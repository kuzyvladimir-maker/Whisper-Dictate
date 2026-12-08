import Foundation
import Network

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
    var onTranscribe: (() -> Void)?
    override var isAvailable: Bool { reply != nil }
    override func locate(modelID: String? = nil) -> LocalEngine? {
        reply == nil ? nil : LocalEngine(cli: "/nonexistent", model: "stub", name: "stub-local",
                                         transcribeCpp: false, takesLanguage: true)
    }
    override func warmUp() {}
    override func transcribe(samples: [Int16], language: String, hint: String, modelID: String? = nil,
                             completion: @escaping (Result<String, LocalWhisperError>) -> Void) {
        calls += 1
        onTranscribe?()
        let r = reply ?? .failure(.notInstalled)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { completion(r) }
    }
}

enum TranscriptGuardSelftest {
    /// Syllable-like bursts (harmonics of 140 Hz under a 5 Hz envelope) separated by pauses,
    /// scaled to `peak`, over background noise of `noiseDB` dBFS RMS whose level pulses by
    /// `pulse` (0.4 = ±40%) at `pulseHz` — a laptop fan or room hum.
    static func speech(_ pattern: [(speech: Double, pause: Double)], lead: Double = 0.5, peak: Double = 0.17,
                       totalSeconds: Double? = nil, noiseDB: Double = -60, pulse: Double = 0,
                       pulseHz: Double = 3) -> [Int16] {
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
        let noise = pow(10, noiseDB / 20)
        var rng = SystemRandomNumberGenerator()
        return out.enumerated().map { i, v in
            let t = Double(i) / sr
            // Sum of four uniforms: close to Gaussian, unit variance after scaling.
            var g = 0.0
            for _ in 0..<4 { g += Double.random(in: -1...1, using: &rng) }
            let n = g * (0.75).squareRoot() * noise * (1 + pulse * sin(2 * Double.pi * pulseHz * t))
            return Int16(max(-32767, min(32767, (v / max(maxAbs, 1e-9) * peak + n) * 32767)))
        }
    }

    /// Text of about `chars` characters made of distinct words, so a prefix of it ("cut") lacks
    /// the ending the way a truncated answer does.
    static func text(_ chars: Int, from start: Int = 0) -> String {
        let syl = ["ба", "ве", "ги", "до", "жу", "зо", "ки", "ла", "ме", "ну", "пы", "ре", "су", "ты", "фа", "хо"]
        var s = ""
        var i = start
        while s.count < chars {
            s += (s.isEmpty ? "" : " ") + syl[i % 16] + syl[(i / 16) % 16] + syl[(i / 256) % 16]
            i += 1
        }
        return String(s.prefix(chars)) + "."
    }

