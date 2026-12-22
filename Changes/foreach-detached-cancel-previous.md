### Fixed

- **`node.forEach` with both `cancelPrevious: true` and `isDetached: true` ignored `isDetached` for the task that reads the sequence.** That task inherited the caller's actor and task-local values, while the task running the closure was detached. Both are detached now, as in `onChange`.
