import AVFoundation
import CoreAudio
import Speech

/// One speech-recognition stream for one channel. Audio goes in via `append`; finished
/// "chat messages" come out when the speaker pauses. On macOS 26 and later, languages the newer engine knows run on
/// `AnalyzerStream`; the rest of this class is the older recogniser, for everything else.
final class SpeechPipe {
    /// Tests only: use the older recogniser even where the newer engine would serve.
    static var classicOnly = false

    let channelID: UUID
    private let locale: Locale
    private var newer: AnyObject?                         // an AnalyzerStream, while one is in use
    private let recognizer: SFSpeechRecognizer?
    private let onDevice: Bool
    private let silence: TimeInterval
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private var running = false
    private var lastPartial = ""
    private var lastChange = Date()
    private var utterance = UUID()
    private var timer: DispatchSourceTimer?
    private var pending: [AVAudioPCMBuffer] = []          // audio that arrived between two recognition tasks
    private var pendingFrames = 0
    private var consecutiveErrors = 0
    private var lastErrorAt = Date.distantPast
    private var trouble: String?                          // what currently stops recognition, nil when it works
    private var taskStartedAt = Date.distantPast

    /// All callbacks arrive on the main queue.
    var onPartial: ((UUID, String, UUID) -> Void)?
    var onCommit: ((UUID, String, UUID) -> Void)?
    /// Text while recognition does not work, nil once it works again.
    var onStatus: ((UUID, String?) -> Void)?

