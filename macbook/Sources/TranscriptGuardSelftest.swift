import Foundation

// Offline checks for the fallback-Gemini completeness guard. Synthetic audio, a scripted
// URLProtocol in place of Google and a stub local engine; runs the app's real pipeline.

final class GuardURLProtocol: URLProtocol {
    struct Reply { let delay: Double; let status: Int; let text: String }
    static let lock = NSLock()
    static var script: [String: Reply] = [:]
    static var started: [String] = []
    private var work: DispatchWorkItem?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let key = request.value(forHTTPHeaderField: "x-goog-api-key") ?? ""
        Self.lock.lock()
        Self.started.append(key)
        let reply = Self.script[key] ?? Reply(delay: 0.01, status: 429, text: "")
        Self.lock.unlock()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let response = HTTPURLResponse(url: self.request.url!, statusCode: reply.status,
                                           httpVersion: "HTTP/1.1", headerFields: nil)!
            let body: [String: Any] = reply.status == 200
                ? ["candidates": [["content": ["parts": [["text": reply.text]]], "finishReason": "STOP"]]]
                : ["error": ["message": "quota"]]
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: body)) ?? Data())
            self.client?.urlProtocolDidFinishLoading(self)
        }
        self.work = work
        DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay, execute: work)
    }
    override func stopLoading() { work?.cancel() }
}

final class StubLocalWhisper: LocalWhisper {
    var reply: Result<String, LocalWhisperError>?
    var calls = 0
    override var isAvailable: Bool { reply != nil }
    override func locate(modelID: String? = nil) -> LocalEngine? {
        reply == nil ? nil : LocalEngine(cli: "/nonexistent", model: "stub", name: "stub-local",
                                         transcribeCpp: false, takesLanguage: true)
    }
    override func warmUp() {}
    override func transcribe(samples: [Int16], language: String, hint: String, modelID: String? = nil,
                             completion: @escaping (Result<String, LocalWhisperError>) -> Void) {
        calls += 1
        let r = reply ?? .failure(.notInstalled)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { completion(r) }
    }
}

enum TranscriptGuardSelftest {
    /// Syllable-like bursts (harmonics of 140 Hz under a 5 Hz envelope) separated by pauses,
    /// with a faint noise floor, scaled to `peak`.
    static func speech(_ pattern: [(speech: Double, pause: Double)], lead: Double = 0.5, peak: Double = 0.17,
                       totalSeconds: Double? = nil) -> [Int16] {
        let sr = Recorder.sampleRate
        var out: [Double] = Array(repeating: 0, count: Int(lead * sr))
        for (s, p) in pattern {
            let n = Int(s * sr)
            for i in 0..<n {
                let t = Double(i) / sr
                let env = pow(sin(Double.pi * 5 * t), 2) * 0.8 + 0.2
                var v = 0.0
                for h in 1...6 { v += sin(2 * Double.pi * 140 * Double(h) * t) / Double(h) }
                out.append(v * env)
            }
            out.append(contentsOf: Array(repeating: 0, count: Int(p * sr)))
        }
        if let total = totalSeconds {
            let want = Int(total * sr)
            if out.count < want { out.append(contentsOf: Array(repeating: 0, count: want - out.count)) }
            if out.count > want { out.removeLast(out.count - want) }
        }
        let maxAbs = out.map(abs).max() ?? 1
        var rng = SystemRandomNumberGenerator()
        return out.map { v in
            let noise = Double(Int.random(in: -40...40, using: &rng))   // about -60 dBFS
            return Int16(max(-32767, min(32767, v / max(maxAbs, 1e-9) * peak * 32767 + noise)))
        }
    }

    /// Russian-looking text of about `chars` characters; a prefix of it is the "cut" answer.
    static func text(_ chars: Int) -> String {
        let words = ["проверка", "диктовки", "через", "запасной", "путь", "длинная", "фраза", "и", "ещё", "одна"]
        var s = ""
        var i = 0
        while s.count < chars {
            s += (s.isEmpty ? "" : " ") + words[i % words.count]
            i += 1
        }
        return String(s.prefix(chars)) + "."
    }

