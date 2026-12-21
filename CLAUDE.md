# wah-copy (`wah-copyd`)

Headless Swift 6 / SPM copy helper bundled inside the wildatheart Electron
launcher. Protocol, formats and build steps are in `README.md`.

## Git workflow

The default branch is protected (PR + green CI, linear history). CI and release design: `../wildatheart/dev-docs/09-ci-cd.md`.

- **Never commit on the default branch.** Start each task from the fresh default branch on a new branch: `git fetch origin && git switch -c <type>/<short-name> origin/<default>` (`feat/`, `fix/`, `chore/`, `docs/`, `refactor/`). If another task already has a branch or worktree, don't touch it.
- Commit at each working step. Conventional Commit subject (`feat: resume partial files`), body says why. Never commit secrets, certificates, `.build/` or other build output (including the ffprobe build and release zips).
- Before pushing, run what CI runs: `swift build --build-tests && swift test`. If you touched `scripts/`, also `bash -n` the script (and `shellcheck` if installed).
- When the task is done: `git push -u origin HEAD`, then `gh pr create` with a summary and how it was tested, then `gh pr merge --auto --rebase --delete-branch`: it merges itself once the required checks pass, so don't wait on CI.
- If CI fails on your PR, fix it on the same branch with a new commit. Never force-push a branch someone else has reviewed.
- **Never** create, move or delete tags, create or publish GitHub Releases, or push to the default branch. Releasing (see README "Releasing") happens only when the user asks for it and approves the tag.
- Changing the protocol, transfer-log, manifest or metadata schema is a server-facing change: say so in the PR, because the server's wah-copyd fixtures must be recaptured (dev-docs/09, "What is pinned").