    init(channelID: UUID, locale: Locale, onDeviceOnly: Bool, silence: TimeInterval) {
        self.channelID = channelID
        self.locale = locale
        self.recognizer = SFSpeechRecognizer(locale: locale)
        self.onDevice = onDeviceOnly
        self.silence = max(0.4, silence)
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !running else { return }
        running = true
        if #available(macOS 26.0, *), !SpeechPipe.classicOnly {
            let stream = AnalyzerStream(locale: locale, silence: silence)
            let id = channelID
            stream.onPartial = { [weak self] in self?.onPartial?(id, $0, $1) }
            stream.onCommit = { self.onCommit?(id, $0, $1) }        // holds the pipe: the last words arrive after stop()
            stream.onStatus = { [weak self] in self?.onStatus?(id, $0) }
            stream.onUnsupported = { [weak self] in self?.startClassic() }
            newer = stream
            stream.start()
            return
        }
        startClassicLocked()
    }

    /// The newer engine does not know this language.
    private func startClassic() {
        lock.lock()
        guard running, let stream = newer else { lock.unlock(); return }
        newer = nil
        startClassicLocked()
        lock.unlock()
        if #available(macOS 26.0, *) { (stream as? AnalyzerStream)?.stop() }
    }

    private func startClassicLocked() {
        beginTaskLocked()
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        t.schedule(deadline: .now() + 0.25, repeating: 0.25)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func stop() {
        lock.lock()
        running = false
        let stream = newer
        newer = nil
        timer?.cancel(); timer = nil
        let text = lastPartial, utt = utterance
        lastPartial = ""
        request?.endAudio(); task?.cancel()
        request = nil; task = nil; generation += 1
        pending.removeAll(); pendingFrames = 0
        lock.unlock()
        if #available(macOS 26.0, *) { (stream as? AnalyzerStream)?.stop() }
        if !text.isEmpty { DispatchQueue.main.async { self.onCommit?(self.channelID, text, utt) } }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        guard running else { lock.unlock(); return }
        if #available(macOS 26.0, *), let stream = newer as? AnalyzerStream {
            lock.unlock()
            stream.append(buffer)
            return
        }
        if let r = request { lock.unlock(); r.append(buffer); return }
        // Between two tasks (a restart after a pause or an error) the audio is kept and handed to the next one, so the
        // first words after a restart are not lost.
        pending.append(buffer)
        pendingFrames += Int(buffer.frameLength)
        let limit = Int(buffer.format.sampleRate * 3)
        while pendingFrames > limit, let first = pending.first { pendingFrames -= Int(first.frameLength); pending.removeFirst() }
        lock.unlock()
    }

    // MARK: internals

    private func beginTaskLocked() {
        guard running else { return }
        guard let recognizer else {
            setTroubleLocked("Speech recognition does not support this language on this Mac. Choose another in the channel's settings.")
            return
        }
        guard recognizer.isAvailable else {
            // Not for good: a server recogniser while offline, or a language still being fetched. Ask again shortly.
            setTroubleLocked("The speech recogniser for this language is not available right now. Trying again…")
            let g = generation
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in self?.cycle(ifGeneration: g) }
            return
        }
        generation += 1
        let gen = generation
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        req.taskHint = .dictation
        if onDevice && recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req
        taskStartedAt = Date()
        for b in pending { req.append(b) }
        pending.removeAll(); pendingFrames = 0
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            self?.handle(gen, result, error)
        }
    }

    private func handle(_ gen: Int, _ result: SFSpeechRecognitionResult?, _ error: Error?) {
        lock.lock()
        guard gen == generation, running else { lock.unlock(); return }
        var partial: (String, UUID)?
        var restartDelay: TimeInterval?
        if let result {
            let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty && text != lastPartial {
                lastPartial = text; lastChange = Date()
                partial = (text, utterance)
            }
            if !text.isEmpty { consecutiveErrors = 0; setTroubleLocked(nil) }
            if result.isFinal { restartDelay = 0.05 }
        }
        if let error {
            // Quick first retry, then back off if it keeps failing. "No speech detected" and our own cancels are normal.
            let ns = error as NSError
            let benign = ns.domain == "kAFAssistantErrorDomain" && [1110, 216, 301].contains(ns.code)
            consecutiveErrors = Date().timeIntervalSince(lastErrorAt) < 5 ? consecutiveErrors + 1 : 0
            lastErrorAt = Date()
            restartDelay = min(2.0, 0.2 * pow(2, Double(consecutiveErrors)))
            if !benign && consecutiveErrors >= 2 { setTroubleLocked("Recogniser trouble: \(error.localizedDescription)") }
        }
        if restartDelay != nil { request = nil }        // from here until the next task starts, append() keeps the audio
        lock.unlock()

        if let (t, u) = partial { DispatchQueue.main.async { self.onPartial?(self.channelID, t, u) } }
        if let d = restartDelay {
            let g = gen
            DispatchQueue.global().asyncAfter(deadline: .now() + d) { [weak self] in self?.cycle(ifGeneration: g) }
        }
    }

    private func tick() {
        lock.lock()
        let due = !lastPartial.isEmpty && Date().timeIntervalSince(lastChange) > silence
        let gen = generation
        // A request that has run this long without an error is working, even if nobody has spoken yet.
        if request != nil && Date().timeIntervalSince(taskStartedAt) > 8 && Date().timeIntervalSince(lastErrorAt) > 8 {
            setTroubleLocked(nil)
        }
        lock.unlock()
        if due { cycle(ifGeneration: gen) }
    }

    /// Finish the current utterance (emit it as a message) and open a fresh recognition request.
    private func cycle(ifGeneration gen: Int) {
        lock.lock()
        guard running, gen == generation else { lock.unlock(); return }
        let text = lastPartial, utt = utterance
        lastPartial = ""
        utterance = UUID()
        request?.endAudio(); task?.cancel()
        request = nil; task = nil
        beginTaskLocked()
        lock.unlock()
        if !text.isEmpty { DispatchQueue.main.async { self.onCommit?(self.channelID, text, utt) } }
    }

    private func setTroubleLocked(_ text: String?) {
        guard trouble != text else { return }
        trouble = text
        DispatchQueue.main.async { self.onStatus?(self.channelID, text) }
    }
}

/// Reads one hardware device through CoreAudio (`HALReader`, every input of it) and fans its channels out to speech pipes.
final class DeviceCapture {
    /// What a device reports about itself once a second, for the channels' status lines.
    struct Report {
        var health: [UUID: InputConditioner.Health] = [:]
        var dropouts = 0
        /// The device is open but has stopped calling us: its clock is not running.
        var stalled = false
        /// The device could not be opened or was lost; the text says what to do.
        var failure: String?
    }

    private struct Entry {
        var pipe: SpeechPipe
        var channel: Int
        var options: InputConditioner.Options
    }

