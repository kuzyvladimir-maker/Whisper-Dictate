import AVFoundation
import Cocoa

// Menu bar app: state machine for push-to-talk / tap-to-toggle, the processing pipeline
// (iMac server, Gemini, local fallback), and the menu.
//
//   key down            -> start recording
//   key up after >=0.35s -> push-to-talk: stop and paste
//   key up sooner        -> toggle mode: keeps recording until the next key press
//   Esc                  -> cancel recording (or abandon a slow request; audio kept for retry)

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = Settings.shared
    private let recorder = Recorder()
    private let gemini: GeminiClient
    private var server: DictationServer?
    private var serverHealth: Result<DictationServer.Health, DictationServerError>?
    private var serverProbeID: UUID?
    private var serverHealthTask: URLSessionTask?
    private var afterServerHealth: (() -> Void)?
    private var serverTask: URLSessionTask?
    private weak var serverStatusItem: NSMenuItem?
    private let local: LocalWhisper
    private let paster = Paster()
    private let hotkey = HotkeyMonitor()
    private let audioQueue = DispatchQueue(label: "audio")

    private enum State { case idle, holding, toggled, finishing, processing }
    private var state: State = .idle
    private var session = 0
    private var pressedAt = Date()
    private var processingSince = Date()
    private let dictionary = UserDictionary.shared
    private let hearing = HearingAlert()
    private var context: String?          // bundle id of the app where dictation started
    private var lastContext: String?
    private var statusItem: NSStatusItem!
    private var tick: Timer?
    private var permissionTimer: Timer?
    private var lastText: String?
    private var pendingAudio: [Int16]?
    private var failedAudio: [Int16]?
    private var unsavedAudio: [Int16]?
    private var lastInfo = ""
    private var flash: String?
    private var sounds: [String: NSSound] = [:]
    /// Selftest only: receives delivered text instead of the clipboard / paste, no notification.
    private var testSink: ((String) -> Void)?

    init(gemini: GeminiClient, local: LocalWhisper) {
        self.gemini = gemini
        self.local = local
        super.init()
    }

    override convenience init() { self.init(gemini: GeminiClient(), local: LocalWhisper()) }

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.whisperdictate.lite"
        let me = ProcessInfo.processInfo.processIdentifier
        if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains(where: { $0.processIdentifier != me }) {
            Log.write("another instance is running, exiting")
            NSApp.terminate(nil)
            return
        }
        EditMenu.install()
        reload()
        loadSounds()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        hotkey.choice = settings.hotkey
        hotkey.onDown = { [weak self] in self?.hotkeyDown() }
        hotkey.onUp = { [weak self] in self?.hotkeyUp() }
        hotkey.onCombo = { [weak self] what in self?.combo(what) }
        hotkey.onKey = { [weak self] code in self?.keyPressed(code) ?? false }

        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async { self.updateIcon() }
            }
        }
        ensureHotkey(prompt: true)
        updateIcon()
        // First run of a fresh install (no env file at all): offer to enter a Gemini key.
        // An existing setup always has the env file, so it never sees this.
        if !useServer && gemini.keyCount == 0 && !FileManager.default.fileExists(atPath: Paths.envFile.path) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.enterKey(firstRun: true) }
        }
        if settings.localOnly || gemini.keyCount == 0 { local.warmUp() }
        Log.write("started: keys=\(gemini.keyCount) models=\(settings.fastModel)/\(settings.model) local=\(local.isAvailable) "
                  + "hotkey=\(settings.hotkey.rawValue) arch=\(machineArch())")
    }

    private func reload() {
        gemini.setKeys(Env.loadKeys())
        let token = Env.loadServerToken()
        if let url = Settings.bundledServerURL(settings.serverURL), let token = token {
            server = DictationServer(url: url, token: token, deadlineSeconds: settings.serverDeadlineSeconds,
                                     cleanup: settings.serverCleanup)
        } else {
            server = nil
        }
        refreshServerProbe()
        dictionary.refresh()
        recorder.idleCloseSeconds = settings.micIdleCloseSeconds
        recorder.preRollSeconds = settings.preRollSeconds
    }

    private func ensureHotkey(prompt: Bool) {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) && hotkey.start() {
            permissionTimer?.invalidate()
            permissionTimer = nil
            Log.write("hotkey tap active")
            updateIcon()
            return
        }
        if permissionTimer == nil {
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                self?.ensureHotkey(prompt: false)
            }
        }
        updateIcon()
    }

    // MARK: - Hotkey state machine

    private var isRecording: Bool { state == .holding || state == .toggled }

    private func hotkeyDown() {
        Log.write("hotkey down (state=\(state))")
        switch state {
        case .idle: startRecording()
        case .toggled: finishRecording()
        case .holding, .finishing, .processing: break
        }
    }

    private func hotkeyUp() {
        Log.write("hotkey up (state=\(state), held \(fmt(Date().timeIntervalSince(pressedAt)))s)")
        guard state == .holding else { return }
        if Date().timeIntervalSince(pressedAt) >= settings.holdThreshold {
            finishRecording()
        } else {
            state = .toggled
            updateIcon()
        }
    }

    private func combo(_ what: String) {
        if state == .holding {
            Log.write("combo with hotkey (\(what)): recording cancelled")
            cancelRecording(silent: true)
        }
    }

    private func keyPressed(_ code: Int64) -> Bool {
        guard code == 53 else { return false }  // Esc
        if isRecording || state == .finishing {
            cancelRecording(silent: false)
            return true
        }
        if state == .processing && Date().timeIntervalSince(processingSince) > 2.5 {
            session += 1
            cancelServerRequests()
            state = .idle
            failedAudio = pendingAudio
            pendingAudio = nil
            note("Обработка прервана — запись можно отправить снова из меню")
            play("cancel")
            updateIcon()
            return true
        }
        return false
    }

    private func startRecording() {
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if mic == .denied || mic == .restricted {
            showError("Нет доступа к микрофону: Системные настройки → Конфиденциальность → Микрофон")
            return
        }
        session += 1
        let my = session
        state = .holding
        pressedAt = Date()
        flash = nil
        context = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if context != nil { lastContext = context }
        if !settings.localOnly && gemini.keyCount > 0 { gemini.warmUp() }
        probeServer()
        audioQueue.async {
            var failure: Error?
            do { try self.recorder.start() } catch { failure = error }
            DispatchQueue.main.async {
                if let failure = failure {
                    Log.write("recorder start failed: \(failure)")
                    if my == self.session && self.isRecording {
                        self.session += 1
                        self.cancelServerRequests()
                        self.state = .idle
                        self.stopTick()
                        self.hearing.stop()
                    }
                    self.showError("Микрофон: \(failure.localizedDescription)")
                    return
                }
                Log.write("recording started")
                if self.settings.hearingAlert && my == self.session && self.isRecording {
                    self.hearing.start { [weak self] in
                        guard let self = self else { return (1, Date()) }
                        return (self.recorder.currentLevel, self.recorder.lastCallbackAt)
                    }
                }
                // Short delay so Option+key typing (which cancels) does not beep.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    if my == self.session && self.isRecording { self.play("start") }
                }
            }
        }
        startTick()
        updateIcon()
    }

    private func finishRecording() {
        guard isRecording else { return }
        let released = Date()
        stopTick()
        hearing.stop()
        let tail = settings.tailSeconds
        if tail <= 0 {
            stopAndProcess(released: released)
            return
        }
        // Keep the mic capturing a little longer so a clipped ending (common on AirPods, which
        // deliver audio with a delay) still makes it in. Esc during this window cancels.
        state = .finishing
        updateIcon()
        Log.write("tail \(fmt(tail))s")
        let my = session
        DispatchQueue.main.asyncAfter(deadline: .now() + tail) {
            guard my == self.session, self.state == .finishing else { return }
            self.stopAndProcess(released: released)
        }
    }

    private func stopAndProcess(released: Date) {
        state = .processing
        processingSince = Date()
        play("stop")
        updateIcon()
        let my = session
        let keep = settings.recordingsKept
        audioQueue.async {
            let (samples, peak) = self.recorder.stop()
            let drain = self.recorder.lastDrain
            Log.write("recording stopped: \(fmt(Double(samples.count) / Recorder.sampleRate))s, peak \(fmt(Double(peak))), "
                      + String(format: "audio lag at stop %.0f ms", drain.lagMs))
            let seconds = Double(samples.count) / Recorder.sampleRate
            let audible = Audio.isDictation(seconds: seconds, peak: peak)
            let saved = audible ? RecordingStore.save(samples, keep: keep) : nil
            DispatchQueue.main.async {
                guard my == self.session else { return }
                if audible {
                    self.unsavedAudio = saved == nil ? samples : nil
                    if keep > 0 && saved == nil {
                        self.showError("Не удалось сохранить запись на диск; до выхода она доступна в памяти")
                    }
                }
                self.process(samples: samples, peak: peak, released: released)
            }
        }
    }

    private func cancelRecording(silent: Bool) {
        guard isRecording || state == .finishing else { return }
        Log.write("recording cancelled\(silent ? " (combo)" : " (Esc)")")
        session += 1
        cancelServerRequests()
        state = .idle
        stopTick()
        hearing.stop()
        audioQueue.async { _ = self.recorder.stop() }
        if !silent {
            play("cancel")
            note("Запись отменена")
        }
        updateIcon()
    }

    // MARK: - Pipeline

    private var useServer: Bool { !settings.localOnly && settings.serverEnabled && server != nil }

    private func cancelServerProbe() {
        serverProbeID = nil
        serverHealthTask?.cancel()
        serverHealthTask = nil
        afterServerHealth = nil
        serverStatusItem?.title = serverStatus
    }

    private func cancelServerRequests() {
        cancelServerProbe()
        serverTask?.cancel()
        serverTask = nil
    }

    private func refreshServerProbe() {
        let resume = afterServerHealth
        cancelServerProbe()
        serverHealth = nil
        if state != .processing { probeServer() }
        serverStatusItem?.title = serverStatus
        resume?()
    }

    private func probeServer() {
        cancelServerProbe()
        guard useServer, let server = server else { return }
        let id = UUID()
        serverProbeID = id
        serverHealth = nil
        serverHealthTask = server.health { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self, self.serverProbeID == id else { return }
                self.serverHealthTask = nil
                self.serverHealth = result
                self.serverStatusItem?.title = self.serverStatus
                let resume = self.afterServerHealth
                self.afterServerHealth = nil
                resume?()
            }
        }
        serverStatusItem?.title = serverStatus
    }

    private func process(samples: [Int16], peak: Float, released: Date) {
        let seconds = Double(samples.count) / Recorder.sampleRate
        if seconds < Audio.minimumDictationSeconds {
            cancelServerProbe()
            state = .idle
            updateIcon()
            return
        }
        if !Audio.isDictation(seconds: seconds, peak: peak) {
            cancelServerProbe()
            state = .idle
            Log.write("silence: peak=\(peak) audio=\(fmt(seconds))s")
            note("Тишина — микрофон ничего не услышал")
            play("cancel")
            updateIcon()
            return
        }
        state = .processing
        processingSince = Date()
        pendingAudio = samples
        updateIcon()
        let token = session
        let mode = settings.mode

        if settings.localOnly {
            runLocal(samples, released: released, seconds: seconds, token: token, mode: mode, reason: nil)
            return
        }
        if useServer && serverHealthTask != nil {
            // Short recordings may finish while the one-second probe is still pending.
            afterServerHealth = { [weak self] in
                guard let self = self, token == self.session, self.state == .processing else { return }
                if self.settings.localOnly {
                    self.runLocal(samples, released: released, seconds: seconds, token: token, mode: mode, reason: nil)
                } else {
                    self.processRemote(samples, peak: peak, released: released, seconds: seconds, token: token, mode: mode)
                }
            }
            return
        }
        processRemote(samples, peak: peak, released: released, seconds: seconds, token: token, mode: mode)
    }

    private func processRemote(_ samples: [Int16], peak: Float, released: Date, seconds: Double,
                               token: Int, mode: DictationMode) {
        guard useServer, let server = server, let health = serverHealth else {
            runGemini(samples, released: released, seconds: seconds, token: token, mode: mode)
            return
        }
        if case .failure(let error) = health {
            Log.write("server failed: health — \(error.localizedDescription)")
            runGemini(samples, released: released, seconds: seconds, token: token, mode: mode)
            return
        }
        let upload = Audio.encodeForUpload(samples, format: settings.audioFormat)
        serverTask = server.dictate(audio: upload.data, mime: upload.mime, seconds: seconds, mode: mode, app: context) { result in
            DispatchQueue.main.async {
                guard token == self.session, self.state == .processing else { return }
                self.serverTask = nil
                do {
                    let dictation = try result.get()
                    Log.write(dictation.timingLine)
                    let text = try dictation.response.deliveryText(mode: mode, peak: peak, seconds: seconds)
                    self.dictionary.refresh()
                    self.deliver(text, mode: mode, released: released, seconds: seconds,
                                 engine: dictation.response.engineLabel)
                } catch {
                    Log.write("server failed: \(error.localizedDescription)")
                    if self.server === server, case .failure(let error) = result {
                        self.serverHealth = .failure(error)
                        self.serverStatusItem?.title = self.serverStatus
                    }
                    self.runGemini(samples, released: released, seconds: seconds, token: token, mode: mode, upload: upload)
                }
            }
        }
    }

    private func runGemini(_ samples: [Int16], released: Date, seconds: Double, token: Int, mode: DictationMode,
                           upload: (data: Data, mime: String)? = nil) {
        if gemini.keyCount == 0 {
            if settings.localFallback && local.isAvailable {
                runLocal(samples, released: released, seconds: seconds, token: token, mode: mode, reason: "нет ключа Gemini")
            } else {
                fail(samples, GeminiError.noKeys.localizedDescription)
            }
            return
        }
        dictionary.refresh()
        let app = context
        let system = Prompts.system(mode: mode, dictionary: dictionary.entries(for: app))
        let upload = upload ?? Audio.encodeForUpload(samples, format: settings.audioFormat)
        // How long the person actually spoke, pauses excluded: the only evidence of a cut answer.
        let activity = SpeechActivity.measure(samples)
        gemini.transcribe(audio: upload.data, mimeType: upload.mime, audioSeconds: seconds, system: system,
                          user: Prompts.user, models: settings.models(mode: mode, seconds: seconds),
                          accept: { TranscriptGuard.accepts($0, activity: activity, mode: mode) }) { result in
            DispatchQueue.main.async {
                guard token == self.session, self.state == .processing else { return }
                switch result {
                case .success(let r):
                    let text = Prompts.clean(r.text, mode: mode)
                    if text.isEmpty {
                        let reason = "Gemini вернул пустой текст"
                        if self.settings.localFallback && self.local.isAvailable {
                            self.runLocal(samples, released: released, seconds: seconds, token: token, mode: mode, reason: reason)
                        } else {
                            self.fail(samples, reason)
                        }
                        return
                    }
                    let engine = r.attempts > 1 ? "\(r.model), попыток \(r.attempts)" : r.model
                    if TranscriptGuard.isSuspect(text, activity: activity, mode: mode) {
                        Log.write("gemini answer incomplete? \(TranscriptGuard.describe(text, activity, mode: mode)) engine=\(engine)")
                        self.verifyLocally(samples, gemini: text, engine: engine, activity: activity, mode: mode,
                                           released: released, seconds: seconds, token: token)
                        return
                    }
                    self.deliver(text, mode: mode, released: released,
                                 seconds: seconds, engine: engine, key: r.keyIndex, requests: r.attempts)
                case .failure(let e):
                    Log.write("gemini failed: \(e.localizedDescription)")
                    if e.allowsLocalFallback && self.settings.localFallback && self.local.isAvailable {
                        self.runLocal(samples, released: released, seconds: seconds, token: token, mode: mode,
                                      reason: e.localizedDescription)
                    } else {
                        self.fail(samples, e.localizedDescription)
                    }
                }
            }
        }
    }

    /// Gemini's answer is too short for the speech heard. The local engine decides: it either
    /// confirms the answer (slow speech) or its own full transcript is pasted instead. If it
    /// cannot run, nothing is pasted; the recording stays for "Повторить". No paid retry.
    private func verifyLocally(_ samples: [Int16], gemini text: String, engine: String, activity: SpeechActivity,
                               mode: DictationMode, released: Date, seconds: Double, token: Int) {
        guard settings.localFallback && local.isAvailable else {
            failIncomplete(samples, gemini: text, activity: activity, mode: mode, why: "локальная проверка недоступна")
            return
        }
        local.transcribe(samples: samples, language: settings.language,
                         hint: Prompts.whisperHint(dictionary: dictionary.entries(for: context))) { result in
            DispatchQueue.main.async {
                guard token == self.session, self.state == .processing else { return }
                guard case .success(let localText) = result,
                      !localText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.failIncomplete(samples, gemini: text, activity: activity, mode: mode,
                                        why: "локальный движок не распознал")
                    return
                }
                let name = self.local.locate()?.name ?? "локально"
                switch TranscriptGuard.resolve(gemini: text, local: localText, mode: mode) {
                case .gemini:
                    Log.write("gemini answer confirmed locally: local units=\(TranscriptGuard.units(localText))")
                    self.deliver(text, mode: mode, released: released, seconds: seconds,
                                 engine: "\(engine), сверено: \(name)")
                case .local:
                    Log.write("gemini answer incomplete, local units=\(TranscriptGuard.units(localText)): using local")
                    self.deliver(localText, mode: mode, released: released, seconds: seconds,
                                 engine: "\(name) (Gemini неполный)")
                    self.note("Gemini вернул неполный текст — вставлен локальный, без причёсывания")
                }
            }
        }
    }

    /// Explicit status instead of a silent fragment. The fragment is only reachable from the menu.
    private func failIncomplete(_ samples: [Int16], gemini text: String, activity: SpeechActivity, mode: DictationMode,
                                why: String) {
        Log.write("gemini answer not pasted: \(TranscriptGuard.describe(text, activity, mode: mode)) (\(why))")
        // Same dictionary as a pasted text, so the copied fragment is ready to use as is.
        lastText = dictionary.apply(text, bundleID: context)
        fail(samples, String(format: "Gemini: неполный текст (%d зн. на %.0f с речи) не вставлен; он в «Скопировать последний текст»",
                             text.count, activity.speechSeconds))
    }

    /// `mode` is the one fixed when the recording started; switching the mode while the
    /// fallback runs must not change how this dictation is pasted.
    private func runLocal(_ samples: [Int16], released: Date, seconds: Double, token: Int, mode: DictationMode,
                          reason: String?) {
        if let reason = reason { Log.write("local fallback: \(reason)") }
        local.transcribe(samples: samples, language: settings.language,
                         hint: Prompts.whisperHint(dictionary: dictionary.entries(for: context))) { result in
            DispatchQueue.main.async {
                guard token == self.session, self.state == .processing else { return }
                switch result {
                case .success(let text):
                    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        self.fail(samples, "Речь не распознана")
                        return
                    }
                    let name = self.local.locate()?.name ?? "локально"
                    let engine = reason == nil ? name : "\(name) (фолбэк)"
                    self.deliver(text, mode: mode, released: released, seconds: seconds, engine: engine)
                    if let reason = reason { self.note("Gemini недоступен (\(reason)) — текст без причёсывания") }
                case .failure(let e):
                    self.fail(samples, e.localizedDescription)
                }
            }
        }
    }

    private func deliver(_ text: String, mode: DictationMode, released: Date, seconds: Double, engine: String,
                         key: Int? = nil, requests: Int? = nil) {
        state = .idle
        pendingAudio = nil
        failedAudio = nil
        guard !text.isEmpty else {
            lastInfo = "\(engine) · речь не распознана"
            Log.write("empty result: audio=\(fmt(seconds))s engine=\(engine)")
            note("Речь не распознана")
            play("cancel")
            updateIcon()
            return
        }
        var out = dictionary.apply(text, bundleID: context)
        if settings.appendSpace && mode != .code { out += " " }
        lastText = out
        if let sink = testSink {
            sink(out)
        } else if settings.paste {
            paster.paste(out, restore: settings.restoreClipboard, restoreDelay: settings.restoreDelay)
        } else {
            paster.copy(out)
        }
        let latency = Date().timeIntervalSince(released)
        lastInfo = String(format: "%.1f с после отпускания · %@ · запись %.0f с", latency, engine, seconds)
        let winner = key.map { " key#\($0 + 1)" } ?? ""
        let reqs = requests.map { " requests=\($0)" } ?? ""
        Log.write("done: audio=\(fmt(seconds))s release->paste=\(fmt(latency))s engine=\(engine)\(winner)\(reqs) "
                  + "chars=\(out.count)")
        updateIcon()
    }

    private func fail(_ samples: [Int16], _ message: String) {
        state = .idle
        pendingAudio = nil
        failedAudio = samples  // memory only; "Повторить" in the menu
        showError(message + " — запись можно отправить снова из меню")
    }

    // MARK: - Feedback

    private func loadSounds() {
        let names = ["start": "Ping", "stop": "Pop", "error": "Basso", "cancel": "Funk"]
        for (key, name) in names {
            if let s = NSSound(named: NSSound.Name(name)) { sounds[key] = s }
        }
    }

    private func play(_ name: String) {
        guard settings.sounds, let s = sounds[name] else { return }
        s.stop()
        s.play()
    }

    private func note(_ message: String) {
        flash = message
        updateIcon()
    }

    private func showError(_ message: String) {
        Log.write("error: \(message)")
        flash = message
        play("error")
        updateIcon()
        if testSink != nil { return }
        let script = "display notification \(appleScriptString(message)) with title \"Whisper Dictate Lite\""
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        try? p.run()
    }

    private func appleScriptString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func startTick() {
        tick?.invalidate()
        tick = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if self.settings.maxRecordingSeconds > 0,
               Date().timeIntervalSince(self.pressedAt) >= self.settings.maxRecordingSeconds {
                self.note("Достигнут лимит длины записи")
                self.finishRecording()
            }
            self.updateIcon()
        }
    }

    private func stopTick() {
        tick?.invalidate()
        tick = nil
    }

    private var needsAttention: Bool {
        !hotkey.isRunning || (!settings.localOnly && !useServer && gemini.keyCount == 0 && !local.isAvailable)
            || AVCaptureDevice.authorizationStatus(for: .audio) == .denied
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        var symbol = settings.localOnly ? "mic.circle" : "mic"
        var fallback = "🎙"
        var tint: NSColor?
        var title = ""
        switch state {
        case .idle:
            if needsAttention { symbol = "exclamationmark.triangle"; fallback = "⚠️" }
        case .holding, .toggled, .finishing:
            symbol = "mic.fill"
            fallback = "🔴"
            tint = .systemRed
            let t = Int(Date().timeIntervalSince(pressedAt))
            title = String(format: " %d:%02d", t / 60, t % 60)
        case .processing:
            symbol = "ellipsis.circle"
            fallback = "⏳"
        }
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "Whisper Dictate Lite") {
            img.isTemplate = true
            button.image = img
            button.imagePosition = title.isEmpty ? .imageOnly : .imageLeft
            button.title = title
        } else {
            button.image = nil
            button.title = fallback + title
        }
        button.contentTintColor = tint
    }

    // MARK: - Menu

    private var serverStatus: String {
        guard server != nil else { return "Сервер · не настроен" }
        guard settings.serverEnabled, !settings.localOnly else { return "Сервер · выключен" }
        switch serverHealth {
        case .success(let health): return "Сервер · на связи · \(health.engine)"
        case .failure: return gemini.keyCount > 0 ? "Сервер · недоступен — работаю через Gemini"
                                                 : "Сервер · недоступен"
        case nil: return serverHealthTask != nil ? "Сервер · проверяю связь…" : "Сервер · ждёт проверки"
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status: String
        switch state {
        case .idle: status = "Готов · держите \(settings.hotkey.title)"
        case .holding: status = "Запись… отпустите клавишу, чтобы вставить"
        case .toggled: status = "Запись… нажмите клавишу ещё раз (Esc — отмена)"
        case .finishing: status = "Дописываю окончание… (Esc — отмена)"
        case .processing: status = "Распознаю… (Esc — прервать)"
        }
        menu.addItem(info(status))
        if settings.localOnly {
            menu.addItem(info(local.locate().map { "Только локально · \($0.name)" } ?? "⚠️ Только локально, но локальная модель не установлена"))
        } else if useServer && gemini.keyCount == 0 {
            menu.addItem(info("Запасной путь Gemini · ключ не задан"))
        } else if gemini.keyCount == 0, let e = local.locate() {
            menu.addItem(info("Локально · \(e.name) (ключ Gemini не задан)"))
        } else if gemini.keyCount == 0 {
            menu.addItem(info("⚠️ Нет ключа Gemini (~/.config/whisper-dictate/env)"))
        } else {
            menu.addItem(info("Gemini · \(settings.fastModel) / \(settings.model) · ключей: \(gemini.keyCount)"))
        }
        if let m = ModelDownloader.shared.current {
            menu.addItem(info(String(format: "Скачиваю %@… %.0f%%", m.title, ModelDownloader.shared.progress * 100)))
        }
        if !lastInfo.isEmpty { menu.addItem(info("Последняя: \(lastInfo)")) }
        if let f = flash { menu.addItem(info("⚠️ \(f)")) }
        if !hotkey.isRunning {
            menu.addItem(item("⚠️ Дать доступ «Универсальный доступ»…", #selector(openAccessibility)))
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
            menu.addItem(item("⚠️ Дать доступ к микрофону…", #selector(openMicrophone)))
        }

        menu.addItem(.separator())
        menu.addItem(info("Режим"))
        for m in DictationMode.allCases {
            let it = item("   " + m.title, #selector(selectMode(_:)))
            it.representedObject = m.rawValue
            it.state = settings.mode == m ? .on : .off
            menu.addItem(it)
        }

        menu.addItem(.separator())
        let keyItem = NSMenuItem(title: "Клавиша: \(settings.hotkey.title)", action: nil, keyEquivalent: "")
        let keyMenu = NSMenu()
        for h in HotkeyChoice.allCases {
            let it = item(h.title, #selector(selectHotkey(_:)))
            it.representedObject = h.rawValue
            it.state = settings.hotkey == h ? .on : .off
            keyMenu.addItem(it)
        }
        keyItem.submenu = keyMenu
        menu.addItem(keyItem)
        let localItem = item("Только локально (без Google)", #selector(toggleLocalOnly))
        localItem.state = settings.localOnly ? .on : .off
        menu.addItem(localItem)
        let serverToggle = item("Распознавание на iMac (сервер)", #selector(toggleServer))
        serverToggle.state = settings.serverEnabled ? .on : .off
        menu.addItem(serverToggle)
        let serverInfo = info(serverStatus)
        serverStatusItem = serverInfo
        menu.addItem(serverInfo)
        menu.addItem(localModelMenu())
        let soundItem = item("Звуки", #selector(toggleSounds))
        soundItem.state = settings.sounds ? .on : .off
        menu.addItem(soundItem)

        menu.addItem(.separator())
        if failedAudio != nil || RecordingStore.hasAny() {
            menu.addItem(item("Повторить отправку последней записи", #selector(retryFailed)))
        }
        if lastText != nil {
            menu.addItem(item("Скопировать последний текст", #selector(copyLast)))
        }
        menu.addItem(item("Добавить слово из буфера", #selector(addWordFromClipboard)))
        menu.addItem(item(dictionary.usesICloud ? "Словарь (iCloud, общий)…" : "Словарь…", #selector(openDictionary)))
        if let app = lastContext, let name = NSRunningApplication.runningApplications(withBundleIdentifier: app).first?.localizedName {
            menu.addItem(item("Словарь для «\(name)»…", #selector(openAppDictionary)))
        }
        menu.addItem(item("Папка настроек…", #selector(openConfigDir)))
        menu.addItem(item("Папка записей…", #selector(openRecordings)))
        menu.addItem(item(gemini.keyCount == 0 ? "Ввести ключ Gemini…" : "Ключ Gemini…", #selector(enterKeyMenu)))
        menu.addItem(item("Перечитать ключи и словарь", #selector(reloadAll)))
        menu.addItem(item("Журнал…", #selector(openLog)))
        menu.addItem(.separator())
        menu.addItem(item("Выйти", #selector(quit)))
    }

    private func info(_ title: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.isEnabled = false
        return it
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
        it.target = self
        return it
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let m = DictationMode(rawValue: raw) else { return }
        settings.mode = m
        settings.save()
    }

    @objc private func selectHotkey(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let h = HotkeyChoice(rawValue: raw) else { return }
        if isRecording || state == .finishing { cancelRecording(silent: true) }
        settings.hotkey = h
        settings.save()
        hotkey.choice = h
        hotkey.reset()
        if h == .fn {
            alert("Клавиша Fn",
                  "Чтобы Fn не переключал раскладку и не открывал эмодзи, выберите в Системных настройках → "
                  + "Клавиатура → «Нажатие клавиши fn/🌐»: «Ничего не делать».")
        }
        updateIcon()
    }

    // MARK: - Local models

    private func localModelMenu() -> NSMenuItem {
        let current = local.locate()
        let top = NSMenuItem(title: "Локальная модель: \(current?.name ?? "нет")", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let hasWhisper = local.locateWhisperCpp() != nil
        let w = item("whisper.cpp small" + (hasWhisper ? "" : " (не установлен)"), #selector(selectLocalModel(_:)))
        w.representedObject = ""
        w.state = settings.localModel.isEmpty ? .on : .off
        w.isEnabled = hasWhisper
        sub.addItem(w)
        sub.addItem(.separator())
        let engineOK = SpeechModels.transcribeCli() != nil
        if !engineOK { sub.addItem(info("Нужен transcribe-cli (bash install.sh --with-local)")) }
        let downloading = ModelDownloader.shared.current
        for m in SpeechModels.all {
            var title = "\(m.title) — \(m.note) · ошибок \(String(format: "%.1f", m.werRu))%"
            if downloading?.id == m.id {
                title += String(format: " · скачиваю %.0f%% (нажмите, чтобы отменить)", ModelDownloader.shared.progress * 100)
            } else if SpeechModels.file(for: m) == nil {
                title += " · скачать \(m.sizeText)"
            }
            let it = item(title, #selector(selectLocalModel(_:)))
            it.representedObject = m.id
            it.state = settings.localModel == m.id ? .on : .off
            it.isEnabled = engineOK && (downloading == nil || downloading?.id == m.id)
            sub.addItem(it)
        }
        sub.addItem(.separator())
        sub.addItem(info("Ошибки — % слов на русском (FLEURS). Аудио не покидает Mac."))
        sub.addItem(item("Папка моделей…", #selector(openModelsDir)))
        top.submenu = sub
        return top
    }

    @objc private func selectLocalModel(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        guard !id.isEmpty, let m = SpeechModels.model(id: id) else {
            settings.localModel = ""
            settings.save()
            updateIcon()
            return
        }
        if ModelDownloader.shared.current?.id == id {
            ModelDownloader.shared.cancel()
            return
        }
        if SpeechModels.file(for: m) != nil {
            useLocalModel(m)
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Скачать \(m.title)?"
        a.informativeText = "\(m.note). Файл \(m.sizeText) с huggingface.co/\(m.repo), проверяется по SHA-256. "
            + "Сохранится в \(SpeechModels.dir.path). Прогресс виден в меню."
        a.addButton(withTitle: "Скачать")
        a.addButton(withTitle: "Отмена")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        ModelDownloader.shared.start(m) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                Log.write("model downloaded: \(m.id)")
                self.useLocalModel(m)
            case .failure(let e):
                Log.write("model download failed: \(m.id) \(e.localizedDescription)")
                if (e as NSError).code != NSURLErrorCancelled {
                    self.alert("Не удалось скачать \(m.title)", e.localizedDescription)
                }
            }
            self.updateIcon()
        }
    }

    private func useLocalModel(_ m: SpeechModel) {
        settings.localModel = m.id
        settings.save()
        note("Локальная модель: \(m.title)")
        local.warmUp()
        updateIcon()
    }

    @objc private func openModelsDir() {
        try? FileManager.default.createDirectory(at: SpeechModels.dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(SpeechModels.dir)
    }

    @objc private func toggleLocalOnly() {
        if !settings.localOnly && !local.isAvailable {
            alert("Локальная модель не выбрана",
                  "Выберите и скачайте модель в меню «Локальная модель» (рекомендуется GigaAM v3 для русского) "
                  + "или установите whisper.cpp: bash install.sh --with-local")
            return
        }
        settings.localOnly.toggle()
        settings.save()
        refreshServerProbe()
        updateIcon()
    }

    @objc private func toggleServer() {
        settings.serverEnabled.toggle()
        settings.save()
        refreshServerProbe()
        updateIcon()
    }

    @objc private func toggleSounds() {
        settings.sounds.toggle()
        settings.save()
    }

    @objc private func retryFailed() {
        guard state == .idle else { return }
        guard let audio = RecordingStore.retrySamples(unsaved: unsavedAudio, failed: failedAudio), !audio.isEmpty else { return }
        session += 1
        state = .processing
        probeServer()
        process(samples: audio, peak: Audio.peak(audio), released: Date())
    }

    @objc private func openRecordings() {
        try? FileManager.default.createDirectory(at: Paths.recordingsDir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.open(Paths.recordingsDir)
    }

    @objc private func copyLast() {
        if let t = lastText { paster.copy(t.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    @objc private func openDictionary() {
        let url = dictionary.usesICloud ? UserDictionary.master : UserDictionary.cache
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var template = UserDictionary.header
            if let bundled = Bundle.main.url(forResource: "dictionary.example", withExtension: "txt"),
               let text = try? String(contentsOf: bundled, encoding: .utf8) {
                template = text
            }
            try? template.write(to: url, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(url)
    }

    @objc private func openAppDictionary() {
        guard let key = UserDictionary.appKey(lastContext) else { return }
        let dir = dictionary.usesICloud ? UserDictionary.masterAppsDir : UserDictionary.cacheAppsDir
        let url = dir.appendingPathComponent(key + ".txt")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let text = "# Словарь для приложения: \(lastContext ?? key)\n# Формат: что_услышал | вариант = Как писать\n"
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(url)
    }

    @objc private func addWordFromClipboard() {
        let clip = NSPasteboard.general.string(forType: .string) ?? ""
        do {
            let line = try dictionary.add(clip)
            note("В словарь добавлено: \(line)")
            Log.write("dictionary: word added (\(line.count) chars)")
        } catch {
            showError(error.localizedDescription)
        }
    }

    @objc private func openConfigDir() {
        try? FileManager.default.createDirectory(at: Paths.configDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Paths.configDir)
    }

    @objc private func reloadAll() {
        settings.load()
        reload()
        hotkey.choice = settings.hotkey
        note("Ключей: \(gemini.keyCount), слов в словаре: \(dictionary.count)")
        Log.write("reloaded: keys=\(gemini.keyCount) dictionary=\(dictionary.count)")
    }

    @objc private func enterKeyMenu() { enterKey(firstRun: false) }

    /// Writes GEMINI_API_KEY to ~/.config/whisper-dictate/env (0600). Empty input removes the key,
    /// which leaves only the local whisper.cpp engine. Cancel changes nothing.
    private func enterKey(firstRun: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = firstRun ? "Whisper Dictate Lite: ключ Gemini" : "Ключ Gemini"
        a.informativeText = (firstRun ? "Ключ не задан. Без него диктовка работает локально (whisper.cpp, без облака, без причёсывания текста).\n\n" : "")
            + "Вставьте ключ Google Gemini API (aistudio.google.com → Get API key). Несколько ключей — через запятую. "
            + "Ключ хранится только на этом Mac: ~/.config/whisper-dictate/env (права 600).\n\n"
            + "Пустое поле — удалить ключ и работать только локально."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.placeholderString = gemini.keyCount > 0 ? "задано ключей: \(gemini.keyCount)" : "AIza…"
        a.accessoryView = field
        a.addButton(withTitle: "Сохранить")
        a.addButton(withTitle: firstRun ? "Работать локально" : "Отмена")
        a.window.initialFirstResponder = field
        let saved = a.runModal() == .alertFirstButtonReturn
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: CharacterSet(charactersIn: " \t\r\n\"'")).joined()
        if !saved {
            // Remember the choice so the first-run prompt does not come back on every launch.
            if firstRun { writeEnv("") }
            return
        }
        if !value.isEmpty && !value.contains(where: { $0.isLetter || $0.isNumber }) { return }
        writeEnv(value)
        reload()
        if !settings.localOnly && gemini.keyCount > 0 { gemini.warmUp() }
        note(gemini.keyCount > 0 ? "Ключей Gemini: \(gemini.keyCount)" : "Ключ удалён · только локально")
        Log.write("key entered: keys=\(gemini.keyCount)")
        updateIcon()
    }

    private func writeEnv(_ keys: String) {
        let text = "# Whisper Dictate Lite: ключи Gemini (через запятую). Не пересылать.\nGEMINI_API_KEY=\(keys)\n"
        do {
            try FileManager.default.createDirectory(at: Paths.configDir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            FileManager.default.createFile(atPath: Paths.envFile.path, contents: nil, attributes: [.posixPermissions: 0o600])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Paths.envFile.path)
            try Data(text.utf8).write(to: Paths.envFile)
        } catch {
            Log.write("env write failed: \(error.localizedDescription)")
            alert("Не удалось сохранить ключ", error.localizedDescription)
        }
    }

    @objc private func openLog() {
        if FileManager.default.fileExists(atPath: Paths.logFile.path) { NSWorkspace.shared.open(Paths.logFile) }
    }

    @objc private func openAccessibility() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openMicrophone() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() {
        recorder.shutdown()
        NSApp.terminate(nil)
    }

    private func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}

func machineArch() -> String {
    var info = utsname()
    uname(&info)
    return withUnsafePointer(to: &info.machine) {
        $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
    }
}


extension AppDelegate {
    /// Exercise the real health deferral and Esc/retry state without recording or pasting.
    static func testServerCancellation(_ server: DictationServer, audio: [Int16]) -> Bool {
        let app = AppDelegate()
        let settings = app.settings
        let saved = (settings.localOnly, settings.serverEnabled, settings.audioFormat, settings.mode)
        defer {
            (settings.localOnly, settings.serverEnabled, settings.audioFormat, settings.mode) = saved
            app.cancelServerRequests()
        }
        settings.localOnly = false
        settings.serverEnabled = true
        settings.audioFormat = "wav"
        settings.mode = .email
        app.server = server
        app.context = "test.slow"
        app.probeServer()
        app.process(samples: audio, peak: Audio.peak(audio), released: Date())
        guard app.afterServerHealth != nil, app.serverTask == nil else { return false }

        let until = Date().addingTimeInterval(0.8)
        while app.serverTask == nil && Date() < until {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        guard app.serverTask != nil, app.afterServerHealth == nil else { return false }
        app.processingSince = .distantPast
        guard app.keyPressed(53), app.state == .idle, app.failedAudio == audio, app.serverTask == nil else { return false }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        app.retryFailed()
        return app.pendingAudio == audio && app.afterServerHealth != nil && app.state == .processing
    }
}

extension AppDelegate {
    struct GuardOutcome {
        var delivered: String?
        var failedKept = false      // recording kept for "Повторить", nothing pasted
        var lastText: String?
        var serverTried = false     // the iMac route was attempted first
        var serverFailed = false    // and marked failed before the fallback
    }

    /// Runs the real Gemini fallback pipeline (process → runGemini → guard → local / fail) with
    /// injected transports. Nothing is pasted, copied, notified or sent to Google.
    /// With `server` the pilot path is exercised: iMac enabled, its health check or /v1/dictate
    /// fails, and the same audio goes to the Gemini fallback.
    static func testGeminiGuard(gemini: GeminiClient, local: LocalWhisper, samples: [Int16],
                                localFallback: Bool, mode: DictationMode = .normal,
                                server: DictationServer? = nil, appendSpace: Bool = false) -> GuardOutcome {
        let app = AppDelegate(gemini: gemini, local: local)
        let settings = app.settings
        let saved = (settings.localOnly, settings.serverEnabled, settings.audioFormat, settings.mode,
                     settings.localFallback, settings.paste, settings.appendSpace)
        defer {
            (settings.localOnly, settings.serverEnabled, settings.audioFormat, settings.mode,
             settings.localFallback, settings.paste, settings.appendSpace) = saved
        }
        settings.localOnly = false
        settings.serverEnabled = server != nil
        settings.audioFormat = "wav"
        settings.mode = mode
        settings.localFallback = localFallback
        settings.paste = false
        settings.appendSpace = appendSpace
        app.context = "test.guard"
        app.server = server
        var outcome = GuardOutcome()
        app.testSink = { outcome.delivered = $0 }
        if server != nil { app.probeServer() }
        app.process(samples: samples, peak: Audio.peak(samples), released: Date())
        let until = Date().addingTimeInterval(20)
        while app.state == .processing && Date() < until {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        outcome.failedKept = app.state == .idle && app.failedAudio == samples && outcome.delivered == nil
        outcome.lastText = app.lastText
        outcome.serverTried = app.serverHealth != nil
        if case .failure? = app.serverHealth { outcome.serverFailed = true }
        return outcome
    }
}
