#!/usr/bin/env bash
set -euo pipefail
umask 077

project="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python="${PYTHON:-/usr/bin/python3}"
python="$(command -v "$python")" || { echo "Python interpreter not found" >&2; exit 1; }
agent="com.whisperdictate.server"
domain="gui/$(id -u)"
agents="$HOME/Library/LaunchAgents"
plist="$agents/$agent.plist"
log="$HOME/Library/Logs/WhisperDictateServer.log"

if [[ ! -x "$python" ]]; then
  printf '%s\n' "Expected a Python environment at $python" >&2
  exit 1
fi

mkdir -p "$agents" "$(dirname "$log")"
touch "$log"
chmod 600 "$log"
pending="$(mktemp "$agents/.whisperdictate-server.XXXXXX")"
trap 'rm -f "$pending"' EXIT

"$python" - "$pending" "$agent" "$python" "$project" "$log" <<'PY'
import plistlib
import sys
from pathlib import Path

output, label, python, project, log = sys.argv[1:]
with Path(output).open("wb") as stream:
    plistlib.dump({
        "Label": label,
        "ProgramArguments": [python, str(Path(project) / "dictation_server.py")],
        "WorkingDirectory": project,
        "RunAtLoad": True,
        "KeepAlive": True,
        "ThrottleInterval": 10,
        "ExitTimeOut": 130,
        "StandardOutPath": log,
        "StandardErrorPath": log,
    }, stream)
PY

if launchctl print "$domain/$agent" >/dev/null 2>&1; then
  if cmp -s "$pending" "$plist"; then
    printf '%s\n' "$agent is already loaded."
    exit 0
  fi
  launchctl bootout "$domain/$agent"
fi

mv -f "$pending" "$plist"
launchctl bootstrap "$domain" "$plist"
printf '%s\n' "$agent loaded. Log: $log"
