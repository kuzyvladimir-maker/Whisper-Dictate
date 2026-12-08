import Foundation

// One generateContent call per dictation: audio in, finished text out.
// Free-tier keys hit 429 quickly, so every (model, key) pair has its own cooldown and a
// request walks the pairs in round-robin order: next key first, then the fallback model
// (which has a separate quota), then one short pause if a cooldown is about to expire.

struct GeminiResult {
    let text: String
    let model: String
    let keyIndex: Int
    let attempts: Int
    let seconds: Double
    /// The answer failed the caller's completeness check and no in-flight request did better.
    var suspect = false
}

enum GeminiError: Error, LocalizedError {
    case noKeys
    case rateLimited
    case badKeys
    case network(String)
    case http(Int, String)
    case blocked(String)

    var errorDescription: String? {
        switch self {
        case .noKeys: return "Нет ключа Gemini (~/.config/whisper-dictate/env)"
        case .rateLimited: return "Лимит Gemini исчерпан на всех ключах"
        case .badKeys: return "Ключи Gemini не принимаются"
        case .network(let m): return "Нет связи с Gemini: \(m)"
        case .http(let code, let m): return "Gemini \(code): \(m)"
        case .blocked(let m): return "Gemini отказался обработать запись: \(m)"
        }
    }

    /// Worth switching to the local engine (as opposed to a request Gemini will never accept).
    var allowsLocalFallback: Bool {
        switch self {
        case .noKeys, .rateLimited, .badKeys, .network: return true
        case .http(let code, _): return code >= 500
        case .blocked: return false
        }
    }
}

/// Splits one request into upload / server wait / download using URLSessionTaskMetrics,
/// so "slow" can be attributed to the network or to Gemini instead of guessed.
final class RequestTiming: NSObject, URLSessionTaskDelegate {
    var onTiming: ((String) -> Void)?

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let t = metrics.transactionMetrics.last, let reqStart = t.requestStartDate,
              let reqEnd = t.requestEndDate, let respStart = t.responseStartDate,
              let respEnd = t.responseEndDate else { return }
        var connect = ""
        if !t.isReusedConnection, let cs = t.connectStartDate, let ce = t.connectEndDate {
            connect = String(format: " connect %.2fs", ce.timeIntervalSince(cs))
        }
        let kb = Double(task.countOfBytesSent) / 1024
        let line = String(format: "gemini timing %@: upload %.2fs (%.0f KB) wait %.2fs download %.2fs total %.2fs %@%@",
                          task.taskDescription ?? "-", reqEnd.timeIntervalSince(reqStart), kb,
                          respStart.timeIntervalSince(reqEnd), respEnd.timeIntervalSince(respStart),
                          metrics.taskInterval.duration, t.isReusedConnection ? "reused" : "new", connect)
        Log.write(line)
        onTiming?(line)
    }
}

final class GeminiClient {
    private let session: URLSession
    let timing = RequestTiming()
    /// A/B knobs for --bench (the app keeps the defaults).
    var hedgeEnabled = true
    /// Once an incomplete-looking answer is held, the requests still in flight get this long
    /// to do better (Gemini is ~1.5 s or ~7 s); a hung one must not stretch the wait to the
    /// 30 s deadline before the local check or the error.
    var holdGraceSeconds = 8.0
    var thinkingOverride: String?   // "none" | "minimal" | "low" | "budget0"
    private let q = DispatchQueue(label: "gemini")
    private var keys: [String] = []
    private var roundRobin = 0
    private var cooldown: [String: Date] = [:]      // "model#keyIndex" -> until
    private var keyBanned: [Int: Date] = [:]        // keyIndex -> until (invalid key, permission)
    private var missingModels = Set<String>()
    private var noThinkingConfig = Set<String>()

    let host = "https://generativelanguage.googleapis.com"