    static func run() -> [(String, Bool)] {
        var checks: [(String, Bool)] = []
        func check(_ name: String, _ ok: Bool) { checks.append((name, ok)) }

        // --- Speech measurement ---------------------------------------------------------
        // Incident shape: 78.48 s, peak 0.17, 12 phrases of 5 s with 1.5 s pauses (~60 s of speech).
        let phrases = Array(repeating: (5.0, 1.5), count: 12)
        let incident = speech(phrases, totalSeconds: 78.48)
        let full = text(640), cut = String(full.prefix(277))
        let shortAndSilence = speech([(3.0, 0)], totalSeconds: 63)
        let activity = SpeechActivity.measure(incident)
        let quiet = SpeechActivity.measure(shortAndSilence)
        let silence = SpeechActivity.measure([Int16](repeating: 0, count: 16000 * 30))
        check(String(format: "speech activity excludes pauses (%.1fs of %.2fs, %d phrases)",
                     activity.speechSeconds, activity.seconds, activity.segments),
              abs(activity.seconds - 78.48) < 0.01 && activity.speechSeconds > 55 && activity.speechSeconds < 63
              && activity.segments == 12 && activity.reliable)
        check(String(format: "short speech + 60 s silence counts only the speech (%.1fs)", quiet.speechSeconds),
              quiet.speechSeconds > 2.5 && quiet.speechSeconds < 3.5 && silence.speechSeconds == 0)
        // Fluent dictation: 4 s phrases with 0.7 s breaths (15% pauses) is measured. With almost
        // no pauses there is no background to measure against: not judged (never rejected).
        let dense = SpeechActivity.measure(speech(Array(repeating: (4.0, 0.7), count: 8), lead: 0.3))
        let continuous = SpeechActivity.measure(speech(Array(repeating: (4.5, 0.4), count: 7), lead: 0.2))
        check(String(format: "fluent speech with short breaths counts (%.1fs of 32); no pauses: not judged",
                     dense.speechSeconds),
              dense.speechSeconds > 29 && dense.speechSeconds < 34 && TranscriptGuard.applies(dense)
              && !TranscriptGuard.isSuspect("Да.", activity: continuous))

        // Review 08.12, blocker 1: Intel MacBook mic (peak 0.07-0.19) over a fan at -40..-36 dBFS,
        // steady or pulsing. Noise must never be counted as speech: a complete answer then
        // looks truncated. Each case: (peak, noise dBFS, pulse, pulse Hz).
        let rooms: [(Double, Double, Double, Double)] = [
            (0.07, -40, 0, 3), (0.07, -36, 0, 3), (0.10, -40, 0, 3), (0.10, -36, 0, 3), (0.17, -36, 0, 3),
            (0.07, -40, 0.25, 0.3), (0.10, -36, 0.25, 0.3), (0.10, -40, 0.4, 3), (0.07, -36, 0.5, 8),
            (0.17, -36, 0.5, 8), (0.10, -40, 0.7, 5)]
        var noiseOK = true, worst = ""
        for (peak, noiseDB, pulse, hz) in rooms {
            // 3.5 s phrase + 55 s of room; 40 s of speech in 78.5 s; the incident pattern.
            let a1 = SpeechActivity.measure(speech([(3.5, 0)], peak: peak, totalSeconds: 59.4, noiseDB: noiseDB,
                                                   pulse: pulse, pulseHz: hz))
            let a2 = SpeechActivity.measure(speech(Array(repeating: (4.0, 3.85), count: 10), peak: peak,
                                                   totalSeconds: 78.5, noiseDB: noiseDB, pulse: pulse, pulseHz: hz))
            let a3 = SpeechActivity.measure(speech(phrases, peak: peak, totalSeconds: 78.48, noiseDB: noiseDB,
                                                   pulse: pulse, pulseHz: hz))
            // Real speech: 3.5 s, 40 s, 60 s. Within +10% and never enough to reject a full answer.
            let ok = a1.speechSeconds <= 4.5 && a2.speechSeconds <= 44 && a3.speechSeconds <= 66
                && !TranscriptGuard.isSuspect("Да, договорились, отправляй.", activity: a1)
                && !TranscriptGuard.isSuspect(text(430), activity: a2)
                && !TranscriptGuard.isSuspect(full, activity: a3)
            if !ok {
                noiseOK = false
                worst += String(format: " [peak %.2f %.0f dB ±%.0f%%: %.1f/%.1f/%.1fs]", peak, noiseDB, pulse * 100,
                                a1.speechSeconds, a2.speechSeconds, a3.speechSeconds)
            }
        }
        check("quiet mic + fan noise (steady / pulsing) never counted as speech, no false reject" + worst, noiseOK)
        let click = SpeechActivity.measure(speech([(0.15, 0)], peak: 0.09, totalSeconds: 25, noiseDB: -38.4,
                                                  pulse: 0.25, pulseHz: 3))
        check(String(format: "click + 25 s of room noise: no speech to judge (%.1fs)", click.speechSeconds),
              click.speechSeconds < 1 && !TranscriptGuard.isSuspect("Ок.", activity: click))
        // Review of 1d55f92: the background changes during the take. 7 s of a quiet room
        // (-52 dBFS), a 5 s phrase (peak 0.12), then a cooler spins up for 48 s at -36 dBFS.
        // The quietest part of the take must not be the reference for the loud part.
        let before = speech([(5.0, 0)], lead: 7, peak: 0.12, noiseDB: -52)
        let cooler = speech([], lead: 48, noiseDB: -36)
        let shifting = SpeechActivity.measure(before + cooler)
        check(String(format: "background rising after the speech (fan spins up) is not speech (%.1fs of 5)",
                     shifting.speechSeconds),
              shifting.speechSeconds > 2 && shifting.speechSeconds < 6.5
              && !TranscriptGuard.isSuspect("Хорошо, тогда созвонимся завтра утром.", activity: shifting))
        // The fan runs before and after 30 s of phrases (4 s + 1 s breaths) in a quiet room.
        // Measured against the fan the speech may come out short (not judged), never longer.
        let fanAround = speech([], lead: 20, noiseDB: -36)
            + speech(Array(repeating: (4.0, 1.0), count: 6), lead: 1, peak: 0.12, noiseDB: -52)
            + speech([], lead: 20, noiseDB: -36)
        let around = SpeechActivity.measure(fanAround)
        // A steady room with the same phrases: measured in full.
        let steady = SpeechActivity.measure(speech(Array(repeating: (4.0, 1.0), count: 6), lead: 1, peak: 0.12,
                                                   noiseDB: -52))
        check(String(format: "fan before and after 24 s of phrases: never more than the speech (%.1fs; steady room %.1fs)",
                     around.speechSeconds, steady.speechSeconds),
              around.speechSeconds < 26.5 && !TranscriptGuard.isSuspect(text(300), activity: around)
              && steady.speechSeconds > 21 && steady.speechSeconds < 26.5)

        // The protection itself stays: the incident cut is caught on the same mic in noise.
        var caught = true
        for (peak, noiseDB, pulse) in [(0.17, -40.0, 0.0), (0.17, -36.0, 0.0), (0.10, -40.0, 0.0), (0.17, -36.0, 0.5)] {
            let a = SpeechActivity.measure(speech(phrases, peak: peak, totalSeconds: 78.48, noiseDB: noiseDB, pulse: pulse))
            caught = caught && TranscriptGuard.isSuspect(cut, activity: a) && !TranscriptGuard.isSuspect(full, activity: a)
        }
        check("incident cut (277 of 640 chars) still caught at peak 0.10-0.17 over fan noise", caught)

        // --- Formatted answers (blocker 2) ------------------------------------------------
        check("277 of 640 chars on ~60 s of speech is suspect, the full text is not",
              TranscriptGuard.isSuspect(cut, activity: activity) && !TranscriptGuard.isSuspect(full, activity: activity))
        check("a short phrase is never suspect, however long the silence",
              !TranscriptGuard.isSuspect("Да.", activity: quiet))
        func voiced(_ seconds: Double) -> SpeechActivity {
            SpeechActivity(seconds: seconds + 10, speechSeconds: seconds, segments: 4)
        }
        let numbers = "Заказ № 124857 от 25.12.2026 на сумму $38950.45, скидка 15.5%."
        let code = "`git diff --stat 729d9d2..d5f3f99` -> `./check.sh`"
        let corrected = "Давай перенесём встречу на четверг."
        check("16 s of numbers / 12 s of code / 12 s of self-corrections: below the guard's minimum, not suspect",
              !TranscriptGuard.isSuspect(numbers, activity: voiced(16))
              && !TranscriptGuard.isSuspect(code, activity: voiced(12), mode: .code)
              && !TranscriptGuard.isSuspect(corrected, activity: voiced(12)))
        // Review of 1d55f92: hyphenated numbers and code over 20 s. "4-8-15-16-23-42" is read
        // "четыре дефис восемь дефис пятнадцать ..." (~6 s); a dictated command spells every
        // dash and dot ("минус минус", "точка").
        let hyphens = Array(repeating: "4-8-15-16-23-42", count: 4).joined(separator: ", ")
        let commands = ["git log --oneline -n 20 -- src/a-b.c;", "npm run build -- --watch;",
                        "ls -la ./x-y/;", "rm -rf ./tmp-1/;"].joined(separator: "\n")
        check("hyphenated numbers on 24 s (normal) and dashed commands on 24 s (code) are not suspect",
              !TranscriptGuard.isSuspect(hyphens, activity: voiced(24))
              && !TranscriptGuard.isSuspect(commands, activity: voiced(24), mode: .code)
              && TranscriptGuard.units("что-то кто-нибудь") == TranscriptGuard.units("чтото ктонибудь"))
        let invoice = Array(repeating: numbers, count: 4).joined(separator: " ")
        let script = Array(repeating: code, count: 3).joined(separator: "\n")
        check("digits and symbols count as spoken words: 4 invoice lines on 60 s, 3 command lines on 36 s (code)",
              TranscriptGuard.units(numbers) >= 96
              && !TranscriptGuard.isSuspect(invoice, activity: voiced(60))
              && !TranscriptGuard.isSuspect(script, activity: voiced(36), mode: .code))
        check("empty answer after cleanup never wins the race; a real one does",
              !TranscriptGuard.accepts("(тишина)", activity: quiet, mode: .normal)
              && !TranscriptGuard.accepts("  ", activity: activity, mode: .normal)
              && TranscriptGuard.accepts("Да, договорились.", activity: quiet, mode: .normal))

        // --- Local cross-check: the ending decides, not the length -------------------------
        let fillers = cut.split(separator: " ").map { "ну вот \($0) это самое" }.joined(separator: " ")
        let localNumbers = "заказ номер сто двадцать четыре тысячи восемьсот пятьдесят семь от двадцать пятого "
            + "декабря две тысячи двадцать шестого года на сумму тридцать восемь тысяч девятьсот пятьдесят "
            + "долларов сорок пять центов скидка пятнадцать с половиной процентов"
        let localCorrection = "э-э давай перенесём встречу на среду нет стой давай в четверг в три часа"
        check("local cross-check: fillers / digits / self-correction keep Gemini, a lost ending takes local",
              TranscriptGuard.resolve(gemini: cut, local: fillers) == .gemini
              && TranscriptGuard.units(cut) < Int(Double(TranscriptGuard.units(fillers)) * 0.6)
              && TranscriptGuard.resolve(gemini: numbers, local: localNumbers) == .gemini
              && TranscriptGuard.resolve(gemini: "Давай перенесём встречу на четверг, 15:00.",
                                         local: localCorrection) == .gemini
              && TranscriptGuard.resolve(gemini: cut, local: full) == .local
              // Review of 1d55f92: an ending with a date and a time, words in raw ASR.
              && TranscriptGuard.resolve(gemini: "Напомни Ивану отправить договор поставки 25.12.2026 в 15:30.",
                                         local: "напомни ивану отправить договор поставки двадцать пятого декабря "
                                             + "две тысячи двадцать шестого года в пятнадцать тридцать") == .gemini
              && TranscriptGuard.resolve(gemini: "Напомни Ивану отправить",
                                         local: "напомни ивану отправить договор поставки двадцать пятого декабря "
                                             + "две тысячи двадцать шестого года в пятнадцать тридцать") == .local
              && TranscriptGuard.resolve(gemini: script, local: "гит дифф минус минус стат стрелка точка слэш чек",
                                         mode: .code) == .gemini)

        // --- The app's real pipeline with scripted Google answers ---------------------------
        func scenario(_ replies: [String: GuardURLProtocol.Reply], local: Result<String, LocalWhisperError>?,
                      samples: [Int16], localFallback: Bool = true, mode: DictationMode = .normal,
                      server: DictationServer? = nil, grace: Double = 8, appendSpace: Bool = false,
                      onLocal: (() -> Void)? = nil) -> (AppDelegate.GuardOutcome, Int, Int, Double) {
            GuardURLProtocol.lock.lock()
            GuardURLProtocol.script = replies
            GuardURLProtocol.started = []
            GuardURLProtocol.lock.unlock()
            let cfg = URLSessionConfiguration.ephemeral
            cfg.protocolClasses = [GuardURLProtocol.self]
            let client = GeminiClient(configuration: cfg)
            client.setKeys(Array(replies.keys).sorted())
            client.holdGraceSeconds = grace
            let stub = StubLocalWhisper()
            stub.reply = local
            stub.onTranscribe = onLocal
            let t0 = Date()
            let outcome = AppDelegate.testGeminiGuard(gemini: client, local: stub, samples: samples,
                                                      localFallback: localFallback, mode: mode, server: server,
                                                      appendSpace: appendSpace)
            let elapsed = Date().timeIntervalSince(t0)
            GuardURLProtocol.lock.lock(); let sent = GuardURLProtocol.started.count; GuardURLProtocol.lock.unlock()
            return (outcome, sent, stub.calls, elapsed)
        }
        typealias R = GuardURLProtocol.Reply
        let bothCut = ["guard-A": R(delay: 0.05, status: 200, text: cut), "guard-B": R(delay: 0.1, status: 200, text: cut)]

        var (o, sent, localCalls, elapsed) = scenario(bothCut, local: .success(full), samples: incident)
        check("incident: cut Gemini answer replaced by the full local transcript (\(sent) requests)",
              o.delivered == full && sent == 2 && localCalls == 1)

        (o, sent, localCalls, elapsed) = scenario(bothCut, local: nil, samples: incident)
        check("incident without local engine: not pasted, recording kept, fragment only in the menu",
              o.failedKept && o.lastText == cut && sent == 2 && localCalls == 0)

        (o, sent, localCalls, elapsed) = scenario(bothCut, local: .failure(.failed("stub")), samples: incident)
        check("incident, local engine fails: not pasted, recording kept", o.failedKept && sent == 2)

        (o, sent, localCalls, elapsed) = scenario(bothCut, local: .success(fillers), samples: incident)
        check("slow speech with fillers: local engine confirms Gemini's formatted text, raw text not pasted",
              o.delivered == cut && localCalls == 1)

        (o, sent, localCalls, elapsed) = scenario(["guard-A": R(delay: 0.05, status: 200, text: cut),
                                                   "guard-B": R(delay: 0.4, status: 200, text: full)],
                                                  local: .success(text(100)), samples: incident)
        check("race: fragment held, the full answer already in flight wins, no local run",
              o.delivered == full && sent == 2 && localCalls == 0)

        (o, sent, localCalls, elapsed) = scenario(["guard-A": R(delay: 0.05, status: 200, text: cut),
                                                   "guard-B": R(delay: 0.2, status: 429, text: "")],
                                                  local: nil, samples: incident)
        check("fragment held + 429 on the other key: no new paid request (\(sent) sent)",
              o.failedKept && sent == 2)

        (o, sent, localCalls, elapsed) = scenario(["guard-A": R(delay: 0.05, status: 200, text: cut),
                                                   "guard-B": R(delay: 20, status: 200, text: full)],
                                                  local: nil, samples: incident, grace: 0.5)
        check(String(format: "fragment held + hung other key: gives up after the grace, not the 30 s deadline (%.1fs)",
                     elapsed), o.failedKept && sent == 2 && elapsed < 5)

        for speechSamples in [shortAndSilence, incident] {
            (o, sent, localCalls, elapsed) = scenario(["guard-A": R(delay: 0.05, status: 200, text: "(тишина)"),
                                                       "guard-B": R(delay: 0.3, status: 200, text: full)],
                                                      local: nil, samples: speechSamples)
            check("fast empty \"(тишина)\" on one key does not cancel the real answer on the other",
                  o.delivered == full && sent == 2)
        }

        // Review of 1d55f92: an empty answer is not held. With a 429 on the other key the normal
        // retry goes on to the next key (either order); two empty answers are silence: no third
        // paid request, nothing pasted; an empty answer never replaces a held fragment.
        for (emptyDelay, limitDelay) in [(0.05, 0.15), (0.15, 0.05)] {
            (o, sent, localCalls, elapsed) = scenario(["guard-A": R(delay: emptyDelay, status: 200, text: "(тишина)"),
                                                       "guard-B": R(delay: limitDelay, status: 429, text: ""),
                                                       "guard-C": R(delay: 0.05, status: 200, text: full)],
                                                      local: nil, samples: incident)
            check("empty answer + 429 on the other key: the retry continues on the next key (\(sent) sent)",
                  o.delivered == full && sent == 3)
        }
        (o, sent, localCalls, elapsed) = scenario(["guard-A": R(delay: 0.05, status: 200, text: "[no speech]"),
                                                   "guard-B": R(delay: 0.1, status: 200, text: "(тишина)"),
                                                   "guard-C": R(delay: 0.05, status: 200, text: full)],
                                                  local: nil, samples: incident)
        check("two empty answers: no extra paid request, nothing pasted (\(sent) sent)",
              o.delivered == nil && sent == 2)
        (o, sent, localCalls, elapsed) = scenario(["guard-A": R(delay: 0.05, status: 200, text: cut),
                                                   "guard-B": R(delay: 0.1, status: 200, text: "(тишина)")],
                                                  local: nil, samples: incident)
        check("empty answer after a held fragment: the fragment stays (not pasted, kept for retry)",
              o.failedKept && o.lastText == cut && sent == 2)
        // Local fallback pastes in the mode the recording started in, even if the mode is
        // switched while it runs (code mode: no trailing space).
        (o, sent, localCalls, elapsed) = scenario(["guard-A": R(delay: 0.05, status: 200, text: "(тишина)"),
                                                   "guard-B": R(delay: 0.1, status: 200, text: "(тишина)")],
                                                  local: .success("ls -la"), samples: shortAndSilence, mode: .code,
                                                  appendSpace: true, onLocal: { Settings.shared.mode = .normal })
        check("local fallback keeps the start mode when the mode changes meanwhile",
              o.delivered == "ls -la" && localCalls == 1)

        (o, sent, localCalls, elapsed) = scenario(["guard-A": R(delay: 0.05, status: 200, text: "Да, договорились."),
                                                   "guard-B": R(delay: 0.3, status: 200, text: "Да, договорились.")],
                                                  local: nil, samples: shortAndSilence)
        check("short phrase + long silence pasted as is, no local run",
              o.delivered == "Да, договорились." && localCalls == 0)

        (o, sent, localCalls, elapsed) = scenario(["guard-A": R(delay: 0.05, status: 200, text: full),
                                                   "guard-B": R(delay: 0.3, status: 200, text: full)],
                                                  local: .success(text(10)), samples: incident)
        check("normal long dictation pasted at once, no local run", o.delivered == full && localCalls == 0)

        let quietFan = speech(Array(repeating: (4.0, 3.85), count: 10), peak: 0.08, totalSeconds: 78.5,
                              noiseDB: -40, pulse: 0.25, pulseHz: 0.3)
        let answer = text(430)
        (o, sent, localCalls, elapsed) = scenario(["guard-A": R(delay: 0.05, status: 200, text: answer),
                                                   "guard-B": R(delay: 0.3, status: 200, text: answer)],
                                                  local: nil, samples: quietFan)
        check("quiet mic over a fan, 40 s of speech: full answer pasted, no error", o.delivered == answer)

        let codeTake = speech(Array(repeating: (4.0, 1.0), count: 6), totalSeconds: 32)
        (o, sent, localCalls, elapsed) = scenario(["guard-A": R(delay: 0.05, status: 200, text: script),
                                                   "guard-B": R(delay: 0.3, status: 200, text: script)],
                                                  local: nil, samples: codeTake, mode: .code)
        check("code mode, 24 s of dictated commands: pasted, not held as incomplete", o.delivered == script)

        // --- Pilot path: iMac enabled but failing, same audio to the Gemini fallback ----------
        if let fixture = try? FailingDictationServer(), let url = fixture.start() {
            defer { fixture.stop() }
            let failing = DictationServer(url: url, token: "selftest", deadlineSeconds: 2, cleanup: true)
            (o, sent, localCalls, elapsed) = scenario(bothCut, local: .success(full), samples: incident, server: failing)
            check("iMac /v1/dictate 503 → Gemini fallback: cut answer replaced by local",
                  o.serverTried && o.serverFailed && fixture.posts == 1 && o.delivered == full && localCalls == 1)
            (o, sent, localCalls, elapsed) = scenario(bothCut, local: nil, samples: incident, server: failing)
            check("iMac 503 → Gemini cut, no local: not pasted, recording kept for retry",
                  o.serverFailed && o.failedKept && o.lastText == cut && sent == 2)
            (o, sent, localCalls, elapsed) = scenario(["guard-A": R(delay: 0.05, status: 200, text: answer),
                                                       "guard-B": R(delay: 0.3, status: 200, text: answer)],
                                                      local: nil, samples: quietFan, server: failing)
            check("iMac 503 → Gemini, quiet mic over a fan: full answer pasted", o.serverFailed && o.delivered == answer)
        } else {
            check("iMac failure fixture", false)
        }
        if let closed = URL(string: "http://127.0.0.1:9") {
            let down = DictationServer(url: closed, token: "selftest", deadlineSeconds: 2, cleanup: true)
            (o, sent, localCalls, elapsed) = scenario(bothCut, local: .success(full), samples: incident, server: down)
            check("iMac unreachable (health fails) → Gemini fallback guarded, local transcript pasted",
                  o.serverTried && o.serverFailed && o.delivered == full && localCalls == 1)
        }
        return checks
    }
}

