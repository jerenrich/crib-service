# Crib Service

Nursery cry monitor: iPhone and Watch apps in `ios/`, Cloudflare Worker in `worker/`. Missed alerts are the worst failure. See `docs/developer-guide.md` for details.

## Before every PR

- Run `scripts/check.sh` and fix any failures. It runs the shared Swift, Worker and iOS unit tests. GitHub runs only the Worker tests, so nothing else checks the iOS app.
- If the change affects screens or onboarding, run `scripts/check.sh --ui` instead.
- State in the PR what you ran and the result. If you skipped something, say so.

## Running iOS tests

- Use `scripts/check.sh --only TEST...` for selected unit or UI tests. Name a class, a test, or `Class/test`.
- Never run `xcodebuild test` directly. It skips the queue that stops worktrees overloading this Mac.
- Runs wait for each other, sometimes for 10 minutes or more. Run the script in the background, and don't stop another session's run.
- If a test fails and then passes on a rerun, say so in the PR. Don't just call it flaky: one such test was a real server bug.

After adding or removing a Swift file, run `python3 scripts/generate-project.py`.