    init(configuration: URLSessionConfiguration = .ephemeral) {
        let cfg = configuration
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 600
        cfg.waitsForConnectivity = false
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: cfg, delegate: timing, delegateQueue: nil)
    }

    var keyCount: Int { q.sync { keys.count } }

    func setKeys(_ newKeys: [String]) {
        var seen = Set<String>()
        let newKeys = newKeys.filter { !$0.isEmpty && seen.insert($0).inserted }
        q.sync {
            if newKeys != keys {
                keys = newKeys
                roundRobin = 0
                cooldown.removeAll()
                keyBanned.removeAll()
            }
        }
    }

    /// Opens DNS + TCP + TLS while the user is still talking, so the real request on key
    /// release reuses a hot HTTP/2 connection.
    func warmUp() {
        guard let url = URL(string: host + "/") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 5
        session.dataTask(with: req).resume()
    }

    /// `accept` checks a 200 answer for completeness. A rejected answer is held while requests
    /// that were already sent are still running (the best one wins); once it exists no new
    /// request is launched, so a fragment never costs another paid call.
    func transcribe(audio: Data, mimeType: String, audioSeconds: Double, system: String, user: String, models: [String],
                    accept: ((String) -> Bool)? = nil,
                    completion: @escaping (Result<GeminiResult, GeminiError>) -> Void) {
        q.async {
            if self.keys.isEmpty {
                completion(.failure(.noKeys))
                return
            }
            let job = Job(client: self, b64: audio.base64EncodedString(), mimeType: mimeType, audioSeconds: audioSeconds,
                          system: system, user: user, models: models, completion: completion)
            job.accept = accept
            job.next()
        }
    }

    // MARK: - Job (runs on q)

    private final class Job {
        let client: GeminiClient
        let b64: String
        let mimeType: String
        let audioSeconds: Double
        let system: String
        let user: String
        let models: [String]
        let completion: (Result<GeminiResult, GeminiError>) -> Void
        let started = Date()
        var tried = Set<String>()
        var attempts = 0
        var paused = false
        var lastError: GeminiError = .rateLimited
        var accept: ((String) -> Bool)?
        var held: (text: String, model: String, keyIndex: Int)?
        /// A 200 answer that is empty after cleanup ("(тишина)", "[no speech]"). It is neither a
        /// winner nor a held fragment: other requests and the normal retries go on, and it is
        /// returned only when nothing else answers (the app then treats it as "no text").
        var empty: (text: String, model: String, keyIndex: Int)?
        /// A retryable failure arrived while another request was still running.
        var retryPending = false
        // Hedging: Gemini usually answers in ~1-1.5 s but has rare 4-8 s spikes. If the
        // first request is still silent after `hedgeAfter`, a second one goes out on the
        // cheap model with another key; the first good answer wins.
        var inFlight = 0
        var done = false
        var hedgeScheduled = false
        var running: [(model: String, idx: Int)] = []
        var tasks: [URLSessionDataTask] = []
        // Racing (18.11 A/B, same WAVs interleaved): Gemini latency is bimodal (~1.5 s or ~7 s)
        // and independent per request, and ~35% of requests hung with no answer at all.
        //  #2 at once: same fast model, another key — two tickets for the fast mode (best median);
        //  #3 after `hedgeTimes[1]`: another model (other serving pool) — caps the tail when the
        //     whole flash-lite pool is slow. First good answer wins, the rest are cancelled.
        var hedgeTimes: [Double] { [0, 2.5 + audioSeconds * 0.03] }
        var hedgesDone = 0
        /// Hard cap for the whole dictation; after it the recording stays for "Повторить".
        var deadline: Double { min(30, 12 + audioSeconds * 0.25) }
        var remaining: Double { deadline - Date().timeIntervalSince(started) }

        func complete(_ result: Result<GeminiResult, GeminiError>) {
            guard !done else { return }
            done = true
            // Winner chosen: cancel the still-running duplicate so it does not linger on the network.
            for t in tasks where t.state == .running || t.state == .suspended { t.cancel() }
            tasks.removeAll()
            completion(result)
        }

        /// A retryable failure: wait for a request still in flight, otherwise go on.
        func retryOrWait() {
            if inFlight > 0 { retryPending = true; return }
            next()
        }

        /// Empty answer: wait for what is in flight; continue a retry that was waiting on this
        /// request; otherwise (genuine silence) return it without another paid request.
        func noteEmpty(text: String, model: String, keyIndex: Int) {
            if empty == nil { empty = (text, model, keyIndex) }
            if inFlight > 0 { return }
            if retryPending && held == nil { next(); return }
            finishFallback()
        }

        /// Nothing usable is coming: a held fragment first, then an empty answer.
        @discardableResult
        func finishFallback() -> Bool {
            if held != nil { finishHeld(); return true }
            if let e = empty { finish(text: e.text, model: e.model, keyIndex: e.keyIndex); return true }
            return false
        }

        /// A fatal failure: only final if nothing else is still in flight.
        func fail(_ error: GeminiError) {
            lastError = error
            if inFlight > 0 { return }
            if finishFallback() { return }
            complete(.failure(error))
        }

        /// Answer that failed `accept`: wait for requests already in flight, keep the longest.
        func hold(text: String, model: String, keyIndex: Int) {
            let first = held == nil
            if held == nil || TranscriptGuard.units(text) > TranscriptGuard.units(held!.text) {
                held = (text, model, keyIndex)
            }
            if inFlight > 0 {
                if first {
                    client.q.asyncAfter(deadline: .now() + client.holdGraceSeconds) { [self] in
                        guard !self.done, self.held != nil else { return }
                        Log.write("gemini: other request(s) silent \(fmt(self.client.holdGraceSeconds))s after the held answer")
                        self.finishHeld()
                    }
                }
                return
            }
            finishHeld()
        }

        func finishHeld() {
            guard let h = held else { return }
            finish(text: h.text, model: h.model, keyIndex: h.keyIndex, suspect: true)
        }

        private func pick(from list: [String], avoidKey: Int?, avoidKeys: Set<Int> = []) -> (String, Int)? {
            let c = client
            let n = c.keys.count
            let now = Date()
            for model in list where !c.missingModels.contains(model) {
                for off in 0..<n {
                    let idx = (c.roundRobin + off) % n
                    let id = "\(model)#\(idx)"
                    if idx == avoidKey || avoidKeys.contains(idx) || tried.contains(id) { continue }
                    if let until = c.keyBanned[idx], until > now { continue }
                    if let until = c.cooldown[id], until > now { continue }
                    return (model, idx)
                }
            }
            return nil
        }

        private func launch(_ model: String, _ idx: Int) {
            tried.insert("\(model)#\(idx)")
            attempts += 1
            running.append((model, idx))
            client.send(model: model, keyIndex: idx, job: self, timeout: max(1, remaining))
            if !hedgeScheduled {
                hedgeScheduled = true
                client.q.asyncAfter(deadline: .now() + deadline) { [self] in
                    guard !self.done else { return }
                    if self.held != nil || self.empty != nil {
                        Log.write("gemini: deadline, keeping the \(self.held != nil ? "incomplete-looking" : "empty") answer")
                        self.finishFallback()
                        return
                    }
                    Log.write("gemini: no answer within \(fmt(self.deadline))s (\(self.attempts) requests), giving up")
                    self.complete(.failure(.network("Gemini не ответил за \(Int(self.deadline)) с")))
                }
                if client.hedgeEnabled {
                    for t in hedgeTimes where t < deadline - 1 {
                        if t == 0 { hedge() } else {
                            client.q.asyncAfter(deadline: .now() + t) { [self] in self.hedge() }
                        }
                    }
                }
            }
        }

        /// Extra request on a model and key that are not already running. Cheap models first;
        /// the quality model (3.6-flash, 20/day) is never used for a duplicate.
        private func hedge() {
            guard !done, held == nil, inFlight > 0, inFlight < 3, remaining > 2 else { return }
            let busyModels = Set(running.map { $0.model })
            let busyKeys = Set(running.map { $0.idx })
            let quality = Settings.shared.model
            let same = models.filter { busyModels.contains($0) && $0 != quality }
            let other = models.filter { !busyModels.contains($0) && $0 != quality }
            hedgesDone += 1
            // First extra request: same model, another key. Later ones: another model first.
            let candidates = hedgesDone == 1 ? same + other : other + same
            for model in candidates {
                if let (m, idx) = pick(from: [model], avoidKey: nil, avoidKeys: busyKeys) {
                    Log.write("gemini: no answer yet, extra request on \(m) key#\(idx + 1)")
                    launch(m, idx)
                    return
                }
            }
        }

        init(client: GeminiClient, b64: String, mimeType: String, audioSeconds: Double, system: String, user: String,
             models: [String], completion: @escaping (Result<GeminiResult, GeminiError>) -> Void) {
            self.client = client
            self.b64 = b64
            self.mimeType = mimeType
            self.audioSeconds = audioSeconds
            self.system = system
            self.user = user
            self.models = models
            self.completion = completion
        }

        func next() {
            guard !done else { return }
            // An answer is already here (only looks incomplete): no new paid request.
            if held != nil { finishHeld(); return }
            retryPending = false
            if remaining < 1 {
                if finishFallback() { return }
                complete(.failure(lastError))
                return
            }
            let c = client
            let now = Date()
            if let (model, idx) = pick(from: models, avoidKey: nil) {
                launch(model, idx)
                return
            }
            // Everything is cooling down. Wait once if a pair frees up soon.
            if !paused, let wait = c.soonestFree(models: models, now: now), wait <= 8 {
                paused = true
                tried.removeAll()
                Log.write("gemini: all pairs busy, pausing \(String(format: "%.1f", wait))s")
                c.q.asyncAfter(deadline: .now() + wait + 0.1) { self.next() }
                return
            }
            if finishFallback() { return }
            complete(.failure(lastError))
        }

        func finish(text: String, model: String, keyIndex: Int, suspect: Bool = false) {
            client.roundRobin = (keyIndex + 1) % max(client.keys.count, 1)
            complete(.success(GeminiResult(text: text, model: model, keyIndex: keyIndex, attempts: attempts,
                                           seconds: Date().timeIntervalSince(started), suspect: suspect)))
        }
    }

    private func soonestFree(models: [String], now: Date) -> Double? {
        var best: Double?
        for model in models where !missingModels.contains(model) {
            for idx in 0..<keys.count {
                if let b = keyBanned[idx], b > now { continue }
                let until = cooldown["\(model)#\(idx)"] ?? now
                let wait = max(0, until.timeIntervalSince(now))
                if best == nil || wait < best! { best = wait }
            }
        }
        return best
    }

    private func thinkingConfig(for model: String) -> [String: Any]? {
        switch thinkingOverride {
        case "none"?: return nil
        case "minimal"?: return ["thinkingLevel": "minimal"]
        case "low"?: return ["thinkingLevel": "low"]
        case "budget0"?: return ["thinkingBudget": 0]
        default: break
        }
        if noThinkingConfig.contains(model) { return nil }
        if model.hasPrefix("gemini-2.5-pro") || model.contains("-pro") { return nil }
        if model.hasPrefix("gemini-2.5") { return ["thinkingBudget": 0] }
        if model.hasPrefix("gemini-3") { return ["thinkingLevel": "minimal"] }
        return ["thinkingBudget": 0]
    }

    private func body(model: String, job: Job) -> Data? {
        var generation: [String: Any] = ["temperature": 0, "maxOutputTokens": 8192]
        if let t = thinkingConfig(for: model) { generation["thinkingConfig"] = t }
        let safety = ["HARM_CATEGORY_HARASSMENT", "HARM_CATEGORY_HATE_SPEECH",
                      "HARM_CATEGORY_SEXUALLY_EXPLICIT", "HARM_CATEGORY_DANGEROUS_CONTENT"]
            .map { ["category": $0, "threshold": "BLOCK_NONE"] }
        let obj: [String: Any] = [
            "systemInstruction": ["parts": [["text": job.system]]],
            "contents": [[
                "role": "user",
                "parts": [
                    ["inlineData": ["mimeType": job.mimeType, "data": job.b64]],
                    ["text": job.user],
                ],
            ]],
            "generationConfig": generation,
            "safetySettings": safety,
        ]
        return try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])
    }

    private func send(model: String, keyIndex: Int, job: Job, timeout: Double) {
        guard let url = URL(string: "\(host)/v1beta/models/\(model):generateContent"),
              let payload = body(model: model, job: job) else {
            job.fail(.http(0, "bad request"))
            return
        }
        job.inFlight += 1
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(keys[keyIndex], forHTTPHeaderField: "x-goog-api-key")
        // Не ждём один ответ слишком долго: длинная запись не должна висеть минуту —
        // hedge на flash-lite и перебор пар подхватят раньше. Потолок 30 с.
        req.timeoutInterval = timeout   // never longer than what is left of the job deadline
        req.httpBody = payload
        let t0 = Date()
        let task = session.dataTask(with: req) { data, response, error in
            self.q.async {
                let dt = Date().timeIntervalSince(t0)
                self.handle(model: model, keyIndex: keyIndex, job: job, data: data,
                            response: response as? HTTPURLResponse, error: error, seconds: dt)
            }
        }
        task.taskDescription = "\(model) key#\(keyIndex + 1)"
        job.tasks.append(task)   // retained so the losing duplicate can be cancelled
        task.resume()
    }

    private func handle(model: String, keyIndex: Int, job: Job, data: Data?, response: HTTPURLResponse?,
                        error: Error?, seconds: Double) {
        let tag = "\(model) key#\(keyIndex + 1)"
        job.inFlight -= 1
        if let i = job.running.firstIndex(where: { $0.model == model && $0.idx == keyIndex }) {
            job.running.remove(at: i)
        }
        if job.done { return }   // another (hedged) request already won, or the deadline passed
        if let error = error {
            let code = (error as NSError).code
            Log.write("gemini \(tag): network error \(code) after \(fmt(seconds))s")
            job.lastError = .network(error.localizedDescription)
            // Таймаут или обрыв соединения на одной паре (model, key) — не приговор:
            // пробуем следующий ключ, затем flash-lite (длинное аудио иногда «вешает»
            // 3.6-flash, а flash-lite отвечает быстро). Перебрав несколько пар, отдаём
            // ошибку наверх, где включается локальный whisper — текст не теряется.
            let transient = code == NSURLErrorTimedOut
                || code == NSURLErrorNetworkConnectionLost
                || code == NSURLErrorCannotConnectToHost
                || code == NSURLErrorCannotFindHost
                || code == NSURLErrorDNSLookupFailed
                || code == NSURLErrorResourceUnavailable
            if transient && job.attempts < 4 {
                job.retryOrWait()
            } else {
                job.fail(.network(error.localizedDescription))
            }
            return
        }
        let status = response?.statusCode ?? 0
        let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let err = json["error"] as? [String: Any]
        let message = (err?["message"] as? String) ?? ""

        switch status {
        case 200:
            let (text, finish, blockReason) = parse(json)
            Log.write("gemini \(tag): 200 in \(fmt(seconds))s, \(text.count) chars, finish=\(finish ?? "-")")
            if text.isEmpty, let reason = blockReason ?? (finish == "STOP" || finish == nil ? nil : finish) {
                job.lastError = .blocked(reason)
                job.retryOrWait()
                return
            }
            // The empty markers are the same in every mode, so the mode is not needed here.
            if job.accept != nil && Prompts.clean(text, mode: .normal).isEmpty {
                Log.write("gemini \(tag): empty answer, \(job.inFlight) request(s) still in flight")
                job.noteEmpty(text: text, model: model, keyIndex: keyIndex)
                return
            }
            if let accept = job.accept, !accept(text) {
                Log.write("gemini \(tag): answer looks incomplete (\(text.count) chars), "
                          + "\(job.inFlight) request(s) still in flight, no new request")
                job.hold(text: text, model: model, keyIndex: keyIndex)
                return
            }
            job.finish(text: text, model: model, keyIndex: keyIndex)
        case 429:
            let wait = retryDelay(err) ?? 30
            let perDay = (data.flatMap { String(data: $0, encoding: .utf8) } ?? "").contains("PerDay")
            let cool = perDay ? max(wait, 3600) : wait
            cooldown["\(model)#\(keyIndex)"] = Date().addingTimeInterval(cool)
            Log.write("gemini \(tag): 429, cooldown \(Int(cool))s\(perDay ? " (daily quota)" : "")")
            job.lastError = .rateLimited
            job.retryOrWait()
        case 400 where message.lowercased().contains("thinking") && !noThinkingConfig.contains(model):
            noThinkingConfig.insert(model)
            job.tried.remove("\(model)#\(keyIndex)")
            Log.write("gemini \(tag): thinking config rejected, retrying without it")
            job.retryOrWait()
        case let code where code == 404 || ((code == 400 || code == 403) && GeminiClient.modelUnavailable(message)):
            missingModels.insert(model)
            Log.write("gemini \(model): unavailable (\(status) \(message.prefix(100))), next model")
            job.lastError = .http(status, message)
            job.retryOrWait()
        case 402:
            // "Prepayment credits are depleted": the key's project is out of credit for every
            // model. Before 18.11 this fell into `default:` (fatal) and round-robin stayed on
            // that key, so every following dictation failed in 0.2 s until a restart
            // (MacBook log 17.11: 19x402, 21 failed dictations). Disable the key, go on.
            keyBanned[keyIndex] = Date().addingTimeInterval(6 * 3600)
            roundRobin = (keyIndex + 1) % max(keys.count, 1)
            Log.write("gemini key#\(keyIndex + 1): 402 (project out of credit), disabled for 6h")
            job.lastError = .badKeys
            job.retryOrWait()
        case 400 where message.contains("API key") || message.contains("API_KEY"),
             401, 403:
            keyBanned[keyIndex] = Date().addingTimeInterval(6 * 3600)
            Log.write("gemini key#\(keyIndex + 1): rejected (\(status)), disabled for 6h")
            job.lastError = .badKeys
            job.retryOrWait()
        case 500...599:
            Log.write("gemini \(tag): \(status) \(message.prefix(120))")
            job.lastError = .http(status, message)
            job.retryOrWait()
        default:
            Log.write("gemini \(tag): \(status) \(message.prefix(200))")
            job.fail(.http(status, message))
        }
    }

    static func modelUnavailable(_ message: String) -> Bool {
        let m = message.lowercased()
        return m.contains("no longer available") || m.contains("is not found") || m.contains("not found for api")
            || m.contains("is not supported for generatecontent") || m.contains("model not found")
    }

    private func parse(_ json: [String: Any]) -> (String, String?, String?) {
        let block = (json["promptFeedback"] as? [String: Any])?["blockReason"] as? String
        guard let first = (json["candidates"] as? [[String: Any]])?.first else { return ("", nil, block) }
        let finish = first["finishReason"] as? String
        let parts = ((first["content"] as? [String: Any])?["parts"] as? [[String: Any]]) ?? []
        let text = parts.filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }
            .joined()
        return (text, finish, block)
    }

    private func retryDelay(_ err: [String: Any]?) -> Double? {
        guard let details = err?["details"] as? [[String: Any]] else { return nil }
        for d in details {
            if let s = d["retryDelay"] as? String {
                let digits = s.trimmingCharacters(in: CharacterSet(charactersIn: "s"))
                if let v = Double(digits) { return max(1, v) }
            }
        }
        return nil
    }

    /// Model ids that support generateContent (for --list-models).
    func listModels(completion: @escaping ([String]) -> Void) {
        let key = q.sync { keys.first }
        guard let key = key, let url = URL(string: "\(host)/v1beta/models?pageSize=200") else {
            completion([])
            return
        }
        var req = URLRequest(url: url)
        req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        session.dataTask(with: req) { data, _, _ in
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            let models = (json["models"] as? [[String: Any]]) ?? []
            let names = models.filter { (($0["supportedGenerationMethods"] as? [String]) ?? []).contains("generateContent") }
                .compactMap { ($0["name"] as? String)?.replacingOccurrences(of: "models/", with: "") }
            completion(names)
        }.resume()
    }
}

func fmt(_ v: Double) -> String { String(format: "%.2f", v) }
