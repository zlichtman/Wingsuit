# Wingsuit: notes for coding agents

Wingsuit is a macOS app (Swift 6, SwiftPM, AppKit and SwiftUI) that lets a model the user
chooses operate their Mac one checked step at a time. Read README.md and CONTRIBUTING.md first;
their rules apply to agents too.

- Build: `Scripts/build-app.sh` ("Wingsuit Dev", rebuilt freely). `Scripts/build-app.sh
  --install` replaces /Applications/Wingsuit.app and quits a running copy: only when asked to
  install.
- Test: `Scripts/test.sh`; every check must pass.
- Build output stays outside the source folder (`swift build --scratch-path <somewhere else>`).
- Never launch the app on the user's screen unasked; headless self-tests are fine.
- Never load large local models, send paid API requests or read keys without the user's go.
- Commit as fresh commits with clear messages; push only when asked.
- Maintainers' working notes, when present, live in `Notes/` (kept out of git);
  start with `Notes/HANDOFF.md`.
- Commit messages are plain and describe the change; no co-author or tool sign-offs.
