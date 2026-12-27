import AVFoundation
import Speech

/// One channel's recognition on Apple's newer engine (`SpeechAnalyzer` with `DictationTranscriber`, macOS 26).
///
/// The older `SFSpeechRecognizer` does not cope with several channels at once: with four people speaking it wrote down
/// fragments of each (60–80 % of the words wrong), where one channel alone was at about 7 %. This engine gave the same 7 %
/// with ten channels at once. It runs on the Mac only, and finishes a sentence when asked to instead of being cancelled, so
/// nothing that has been heard is thrown away at a pause.
@available(macOS 26.0, *)
final class AnalyzerStream: @unchecked Sendable {       // every mutable property is read and written under `lock`
    /// All callbacks arrive on the main queue.
    var onPartial: ((String, UUID) -> Void)?
    var onCommit: ((String, UUID) -> Void)?
    /// Text while recognition does not work, nil once it works again.
    var onStatus: ((String?) -> Void)?
    /// The engine has no model for this language: use the older recogniser.
    var onUnsupported: (() -> Void)?

    private let locale: Locale
    private let silence: TimeInterval
    private let lock = NSLock()
    private var running = false
    private var session = 0                                  // one per analyzer; a late callback of an old one is ignored
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var results: Task<Void, Never>?
    private var converter: AVAudioConverter?
    private var target: AVAudioFormat?
    private var timer: DispatchSourceTimer?

    private var pending: [Float] = []                        // audio not yet handed to the analyzer
    private var pendingFormat: AVAudioFormat?
    private var finals: [String] = []                        // finished pieces of the message being spoken
    private var volatile = ""                                // the part still being worked out
    private var utterance = UUID()
    private var lastAudio = Date.distantPast
    private var lastChange = Date.distantPast
    private var unfinished = false                           // audio handed over since the last request to finish
    private var finishing = false
    private var failures = 0

    init(locale: Locale, silence: TimeInterval) {
        self.locale = locale
        self.silence = max(0.4, silence)
    }