    let deviceID: AudioDeviceID
    let reader: HALReader
    private let lock = NSLock()
    private var pipes: [UUID: Entry] = [:]
    private var conditioners: [UUID: (conditioner: InputConditioner, rate: Double)] = [:]
    private var lastHealth: [UUID: InputConditioner.Health] = [:]
    private var failure: String?
    private var opened = false
    private var running = false
    private var timer: DispatchSourceTimer?
    private var retry: DispatchWorkItem?
    private var lastLevelEmit = Date.distantPast
    private var levelSums: [UUID: (square: Float, count: Int)] = [:]      // confined to `queue`
    private var lastReportEmit = Date.distantPast
    private var monoFormat: AVAudioFormat?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: InputConditioner.rate, channels: 1, interleaved: false)!
    private let queue = DispatchQueue(label: "CueComm.DeviceCapture", qos: .userInitiated)

    var onLevels: (([UUID: Float]) -> Void)?
    var onReport: ((Report) -> Void)?

    init(deviceID: AudioDeviceID) {
        self.deviceID = deviceID
        reader = HALReader(deviceID: deviceID)
        reader.onReset = { [weak self] in self?.setFailure(nil) }
        reader.onFailure = { [weak self] message in
            self?.setFailure(message)
            self?.scheduleRetry()
        }
    }

    var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return pipes.isEmpty }

    func set(pipe: SpeechPipe, channel: Int, options: InputConditioner.Options) {
        lock.lock()
        pipes[pipe.channelID] = Entry(pipe: pipe, channel: channel, options: options)
        let wanted = Set(pipes.values.map(\.channel))
        lock.unlock()
        reader.subscribe(wanted)
    }

    func removePipe(_ id: UUID) -> SpeechPipe? {
        lock.lock()
        conditioners[id] = nil
        lastHealth[id] = nil
        let removed = pipes.removeValue(forKey: id)?.pipe
        let wanted = Set(pipes.values.map(\.channel))
        lock.unlock()
        reader.subscribe(wanted)
        return removed
    }

    private func setFailure(_ text: String?) {
        lock.lock(); failure = text; lock.unlock()
    }

    /// `io: false` runs only the processing side; the tests feed `reader.render` themselves.
    func start(io: Bool = true) {
        lock.lock()
        if running { lock.unlock(); return }
        running = true
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 0.02, repeating: 0.02, leeway: .milliseconds(5))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            self.timer = t
            if io { self.openDevice() }
            else { self.lock.lock(); self.opened = true; self.lock.unlock() }     // tests stand in for the device
        }
    }

    func stop() {
        lock.lock()
        running = false
        let all = pipes.values.map(\.pipe)
        pipes = [:]; conditioners = [:]; lastHealth = [:]
        retry?.cancel(); retry = nil
        lock.unlock()
        all.forEach { $0.stop() }
        queue.async {                       // holds the capture until the device is closed
            self.timer?.cancel()
            self.timer = nil
            self.reader.stop()
        }
    }

    private var permissionAsked = false

    /// Microphone permission first (without it CoreAudio delivers silence, or refuses to start, and nothing says why), then the
    /// device. Never blocks on the permission dialog: the status line says what is awaited and the retry picks up the answer.
    private func openDevice() {
        lock.lock(); let go = running; lock.unlock()
        guard go else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            if !permissionAsked {
                permissionAsked = true
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
            }
            fail("Waiting for you to answer the microphone permission question on screen.")
            return
        default:
            fail("Microphone access is off for CueComm. Switch it on in System Settings > Privacy & Security > Microphone, then restart CueComm.")
            return
        }
        do {
            try reader.start()
            setFailure(nil)
            lock.lock(); opened = true; lock.unlock()
        } catch {
            fail((error as? HALReader.Failure)?.message ?? error.localizedDescription)
        }
    }

    private func fail(_ text: String) {
        setFailure(text)
        scheduleRetry()
    }

    /// The soundcard may simply not be ready yet (Dante Virtual Soundcard not started, permission just granted).
    private func scheduleRetry() {
        lock.lock()
        guard running else { lock.unlock(); return }
        retry?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.openDevice() }
        retry = work
        lock.unlock()
        queue.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// Every 20 ms: take what the IOProc collected, condition it, hand it to the speech pipes.
    private func tick() {
        let data = reader.drain()
        lock.lock(); let snapshot = pipes; lock.unlock()
        let rate = reader.sampleRate
        if monoFormat?.sampleRate != rate { monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) }

        for (id, entry) in snapshot {
            guard let samples = data[entry.channel], !samples.isEmpty, let mono = monoFormat,
                  let raw = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(samples.count)),
                  let dst = raw.floatChannelData?[0] else { continue }
            raw.frameLength = AVAudioFrameCount(samples.count)
            var sum: Float = 0
            samples.withUnsafeBufferPointer { src in
                for i in 0..<samples.count { dst[i] = src[i]; sum += src[i] * src[i] }
            }
            let held0 = levelSums[id] ?? (0, 0)
            levelSums[id] = (held0.square + sum, held0.count + samples.count)

            // The conditioner is rebuilt if the interface changes its sample rate under us.
            lock.lock()
            var held = conditioners[id]
            if held == nil || held!.rate != rate, let c = InputConditioner(sampleRate: rate, options: entry.options) {
                held = (c, rate); conditioners[id] = held
            }
            lock.unlock()
            guard let cond = held?.conditioner else { continue }
            cond.update(entry.options)

            let conditioned = cond.process(raw)
            lock.lock(); lastHealth[id] = cond.health; lock.unlock()
            if !conditioned.isEmpty, let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(conditioned.count)),
               let o = out.floatChannelData?[0] {
                conditioned.withUnsafeBufferPointer { o.update(from: $0.baseAddress!, count: conditioned.count) }
                out.frameLength = AVAudioFrameCount(conditioned.count)
                entry.pipe.append(out)
            }
        }

        let now = Date()
        if now.timeIntervalSince(lastLevelEmit) > 0.1 {
            lastLevelEmit = now
            // Over the whole interval: with a large device buffer many ticks bring nothing, which is not silence.
            var levels: [UUID: Float] = [:]
            for id in snapshot.keys {
                let h = levelSums[id] ?? (0, 0)
                let rms = h.count > 0 ? (h.square / Float(h.count)).squareRoot() : 0
                levels[id] = max(0, min(1, (20 * log10(max(rms, 1e-7)) + 60) / 60))
            }
            levelSums = [:]
            DispatchQueue.main.async { [weak self] in self?.onLevels?(levels) }
        }
        if now.timeIntervalSince(lastReportEmit) > 1 {
            lastReportEmit = now
            let stats = reader.takeStats()
            lock.lock()
            let report = Report(health: lastHealth, dropouts: stats.dropouts + (stats.overruns > 0 ? 2 : 0),
                                stalled: opened && failure == nil && stats.silenceOfDevice > 2.5, failure: failure)
            lock.unlock()
            DispatchQueue.main.async { [weak self] in self?.onReport?(report) }
        }
    }
}

