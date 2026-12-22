# Contributing

Thanks for helping. A few things keep Wingsuit safe and small:

- **Build and test** with `Scripts/build-app.sh` and `Scripts/test.sh` (see the
  README). Every change keeps the self-tests passing.
- **Safety checks are never weakened** to make a task work: approvals, refused apps, secrets that
  are never typed, Stop. If a check gets in the way, propose a better check.
- **No app-specific rules.** Wingsuit works the same in every app; the model decides, and the
  harness checks evidence (the focused field, its contents, the screen).
- **The model's conversation is append-only** within a task: earlier messages, the system prompt and
  the tools never change, or reasoning and caching break.
- **One way to do each thing.** Prefer removing a second copy to adding a third.
- Plain comments that say what and why; tunable numbers live in `Sources/Wingsuit/Tuning.swift`.
