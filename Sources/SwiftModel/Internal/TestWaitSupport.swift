import Foundation
#if canImport(Dispatch)
import Dispatch
#endif

private func _monotonicNs() -> UInt64 {
    #if canImport(Dispatch)
    return DispatchTime.now().uptimeNanoseconds
    #else
    return UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
    #endif
}

extension TestAccess {
    // MARK: - waitUntilSettled

    /// Waits until the model is quiet: the test executor has nothing running or queued, the
    /// observation queues are empty and no task is waiting for its first run
    /// (`_driveToStableFixpoint`). It is not about active tasks: a healthy long-lived consumer
    /// (`forEach` over an async sequence, a captured `Observed`) stays active and still settles,
    /// as long as it isn't working.
    ///
    /// It waits as long as necessary. Only evidence of a model that never goes quiet (a runaway
    /// source or task) fails it, or the drive's last-resort ceiling.
    ///
    /// - Parameter cleanup: `true` for the end-of-test cleanup after `cancelAllRecursively`,
    ///   which reports nothing itself: `checkExhaustion` reports the tasks still running.
    ///
    /// Returns `true` when settled, `false` if the wait was cancelled or given up.
    @discardableResult
    package func waitUntilSettled(cleanup: Bool = false, at fileAndLine: FileAndLine) async -> Bool {
        let endWait = _TestWaitLog.begin(cleanup ? "the end-of-test cleanup of the model anchored" : "settle", at: fileAndLine._shortDescription)
        defer { endWait() }
        guard _hasTestExecutor(reportAt: cleanup ? nil : fileAndLine) else { return false }
        let outcome = await _driveToStableFixpoint(
            hangDeadlineNs: _driveCeilingDeadlineNs(),
            graceNs: Self._settleGraceNs,
            runawayBound: Self._settleRunawayFireBound
        )
        switch outcome {
        case .reached:
            return true
        case .runaway(_, let fires):
            // Evidence-based verdict: one reactive call-site did `fires`
            // deliveries within this one settle without ever letting the
            // model go quiet — unbounded same-site work, which no amount
            // of load can produce from a healthy (bounded) pending set.
            // `settleDiagnostics()` names the site via the runaway callout.
            if !cleanup {
                fail("settle() timed out: model never reached a fixpoint — a reactive source fired \(fires)× within this settle without a single quiet gap (runaway).\n\(settleDiagnostics())", at: fileAndLine)
            }
            return false
        case .runawayTask(let site, let resumes):
            if !cleanup {
                fail("settle() timed out: model never reached a fixpoint.\n\(_runawayTaskMessage(site: site, resumes: resumes))", at: fileAndLine)
            }
            return false
        case .gaveUp:
            // Cancellation (the trait cap tearing the test down, or an
            // external kill) is the canceller's report, not settle's.
            // Reporting it here as "never reached a fixpoint" buries the
            // real signal under a misleading secondary issue. An
            // uncancelled `.gaveUp` is the last-resort termination ceiling
            // (`_driveCeilingDeadlineNs`): a wait that produced neither a
            // fixpoint nor runaway evidence for the whole span — a
            // deadlocked drain, or a non-reactive runaway writer.
            if !cleanup, !Task.isCancelled {
                fail("settle() timed out: model never reached a fixpoint (deadlock or runaway).\n\(settleDiagnostics())", at: fileAndLine)
            }
            return false
        }
    }

    /// Compact diagnostic listing models with active tasks at settle-timeout
    /// time. One line per task with model name and source location. When one
    /// reactive registration kept firing right up to the timeout, a runaway
    /// callout is prepended naming it (the usual cause of a non-fixpoint).
    private func settleDiagnostics() -> String {
        var lines: [String] = []
        for info in context.activeTasks {
            for (taskName, fl) in info.tasks {
                lines.append("  \(info.modelName): \"\(taskName)\" @ \(fl.fileID):\(fl.line)")
            }
        }
        let listing = lines.joined(separator: "\n")
        if let runaway = _runawayDiagnosticLine() {
            return runaway + "\n" + listing
        }
        return listing
    }

    /// Explains a `.runawayTask` verdict: the task created at `site` resumed `resumes`
    /// times within one wait without the model going quiet.
    func _runawayTaskMessage(site: FileAndLine, resumes: Int) -> String {
        var label = "@ \(site.fileID):\(site.line)"
        for info in context.activeTasks {
            for (taskName, fl) in info.tasks where fl == site {
                label = "\(info.modelName): \"\(taskName)\""
            }
        }
        return """
          ⚠️ runaway task: \(label) started or resumed \(resumes)× within one wait and was still running.
             A task that loops without ever waiting for anything never lets the model go quiet.
             The usual cause is a timer loop (`while … { try await clock.sleep(…); … }`) on a
             clock whose sleep returns at once, such as an `ImmediateClock`: anchor the model
             with a `TestClock` and advance it, or end the loop when there is nothing to do.
        """
    }

    /// Reports a runaway task found while an `expect` was waiting, at the task's own
    /// call site. The `expect` then fails as unmet.
    func _noteRunawayTask(site: FileAndLine, resumes: Int) {
        fail("expect could not complete: the model never went quiet.\n\(_runawayTaskMessage(site: site, resumes: resumes))", at: site)
    }

    /// If exactly the failure shape "a reactive body that never stops firing"
    /// is present, name it. The runaway is the call site that (a) fired far more
    /// than a one-shot would and (b) was *still firing* at the timeout — i.e. the
    /// model never reached a fixpoint because this source keeps emitting. Returns
    /// nil for other stalls (genuine deadlock, parked task), so their output is
    /// unchanged.
    private func _runawayDiagnosticLine() -> String? {
        let stats = _reactiveFireStats()
        guard !stats.isEmpty else { return nil }
        let now = _monotonicNs()
        let stillFiringWindowNs: UInt64 = 1_000_000_000   // fired within the last 1 s
        let minFiresToFlag = 20                            // a one-shot fires ~once; a runaway, thousands

        var best: (fl: FileAndLine, count: Int)?
        for (fl, s) in stats {
            let stillFiring = s.lastFireNs != 0 && now >= s.lastFireNs && (now &- s.lastFireNs) <= stillFiringWindowNs
            guard stillFiring, s.count >= minFiresToFlag else { continue }
            if best == nil || s.count > best!.count { best = (fl, s.count) }
        }
        guard let best else { return nil }

        // Prefer the active-task label (model + taskName; the taskName already
        // carries "@ file:line" for forEach/onChange). Fall back to the bare
        // location if the call site isn't in activeTasks (e.g. a child context).
        var label = "@ \(best.fl.fileID):\(best.fl.line)"
        for info in context.activeTasks {
            for (taskName, fl) in info.tasks where fl == best.fl {
                label = "\(info.modelName): \"\(taskName)\""
            }
        }
        return """
          ⚠️ likely runaway: \(label) fired \(best.count)× and was still firing at the timeout.
             A reactive source (node.forEach / node.onChange) that keeps firing never reaches a
             fixpoint. It almost certainly emits a non-isSame value each evaluation, or sits in a
             feedback loop (a write that re-triggers it). Make the emitted value isSame/Equatable-
             stable, or break the cycle.
        """
    }
}