/// Reconciles the desired set of listening channels with running device captures and speech pipes.
final class CaptureManager {
    private var captures: [AudioDeviceID: DeviceCapture] = [:]
    private var pipes: [UUID: (pipe: SpeechPipe, signature: String, device: AudioDeviceID)] = [:]
    private var base: [UUID: String] = [:]                  // "Listening · device ch N"
    private var shown: [UUID: String] = [:]
    private var problem: [UUID: (kind: String, seen: Int)] = [:]
    private var deviceNames: [AudioDeviceID: String] = [:]
    private var levelsByDevice: [AudioDeviceID: [UUID: Float]] = [:]
    private var speechTrouble: [UUID: String] = [:]
    private var peaks: [UUID: [Float]] = [:]                // loudest sample of each of the last 60 seconds, per channel

    /// The tests put simulated soundcards in place of hardware: they make the captures and feed them themselves.
    var makeCapture: (AudioDeviceID) -> DeviceCapture = { DeviceCapture(deviceID: $0) }
    var opensHardware = true

    var onPartial: ((UUID, String, UUID) -> Void)?
    var onCommit: ((UUID, String, UUID) -> Void)?
    var onStatus: ((UUID, String) -> Void)?
    var onLevels: (([UUID: Float]) -> Void)?

    func sync(listening: Bool, channels: [Channel], devices: [AudioInputDevice], silence: TimeInterval) {
        let wanted = listening ? channels.filter { $0.enabled && !$0.isRemote } : []
        var wantedIDs = Set<UUID>()

        for ch in wanted {
            let device: AudioInputDevice?
            if let uid = ch.deviceUID {
                device = devices.first { $0.uid == uid }
            } else if let def = AudioDevices.defaultInputID() {
                device = devices.first { $0.id == def }
            } else { device = devices.first }
            guard let device else {
                removePipe(ch.id)
                publish(ch.id, "Input device not connected")
                continue
            }
            // An input number the device does not have is a setup mistake, not something to hide by listening to another
            // input: with "System default" it happens when the default switches to a microphone with one input.
            guard ch.inputChannel < device.inputChannels else {
                removePipe(ch.id)
                publish(ch.id, "Input \(ch.inputChannel + 1) is not on “\(device.name)” (it has \(device.inputChannels)). Choose the soundcard in the channel's settings.")
                continue
            }
            wantedIDs.insert(ch.id)
            let channel = ch.inputChannel
            let options = InputConditioner.Options(gainDB: Float(ch.inputGainDB), autoLevel: ch.autoLevel, gate: ch.speechGate)
            let signature = "\(device.id)|\(channel)|\(ch.localeID)|\(ch.onDeviceOnly)|\(silence)|\(options.gainDB)|\(options.autoLevel)|\(options.gate)"
            if let existing = pipes[ch.id], existing.signature == signature { continue }
            removePipe(ch.id)

            let pipe = SpeechPipe(channelID: ch.id, locale: Locale(identifier: ch.localeID), onDeviceOnly: ch.onDeviceOnly, silence: silence)
            pipe.onPartial = { [weak self] in self?.onPartial?($0, $1, $2) }
            pipe.onCommit = { [weak self] in self?.onCommit?($0, $1, $2) }
            pipe.onStatus = { [weak self, weak pipe] id, text in
                guard let self, let pipe, self.pipes[id]?.pipe === pipe else { return }    // a replaced pipe has no say
                self.speechTrouble[id] = text
                if let now = text ?? self.base[id] { self.publish(id, now) }
            }
            let capture = captures[device.id] ?? {
                let c = makeCapture(device.id)
                let id = device.id
                // Two soundcards at once each report their own channels; the store keeps one dictionary, so merge them here.
                c.onLevels = { [weak self, weak c] v in
                    guard let self, let c, self.captures[id] === c else { return }   // a last report from a stopped device
                    self.levelsByDevice[id] = v
                    self.onLevels?(self.levelsByDevice.values.reduce(into: [:]) { $0.merge($1) { a, _ in a } })
                }
                c.onReport = { [weak self, weak c] report in
                    guard let self, let c, self.captures[id] === c else { return }
                    self.evaluate(device: id, report: report)
                }
                captures[device.id] = c
                return c
            }()
            deviceNames[device.id] = device.name
            capture.set(pipe: pipe, channel: channel, options: options)
            pipes[ch.id] = (pipe, signature, device.id)
            pipe.start()
            capture.start(io: opensHardware)
            base[ch.id] = "Listening · \(device.name) input \(channel + 1)"
            problem[ch.id] = nil
            publish(ch.id, base[ch.id]!)
        }

        for id in pipes.keys where !wantedIDs.contains(id) { removePipe(id) }
        for (id, capture) in captures where capture.isEmpty {
            capture.stop()
            captures[id] = nil
            levelsByDevice[id] = nil
            onLevels?(levelsByDevice.values.reduce(into: [:]) { $0.merge($1) { a, _ in a } })   // no frozen meters
        }
        if !listening { levelsByDevice = [:]; onLevels?([:]) }
    }

