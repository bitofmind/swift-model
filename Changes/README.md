# Unreleased changes

One file per pull request, so two open pull requests never conflict in `CHANGELOG.md`.

Add `Changes/<topic>.md`, written like the changelog itself: one or more headings
(`### Added`, `### Changed`, `### Deprecated`, `### Removed`, `### Fixed`, `### Performance`,
`### Tests`, `### Documentation`) with their entries below.

```markdown
### Fixed

- **What was wrong, in one sentence.** What a user of the library saw, and what happens now.
```

`scripts/changelog` prints them all as the next release's notes. `scripts/release` moves
them into `CHANGELOG.md` and deletes the files. Don't edit `CHANGELOG.md` in a pull request.
