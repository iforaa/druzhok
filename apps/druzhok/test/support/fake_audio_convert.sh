#!/usr/bin/env bash
# Stands in for ops/audio-convert's --inner part in tests (Runner.Local): no
# ffmpeg. The input decides: "BAD…" fails (exit 3), "SLOW…" times out (exit 4),
# "GONE…" exits 5; anything else becomes out/reference.mp3 = "MP3:" + input.
set -euo pipefail
[ "$1" = --inner ] || exit 2
job=$2
in="$job/in/input"
case "$(head -c 4 "$in")" in
  BAD*) echo "fake: unreadable" >&2; exit 3;;
  SLOW) exit 4;;
  GONE) exit 5;;
esac
{ printf 'MP3:'; cat "$in"; } > "$job/out/reference.mp3"
echo "$job/out/reference.mp3"