/// iMac stand-in for the failover path: /v1/health answers, /v1/dictate returns 503 after
/// reading the whole upload. 127.0.0.1 only, OS-selected port.
final class FailingDictationServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "guard-test-http")
    private let lock = NSLock()
    private var postCount = 0
    var posts: Int { lock.lock(); defer { lock.unlock() }; return postCount }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() -> URL? {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self = self else { connection.cancel(); return }
            connection.start(queue: self.queue)
            self.receive(connection, buffer: Data())
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 2) == .success, let port = listener.port else { stop(); return nil }
        return URL(string: "http://127.0.0.1:\(port.rawValue)")
    }

    func stop() { listener.cancel() }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] bytes, _, atEnd, error in
            guard let self = self, error == nil else { connection.cancel(); return }
            var buffer = buffer
            if let bytes = bytes { buffer.append(bytes) }
            if let boundary = buffer.range(of: Data("\r\n\r\n".utf8)),
               let head = String(data: buffer[..<boundary.lowerBound], encoding: .utf8) {
                let lines = head.components(separatedBy: "\r\n")
                let length = lines.first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                if buffer.count - boundary.upperBound >= length {
                    if lines.first?.hasPrefix("GET /v1/health") == true {
                        self.send(connection, status: "200 OK", json: #"{"ok":true,"engine":"fake-v1","version":1}"#)
                    } else {
                        self.lock.lock(); self.postCount += 1; self.lock.unlock()
                        self.send(connection, status: "503 Service Unavailable", json: #"{"error":"busy"}"#)
                    }
                    return
                }
            }
            guard !atEnd, buffer.count <= 32 << 20 else { connection.cancel(); return }
            self.receive(connection, buffer: buffer)
        }
    }

    private func send(_ connection: NWConnection, status: String, json: String) {
        let http = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\n"
            + "Connection: close\r\n\r\n\(json)"
        connection.send(content: Data(http.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
