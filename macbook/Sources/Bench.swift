import AVFoundation
import Cocoa

// Command-line entry points (no menu bar):
//   --bench [--model M] [--mode normal|email|code] [--format aac|wav] [--cold] file...
//   --bench --local [--local-model ID] file...   same through the local engine
//   --local-models                                                    local models and their status
//   --download-model ID                                               download + SHA-256 check
//   --list-models                                                     models available to the key
//   --selftest                                                        offline checks
//   --speech-check [--mode M] [--chars N[,M]] [--text F[,G]] [--local-text L] file...
//                                        seconds of speech (pauses excluded), the background level
//                                        and the fallback guard's verdict for answers of N characters
//                                        or for the actual answer texts in files F, G (same clean,
//                                        units and guard as the app; with L, a local transcript,
//                                        also the ending cross-check). Offline, prints numbers only,
//                                        never the texts
// The bench runs the same GeminiClient the app uses. Without --cold it warms the connection
// first, exactly like the app does when recording starts.

enum CLI {
    static func run(_ args: [String]) -> Int32 {
        var files: [String] = []
        var models: [String] = []
        var mode = DictationMode.normal
        var cold = false
        var useLocal = false
        var useServer = false
        var skipCleanup = false
        var localModel: String?
        var format = Settings.shared.audioFormat
        var opts = BenchOptions()
        var command = ""
        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "--bench", "--list-models", "--selftest", "--mic-test", "--aac-check", "--server-check",
                 "--speech-check": command = a
            case "--chars":
                i += 1
                if i < args.count { opts.chars = args[i].split(separator: ",").compactMap { Int($0) } }
            case "--text":
                i += 1
                if i < args.count { opts.texts = args[i].split(separator: ",").map(String.init) }
            case "--local-text":
                i += 1
                if i < args.count { opts.localText = args[i] }
            case "--server-http-host":
                guard args.count <= 2 else { return 2 }
                let value = args.count == 2 ? args[1] : Settings.shared.serverURL
                guard let url = Settings.parseServerURL(value) else { return args.count == 2 ? 2 : 0 }
                if url.scheme?.lowercased() == "http", let host = url.host { print(host.lowercased()) }
                return 0
            case "--configure-server-url":
                guard args.count == 2, let url = Settings.bundledServerURL(args[1]) else {
                    print("Нужен адрес сервера из сборки для HTTP или адрес HTTPS без пути и параметров")
                    return 2
                }
                do { try Settings.updateServerURL(url.absoluteString) } catch {
                    print("Не удалось обновить lite.json")
                    return 2
                }
                return 0
            case "--model":
                i += 1
                if i < args.count { models.append(args[i]) }
            case "--mode":
                i += 1
                if i < args.count, let m = DictationMode(rawValue: args[i]) { mode = m }
            case "--cold": cold = true
            case "--local": useLocal = true
            case "--server": useServer = true
            case "--no-cleanup": skipCleanup = true
            case "--local-model":
                i += 1
                if i < args.count { localModel = args[i]; useLocal = true }
            case "--local-models": command = a
            case "--download-model":
                command = a
                i += 1
                if i < args.count { localModel = args[i] }
            case "--format":
                i += 1
                if i < args.count { format = args[i] }
            case "--no-hedge": opts.hedge = false
            case "--no-dict": opts.dictionary = false
            case "--quiet": opts.quiet = true
            case "--thinking":
                i += 1
                if i < args.count { opts.thinking = args[i] }
            case "--repeat":
                i += 1
                if i < args.count, let n = Int(args[i]) { opts.repeats = max(1, n) }
            case "--pause":
                i += 1
                if i < args.count, let p = Double(args[i]) { opts.pause = max(0, p) }
            default: files.append(a)
            }
            i += 1
        }
        switch command {
        case "--selftest": return selftest()
        case "--mic-test": return micTest()
        case "--aac-check": return aacCheck(files)
        case "--list-models": return listModels()
        case "--local-models": return listLocalModels()
        case "--download-model": return downloadModel(localModel ?? "")
        case "--server-check": return serverCheck()
        case "--speech-check": return speechCheck(files, chars: opts.chars, texts: opts.texts,
                                                  localText: opts.localText, mode: mode)
        case "--bench" where useServer && useLocal:
            print("Выберите один режим замера: --server или --local")
            return 2
        case "--bench" where useServer:
            return benchServer(files: files, models: models, mode: mode, format: format,
                               opts: opts, skipCleanup: skipCleanup)
        case "--bench" where useLocal: return benchLocal(files: files, modelID: localModel)
        case "--bench": return bench(files: files, models: models, mode: mode, cold: cold, format: format, opts: opts)
        default:
            print("usage: WhisperDictateLite --bench [--model M] [--mode normal|email|code] [--cold] file...")
            print("       WhisperDictateLite --list-models | --selftest")
            print("       WhisperDictateLite --bench --server [--no-cleanup] [--quiet] file... | --server-check")
            return 2
        }
    }

    private static func client() -> GeminiClient? {
        let keys = Env.loadKeys()
        guard !keys.isEmpty else {
            print("Нет ключа: GEMINI_API_KEY в окружении или в \(Paths.envFile.path)")
            return nil
        }
        let c = GeminiClient()
        c.setKeys(keys)
        return c
    }

    private static func serverClient(skipCleanup: Bool = false) -> DictationServer? {
        let settings = Settings.shared
        guard let url = Settings.bundledServerURL(settings.serverURL) else {
            print("server_url не задан или неверен")
            return nil
        }
        guard let token = Env.loadServerToken() else {
            print("Токен сервера отсутствует или неверен формат файла server.token")
            return nil
        }
        return DictationServer(url: url, token: token, deadlineSeconds: settings.serverDeadlineSeconds,
                               cleanup: settings.serverCleanup && !skipCleanup)
    }

    private static func serverCheck() -> Int32 {
        guard let server = serverClient() else { return 2 }
        do {
            let health = try waitForCallback { server.health(completion: $0) }.get()
            try waitForCallback { server.checkAuthorization(completion: $0) }.get()
            print("ok · \(health.engine) · v\(health.version)")
            return 0
        } catch {
            print("server failed: \(error.localizedDescription)")
            return 1
        }
    }

    private static func benchServer(files: [String], models: [String], mode: DictationMode, format: String,
                                    opts: BenchOptions, skipCleanup: Bool) -> Int32 {
        guard !files.isEmpty, let server = serverClient(skipCleanup: skipCleanup) else { return 2 }
        let settings = Settings.shared
        let gemini = GeminiClient()
        gemini.setKeys(Env.loadKeys())
        gemini.hedgeEnabled = opts.hedge
        gemini.thinkingOverride = opts.thinking
        let local = LocalWhisper()
        let dictionary = UserDictionary.shared
        var failed = false
        for path in files.flatMap({ Array(repeating: $0, count: opts.repeats) }) {
            let file = URL(fileURLWithPath: path)
            guard let samples = try? Audio.load(file) else {
                print("\(file.lastPathComponent): не читается")
                failed = true
                continue
            }
            let seconds = Double(samples.count) / Recorder.sampleRate
            let peak = Audio.peak(samples)
            let probeStarted = Date()
            let health = waitForCallback { server.health(completion: $0) }
            let probeSeconds = Date().timeIntervalSince(probeStarted)
            let start = Date()
            let upload = Audio.encodeForUpload(samples, format: format)
            do {
                _ = try health.get()
                let dictation = try waitForCallback { done in
                    server.dictate(audio: upload.data, mime: upload.mime, seconds: seconds, mode: mode,
                                   app: nil, completion: done)
                }.get()
                print(dictation.timingLine)
                let delivered = try dictation.response.deliveryText(mode: mode, peak: peak, seconds: seconds)
                dictionary.refresh()
                let text = opts.dictionary ? dictionary.apply(delivered, bundleID: nil) : delivered
                if !printBenchResult(file: file, start: start, engine: dictation.response.engineLabel, text: text,
                                     quiet: opts.quiet) { failed = true }
            } catch {
                if case .failure = health {
                    print(String(format: "server failed: health — %@ (%.2fs), запасной путь", error.localizedDescription,
                                 probeSeconds))
                } else {
                    print(String(format: "server failed: %@ (%.2fs), запасной путь", error.localizedDescription,
                                 Date().timeIntervalSince(start)))
                }
                dictionary.refresh()
                let entries = opts.dictionary ? dictionary.entries(for: nil) : []
                let chain = models.isEmpty ? settings.models(mode: mode, seconds: seconds) : models
                let activity = SpeechActivity.measure(samples)
                let geminiResult: Result<GeminiResult, GeminiError> = waitForCallback { done in
                    gemini.transcribe(audio: upload.data, mimeType: upload.mime, audioSeconds: seconds,
                                     system: Prompts.system(mode: mode, dictionary: entries), user: Prompts.user,
                                     models: chain,
                                     accept: { TranscriptGuard.accepts($0, activity: activity, mode: mode) },
                                     completion: done)
                }
                // Same as the app: no Gemini text (an error or an empty answer) → local engine.
                func localFallback() {
                    let result = waitForCallback { done in
                        local.transcribe(samples: samples, language: settings.language,
                                         hint: Prompts.whisperHint(dictionary: entries), completion: done)
                    }
                    switch result {
                    case .success(let text):
                        if !printBenchResult(file: file, start: start, engine: local.locate()?.name ?? "локально",
                                             text: UserDictionary.apply(text, entries: entries), quiet: opts.quiet) {
                            failed = true
                        }
                    case .failure:
                        print("\(file.lastPathComponent): ошибка локального движка")
                        failed = true
                    }
                }
                switch geminiResult {
                case .success(let result):
                    let cleaned = Prompts.clean(result.text, mode: mode)
                    if cleaned.isEmpty {
                        print("\(file.lastPathComponent): Gemini вернул пустой текст")
                        if settings.localFallback && local.isAvailable { localFallback() } else { failed = true }
                        break
                    }
                    if TranscriptGuard.isSuspect(cleaned, activity: activity, mode: mode) {
                        guard let v = verifySuspect(cleaned, model: result.model, activity: activity, mode: mode,
                                                    samples: samples, local: local,
                                                    hint: Prompts.whisperHint(dictionary: entries),
                                                    file: file.lastPathComponent) else {
                            failed = true
                            break
                        }
                        if !printBenchResult(file: file, start: start, engine: v.engine,
                                             text: UserDictionary.apply(v.text, entries: entries), quiet: opts.quiet) {
                            failed = true
                        }
                        break
                    }
                    let text = UserDictionary.apply(cleaned, entries: entries)
                    if !printBenchResult(file: file, start: start, engine: result.model, text: text, quiet: opts.quiet) {
                        failed = true
                    }
                case .failure(let error) where error.allowsLocalFallback && settings.localFallback && local.isAvailable:
                    localFallback()
                case .failure(let error):
                    let reason: String
                    if case .noKeys = error { reason = "нет ключа Gemini" } else { reason = "ошибка Gemini" }
                    print("\(file.lastPathComponent): \(reason), запись не распознана")
                    failed = true
                }
            }
            if opts.pause > 0 { Thread.sleep(forTimeInterval: opts.pause) }
        }
        return failed ? 1 : 0
    }

    /// Same rule as the app for an answer too short for the speech heard: the local engine
    /// confirms it or replaces it (by the ending check); without a local result the fragment is
    /// not printed as the result and the file counts as failed.
    private static func verifySuspect(_ cleaned: String, model: String, activity: SpeechActivity, mode: DictationMode,
                                      samples: [Int16], local: LocalWhisper, hint: String,
                                      file: String) -> (text: String, engine: String)? {
        print("\(file): ответ Gemini неполный? \(TranscriptGuard.describe(cleaned, activity, mode: mode))")
        let settings = Settings.shared
        let localText = settings.localFallback && local.isAvailable
            ? try? waitForCallback({ done in
                local.transcribe(samples: samples, language: settings.language, hint: hint, completion: done)
            }).get() : nil
        guard let lt = localText, !lt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            print("\(file): не подтверждено, результат не выдан (запись остаётся)")
            return nil
        }
        let name = local.locate()?.name ?? "локально"
        return TranscriptGuard.resolve(gemini: cleaned, local: lt, mode: mode) == .local
            ? (lt, "\(name) (Gemini неполный)") : (cleaned, "\(model), сверено: \(name)")
    }

    /// False for an empty text: like the app ("речь не распознана"), that is not a result.
    @discardableResult
    private static func printBenchResult(file: URL, start: Date, engine: String, text: String, quiet: Bool) -> Bool {
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        print(String(format: "%@ → %.2fs · %@%@", file.lastPathComponent, Date().timeIntervalSince(start), engine,
                     empty ? " · пустой текст, результат не выдан" : ""))
        if !quiet && !empty { print(text) }
        return !empty
    }

    private static func listModels() -> Int32 {
        guard let c = client() else { return 2 }
        let done = DispatchSemaphore(value: 0)
        c.listModels { names in
            names.filter { $0.contains("flash") || $0.contains("gemini-3") }.forEach { print($0) }
            done.signal()
        }
        done.wait()
        return 0
    }

    struct BenchOptions {
        var hedge = true
        var dictionary = true
        var thinking: String?
        var repeats = 1
        var pause = 1.0
        var quiet = false
        var chars: [Int] = []
        var texts: [String] = []
        var localText: String?
    }

    private static func speechCheck(_ files: [String], chars: [Int], texts: [String], localText: String?,
                                    mode: DictationMode) -> Int32 {
        guard !files.isEmpty else {
            print("usage: WhisperDictateLite --speech-check [--mode normal|code] [--chars N[,M...]] "
                  + "[--text answer.txt[,other.txt]] [--local-text local.txt] file...")
            return 2
        }
        // Answer texts are private dictations: only their lengths and the verdicts are printed.
        var answers: [(name: String, raw: String)] = []
        for path in texts {
            guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
                print("\((path as NSString).lastPathComponent): не читается"); return 2
            }
            answers.append(((path as NSString).lastPathComponent, raw))
        }
        var local: String?
        if let path = localText {
            guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
                print("\((path as NSString).lastPathComponent): не читается"); return 2
            }
            local = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func db(_ v: Float) -> String { v > 0 ? String(format: "%.0f dBFS", 20 * log10(Double(v))) : "-inf" }
        var failed = false
        for path in files {
            guard let samples = try? Audio.load(URL(fileURLWithPath: path)) else {
                print("\((path as NSString).lastPathComponent): не читается"); failed = true; continue
            }
            let a = SpeechActivity.measure(samples)
            let state = !a.reliable ? "off (speech not clearly above background)"
                : a.speechSeconds < TranscriptGuard.minimumSpeechSeconds ? "off (short speech)"
                : "min \(TranscriptGuard.expectedUnits(a, mode: mode)) units"
            var line = String(format: "%@: %.2fs, peak %.2f, %@ background %@, voice %@, speech %.1fs in %d segments, guard %@",
                              (path as NSString).lastPathComponent, a.seconds, Audio.peak(samples),
                              a.voiceBand ? "voice band" : "full band", db(a.floorRMS),
                              db(a.loudRMS), a.speechSeconds, a.segments, state)
            for n in chars {
                // Units ≈ 0.83 × characters for Russian prose with spaces and punctuation, no digits.
                let units = Int(Double(n) * 0.83)
                let suspect = TranscriptGuard.applies(a) && units < TranscriptGuard.expectedUnits(a, mode: mode)
                line += " · \(n) chars ≈ \(units) units → \(suspect ? "SUSPECT" : "ok")"
            }
            print(line)
            for answer in answers {
                // The app's path: clean, then the race filter and the suspect check, then (if a
                // local transcript is given) the ending cross-check that decides a suspect answer.
                let text = Prompts.clean(answer.raw, mode: mode)
                var verdict: String
                if text.isEmpty {
                    verdict = "empty after cleanup → not accepted, no text"
                } else if TranscriptGuard.accepts(answer.raw, activity: a, mode: mode) {
                    verdict = "ok"
                } else {
                    verdict = "SUSPECT"
                    if let l = local, !l.isEmpty {
                        let choice = TranscriptGuard.resolve(gemini: text, local: l, mode: mode)
                        verdict += String(format: ", local %d units → %@", TranscriptGuard.units(l, mode: mode),
                                          choice == .gemini ? "Gemini confirmed" : "local replaces Gemini")
                    } else {
                        verdict += ", no local transcript → not pasted"
                    }
                }
                print("   \(answer.name): \(text.count) chars, \(TranscriptGuard.units(text, mode: mode)) units → \(verdict)")
            }
        }
        return failed ? 1 : 0
    }

    private static func bench(files: [String], models: [String], mode: DictationMode, cold: Bool,
                              format: String, opts: BenchOptions = BenchOptions()) -> Int32 {
        guard let c = client() else { return 2 }
        c.hedgeEnabled = opts.hedge
        c.thinkingOverride = opts.thinking
        c.timing.onTiming = { line in print("   · " + line) }
        UserDictionary.shared.refresh()
        let dict = opts.dictionary ? UserDictionary.shared.entries(for: nil) : []
        let system = Prompts.system(mode: mode, dictionary: dict)
        print("hedge=\(opts.hedge) dictionary=\(dict.count) terms thinking=\(opts.thinking ?? "default") repeats=\(opts.repeats)")
        var failures = 0
        let local = LocalWhisper()
        let route = models.isEmpty ? "auto (\(Settings.shared.fastModel) во всех режимах; \(Settings.shared.model) запасная)" : models.joined(separator: ",")
        print("arch=\(machineArch()) keys=\(c.keyCount) models=\(route) mode=\(mode.rawValue) format=\(format) warm=\(!cold)")
        var totals: [Double] = []
        for path in files.flatMap({ Array(repeating: $0, count: opts.repeats) }) {
            let url = URL(fileURLWithPath: path)
            let samples: [Int16]
            do { samples = try Audio.load(url) } catch {
                print("\(url.lastPathComponent): не читается (\(error.localizedDescription))")
                continue
            }
            let seconds = Double(samples.count) / Recorder.sampleRate
            let chain = models.isEmpty ? Settings.shared.models(mode: mode, seconds: seconds) : models
            let activity = SpeechActivity.measure(samples)
            if !cold {
                c.warmUp()
                Thread.sleep(forTimeInterval: 1.0)
            }
            // Timed from "key release": encoding + request + cleanup, as in the app.
            let t0 = Date()
            let upload = Audio.encodeForUpload(samples, format: format)
            let done = DispatchSemaphore(value: 0)
            var line = ""
            var text = ""
            var model = ""
            // Same completeness rule as the app, so a fragment does not win the race here either.
            c.transcribe(audio: upload.data, mimeType: upload.mime, audioSeconds: seconds, system: system,
                         user: Prompts.user, models: chain,
                         accept: { TranscriptGuard.accepts($0, activity: activity, mode: mode) }) { r in
                let dt = Date().timeIntervalSince(t0)
                switch r {
                case .success(let res):
                    text = Prompts.clean(res.text, mode: mode)
                    model = res.model
                    totals.append(dt)
                    line = String(format: "%@\taudio %.1fs\t%@ %dKB\t→ %.2fs\t%@ key#%d tries=%d",
                                  url.lastPathComponent, seconds, upload.mime, upload.data.count / 1024, dt, res.model,
                                  res.keyIndex + 1, res.attempts)
                case .failure(let e):
                    failures += 1
                    line = String(format: "%@\taudio %.1fs\tFAILED after %.2fs: %@", url.lastPathComponent,
                                  seconds, dt, e.localizedDescription)
                }
                done.signal()
            }
            done.wait()
            Thread.sleep(forTimeInterval: 0.2)   // let the timing delegate report
            print(line)
            if !model.isEmpty && text.isEmpty {
                // An empty answer ("(тишина)") is not a successful result, same as in the app.
                print("   пустой текст, результат не выдан")
                totals.removeLast()
                failures += 1
            } else if !model.isEmpty && TranscriptGuard.isSuspect(text, activity: activity, mode: mode) {
                // Same rule as the app and --bench --server: a fragment is not a result.
                if let v = verifySuspect(text, model: model, activity: activity, mode: mode, samples: samples,
                                         local: local, hint: Prompts.whisperHint(dictionary: dict), file: url.lastPathComponent) {
                    print("   → \(v.engine)")
                    text = v.text
                } else {
                    totals.removeLast()
                    failures += 1
                    text = ""
                }
            }
            if !text.isEmpty && !opts.quiet { print("   " + text.replacingOccurrences(of: "\n", with: "\n   ")) }
            if opts.pause > 0 { Thread.sleep(forTimeInterval: opts.pause) }
        }
        if !totals.isEmpty {
            let sorted = totals.sorted()
            let p90 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))]
            print(String(format: "release→text: ok %d, failed %d; median %.2fs, p90 %.2fs, min %.2fs, max %.2fs",
                         sorted.count, failures, sorted[sorted.count / 2], p90, sorted.first!, sorted.last!))
        } else {
            print("release→text: ok 0, failed \(failures)")
        }
        return failures > 0 ? 1 : 0
    }

    private static func downloadModel(_ id: String) -> Int32 {
        guard let m = SpeechModels.model(id: id) else {
            print("неизвестная модель: \(id). Есть: \(SpeechModels.all.map { $0.id }.joined(separator: ", "))")
            return 2
        }
        if let f = SpeechModels.file(for: m) { print("уже есть: \(f)"); return 0 }
        var outcome: Result<String, Error>?
        var shown = -1
        ModelDownloader.shared.start(m) { outcome = $0 }
        while outcome == nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            let pct = Int(ModelDownloader.shared.progress * 100)
            if pct / 10 != shown / 10 { shown = pct; print("\(m.id): \(pct)%") }
        }
        switch outcome! {
        case .success(let path): print("готово, SHA-256 совпала: \(path)"); return 0
        case .failure(let e): print("ошибка: \(e.localizedDescription)"); return 1
        }
    }

    private static func listLocalModels() -> Int32 {
        print("transcribe-cli: \(SpeechModels.transcribeCli() ?? "не найден")")
        print("whisper.cpp: \(LocalWhisper().locateWhisperCpp().map { "\($0.cli) + \(($0.model as NSString).lastPathComponent)" } ?? "не установлен")")
        for m in SpeechModels.all {
            let mark = Settings.shared.localModel == m.id ? "*" : " "
            print("\(mark) \(m.id)\t\(m.title)\tru WER \(m.werRu)%\t\(m.sizeText)\t\(SpeechModels.file(for: m) ?? "не скачана")")
        }
        return 0
    }

    private static func benchLocal(files: [String], modelID: String?) -> Int32 {
        let local = LocalWhisper()
        if let id = modelID, let m = SpeechModels.model(id: id), SpeechModels.file(for: m) == nil {
            print("модель \(id) не скачана")
            return 2
        }
        guard let found = local.locate(modelID: modelID) else {
            print(LocalWhisperError.notInstalled.localizedDescription)
            return 2
        }
        print("arch=\(machineArch()) engine=\(found.name) cli=\(found.cli) model=\((found.model as NSString).lastPathComponent)")
        UserDictionary.shared.refresh()
        let hint = Prompts.whisperHint(dictionary: UserDictionary.shared.entries(for: nil))
        for path in files {
            let url = URL(fileURLWithPath: path)
            guard let samples = try? Audio.load(url) else { continue }
            let t0 = Date()
            let done = DispatchSemaphore(value: 0)
            var line = ""
            local.transcribe(samples: samples, language: Settings.shared.language, hint: hint, modelID: modelID) { r in
                switch r {
                case .success(let text):
                    line = String(format: "%@\taudio %.1fs\t→ %.2fs\n   %@", url.lastPathComponent,
                                  Double(samples.count) / Recorder.sampleRate, Date().timeIntervalSince(t0), text)
                case .failure(let e):
                    line = "\(url.lastPathComponent)\tFAILED: \(e.localizedDescription)"
                }
                done.signal()
            }
            done.wait()
            print(line)
        }
        return 0
    }

    /// Does AAC encoding keep the END of the audio? Encodes in memory, decodes back and
    /// compares the energy of the last 50 ms windows (numbers only, no audio leaves).
    private static func aacCheck(_ files: [String]) -> Int32 {
        func tailRMS(_ s: [Int16], windows: Int) -> [String] {
            let win = 800
            return (1...windows).reversed().map { k -> String in
                let end = s.count - (k - 1) * win, start = max(0, end - win)
                guard end > start else { return "-" }
                var acc = 0.0
                for v in s[start..<end] { acc += Double(v) * Double(v) }
                return String(format: "%.3f", (acc / Double(end - start)).squareRoot() / 32768)
            }
        }
        for path in files {
            guard let pcm = try? Audio.load(URL(fileURLWithPath: path)), let aac = Audio.aac(pcm) else { continue }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("wdl-aac-\(UUID().uuidString).aac")
            defer { try? FileManager.default.removeItem(at: tmp) }
            guard (try? aac.write(to: tmp)) != nil, let back = try? Audio.load(tmp) else { continue }
            print(String(format: "%@: pcm %d samples, aac-decoded %d (+%d)", (path as NSString).lastPathComponent,
                         pcm.count, back.count, back.count - pcm.count))
            print("   pcm  last 6x50ms: " + tailRMS(pcm, windows: 6).joined(separator: " "))
            // Decoded stream = encoder priming (2112) + audio + padding: align on the priming offset.
            let aligned = Array(back.dropFirst(2112).prefix(pcm.count))
            print("   aac  last 6x50ms: " + tailRMS(aligned, windows: 6).joined(separator: " ")
                  + String(format: "  (aligned %d of %d)", aligned.count, pcm.count))
        }
        return 0
    }

    /// Two short captures in a row: the second must reuse the open engine (no "mic opened"
    /// in between). No hotkeys involved.
    private static func micTest() -> Int32 {
        let r = Recorder()
        r.idleCloseSeconds = 2
        for i in 1...2 {
            do { try r.start() } catch {
                print("start failed: \(error.localizedDescription)")
                return 1
            }
            Thread.sleep(forTimeInterval: 1.5)
            let (samples, peak) = r.stop()
            print(String(format: "capture %d: %.2fs, peak %.3f, live level %.3f, audio lag at stop %.0f ms", i,
                         Double(samples.count) / Recorder.sampleRate, peak, r.currentLevel, r.lastDrain.lagMs))
            Thread.sleep(forTimeInterval: 0.3)
        }
        Thread.sleep(forTimeInterval: 2.5)   // idle close fires
        print("done (see ~/Library/Logs/WhisperDictateLite.log for mic opened/closed)")
        return 0
    }

    private static func selftest() -> Int32 {
        var ok = true
        func check(_ name: String, _ cond: Bool, _ detail: String = "") {
            print("\(cond ? "ok  " : "FAIL") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
            if !cond { ok = false }
        }
        print("arch=\(machineArch()) macOS=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        // Checks drive the real pipeline; keep their log lines out of the installed app's log.
        let selftestLog = FileManager.default.temporaryDirectory.appendingPathComponent("wdl-selftest-\(UUID().uuidString).log")
        Log.overrideURL = selftestLog
        defer { try? FileManager.default.removeItem(at: selftestLog) }

        var tone = [Int16](repeating: 0, count: 16000)
        for n in 0..<tone.count {
            let phase: Double = Double(n) * 2.0 * Double.pi * 440.0 / 16000.0
            tone[n] = Int16(8000.0 * Foundation.sin(phase))
        }
        let wav = Audio.wav(tone)
        check("wav header", wav.count == 44 + 32000 && wav.prefix(4) == Data("RIFF".utf8))
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("wdl-selftest-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmp) }
        if (try? wav.write(to: tmp)) != nil, let back = try? Audio.load(tmp) {
            check("wav round trip", abs(back.count - tone.count) < 64, "\(back.count) samples")
        } else {
            check("wav round trip", false)
        }

        if let aac = Audio.aac(tone) {
            let aacFile = FileManager.default.temporaryDirectory.appendingPathComponent("wdl-selftest-\(UUID().uuidString).aac")
            defer { try? FileManager.default.removeItem(at: aacFile) }
            let decoded = (try? aac.write(to: aacFile)).flatMap { _ in try? Audio.load(aacFile) } ?? []
            check("aac encode/decode", decoded.count > 15000 && decoded.count < 20000,
                  "\(aac.count) bytes vs wav \(wav.count), decoded \(decoded.count) samples")
        } else {
            check("aac encode", false)
        }

        let dict = UserDictionary.parse("# c\nContoso\nфабрик | фабрек = Fabrikam\n\nнорт винд = Northwind\n= Alex\n")
        check("dictionary parse (iMac format)", dict.count == 4 && dict[1].variants == ["фабрик", "фабрек"]
              && dict[1].term == "Fabrikam" && dict[2].term == "Northwind" && dict[3].term == "Alex")
        let sys = Prompts.system(mode: .code, dictionary: dict)
        check("prompt has dictionary", sys.contains("Fabrikam (может прозвучать как: фабрик, фабрек)"))
        check("dictionary replacements", UserDictionary.apply("Проверь фабрик и норт   винд, но не фабрика", entries: dict)
              == "Проверь Fabrikam и Northwind, но не фабрика")
        check("legacy Lite format converted", UserDictionary.convertLegacy("# Whisper Dictate Lite\nFabrikam = фабрик, фабрек\nContoso")
              == "# Whisper Dictate Lite\nфабрик | фабрек = Fabrikam\nContoso")
        check("clean quotes", Prompts.clean("«Привет»", mode: .normal) == "Привет")
        check("clean fence", Prompts.clean("```\nhello\n```", mode: .normal) == "hello")
        check("clean silence", Prompts.clean("(тишина)", mode: .normal) == "")
        let short = Settings.shared.models(mode: .normal, seconds: 5)
        let long = Settings.shared.models(mode: .normal, seconds: 60)
        let email = Settings.shared.models(mode: .email, seconds: 5)
        let longEmail = Settings.shared.models(mode: .email, seconds: 60)
        // Длинное аудио (в любом режиме) ведёт flash-lite — 3.6-flash на длинном висит;
        // короткое письмо/код — качественной моделью. Тяжёлая модель остаётся в хвосте запасной.
        check("model routing", short.first == Settings.shared.fastModel && long.first == Settings.shared.fastModel
              && email.first == Settings.shared.fastModel && longEmail.first == Settings.shared.fastModel
              && long.contains(Settings.shared.model) && !short.contains(where: Settings.isRetired),
              "короткая → \(short.joined(separator: " → ")); длинная → \(long.joined(separator: " → ")); письмо → \(email.joined(separator: " → "))")
        check("model unavailable detection",
              GeminiClient.modelUnavailable("models/gemini-2.5-flash is no longer available to new users"))
        check("whisper hallucination filter", LocalWhisper.isHallucination("Продолжение следует...")
              && !LocalWhisper.isHallucination("Спасибо за просмотр, давай теперь обсудим цену и сроки поставки для Walmart"))

        // RecordingStore: keeps the newest N on disk, latest() returns the newest.
        let recDir = FileManager.default.temporaryDirectory.appendingPathComponent("wdl-rec-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: recDir) }
        let clip = [Int16](repeating: 100, count: 1600)
        for i in 1...5 { _ = RecordingStore.save(clip, keep: 3, in: recDir, name: String(format: "2026-%02d", i)) }
        let kept = ((try? FileManager.default.contentsOfDirectory(at: recDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "wav" }
        check("recordings prune keeps N", kept.count == 3, "осталось \(kept.count)")
        check("recordings latest is newest", RecordingStore.latest(in: recDir)?.lastPathComponent == "rec-2026-05.wav",
              RecordingStore.latest(in: recDir)?.lastPathComponent ?? "nil")

        if let latest = RecordingStore.latest(in: recDir) {
            let attrs = try? FileManager.default.attributesOfItem(atPath: latest.path)
            check("recording mode 0600", (attrs?[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            let restored = try? Audio.load(latest)
            check("recording reload after restart", restored == clip)
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: recDir.path)
        check("recording directory mode 0700", (attrs?[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let failedClip: [Int16] = [123]
        let unsavedClip: [Int16] = [456]
        check("retry uses failed or unsaved audio before archive",
              RecordingStore.retrySamples(unsaved: nil, failed: failedClip, in: recDir) == failedClip
              && RecordingStore.retrySamples(unsaved: unsavedClip, failed: failedClip, in: recDir) == unsavedClip
              && RecordingStore.retrySamples(unsaved: nil, failed: nil, in: recDir) == clip)
        check("empty tap is filtered before recording archive",
              !Audio.isDictation(seconds: 0.4, peak: 0.005)
              && !Audio.isDictation(seconds: 0.29, peak: 0.2)
              && Audio.isDictation(seconds: 0.3, peak: 0.006))
        _ = RecordingStore.save(clip, keep: 0, in: recDir)
        check("recording retention disabled", !RecordingStore.hasAny(in: recDir))
        for (name, passed) in SelftestURLProtocol.run() { check(name, passed) }
        for (name, passed) in DictationServerSelftest.run(samples: tone) { check(name, passed) }
        for (name, passed) in TranscriptGuardSelftest.run() { check(name, passed) }

        let keys = Env.loadKeys()
        print("info gemini keys: \(keys.count)")
        let local = LocalWhisper().locate()
        print("info local engine: \(local.map { "\($0.name): \($0.cli) + \(($0.model as NSString).lastPathComponent)" } ?? "не установлен")")
        print("info accessibility granted: \(AXIsProcessTrusted())")
        let mic: String
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: mic = "разрешён"
        case .denied: mic = "запрещён"
        case .restricted: mic = "ограничен"
        default: mic = "ещё не спрашивали"
        }
        print("info microphone: \(mic)")
        print(ok ? "selftest: PASS" : "selftest: FAIL")
        return ok ? 0 : 1
    }
}

func waitForCallback<Value>(_ start: (@escaping (Value) -> Void) -> Void) -> Value {
    let done = DispatchSemaphore(value: 0)
    var value: Value?
    start {
        value = $0
        done.signal()
    }
    done.wait()
    return value!
}
