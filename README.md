# Whisper Dictate

Local, offline macOS dictation. Hold `Fn` to record, release to transcribe and paste. Runs entirely on-device, no cloud, no subscription.

## What it does

- **Hold `Fn` / Globe**: record while held.
- **Release `Fn`**: stop, transcribe locally, paste with `Cmd+V`.
- **Double-tap `Fn`**: start recording without holding. Tap `Fn` again to stop.

Menu bar states: `🎙` ready · `🔴` recording · `⏳` transcribing.

Powered by [whisper.cpp](https://github.com/ggml-org/whisper.cpp) with Metal acceleration on Apple Silicon. Default model is `large-v3-turbo` (~1.6 GB). Karabiner-Elements is required to capture the `Fn` key, which macOS does not expose as a global hotkey to regular apps.

## Install — for end users

1. Install **Karabiner-Elements**: <https://karabiner-elements.pqrs.org>
2. Double-click `WhisperDictate-x.y.z.pkg`. macOS will warn that the developer is unverified — right-click the .pkg → **Open** → **Open**.
3. After install, the System Settings panels for Microphone and Accessibility will open automatically. Allow both for **Whisper Dictate**.
4. Open Karabiner-Elements → **Complex Modifications** → **Add rule** → enable **Whisper Dictate: Fn/Globe to F18**.
5. Done. The app auto-starts on login. Hold `Fn` in any text field to dictate.

## Install — for developers (build from source)

```bash
bash install.sh
```

This installs Python 3.11, builds whisper.cpp with Metal, downloads the model, builds the `.app` bundle, and registers the LaunchAgent for the local `dist/Whisper Dictate.app`. After that, grant Microphone + Accessibility in System Settings and enable the Karabiner rule.

To produce a `.pkg` installer for distribution:

```bash
bash build_pkg.sh
```

Outputs `dist/WhisperDictate-x.y.z.pkg` (~1.4 GB, includes the model).
For public distribution, set `CODESIGN_IDENTITY`, `INSTALLER_IDENTITY`, and
optionally `NOTARY_PROFILE` (an `xcrun notarytool` keychain profile) to produce a
Developer ID-signed and notarized package. Without them, the build remains an
ad-hoc personal build and Gatekeeper will warn.

## Configuration

User config lives at `~/Library/Application Support/Whisper Dictate/config.json` (auto-created on first toggle from the menu). Bundle default is at `Contents/Resources/config.json`.
Source checkouts keep overrides in the ignored `config.local.json`, leaving the
tracked `config.json` as the reproducible default.

- `language` — `auto`, `en`, `ru`, etc.
- `paste_after_transcription` — auto-paste or copy-only.
- `tap_threshold_seconds`, `double_tap_window_seconds` — tap/hold timing.
- `initial_prompt` — Whisper prompt to bias style.
- `model_filename` — to swap models, drop a different `ggml-*.bin` into `Contents/Resources/models/` and update this field.
- `persistent_server` — keep one model-loaded worker for lower latency.
- `vad`, `vad_min_duration_seconds` — use Silero VAD only for longer recordings.
- `keep_recordings`, `keep_transcripts` — local retention limits (`0` keeps everything).
- `strip_fillers` — local removal of hesitations and filler words ("э-э", "ну,", "вот.", ", короче,") before cleanup; only unambiguous positions, meaningful "вот"/"там" stay. Default on.
- `local_model` — fast ASR through transcribe.cpp instead of whisper (`gigaam-v3-e2e-rnnt` recommended for Russian, also `gigaam-v3-e2e-ctc`, `parakeet-ultra`, `parakeet-tdt-0.6b-v3`). Needs `~/.local/share/whisper-dictate/bin/transcribe-cli` and the GGUF model in `~/.local/share/whisper-dictate/models/` (or T3 Code's `~/.t3/userdata/speech/models/`). Whisper stays loaded as the fallback. Empty = whisper only.

The global correction dictionary is `dictionary.txt`. Per-application dictionaries
live in `dictionaries/<bundle-id>.txt`; use the menu-bar command to create one for
the last application where dictation was started.

## Причёсывание через Gemini, режимы, общий словарь

- **Причёсывание.** Меню «✨ Причёсывание текста» → Gemini, включено по умолчанию. Распознаёт локальный whisper, в Google уходит **только готовый текст**, аудио остаётся на Маке.
  - Ключи берутся из `~/.config/whisper-dictate/env` (`GEMINI_API_KEY=к1,к2,…`) и перечитываются сами.
  - Модели: текст короче 60 слов идёт в `gemini-3.5-flash-lite`; длиннее и в режимах «письмо»/«код» — в `gemini-3.6-flash`.
  - На 429 берётся следующий ключ, на 404 — следующая модель.
  - Если ответа нет за 1.0 с, уходит дублирующий запрос на flash-lite с другим ключом.
  - Через 4 с (у длинных текстов чуть больше) вставляется сырой текст, диктовка не виснет.
  - Фразы короче 7 слов в обычном режиме не причёсываются (`cleanup_min_words`).
- **Режимы.** Меню «✍️ Режим текста»: Обычный / Письмо / Код (промпт для ИИ).
- **Буфер обмена.** После вставки прежний буфер возвращается через 0.8 с (`restore_clipboard`). Текст доступен в истории.
- **Общий словарь с MacBook (Lite).** Файл `iCloud Drive/WhisperDictate/dictionary.txt` в формате `услышал | вариант = Как писать`; строка с одним словом — подсказка написания.
  - Замены применяются после распознавания, термины идут в Gemini-промпт.
  - Если файл в iCloud выгружен, используется локальная копия `dictionary.cache.txt`.
  - Словари для отдельных приложений лежат в папке `dictionaries/` рядом.
  - Пункт меню «➕ Добавить слово из буфера» дописывает скопированное слово.

## Сервер диктовки

Lite отправляет запись по Tailscale на iMac. GigaAM v3 распознаёт её локально,
затем применяются фильтр слов-паразитов и общий словарь. Для запуска нужны
системный `/usr/bin/python3` (Python 3.9+), установленный `transcribe-cli` и модель `gigaam-v3-e2e-rnnt`.
При сбое GigaAM сервер использует `whisper-cli` с `ggml-large-v3-turbo.bin`, если
оба файла доступны в `vendor/whisper.cpp` (в `build/bin/` и `models/` соответственно).

```bash
/usr/bin/python3 dictation_server.py --check
/usr/bin/python3 dictation_server.py --print-url
/usr/bin/python3 dictation_server.py
```

`--check` проверяет возможность занять порт, доступ к токену и прогрев ASR.
Настройки читаются из `config.json` и `config.local.json`. По умолчанию сервер
слушает `127.0.0.1` и обнаруженный IPv4 Tailscale на порту 8765.
Адрес и порт можно переопределить через `server_bind`/`server_port` или
`--bind`/`--port`. Если интерфейс Tailscale ещё недоступен, запуск завершится
ошибкой, и LaunchAgent повторит попытку. Для работы только через localhost
укажите `--bind 127.0.0.1` или `"server_bind": "127.0.0.1"` в настройках.
Если `--check` проходит, а запрос с другого устройства зависает, проверьте
входящие подключения для системного Python в брандмауэре macOS.

- `GET /v1/health` без авторизации возвращает `ok`, `engine` и `version: 1`.
- `POST /v1/dictate?mode=normal&cleanup=1` принимает сырые `audio/wav` или `audio/aac`
  (ADTS) до 64 МиБ с `Authorization: Bearer <токен>`. Режимы — `normal`,
  `email`, `code`. `app` выбирает словарь приложения, `lang` задаёт язык
  запасному движку Whisper.
- Ответ содержит `text`, `raw_text`, `engine`, `cleanup`, `audio_seconds`
  и `timing` (`decode`, `asr`, `clean`, `total` в секундах). `cleanup`
  содержит имя модели Gemini, `gemini-mixed`, `partial`, `none`, `skipped`,
  `failed` или `rejected`. Длинный текст в обычном режиме может чиститься
  фрагментами с общим сроком и сохранением порядка. При тайм-ауте или
  отклонении фрагмента сервер оставляет его локальный текст.

Токен создаётся в `~/.config/whisper-dictate/server.token` с правами `600`.
Передайте его в настройки Lite через защищённый канал. Временное аудио удаляется
до причёсывания, в журнал попадают только метрики запросов. Gemini получает
только готовый текст и подсказки словаря при включённой чистке. Используйте
`cleanup=0` для полностью локальной обработки. Для тестового запуска можно
передать отдельный токен через `WHISPER_DICTATE_SERVER_TOKEN`.

`bash server/install_server.sh` загружает отдельный LaunchAgent
`com.whisperdictate.server` с журналом `~/Library/Logs/WhisperDictateServer.log`. Интерпретатор можно
переопределить через переменную `PYTHON`.
`bash server/uninstall_server.sh` выгружает его и удаляет plist.

## Development checks

```bash
python -m pip install -r requirements-dev.txt
bash check.sh
```

This runs syntax checks and the regression suite for recording failures, hotkey
timing, transcription cleanup, VAD routing, inference fallback, and dictionaries.

## Where things live

- **Bundle**: `/Applications/Whisper Dictate.app` (installed) or `dist/Whisper Dictate.app` (dev).
- **Model + binaries**: inside the bundle (`Contents/Resources/models/`, `Contents/Resources/whisper-cli-bin/`).
- **Recordings + logs + user config**: `~/Library/Application Support/Whisper Dictate/`.
- **LaunchAgent**: `~/Library/LaunchAgents/com.whisperdictate.app.plist`.
- **Karabiner rule**: `~/.config/karabiner/assets/complex_modifications/whisper_fn_to_f18.json`.

## FAQ

| Question | Answer |
|---|---|
| Internet required? | Only at install time, to download the model and Karabiner-Elements. Dictation itself is fully offline. |
| Max length? | 10 minutes by default (`max_recording_seconds`); set it to `0` for no automatic stop. |
| Cost? | Free. MIT-licensed code, free models, no cloud calls. |
| Privacy? | Audio never leaves your machine. |

## Uninstall

```bash
bash uninstall.sh
```

Removes the LaunchAgent, Karabiner rule, and installed bundle. Data (recordings, user config) is kept; set `PURGE_DATA=1` to wipe it too.

## Troubleshooting

- **Nothing happens on `Fn`**: check `/var/log/karabiner/core_service.log` for rule errors. The rule must be enabled in Karabiner UI.
- **Records but does not paste**: Accessibility permission for `Whisper Dictate.app` is missing or stale. After a rebuild the bundle's signature changes — remove the old Accessibility entry and re-add the bundle.
- **Errors**: see `~/Library/Application Support/Whisper Dictate/whisper-dictate.err.log` (installed) or `whisper-dictate.err.log` in the project folder (dev).
- **Logitech / third-party keyboards**: `Fn` may be handled inside the keyboard and never reach macOS. Map another key (right Option, spare F-key) to the same trigger in Karabiner.
