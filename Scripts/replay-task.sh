#!/bin/zsh
# Replay a single local task with a previously built test suite. No dependency updates.
set -euo pipefail
if [[ $# != 1 || ! -f "$1/task.json" ]]; then
    print -u2 "Usage: zsh Scripts/replay-task.sh <recording-folder>"
    exit 2
fi
export WINGSUIT_REPLAY_FOLDER="${1:A}"
exec zsh "${0:A:h}/test.sh" --skip-build --disable-automatic-resolution --filter replaySelectedRecording
