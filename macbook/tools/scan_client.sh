#!/usr/bin/env bash
# Secret / personal-data scan of a client bundle. Prints findings, never prints secret values.
#   bash macbook/tools/scan_client.sh "path/to/Whisper Dictate Lite.app"
# Exit 1 if anything that looks like a secret or personal data is found.
set -uo pipefail
APP="$1"
fail=0
say() { printf '%s\n' "$*"; }
hit() { say "FAIL $*"; fail=1; }

say "Бандл: $(basename "$APP")"
say "Файлы:"
(cd "$APP" && find . -type f -exec ls -l {} + | awk '{printf "  %10s  %s\n", $5, substr($0, index($0,$9))}')

say ""
say "1) Шаблоны ключей/токенов (grep -a по всем файлам, вкл. модель):"
for pat in 'AIza[0-9A-Za-z_-]{30,}' 'sk-[A-Za-z0-9_-]{20,}' 'sk-ant-' 'ghp_[A-Za-z0-9]{20,}' 'github_pat_' \
           'xox[abpr]-' 'BEGIN [A-Z ]*PRIVATE KEY' 'Bearer [A-Za-z0-9._-]{20,}' 'AKIA[0-9A-Z]{16}'; do
  n=$(grep -raEo "$pat" "$APP" 2>/dev/null | wc -l | tr -d ' ')
  if [ "$n" != "0" ]; then hit "$pat: $n"; else say "  ok   $pat: 0"; fi
done

say ""
say "2) Сверка с нашими настоящими ключами и секретами (значения не печатаются):"
vals=()
if [ -f "$HOME/.config/whisper-dictate/env" ]; then
  while IFS= read -r line; do
    case "$line" in GEMINI_API_KEY*=*|export\ GEMINI_API_KEY*=*)
      v="${line#*=}"; v="${v//\"/}"; v="${v//\'/}"
      IFS=', ;' read -ra parts <<< "$v"
      for p in "${parts[@]}"; do [ ${#p} -ge 12 ] && vals+=("$p"); done ;;
    esac
  done < "$HOME/.config/whisper-dictate/env"
fi
for f in "$HOME"/.secrets/*; do
  [ -f "$f" ] || continue
  while IFS= read -r line; do
    v="${line#*=}"; v="$(printf '%s' "$v" | tr -d ' "'"'")"
    [ ${#v} -ge 12 ] && vals+=("$v")
  done < "$f"
done
say "  проверено значений: ${#vals[@]} (ключи Gemini из ~/.config/whisper-dictate/env + ~/.secrets/*)"
found=0
for v in "${vals[@]}"; do
  if grep -raqF -- "$v" "$APP"; then found=$((found+1)); fi
done
if [ "$found" != "0" ]; then hit "найдено совпадений с нашими секретами: $found"; else say "  ok   совпадений: 0"; fi

say ""
say "3) Наши имена, пути, бизнес-словарь (все файлы, кроме модели — она проверяется по sha256 ниже):"
for pat in '/Users/' 'vladimir' 'kuznetsov' 'kuzy' '\.secrets' 'openclaw' 'jackie' 'Salutem' 'Veeqo' 'STARFIT' \
           'Still Frozen' 'lg-tv' 'webos' '\.t3/worktrees'; do
  n=$(grep -raiEo --exclude='ggml-*.bin' -- "$pat" "$APP" 2>/dev/null | wc -l | tr -d ' ')
  if [ "$n" != "0" ]; then hit "$pat: $n"; else say "  ok   $pat: 0"; fi
done
MODEL_SHA="1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b"
m="$APP/Contents/Resources/whisper/ggml-small.bin"
if [ -f "$m" ]; then
  got=$(shasum -a 256 "$m" | cut -d' ' -f1)
  if [ "$got" = "$MODEL_SHA" ]; then
    say "  ok   ggml-small.bin = официальный файл huggingface.co/ggerganov/whisper.cpp (sha256 $got)"
    say "       (в его словаре токенов есть общие слова вроде «Vladimir», «Jackie» — это словарь OpenAI Whisper, не наши данные)"
  else
    hit "ggml-small.bin sha256 $got не совпадает с официальным"
  fi
fi

say ""
say "4) Личные файлы (WAV, логи, история, env, настройки, словари пользователя):"
bad=$(cd "$APP" && find . -type f \( -iname '*.wav' -o -iname '*.m4a' -o -iname '*.aac' -o -iname '*.log' \
      -o -iname '*.jsonl' -o -name 'env' -o -name '.env*' -o -name 'lite.json' -o -name 'dictionary.txt' \
      -o -name '*.cache.txt' -o -iname '*history*' -o -iname '*transcript*' -o -name '.DS_Store' \))
if [ -n "$bad" ]; then hit "$bad"; else say "  ok   нет"; fi

say ""
say "5) Слова key/token в исполняемом файле приложения (strings, для ручного просмотра):"
strings -a "$APP/Contents/MacOS/WhisperDictateLite" | grep -iE 'key|token' | grep -viE '^_|swift' | sort -u | sed 's/^/  /' | head -60
say "  whisper-cli: строк с key/token — $(strings -a "$APP/Contents/Resources/whisper/whisper-cli" | grep -ciE 'key|token') (токены модели whisper, без значений-секретов; см. п.1-2)"

say ""
if [ "$fail" = "0" ]; then say "ИТОГ: чисто"; else say "ИТОГ: НАЙДЕНЫ ПРОБЛЕМЫ"; fi
exit $fail
