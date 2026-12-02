#!/usr/bin/env bash
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$APP_DIR"

PYTHON="${PYTHON:-$APP_DIR/.venv/bin/python}"

SOURCES=(main.py paste.py recorder.py transcriber.py vocabulary.py whisper_server.py cleaner.py gemini_client.py
         live_chunker.py transcribe_engine.py dictation_server.py)

"$PYTHON" -m py_compile "${SOURCES[@]}"
"$PYTHON" -m ruff check "${SOURCES[@]}" tests
"$PYTHON" -m unittest discover -s tests -v
if [[ "$(uname -s)" == Darwin ]]; then
  for suite in dictation_server cleaner gemini_client; do
    /usr/bin/python3 -m unittest discover -s tests -p "test_${suite}.py" -v
  done
fi
for script in install.sh build_app.sh build_pkg.sh uninstall.sh control.sh check.sh \
              server/install_server.sh server/uninstall_server.sh macbook/install.sh macbook/build.sh; do
  bash -n "$script"
done
jq empty config.json karabiner/whisper_fn_to_f18.template.json

echo "All checks passed."