    func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        lock.unlock()
        open()
    }

    func stop() {
        lock.lock()
        running = false
        session += 1
        timer?.cancel(); timer = nil
        let text = (finals + [volatile]).filter { !$0.isEmpty }.joined(separator: " "), utt = utterance
        finals = []; volatile = ""; pending = []
        let old = analyzer, task = results
        analyzer = nil; results = nil
        input?.finish(); input = nil
        lock.unlock()
        task?.cancel()
        if let old { Task { await old.cancelAndFinishNow() } }
        if !text.isEmpty { DispatchQueue.main.async { self.onCommit?(text, utt) } }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard running else { return }
        if pendingFormat?.sampleRate != buffer.format.sampleRate { pending = []; pendingFormat = buffer.format; converter = nil }
        pending.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
        lastAudio = Date()
        let rate = buffer.format.sampleRate
        if input != nil {
            if Double(pending.count) >= rate * 0.1 { handOverLocked() }           // it wants a tenth of a second at least
        } else if Double(pending.count) > rate * 5 {
            pending.removeFirst(pending.count - Int(rate * 5))                    // still opening: keep the latest five seconds
        }
    }

    // MARK: Opening

    private func open() {
        lock.lock()
        guard running else { lock.unlock(); return }
        session += 1
        let mine = session
        lock.unlock()

        Task { [weak self, locale] in
            do {
                guard let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale),
                      supported.language.languageCode == locale.language.languageCode, supported.region == locale.region else {
                    DispatchQueue.main.async { self?.onUnsupported?() }
                    return
                }
                let transcriber = DictationTranscriber(locale: supported, contentHints: [], transcriptionOptions: [.punctuation],
                                                       reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [])
                // The request can be there just to reserve a language already on the Mac; only a missing model is news.
                let present = await DictationTranscriber.installedLocales.contains {
                    $0.language.languageCode == supported.language.languageCode && $0.region == supported.region
                }
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    if !present {
                        let language = Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
                        self?.say("Downloading the speech model for \(language)…", session: mine)
                    }
                    try await request.downloadAndInstall()
                    if !present { self?.say(nil, session: mine) }
                }
                let analyzer = SpeechAnalyzer(modules: [transcriber])
                guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                    throw HALReader.Failure(message: "No audio format for this language.")
                }
                let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
                let reading = Task { [weak self] in
                    do {
                        for try await r in transcriber.results { self?.take(String(r.text.characters), isFinal: r.isFinal, session: mine) }
                    } catch {
                        self?.failed(error, session: mine)
                    }
                }
                try await analyzer.start(inputSequence: stream)
                if self?.adopt(analyzer, continuation, format, reading, session: mine) != true {
                    reading.cancel()
                    continuation.finish()
                    await analyzer.cancelAndFinishNow()
                }
            } catch {
                self?.failed(error, session: mine)
            }
        }
    }

    private func adopt(_ a: SpeechAnalyzer, _ c: AsyncStream<AnalyzerInput>.Continuation, _ f: AVAudioFormat, _ t: Task<Void, Never>, session mine: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard running, mine == session else { return false }
        analyzer = a; input = c; target = f; results = t; converter = nil
        finishing = false; unfinished = false
        if !pending.isEmpty { handOverLocked() }
        if failures > 0 { DispatchQueue.main.async { self.onStatus?(nil) } }
        return true
    }

    private func failed(_ error: Error, session mine: Int) {
        lock.lock()
        guard running, mine == session, !(error is CancellationError) else { lock.unlock(); return }
        session += 1
        failures += 1
        let delay = min(10.0, pow(2, Double(failures - 1)))
        let old = analyzer
        analyzer = nil; input?.finish(); input = nil; results = nil
        keepVolatileLocked()
        lock.unlock()
        if let old { Task { await old.cancelAndFinishNow() } }
        DispatchQueue.main.async { self.onStatus?("Recogniser trouble: \(error.localizedDescription)") }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in self?.open() }
    }

    private func say(_ text: String?, session mine: Int) {
        lock.lock(); let current = running && mine == session; lock.unlock()
        if current { DispatchQueue.main.async { self.onStatus?(text) } }
    }

    // MARK: Audio and results

    /// Converts what has been collected into the analyzer's format and hands it over. Call with the lock held.
    private func handOverLocked() {
        guard let input, let target, let format = pendingFormat, !pending.isEmpty,
              let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pending.count)),
              let dst = chunk.floatChannelData?[0] else { return }
        chunk.frameLength = AVAudioFrameCount(pending.count)
        pending.withUnsafeBufferPointer { dst.update(from: $0.baseAddress!, count: $0.count) }
        pending.removeAll(keepingCapacity: true)
        if converter == nil { converter = AVAudioConverter(from: format, to: target) }
        guard let converter,
              let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(chunk.frameLength) * target.sampleRate / format.sampleRate) + 64) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return chunk
        }
        guard out.frameLength > 0 else { return }
        input.yield(AnalyzerInput(buffer: out))
        unfinished = true
    }

    private func take(_ raw: String, isFinal: Bool, session mine: Int) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        guard running, mine == session else { lock.unlock(); return }
        if isFinal {
            if !text.isEmpty { finals.append(text) }
            volatile = ""
        } else {
            volatile = text
        }
        lastChange = Date()
        let recovered = failures > 0 && !text.isEmpty
        if recovered { failures = 0 }
        let soFar = (finals + [volatile]).filter { !$0.isEmpty }.joined(separator: " ")
        let utt = utterance
        // Someone who never pauses still gets their words written down in readable pieces.
        let long = isFinal && finals.joined(separator: " ").count > 240
        lock.unlock()
        if recovered { DispatchQueue.main.async { self.onStatus?(nil) } }
        if !soFar.isEmpty { DispatchQueue.main.async { self.onPartial?(soFar, utt) } }
        if long { commit(session: mine) }
    }

    /// Ten times a second: hand over the tail of a sentence, and finish it once the speaker has paused.
    private func tick() {
        lock.lock()
        guard running, input != nil, let analyzer else { lock.unlock(); return }
        let now = Date()
        if !pending.isEmpty && now.timeIntervalSince(lastAudio) > 0.15 { handOverLocked() }
        // With noise between speech ignored, a pause shows as no audio arriving (after the gate's own 0.7 s tail). With the
        // gate off audio never stops, so there it is the words that stop changing.
        let paused = unfinished && now.timeIntervalSince(lastAudio) > max(0.3, silence - 0.7)
        let settled = !(finals.isEmpty && volatile.isEmpty) && now.timeIntervalSince(lastChange) > silence
        let due = !finishing && (paused || settled)
        if due { finishing = true; unfinished = false }
        let mine = session
        lock.unlock()
        guard due else { return }
        Task { [weak self] in
            do {
                try await analyzer.finalize(through: nil)
                try await Task.sleep(nanoseconds: 80_000_000)          // let the finished text arrive
                self?.settle(session: mine)
                self?.commit(session: mine)
            } catch {
                self?.failed(error, session: mine)
            }
            self?.doneFinishing(session: mine)
        }
    }

    private func doneFinishing(session mine: Int) {
        lock.lock(); defer { lock.unlock() }
        if mine == session { finishing = false }
    }

    /// Asked to finish, no new audio since, and still unfinished seconds later: it never will be. (The wait matters: a
    /// finished text that is merely a little late must not be written down twice.)
    private func settle(session mine: Int) {
        lock.lock(); defer { lock.unlock() }
        if mine == session && !unfinished && Date().timeIntervalSince(lastChange) > silence + 2 { keepVolatileLocked() }
    }

    private func keepVolatileLocked() {
        if !volatile.isEmpty { finals.append(volatile); volatile = "" }
    }

    private func commit(session mine: Int) {
        lock.lock()
        guard running, mine == session, !finals.isEmpty else { lock.unlock(); return }
        let text = finals.joined(separator: " "), utt = utterance, next = volatile
        finals = []
        utterance = UUID()
        let nextID = utterance
        lock.unlock()
        DispatchQueue.main.async {
            self.onCommit?(text, utt)
            if !next.isEmpty { self.onPartial?(next, nextID) }
        }
    }
}
