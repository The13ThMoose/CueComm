import AVFoundation
import CoreAudio
import Foundation
import Speech

/// `--mocktest <folder>`: two simulated soundcards feed the app's real listening logic (CaptureManager → DeviceCapture →
/// HALReader.render → InputConditioner → SpeechPipe → on-device recognition) through what a show can throw at it.
/// No hardware is opened and no audio setting is touched. The newer engine needs no permission; `--classic` runs the same
/// scenario on the older recogniser (which asks for Speech Recognition, and fails with several channels at once).
/// The folder holds six or more `name.wav` clips, each with a `name.txt` saying what is spoken (Norwegian).
enum MockTest {
    static var requested: Bool { CommandLine.arguments.contains("--mocktest") }
    private static func out(_ s: String) { print(s); fflush(stdout) }

    private static var checks = 0
    private static var failures: [String] = []
    private static func check(_ ok: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
        checks += 1
        let d = detail()
        out("  \(ok ? "PASS" : "FAIL")  \(what)\(d.isEmpty ? "" : "  [\(d)]")")
        if !ok { failures.append(what) }
    }

    static func run(done: @escaping () -> Void) {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--mocktest"), i + 1 < a.count else { out("usage: --mocktest <folder of clips>"); done(); return }
        let clips = SpeechTest.loadClips(URL(fileURLWithPath: a[i + 1]))
        guard clips.count >= 6 else { out("Six clips are needed, \(a[i + 1]) has \(clips.count)"); done(); return }
        SpeechPipe.classicOnly = a.contains("--classic")
        DispatchQueue.global(qos: .userInitiated).async {
            out("CueComm mock test · \(SpeechPipe.classicOnly ? "older recogniser" : "recogniser as the app chooses it")")
            let allowed = !SpeechPipe.classicOnly || SpeechTest.authorise()
            // Ask for the microphone now too if a hardware test follows, so both questions come at the start.
            if HALTest.requested && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                let sem = DispatchSemaphore(value: 0)
                AVCaptureDevice.requestAccess(for: .audio) { _ in sem.signal() }
                _ = sem.wait(timeout: .now() + 900)
            }
            DispatchQueue.main.async {
                guard allowed else { out("Speech recognition not authorised. MOCKTEST NOT RUN"); done(); return }
                Task { @MainActor in
                    await Scenario(clips: clips).run()
                    out("\nMOCKTEST \(failures.isEmpty ? "PASSED" : "FAILED"): \(checks - failures.count) of \(checks) checks")
                    for f in failures { out("   failed: \(f)") }
                    done()
                }
            }
        }
    }

    // MARK: A simulated soundcard

    private final class MockCard {
        private struct Source { var signal: [Float]; var start: Int; var loop: Bool; var noise: Float }

        let uid: String
        let name: String
        private(set) var id: AudioDeviceID
        let streams: [Int]
        let format: HALReader.SampleFormat
        let block: Int
        let duplex: Bool
        private(set) var rate: Double
        /// Callbacks after which the output buffers were not silent (a duplex card sends them to the network).
        private(set) var noisyOutputs = 0

        private let lock = NSLock()
        private var sources: [Int: Source] = [:]
        private weak var capture: DeviceCapture?
        private var frame = 0
        private var origin = (at: Date(), frame: 0)
        private var frozen = false
        private var jumping = false
        private var slip = 0
        private var blocks = 0
        private var timer: DispatchSourceTimer?
        private let queue: DispatchQueue
        private let input: UnsafeMutableAudioBufferListPointer
        private var memory: [UnsafeMutableRawPointer] = []
        private let output: UnsafeMutableAudioBufferListPointer
        private let white: [Float]

        init(id: AudioDeviceID, uid: String, name: String, streams: [Int], format: HALReader.SampleFormat, rate: Double, block: Int, duplex: Bool) {
            self.id = id; self.uid = uid; self.name = name; self.streams = streams; self.format = format
            self.rate = rate; self.block = block; self.duplex = duplex
            queue = DispatchQueue(label: "mock.\(uid)", qos: .userInteractive)
            let width = format == .int16 ? 2 : 4
            input = AudioBufferList.allocate(maximumBuffers: streams.count)
            for (i, n) in streams.enumerated() {
                let size = block * n * width
                let p = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
                input[i] = AudioBuffer(mNumberChannels: UInt32(n), mDataByteSize: UInt32(size), mData: p)
                memory.append(p)
            }
            let outSize = block * streams.reduce(0, +) * 4
            let o = UnsafeMutableRawPointer.allocate(byteCount: outSize, alignment: 16)
            output = AudioBufferList.allocate(maximumBuffers: 1)
            output[0] = AudioBuffer(mNumberChannels: UInt32(streams.reduce(0, +)), mDataByteSize: UInt32(outSize), mData: o)
            memory.append(o)
            var rng = SpeechTest.SplitMix(seed: UInt64(id))
            white = (0..<65_536).map { _ in (rng.unit() * 2 - 1) * 1.732 }      // RMS 1
        }

        var info: AudioInputDevice {
            let n = streams.reduce(0, +)
            return AudioInputDevice(id: id, uid: uid, name: name, inputChannels: n, channelNames: (1...n).map { "Input \($0)" })
        }

        private var layout: HALReader.Layout { HALReader.Layout(streams: streams.map { HALReader.Stream(channels: $0, format: format) }) }

        func attach(_ c: DeviceCapture) {
            lock.lock(); defer { lock.unlock() }
            capture = c
            c.reader.setLayoutForTesting(layout, rate: rate)
        }

        func start() {
            lock.lock(); origin = (Date(), frame); lock.unlock()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: 0.005, leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in self?.pump() }
            t.resume()
            timer = t
        }

        func stop() { timer?.cancel(); timer = nil }

        /// `signal` is 48 kHz mono and begins `after` seconds from now on `channel` (0-based). `noise` is the RMS of that input's hiss.
        @discardableResult
        func play(_ signal: [Float], on channel: Int, after: Double, noise: Float = 0, loop: Bool = false) -> Double {
            lock.lock(); defer { lock.unlock() }
            let n = Int(Double(signal.count) * rate / 48_000)
            let resampled: [Float] = (0..<n).map { i in
                let p = Double(i) * 48_000 / rate, j = min(Int(p), signal.count - 1), f = Float(p - Double(Int(p)))
                return signal[j] + (signal[min(j + 1, signal.count - 1)] - signal[j]) * f
            }
            sources[channel] = Source(signal: resampled, start: frame + Int(after * rate), loop: loop, noise: noise)
            return after + Double(signal.count) / 48_000
        }

        func setFrozen(_ on: Bool) { lock.lock(); frozen = on; lock.unlock() }
        func setJumping(_ on: Bool) { lock.lock(); jumping = on; lock.unlock() }

        /// The card's clock changes rate: what HALReader's restart does on a real device is to read the layout and rate again.
        func setRate(_ r: Double) {
            lock.lock(); defer { lock.unlock() }
            rate = r
            sources = [:]
            origin = (Date(), frame)
            capture?.reader.setLayoutForTesting(layout, rate: r)
        }

        /// Unplugged and back again: the same card under a new CoreAudio number, as macOS does it.
        func replug(as newID: AudioDeviceID) { lock.lock(); id = newID; capture = nil; lock.unlock() }

        private func pump() {
            lock.lock(); defer { lock.unlock() }
            let due = origin.frame + Int(Date().timeIntervalSince(origin.at) * rate)
            var n = 0
            while frame + block <= due && n < 32 {
                if !frozen { renderLocked() }
                frame += block
                n += 1
            }
        }

        private func renderLocked() {
            guard let capture else { return }
            var base = 0
            for (b, channels) in streams.enumerated() {
                memset(memory[b], 0, Int(input[b].mDataByteSize))
                for o in 0..<channels {
                    guard let s = sources[base + o] else { continue }
                    let count = s.signal.count
                    for f in 0..<block {
                        let k = frame + f - s.start
                        var v: Float = 0
                        if k >= 0 && count > 0 { v = s.loop ? s.signal[k % count] : (k < count ? s.signal[k] : 0) }
                        if s.noise > 0 { v += white[(frame + f + (base + o) * 977) & 0xFFFF] * s.noise }
                        v = max(-1, min(1, v))
                        let i = f * channels + o
                        switch format {
                        case .float32: memory[b].assumingMemoryBound(to: Float.self)[i] = v
                        case .int32: memory[b].assumingMemoryBound(to: Int32.self)[i] = Int32(Double(v) * 2_147_483_520)
                        case .int16: memory[b].assumingMemoryBound(to: Int16.self)[i] = Int16(v * 32_767)
                        }
                    }
                }
                base += channels
            }
            blocks += 1
            if jumping && blocks % 25 == 0 { slip += 480 }                          // the sample clock skips: lost audio
            if duplex { memset(output[0].mData!, 0x3F, Int(output[0].mDataByteSize)) }
            capture.reader.render(input: input.unsafePointer, output: duplex ? output.unsafeMutablePointer : nil,
                                  sampleTime: Float64(frame + slip), timeValid: true)
            if duplex {
                let p = output[0].mData!.assumingMemoryBound(to: UInt32.self)
                for i in 0..<Int(output[0].mDataByteSize) / 4 where p[i] != 0 { noisyOutputs += 1; break }
            }
        }
    }

    // MARK: The scenario

    private struct WeakCapture { weak var value: DeviceCapture? }

    @MainActor
    private final class Scenario {
        let clips: [SpeechTest.Clip]
        let dante = MockCard(id: 90_001, uid: "mock.dvs", name: "Mock Dante Virtual Soundcard", streams: [64], format: .float32,
                             rate: 48_000, block: 512, duplex: true)
        let rme = MockCard(id: 90_002, uid: "mock.rme", name: "Mock RME MADIface", streams: [16, 16], format: .int32,
                           rate: 96_000, block: 1024, duplex: false)
        let manager = CaptureManager()
        var made: [WeakCapture] = []
        var status: [UUID: String] = [:]
        var statusLog: [UUID: [String]] = [:]
        var commits: [UUID: [String]] = [:]
        var levels: [UUID: Float] = [:]
        var loudest: [UUID: Float] = [:]
        var bothCardsMetered = false
        var channels: [Channel] = []
        var names: [UUID: String] = [:]
        let began = Date()

        init(clips: [SpeechTest.Clip]) { self.clips = clips }

        private func channel(_ name: String, _ uid: String, _ input: Int, locale: String = "nb-NO", gain: Double = 0) -> Channel {
            var c = Channel()
            c.name = name; c.deviceUID = uid; c.inputChannel = input; c.localeID = locale; c.inputGainDB = gain
            names[c.id] = name
            return c
        }

        private var clock: String { String(format: "%5.1fs", Date().timeIntervalSince(began)) }

        private func sync(_ listening: Bool = true, cards: [MockCard]? = nil) {
            manager.sync(listening: listening, channels: channels, devices: (cards ?? [dante, rme]).map(\.info), silence: 1.2)
        }

        private func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        /// Waits until the condition holds, at most `timeout` seconds. Returns how long it took, nil if it never did.
        private func wait(_ timeout: Double, until condition: () -> Bool) async -> Double? {
            let t = Date()
            while Date().timeIntervalSince(t) < timeout {
                if condition() { return Date().timeIntervalSince(t) }
                await sleep(0.2)
            }
            return condition() ? timeout : nil
        }

        private func has(_ c: Channel, _ text: String) -> Bool { status[c.id]?.contains(text) == true }

        /// Clips in a row at `level` dBFS with 2.5 s between them, as 48 kHz mono, and the text they say.
        private func speech(_ indices: [Int], level: Float) -> (signal: [Float], text: String) {
            var s: [Float] = []
            for (n, i) in indices.enumerated() {
                if n > 0 { s += [Float](repeating: 0, count: 120_000) }
                let g = powf(10, level / 20) / SpeechTest.activeRMS(clips[i].samples)
                s += clips[i].samples.map { $0 * g }
            }
            return (s, indices.map { clips[$0].text }.joined(separator: " "))
        }

        private func db(_ v: Float) -> Float { powf(10, v / 20) }
        private func tone(_ peakDB: Float) -> [Float] { (0..<48_000).map { sinf(Float($0) * 2 * .pi * 440 / 48_000) * powf(10, peakDB / 20) } }

        private func heard(_ c: Channel, from mark: Int = 0) -> String { (commits[c.id] ?? []).dropFirst(mark).joined(separator: " ") }
        private func mark(_ c: Channel) -> Int { commits[c.id]?.count ?? 0 }

        /// Plays one clip into an input and checks that the channel writes it down.
        private func expect(_ c: Channel, on card: MockCard, clip: Int, level: Float, _ what: String, decoy: (input: Int, clip: Int)? = nil) async {
            let m = mark(c)
            let s = speech([clip], level: level)
            var length = card.play(s.signal, on: c.inputChannel, after: 1.0, noise: db(-75))
            if let decoy { length = max(length, card.play(speech([decoy.clip], level: level).signal, on: decoy.input, after: 1.0, noise: db(-75))) }
            _ = await wait(length + 12) { SpeechTest.wer(reference: s.text, hypothesis: self.heard(c, from: m)) <= 0.35 }
            await sleep(0.5)
            let text = heard(c, from: m)
            let e = SpeechTest.wer(reference: s.text, hypothesis: text)
            check(e <= 0.35, what, String(format: "WER %.0f%%, heard “%@”", e * 100, text))
        }

        func run() async {
            manager.opensHardware = false
            manager.makeCapture = { [unowned self] id in
                let c = DeviceCapture(deviceID: id)
                (id == self.rme.id ? self.rme : self.dante).attach(c)
                self.made.append(WeakCapture(value: c))
                return c
            }
            manager.onStatus = { [unowned self] id, s in
                self.status[id] = s
                self.statusLog[id, default: []].append(s)
                out("      \(self.clock)  \(self.names[id] ?? "?"): \(s)")
            }
            manager.onCommit = { [unowned self] id, text, _ in
                self.commits[id, default: []].append(text)
                out("      \(self.clock)  \(self.names[id] ?? "?") wrote: \(text)")
            }
            manager.onLevels = { [unowned self] v in
                self.levels = v
                for (k, x) in v { self.loudest[k] = max(self.loudest[k] ?? 0, x) }
                if self.channels.count > 3, v[self.channels[0].id] != nil, v[self.channels[3].id] != nil { self.bothCardsMetered = true }
            }

            var a = channel("A Dante in 1", "mock.dvs", 0)
            let b = channel("B Dante in 40", "mock.dvs", 39)
            let c = channel("C Dante in 64", "mock.dvs", 63)
            let d = channel("D RME in 32", "mock.rme", 31, gain: 19)              // a quiet send with manual gain set
            let silent = channel("E empty Dante in 2", "mock.dvs", 1)
            let quiet = channel("F weak Dante in 5", "mock.dvs", 4)
            let loud = channel("G clipping Dante in 6", "mock.dvs", 5)
            let beyond = channel("H input 71 of 64", "mock.dvs", 70)
            let missing = channel("I card not there", "mock.gone", 0)
            let language = channel("J unknown language", "mock.dvs", 6, locale: "xx-XX")
            channels = [a, b, c, d, silent, quiet, loud, beyond, missing, language]

            dante.start(); rme.start()
            sync()

            out("\n1. Four people speak at the same time on two soundcards, next to six faulty patches")
            let sa = speech([0, 1, 2], level: -20), sb = speech([3, 4, 5], level: -30), sc = speech([1, 3, 5], level: -46), sd = speech([4, 2, 0], level: -42)
            dante.play(tone(-60), on: quiet.inputChannel, after: 0, loop: true)
            dante.play(tone(0), on: loud.inputChannel, after: 0, loop: true)
            let endA = dante.play(sa.signal, on: a.inputChannel, after: 1.0)                       // digital silence between sentences
            let endB = dante.play(sb.signal, on: b.inputChannel, after: 1.7, noise: db(-62))       // a live microphone in a room
            let endC = dante.play(sc.signal, on: c.inputChannel, after: 2.4, noise: db(-75))
            let endD = rme.play(sd.signal, on: d.inputChannel, after: 3.1, noise: db(-70))
            let end = max(endA, endB, endC, endD)
            await sleep(end + 6)

            let said = [(a, sa.text), (b, sb.text), (c, sc.text), (d, sd.text)]
            for (ch, ref) in said {
                let text = heard(ch)
                let e = SpeechTest.wer(reference: ref, hypothesis: text)
                check(e <= 0.3, "\(ch.name) is written down", String(format: "WER %.0f%%, %d messages", e * 100, commits[ch.id]?.count ?? 0))
                let others = said.filter { $0.0.id != ch.id }.map { SpeechTest.wer(reference: $0.1, hypothesis: text) }
                check(e < (others.min() ?? 1), "\(ch.name) hears its own input and no other", String(format: "nearest other: WER %.0f%%", (others.min() ?? 1) * 100))
            }
            // The meter runs from -60 to 0 dBFS, so the weak send at -46 dBFS belongs around a quarter of the way up.
            for ch in [a, b, c, d] { check((loudest[ch.id] ?? 0) > 0.2, "\(ch.name) moves its meter", String(format: "%.2f", loudest[ch.id] ?? 0)) }
            check(bothCardsMetered, "meters of both soundcards are shown together")
            check((loudest[silent.id] ?? 0) < 0.05, "the empty input's meter stays down", String(format: "%.2f", loudest[silent.id] ?? 0))
            check(has(silent, "No signal"), "empty input says so", status[silent.id] ?? "-")
            check(has(quiet, "Very quiet"), "weak send says so", status[quiet.id] ?? "-")
            check(has(loud, "clips"), "clipping send says so", status[loud.id] ?? "-")
            check(has(beyond, "Input 71 is not on"), "an input the card does not have says so", status[beyond.id] ?? "-")
            check(status[missing.id] == "Input device not connected", "a card that is not there says so", status[missing.id] ?? "-")
            check(has(language, "does not support") || has(language, "not available"), "an unusable language stays on the status line", status[language.id] ?? "-")
            check(commits[silent.id] == nil && commits[quiet.id] == nil && commits[loud.id] == nil, "nothing is invented on empty, tone or clipping inputs",
                  [silent, quiet, loud].map { heard($0) }.joined(separator: " | "))

            out("\n2. A long pause")
            await sleep(12)
            check(has(b, "Listening"), "a live microphone in a pause is not reported as a fault", status[b.id] ?? "-")
            check(!(statusLog[b.id] ?? []).contains { $0.contains("Very quiet") || $0.contains("No signal") }, "…and never was", (statusLog[b.id] ?? []).joined(separator: " / "))
            check(has(a, "No signal"), "an input gone digitally silent is reported", status[a.id] ?? "-")

            out("\n3. A channel is moved from input 1 to input 17 while listening")
            a.inputChannel = 16
            channels[0] = a
            sync()
            check(has(a, "input 17"), "status names the new input", status[a.id] ?? "-")
            await expect(a, on: dante, clip: 5, level: -24, "the channel follows the new input, not the old", decoy: (input: 0, clip: 0))

            out("\n4. The Dante soundcard stops delivering, then starts again")
            dante.setFrozen(true)
            let stalled = await wait(14) { self.has(a, "not delivering") && self.has(c, "not delivering") }
            check(stalled != nil, "its channels say it is not delivering", stalled.map { String(format: "after %.0f s", $0) } ?? (status[a.id] ?? "-"))
            check(!has(d, "not delivering"), "the other card's channel is untouched", status[d.id] ?? "-")
            dante.setFrozen(false)
            let back = await wait(8) { !self.has(a, "not delivering") && !self.has(c, "not delivering") }
            check(back != nil, "the message clears when audio returns", status[a.id] ?? "-")
            await expect(b, on: dante, clip: 2, level: -28, "recognition carries on after the stop")

            out("\n5. The Dante soundcard drops audio")
            dante.setJumping(true)
            let dropped = await wait(16) { self.has(a, "dropouts") }
            check(dropped != nil, "dropouts are reported", dropped.map { String(format: "after %.0f s", $0) } ?? (status[a.id] ?? "-"))
            dante.setJumping(false)
            let clean = await wait(8) { !self.has(a, "dropouts") }
            check(clean != nil, "the message clears", status[a.id] ?? "-")

            out("\n6. The RME clock changes from 96 kHz to 48 kHz while listening")
            rme.setRate(48_000)
            await sleep(1)
            await expect(d, on: rme, clip: 3, level: -36, "recognition carries on at the new rate")

            out("\n7. The Dante soundcard disappears, then returns under a new number")
            sync(cards: [rme])
            check([a, b, c, silent].allSatisfy { status[$0.id] == "Input device not connected" }, "its channels say it is not connected", status[a.id] ?? "-")
            await expect(d, on: rme, clip: 1, level: -36, "the other card keeps working")
            dante.replug(as: 90_003)
            sync()
            check(has(b, "Listening"), "its channels resume", status[b.id] ?? "-")
            await expect(c, on: dante, clip: 0, level: -40, "and are written down again")

            out("\n8. One channel is muted, then listening is switched off")
            channels[1].enabled = false
            sync()
            await sleep(0.5)
            check(levels[b.id] == nil && levels[c.id] != nil, "the muted channel's meter goes, the others stay")
            sync(false)
            let marks = [a, b, c, d].map { mark($0) }
            dante.play(speech([4], level: -24).signal, on: c.inputChannel, after: 0.5)
            await sleep(6)
            check([a, b, c, d].map { mark($0) } == marks, "nothing is written after listening stops")
            check(levels.isEmpty, "meters are empty")
            let alive = made.filter { $0.value != nil }.count
            check(alive == 0, "every device capture is released", "\(alive) of \(made.count) still alive")

            out("\n9. Listening is switched on again")
            sync()
            check(has(c, "Listening") && has(d, "Listening"), "channels report listening", status[c.id] ?? "-")
            await expect(d, on: rme, clip: 5, level: -36, "RME input 32 is written down")
            await expect(c, on: dante, clip: 2, level: -40, "Dante input 64 is written down")
            sync(false)
            await sleep(0.5)
            check(dante.noisyOutputs == 0, "the duplex card's outputs were silent in every callback", "\(dante.noisyOutputs) were not")
            dante.stop(); rme.stop()
        }
    }
}
