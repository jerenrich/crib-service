# Crib Service

Nursery cry monitor: iPhone and Watch apps in `ios/`, Cloudflare Worker in `worker/`. Missed alerts are the worst failure. See `docs/developer-guide.md` for details.

## Before every PR

- Run `scripts/check.sh` and fix any failures. It runs the shared Swift, Worker and iOS unit tests. GitHub runs only the Worker tests, so nothing else checks the iOS app.
- If the change affects screens or onboarding, run `scripts/check.sh --ui` instead.
- State in the PR what you ran and the result. If you skipped something, say so.

After adding or removing a Swift file, run `python3 scripts/generate-project.py`.