    private func publish(_ id: UUID, _ text: String) {
        if shown[id] != text { shown[id] = text; onStatus?(id, text) }
    }

    /// Once a second, per channel: is the signal usable? A meter that moves does not say so, so say it in words, and only
    /// after the same finding has held for a few seconds, so the line does not flicker. A device that could not be opened
    /// is shown at once: nothing else about that channel is true.
    private func evaluate(device: AudioDeviceID, report: DeviceCapture.Report) {
        let name = deviceNames[device] ?? "the soundcard"
        for (id, entry) in pipes where entry.device == device {
            guard let normal = base[id] else { continue }
            if let failure = report.failure {
                problem[id] = nil
                publish(id, "“\(name)”: \(failure)")
                continue
            }
            // Why nothing is being written matters more than how the signal looks.
            if let trouble = speechTrouble[id], !report.stalled {
                problem[id] = nil
                publish(id, trouble)
                continue
            }
            var finding: (kind: String, text: String)?
            if report.stalled {
                finding = ("stalled", "“\(name)” is not delivering audio. For Dante Virtual Soundcard: open it, press Start, and check that it has a clock.")
            } else if report.dropouts >= 2 {
                finding = ("dropouts", "Audio dropouts from “\(name)”. Raise its buffer or latency (for Dante Virtual Soundcard: the latency in its window), and close heavy apps.")
            } else if let h = report.health[id] {
                var recent = (peaks[id] ?? []) + [h.peakDB]
                if recent.count > 60 { recent.removeFirst(recent.count - 60) }
                peaks[id] = recent
                // A pause between sentences is not a fault: silence is judged over some seconds, a weak send over a minute.
                let loudest = recent.max() ?? h.peakDB
                if (recent.suffix(6).max() ?? h.peakDB) < -85 {
                    finding = ("silent", "No signal on this input.")
                } else if recent.count >= 10 && loudest < -50 {
                    finding = ("quiet", "Very quiet signal (peak \(Int(loudest)) dBFS), raised \(Int(h.gainDB)) dB. A stronger send recognises better.")
                } else if h.peakDB > -0.5 {
                    finding = ("clips", "The signal clips. Lower the send level at the source.")
                }
            }
            if let finding {
                // Counted by kind: the figures in the text move from second to second.
                let seen = (problem[id]?.kind == finding.kind ? problem[id]!.seen : 0) + 1
                problem[id] = (finding.kind, seen)
                if seen >= 4 { publish(id, finding.text) }
            } else {
                problem[id] = nil
                publish(id, normal)
            }
        }
    }