    static func run() -> [(String, Bool)] {
        var checks: [(String, Bool)] = []

        // Incident shape: 78.48 s, peak 0.17, 12 phrases of 5 s with 1.5 s pauses (~60 s of speech).
        let incident = speech(Array(repeating: (5.0, 1.5), count: 12), totalSeconds: 78.48)
        let full = text(640), cut = String(full.prefix(277))
        let shortAndSilence = speech([(3.0, 0)], totalSeconds: 63)
        let activity = SpeechActivity.measure(incident)
        let quiet = SpeechActivity.measure(shortAndSilence)
        let silence = SpeechActivity.measure([Int16](repeating: 0, count: 16000 * 30))
        checks.append((String(format: "speech activity excludes pauses (%.1fs of %.2fs, %d phrases)",
                              activity.speechSeconds, activity.seconds, activity.segments),
                       abs(activity.seconds - 78.48) < 0.01 && activity.speechSeconds > 55 && activity.speechSeconds < 63
                       && activity.segments == 12))
        checks.append((String(format: "short speech + 60 s silence counts only the speech (%.1fs)", quiet.speechSeconds),
                       quiet.speechSeconds > 2.5 && quiet.speechSeconds < 3.5 && silence.speechSeconds == 0))
        // Fan / street noise at about -36 dBFS under the same phrase pattern.
        var rng = SystemRandomNumberGenerator()
        let noisy = incident.map { Int16(max(-32767, min(32767, Int($0) + Int.random(in: -900...900, using: &rng)))) }
        let noisyActivity = SpeechActivity.measure(noisy)
        checks.append((String(format: "steady background noise is not speech (%.1fs)", noisyActivity.speechSeconds),
                       noisyActivity.speechSeconds > 50 && noisyActivity.speechSeconds < 66))
        checks.append(("277 of 640 chars on ~60 s of speech is suspect, the full text is not",
                       TranscriptGuard.isSuspect(cut, activity: activity) && !TranscriptGuard.isSuspect(full, activity: activity)))
        checks.append(("a short phrase is never suspect, however long the silence",
                       !TranscriptGuard.isSuspect("Да.", activity: quiet)))
        checks.append(("local cross-check: fillers dropped = confirm, half missing = local",
                       TranscriptGuard.resolve(gemini: text(300), local: text(380)) == .gemini
                       && TranscriptGuard.resolve(gemini: cut, local: full) == .local))

        func scenario(_ replies: [String: GuardURLProtocol.Reply], local: Result<String, LocalWhisperError>?,
                      samples: [Int16], localFallback: Bool = true) -> (AppDelegate.GuardOutcome, Int, Int) {
            GuardURLProtocol.lock.lock()
            GuardURLProtocol.script = replies
            GuardURLProtocol.started = []
            GuardURLProtocol.lock.unlock()
            let cfg = URLSessionConfiguration.ephemeral
            cfg.protocolClasses = [GuardURLProtocol.self]
            let client = GeminiClient(configuration: cfg)
            client.setKeys(Array(replies.keys).sorted())
            let stub = StubLocalWhisper()
            stub.reply = local
            let outcome = AppDelegate.testGeminiGuard(gemini: client, local: stub, samples: samples,
                                                      localFallback: localFallback)
            GuardURLProtocol.lock.lock(); let sent = GuardURLProtocol.started.count; GuardURLProtocol.lock.unlock()
            return (outcome, sent, stub.calls)
        }
        typealias R = GuardURLProtocol.Reply
        let bothCut = ["guard-A": R(delay: 0.05, status: 200, text: cut), "guard-B": R(delay: 0.1, status: 200, text: cut)]

        var (o, sent, localCalls) = scenario(bothCut, local: .success(full), samples: incident)
        checks.append(("incident: cut Gemini answer replaced by the full local transcript (\(sent) requests)",
                       o.delivered == full && sent == 2 && localCalls == 1))

        (o, sent, localCalls) = scenario(bothCut, local: nil, samples: incident)
        checks.append(("incident without local engine: not pasted, recording kept, fragment only in the menu",
                       o.failedKept && o.lastText == cut && sent == 2 && localCalls == 0))

        (o, sent, localCalls) = scenario(bothCut, local: .failure(.failed("stub")), samples: incident)
        checks.append(("incident, local engine fails: not pasted, recording kept", o.failedKept && sent == 2))

        (o, sent, localCalls) = scenario(bothCut, local: .success(text(300)), samples: incident)
        checks.append(("slow speech: local engine confirms the short Gemini answer",
                       o.delivered == cut && localCalls == 1))

        (o, sent, localCalls) = scenario(["guard-A": R(delay: 0.05, status: 200, text: cut),
                                          "guard-B": R(delay: 0.4, status: 200, text: full)],
                                         local: .success(text(100)), samples: incident)
        checks.append(("race: fragment held, the full answer already in flight wins, no local run",
                       o.delivered == full && sent == 2 && localCalls == 0))

        (o, sent, localCalls) = scenario(["guard-A": R(delay: 0.05, status: 200, text: cut),
                                          "guard-B": R(delay: 0.2, status: 429, text: "")],
                                         local: nil, samples: incident)
        checks.append(("fragment held + 429 on the other key: no new paid request (\(sent) sent)",
                       o.failedKept && sent == 2))

        (o, sent, localCalls) = scenario(["guard-A": R(delay: 0.05, status: 200, text: "Да, договорились."),
                                          "guard-B": R(delay: 0.3, status: 200, text: "Да, договорились.")],
                                         local: nil, samples: shortAndSilence)
        checks.append(("short phrase + long silence pasted as is, no local run",
                       o.delivered == "Да, договорились." && localCalls == 0))

        (o, sent, localCalls) = scenario(["guard-A": R(delay: 0.05, status: 200, text: full),
                                          "guard-B": R(delay: 0.3, status: 200, text: full)],
                                         local: .success(text(10)), samples: incident)
        checks.append(("normal long dictation pasted at once, no local run", o.delivered == full && localCalls == 0))
        return checks
    }
}
