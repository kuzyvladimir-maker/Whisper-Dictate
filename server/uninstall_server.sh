#!/usr/bin/env bash
set -euo pipefail

agent="com.whisperdictate.server"
target="gui/$(id -u)/$agent"
if launchctl print "$target" >/dev/null 2>&1; then
  launchctl bootout "$target"
fi
rm -f "$HOME/Library/LaunchAgents/$agent.plist"
printf '%s\n' "$agent removed."