    private func removePipe(_ id: UUID) {
        base[id] = nil; problem[id] = nil; speechTrouble[id] = nil; peaks[id] = nil
        guard let entry = pipes.removeValue(forKey: id) else { return }
        _ = captures[entry.device]?.removePipe(id)
        entry.pipe.stop()
    }
}

/// Meters every input of one soundcard so the user can see which physical input carries signal
/// while patching a channel. Used only while the channel editor is open.
final class InputMonitor: ObservableObject {
    @Published var levels: [Float] = []
    /// Loudest sample of each input over the last ~1.5 s, in dBFS. This is what tells you whether a send is usable.
    @Published var peaksDB: [Float] = []
    @Published var error: String?

    private var reader: HALReader?
    private var generation = 0
    private let queue = DispatchQueue(label: "CueComm.InputMonitor", qos: .userInitiated)
    // Confined to `queue`.
    private var timer: DispatchSourceTimer?
    private var smoothed: [Float] = []
    private var peakHold: [Float] = []
    private var peakAge: [Int] = []

    func start(deviceID: AudioDeviceID?) {
        stop()
        guard let deviceID else { return }
        generation += 1
        let gen = generation
        let reader = HALReader(deviceID: deviceID, meterAll: true)
        reader.onFailure = { [weak self] message in
            guard let self, self.generation == gen else { return }
            self.error = message
        }
        self.reader = reader
        queue.async { [weak self] in
            do {
                try reader.start()
            } catch {
                let message = (error as? HALReader.Failure)?.message ?? error.localizedDescription
                DispatchQueue.main.async { if let self, self.generation == gen { self.error = "Could not meter this input device. \(message)" } }
                return
            }
            DispatchQueue.main.async { if let self, self.generation == gen { self.error = nil } }
            guard let self else { return }
            self.smoothed = []; self.peakHold = []; self.peakAge = []
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 0.07, repeating: 0.07, leeway: .milliseconds(10))
            t.setEventHandler { [weak self] in self?.tick(reader, gen) }
            t.resume()
            self.timer = t
        }
    }

    func stop() {
        generation += 1
        let old = reader
        reader = nil
        queue.async { [weak self] in
            self?.timer?.cancel()
            self?.timer = nil
            old?.stop()
        }
        levels = []
        peaksDB = []
    }

    private func tick(_ reader: HALReader, _ gen: Int) {
        let m = reader.takeMeters()
        let n = m.rms.count
        guard n > 0 else { return }
        if smoothed.count != n {
            smoothed = Array(repeating: 0, count: n); peakHold = Array(repeating: 0, count: n); peakAge = Array(repeating: 0, count: n)
        }
        for c in 0..<n {
            let level = max(0, min(1, (20 * log10(max(m.rms[c], 1e-7)) + 60) / 60))
            smoothed[c] = max(level, smoothed[c] * 0.85)
            peakAge[c] += 1
            if m.peak[c] >= peakHold[c] || peakAge[c] > 22 { peakHold[c] = m.peak[c]; peakAge[c] = 0 }     // ~1.5 s at 70 ms
        }
        let lv = smoothed
        let pk = peakHold.map { 20 * log10(max($0, 1e-6)) }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == gen else { return }
            self.levels = lv
            self.peaksDB = pk
        }
    }

    deinit {
        let old = reader
        queue.async { [timer] in timer?.cancel(); old?.stop() }
    }
}
