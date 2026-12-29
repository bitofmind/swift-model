### Fixed

- **A test sees writes through the reference a child was set up with.** After `let child = Child().withDependencies { … }` (or `withActivation`) and `parent.child = child`, a write through `child` reached the model but not the test, so `expect` failed with "the tester's recorded state never caught up". Only tests were affected: the app's views and observers got the write.
- **A test sees events sent through the reference a child had before it was added.** After `let child = Child()` and `parent.child = child`, `child.node.send(…)` reached the parent but not the test, so `didSend` failed. A test that is exhaustive on events may now report one it missed before.
