import AVFoundation
import CoreAudio
import Foundation

/// `--haltest selftest` checks the CoreAudio reader against hand-made buffer lists (every stream layout and sample format a
/// soundcard can present). `--haltest device "<name>" [seconds]` opens a real device read-only and reports what it delivers.
enum HALTest {
    static var requested: Bool { CommandLine.arguments.contains("--haltest") }
    private static func out(_ s: String) { print(s); fflush(stdout) }

    private static var failures = 0
    private static var checks = 0
    private static func check(_ ok: Bool, _ what: String) {
        checks += 1
        if !ok { failures += 1; out("   FAIL: \(what)") }
    }

    static func run(done: @escaping () -> Void) {
        let a = CommandLine.arguments
        let mode = a.firstIndex(of: "--haltest").flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil } ?? "selftest"
        DispatchQueue.global(qos: .userInitiated).async {
            defer { DispatchQueue.main.async { done() } }
            switch mode {
            case "capture":
                let i = a.firstIndex(of: "capture")!
                let names = (i + 1 < a.count ? a[i + 1] : "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
                let seconds = i + 2 < a.count ? Double(a[i + 2]) ?? 5 : 5
                for name in names { captureRun(named: name, seconds: seconds); out("") }
            case "device", "devices":
                let i = a.firstIndex(of: mode)!
                let names = (i + 1 < a.count ? a[i + 1] : "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
                let seconds = i + 2 < a.count ? Double(a[i + 2]) ?? 3 : 3
                for name in names { device(named: name, seconds: seconds); out("") }
            case "lifecycle":
                lifecycle()
            default:
                selfTest()
            }
        }
    }

    // MARK: Hand-made buffer lists

    private final class Built {
        let list: UnsafeMutableAudioBufferListPointer
        var storage: [UnsafeMutableRawPointer] = []
        init(streams: [(channels: Int, bytes: Int)], frames: Int, fill: UInt8 = 0) {
            list = AudioBufferList.allocate(maximumBuffers: streams.count)
            for (i, s) in streams.enumerated() {
                let size = frames * s.channels * s.bytes
                let p = UnsafeMutableRawPointer.allocate(byteCount: max(size, 1), alignment: 16)
                memset(p, Int32(fill), size)
                list[i] = AudioBuffer(mNumberChannels: UInt32(s.channels), mDataByteSize: UInt32(size), mData: p)
                storage.append(p)
            }
        }
        deinit { storage.forEach { $0.deallocate() }; free(list.unsafeMutablePointer) }
    }

    private static func floatList(streams: [Int], frames: Int, value: (_ channel: Int, _ frame: Int) -> Float) -> Built {
        let b = Built(streams: streams.map { ($0, 4) }, frames: frames)
        var base = 0
        for (i, n) in streams.enumerated() {
            let p = b.list[i].mData!.assumingMemoryBound(to: Float.self)
            for f in 0..<frames { for o in 0..<n { p[f * n + o] = value(base + o, f) } }
            base += n
        }
        return b
    }

    private static func layout(_ streams: [Int]) -> HALReader.Layout {
        HALReader.Layout(streams: streams.map { HALReader.Stream(channels: $0, format: .float32) })
    }

    // MARK: Self test

    private static func selfTest() {
        out("CoreAudio reader self test (hand-made buffer lists, no device is opened)")

        // 1. One stream with 64 interleaved channels, like Dante Virtual Soundcard or SoundGrid. Inputs 3, 31, 32 and 64 must
        //    arrive with their own samples, not those of input 1 or 2.
        do {
            let r = HALReader(deviceID: 0)
            r.setLayoutForTesting(layout([64]), rate: 48_000)
            let wanted: Set<Int> = [0, 1, 2, 30, 31, 63]
            r.subscribe(wanted)
            let v: (Int, Int) -> Float = { c, f in Float(c + 1) / 100 + Float(f) * 1e-6 }
            for cb in 0..<3 {
                let b = floatList(streams: [64], frames: 512) { c, f in v(c, cb * 512 + f) }
                r.render(input: b.list.unsafePointer, output: nil, sampleTime: Float64(cb * 512), timeValid: true)
            }
            let d = r.drain()
            check(Set(d.keys) == wanted, "1: only the subscribed channels are delivered, got \(d.keys.sorted())")
            for c in wanted {
                let got = d[c] ?? []
                check(got.count == 1536, "1: channel \(c + 1) frames \(got.count) != 1536")
                check((0..<got.count).allSatisfy { got[$0] == v(c, $0) }, "1: channel \(c + 1) carries another channel's samples")
            }
            check(r.takeStats().dropouts == 0, "1: no dropouts on contiguous callbacks")
            out("1. 64 interleaved channels: inputs 1, 2, 3, 31, 32, 64 read their own samples")
        }

        // 2. Eight one-channel streams (non-interleaved device).
        do {
            let r = HALReader(deviceID: 0)
            r.setLayoutForTesting(layout(Array(repeating: 1, count: 8)), rate: 44_100)
            r.subscribe([7, 3])
            let b = floatList(streams: Array(repeating: 1, count: 8), frames: 256) { c, f in Float(c + 1) + Float(f) * 1e-3 }
            r.render(input: b.list.unsafePointer, output: nil, sampleTime: 0, timeValid: true)
            let d = r.drain()
            check(d[7]?.first == 8 && d[3]?.first == 4 && d[7]?.count == 256, "2: separate mono streams map to channels 4 and 8")
            check(r.sampleRate == 44_100, "2: rate kept")
            out("2. eight mono streams: inputs 4 and 8 correct")
        }

        // 3. Several multichannel streams: channel numbers run on across streams.
        do {
            let r = HALReader(deviceID: 0)
            r.setLayoutForTesting(layout([16, 16, 16, 16]), rate: 96_000)
            let wanted: Set<Int> = [15, 16, 17, 33, 63]
            r.subscribe(wanted)
            let b = floatList(streams: [16, 16, 16, 16], frames: 128) { c, f in Float(c) * 0.01 + Float(f) * 1e-5 }
            r.render(input: b.list.unsafePointer, output: nil, sampleTime: 0, timeValid: true)
            let d = r.drain()
            for c in wanted { check(d[c]?.first == Float(c) * 0.01 && d[c]?.count == 128, "3: channel \(c + 1) of 4x16") }
            out("3. four streams of 16: channels 16, 17, 18, 34 and 64 map across streams")
        }

        // 4. Integer sample formats are scaled to the same ±1.0.
        do {
            let r = HALReader(deviceID: 0)
            r.setLayoutForTesting(HALReader.Layout(streams: [HALReader.Stream(channels: 2, format: .int16),
                                                             HALReader.Stream(channels: 2, format: .int32),
                                                             HALReader.Stream(channels: 2, format: .float32)]), rate: 48_000)
            r.subscribe([1, 2, 3, 5])
            let b = Built(streams: [(2, 2), (2, 4), (2, 4)], frames: 4)
            let p16 = b.list[0].mData!.assumingMemoryBound(to: Int16.self)
            let p32 = b.list[1].mData!.assumingMemoryBound(to: Int32.self)
            let pf = b.list[2].mData!.assumingMemoryBound(to: Float.self)
            for f in 0..<4 { p16[f * 2 + 1] = 16_384; p32[f * 2] = 1_073_741_824; p32[f * 2 + 1] = -1_073_741_824; pf[f * 2 + 1] = 0.5 }
            r.render(input: b.list.unsafePointer, output: nil, sampleTime: 0, timeValid: true)
            let d = r.drain()
            check(d[1]?.allSatisfy { $0 == 0.5 } == true, "4: int16 -> 0.5")
            check(d[2]?.allSatisfy { $0 == 0.5 } == true, "4: int32 -> 0.5")
            check(d[3]?.allSatisfy { $0 == -0.5 } == true, "4: int32 negative -> -0.5")
            check(d[5]?.allSatisfy { $0 == 0.5 } == true, "4: float stays")
            out("4. Int16, Int32 and Float32 streams read as the same scale")
        }

        // 5. Meters for every channel.
        do {
            let r = HALReader(deviceID: 0, meterAll: true)
            r.setLayoutForTesting(layout([64]), rate: 48_000)
            let b = floatList(streams: [64], frames: 512) { c, f in (f % 2 == 0 ? 1 : -1) * Float(c + 1) / 100 }
            r.render(input: b.list.unsafePointer, output: nil, sampleTime: 0, timeValid: true)
            r.render(input: b.list.unsafePointer, output: nil, sampleTime: 512, timeValid: true)
            let m = r.takeMeters()
            check(m.rms.count == 64 && m.peak.count == 64, "5: one meter per input, got \(m.rms.count)")
            var levelsOK = true
            for c in 0..<min(64, m.rms.count) {
                let expected: Float = Float(c + 1) / 100
                if abs(m.rms[c] - expected) > 1e-5 || abs(m.peak[c] - expected) > 1e-6 { levelsOK = false }
            }
            check(levelsOK, "5: level of each input")
            let again = r.takeMeters()
            check(again.rms.allSatisfy { $0 == 0 }, "5: meters reset after being read")
            out("5. meters: all 64 inputs measured separately")
        }

        // 6. Dropouts are the jump in the device's sample clock.
        do {
            let r = HALReader(deviceID: 0)
            r.setLayoutForTesting(layout([2]), rate: 48_000)
            r.subscribe([0])
            let b = floatList(streams: [2], frames: 512) { _, _ in 0.1 }
            r.render(input: b.list.unsafePointer, output: nil, sampleTime: 0, timeValid: true)
            r.render(input: b.list.unsafePointer, output: nil, sampleTime: 512, timeValid: true)
            check(r.takeStats().dropouts == 0, "6: no dropout when contiguous")
            r.render(input: b.list.unsafePointer, output: nil, sampleTime: 2048, timeValid: true)
            check(r.takeStats().dropouts == 1, "6: a gap of 1024 frames is one dropout")
            r.render(input: b.list.unsafePointer, output: nil, sampleTime: 99_999, timeValid: false)
            check(r.takeStats().dropouts == 0, "6: an invalid time stamp is not read as a dropout")
            out("6. dropouts counted from the sample clock")
        }

        // 7. A reader that falls behind loses the oldest audio, and says so.
        do {
            let r = HALReader(deviceID: 0)
            r.setLayoutForTesting(layout([1]), rate: 48_000)
            r.subscribe([0])
            for k in 0..<2 {
                let b = floatList(streams: [1], frames: 200_000) { _, f in Float(k * 200_000 + f) }
                r.render(input: b.list.unsafePointer, output: nil, sampleTime: Float64(k * 200_000), timeValid: true)
            }
            let st = r.takeStats()
            let d = r.drain()[0] ?? []
            check(st.overruns == 400_000 - (1 << 18), "7: overrun count \(st.overruns)")
            check(d.count == 1 << 18 && d.last == 399_999 && d.first == Float(400_000 - (1 << 18)), "7: the newest audio is kept")
            out("7. overrun keeps the newest \(1 << 18) frames and counts the loss")
        }

        // 8. Output buffers of a duplex device are silenced.
        do {
            let r = HALReader(deviceID: 0)
            r.setLayoutForTesting(layout([2]), rate: 48_000)
            let o = Built(streams: [(64, 4), (64, 4)], frames: 128, fill: 0xFF)
            let i = floatList(streams: [2], frames: 128) { _, _ in 0.25 }
            r.render(input: i.list.unsafePointer, output: o.list.unsafeMutablePointer, sampleTime: 0, timeValid: true)
            let clean = (0..<2).allSatisfy { k in
                let p = o.list[k].mData!.assumingMemoryBound(to: UInt8.self)
                return (0..<Int(o.list[k].mDataByteSize)).allSatisfy { p[$0] == 0 }
            }
            check(clean, "8: output buffers must be zero")
            r.render(input: nil, output: o.list.unsafeMutablePointer, sampleTime: 0, timeValid: false)
            out("8. output buffers of a duplex device are zeroed")
        }

        // 9. Sample format recognition.
        do {
            func asbd(_ flags: AudioFormatFlags, bits: UInt32, bytes: UInt32) -> AudioStreamBasicDescription {
                AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags, mBytesPerPacket: bytes * 2,
                                            mFramesPerPacket: 1, mBytesPerFrame: bytes * 2, mChannelsPerFrame: 2, mBitsPerChannel: bits, mReserved: 0)
            }
            check(HALReader.sampleFormat(asbd(kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, bits: 32, bytes: 4)) == .float32, "9: float32")
            check(HALReader.sampleFormat(asbd(kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bits: 16, bytes: 2)) == .int16, "9: int16")
            check(HALReader.sampleFormat(asbd(kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bits: 32, bytes: 4)) == .int32, "9: int32")
            check(HALReader.sampleFormat(asbd(kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bits: 24, bytes: 3)) == nil, "9: packed 24-bit is refused")
            check(HALReader.sampleFormat(asbd(kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, bits: 64, bytes: 8)) == nil, "9: float64 is refused")
            out("9. sample formats recognised")
        }

        // 11. With the automatic level on, the manual gain must not be added on top of it (it drove speech into the limiter).
        do {
            let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
            func conditioned(auto: Bool, gain: Float) -> [Float] {
                guard let c = InputConditioner(sampleRate: 48_000, options: .init(gainDB: gain, autoLevel: auto, gate: false)),
                      let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 48_000) else { return [] }
                b.frameLength = 48_000
                for i in 0..<48_000 { b.floatChannelData![0][i] = 0.015 * sinf(Float(i) * 2 * .pi * 440 / 48_000) }
                return c.process(b)
            }
            func rms(_ v: [Float]) -> Float { 10 * log10(v.suffix(8000).reduce(0) { $0 + $1 * $1 } / 8000 + 1e-12) }
            let plain = rms(conditioned(auto: true, gain: 0)), pushed = rms(conditioned(auto: true, gain: 19))
            check(abs(plain - pushed) < 0.1, "11: automatic level ignores the manual gain (\(plain) vs \(pushed) dBFS)")
            check(abs(plain + 24) < 2, "11: automatic level lands at -24 dBFS (\(plain))")
            let manual = rms(conditioned(auto: false, gain: 19)), untouched = rms(conditioned(auto: false, gain: 0))
            check(abs(manual - untouched - 19) < 0.5, "11: manual gain applies when the automatic level is off (\(manual - untouched) dB)")
            out("11. automatic and manual gain do not stack")
        }

        // 10. The reader agrees with the app's device list on how many inputs every present device has.
        for dev in AudioDevices.inputs() {
            let l = HALReader.readLayout(dev.id)
            check(l.total == dev.inputChannels, "10: \(dev.name): reader \(l.total) vs device list \(dev.inputChannels)")
            out("10. \(dev.name): \(l.total) inputs in \(l.streams.count) stream(s), \(l.streams.first.map { "\($0.format)" } ?? "-"), \(Int(HALReader.nominalRate(dev.id))) Hz")
        }

        out("\n\(checks - failures) of \(checks) checks passed" + (failures == 0 ? "" : ", \(failures) FAILED"))
    }

    // MARK: Real device, read only

    private static func device(named name: String, seconds: Double) {
        out("Real device test: reading '\(name)' for \(seconds) s. Nothing is changed on the device; output buffers are silenced.")
        guard let dev = AudioDevices.inputs().first(where: { $0.name.localizedCaseInsensitiveContains(name) || $0.uid == name }) else {
            out("No input device matches '\(name)'. Present: \(AudioDevices.inputs().map(\.name))"); return
        }
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: .audio) { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 900)
        }
        out("microphone permission: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue) (3 = authorised)")
        let last = dev.inputChannels - 1
        let r = HALReader(deviceID: dev.id, meterAll: true)
        do { try r.start() } catch { out("start failed: \((error as? HALReader.Failure)?.message ?? error.localizedDescription)"); return }
        r.subscribe([0, last])
        out("\(dev.name): \(r.channelCount) inputs (the device list says \(dev.inputChannels)), \(Int(r.sampleRate)) Hz, input \(last + 1) is subscribed")
        var peak = [Float](repeating: 0, count: r.channelCount)
        var frames0 = 0, framesLast = 0
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            Thread.sleep(forTimeInterval: 0.1)
            let m = r.takeMeters()
            for c in 0..<min(peak.count, m.peak.count) { peak[c] = max(peak[c], m.peak[c]) }
            let d = r.drain()
            frames0 += d[0]?.count ?? 0; framesLast += d[last]?.count ?? 0
        }
        let st = r.takeStats()
        r.stop()
        let live = (0..<peak.count).filter { peak[$0] > 1e-5 }
        out("input 1 delivered \(frames0) frames, input \(last + 1) delivered \(framesLast) frames (expected about \(Int(r.sampleRate * seconds)) each)")
        out("callbacks \(st.callbacks), dropouts \(st.dropouts), overruns \(st.overruns)")
        out("inputs with any signal (peak above -100 dBFS): \(live.isEmpty ? "none" : live.map { "\($0 + 1)" }.joined(separator: ", "))")
        check(abs(Double(framesLast) - r.sampleRate * seconds) < r.sampleRate * 0.5, "the last input delivers the same number of frames as the first")
        check(frames0 == framesLast || abs(frames0 - framesLast) < Int(r.sampleRate * 0.2), "first and last input stay in step")
        out(failures == 0 ? "OK" : "FAILED")
    }

    // MARK: The production capture class on a real device

    /// Runs DeviceCapture exactly as the app does (permission, reader, conditioning, reports) on a real device with a channel on
    /// its last input, for a few seconds. No speech recognition is started, so no speech permission is needed.
    private static func captureRun(named name: String, seconds: Double) {
        out("DeviceCapture on '\(name)' for \(seconds) s (read-only, nothing is changed on the device)")
        guard let dev = AudioDevices.inputs().first(where: { $0.name.localizedCaseInsensitiveContains(name) || $0.uid == name }) else {
            out("No input device matches '\(name)'"); return
        }
        let input = dev.inputChannels - 1
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: .audio) { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 900)
        }
        out("microphone permission: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue) (3 = authorised)")
        let id = UUID()
        let pipe = SpeechPipe(channelID: id, locale: Locale(identifier: "nb-NO"), onDeviceOnly: true, silence: 1.2)   // never started
        let capture = DeviceCapture(deviceID: dev.id)
        let lock = NSLock()
        var reports: [DeviceCapture.Report] = []
        var levelCalls = 0
        capture.onReport = { r in lock.lock(); reports.append(r); lock.unlock() }
        capture.onLevels = { _ in lock.lock(); levelCalls += 1; lock.unlock() }
        capture.set(pipe: pipe, channel: input, options: .init())
        capture.start()
        out("\(dev.name): \(dev.inputChannels) inputs, channel on input \(input + 1)")
        Thread.sleep(forTimeInterval: seconds)
        lock.lock(); let rs = reports; let lc = levelCalls; lock.unlock()
        capture.stop()
        Thread.sleep(forTimeInterval: 0.3)
        out("level updates: \(lc), reports: \(rs.count)")
        if let last = rs.last {
            out("last report: failure=\(last.failure ?? "none") stalled=\(last.stalled) dropouts=\(last.dropouts)")
            if let h = last.health[id] {
                out(String(format: "input %d health: peak %.0f dBFS, floor %.0f dBFS, gain %.0f dB, gate open %@", input + 1, h.peakDB, h.floorDB, h.gainDB, "\(h.gateOpen)"))
            } else { out("no health yet for input \(input + 1) (no audio reached the conditioner)") }
        }
        check(!rs.isEmpty, "the device reported at least once")
        check(rs.last?.failure == nil, "no failure: \(rs.last?.failure ?? "")")
        check(lc > 10, "levels flow (\(lc))")
        out(failures == 0 ? "OK" : "FAILED")
    }

    // MARK: Opening, closing and device changes on the real CoreAudio

    private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v)
        return v
    }

    /// A device only this process can see, made of one input device, whose make-up can be changed without touching that device.
    private static func setMembers(_ aggregate: AudioDeviceID, _ uids: [String]) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioAggregateDevicePropertyFullSubDeviceList, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var list = uids as CFArray
        return withUnsafePointer(to: &list) { AudioObjectSetPropertyData(aggregate, &addr, 0, nil, UInt32(MemoryLayout<CFArray>.size), $0) } == noErr
    }

    /// Start and stop many times on real devices, then change and remove a private aggregate device under a running capture.
    /// No setting of a real device is changed.
    private static func lifecycle() {
        out("Lifecycle test on the real CoreAudio (read-only for every real device)")
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: .audio) { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 900)
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { out("Microphone permission missing. NOT RUN"); return }
        let inputs = AudioDevices.inputs()
        let real = inputs.filter { $0.name.contains("MacBook") || $0.name.contains("SoundGrid") }
        let settings = { real.map { "\($0.name): \(Int(HALReader.nominalRate($0.id))) Hz, buffer \(uint32($0.id, kAudioDevicePropertyBufferFrameSize))" } }
        let before = settings()
        out(before.joined(separator: "; "))

        for dev in real {
            for i in 0..<40 {
                let capture = DeviceCapture(deviceID: dev.id)
                let pipe = SpeechPipe(channelID: UUID(), locale: Locale(identifier: "nb-NO"), onDeviceOnly: true, silence: 1.2)
                capture.set(pipe: pipe, channel: dev.inputChannels - 1, options: .init())
                capture.start()
                Thread.sleep(forTimeInterval: Double(i % 8) * 0.012)
                capture.stop()                                              // and released at once, as the app does
            }
            var started = 0
            for i in 0..<40 {
                var reader: HALReader? = HALReader(deviceID: dev.id, meterAll: true)
                if (try? reader?.start()) != nil { started += 1 }
                Thread.sleep(forTimeInterval: Double(i % 5) * 0.007)
                reader = nil                                                // released while the device is still calling
            }
            Thread.sleep(forTimeInterval: 1.0)
            check(started == 40, "\(dev.name): opened 40 times in a row (\(started))")
            check(HALReader.listeningReaders == 0, "\(dev.name): no listener left behind (\(HALReader.listeningReaders))")
            let r = HALReader(deviceID: dev.id)
            try? r.start()
            r.subscribe([0])
            Thread.sleep(forTimeInterval: 1.0)
            let n = r.drain()[0]?.count ?? 0
            check(n > Int(r.sampleRate * 0.7), "\(dev.name): still delivers afterwards (\(n) frames in 1 s)")
            r.stop()
            out("  \(dev.name): 40 captures and 40 readers opened and closed")
        }
        check(settings() == before, "rate and buffer of the real devices are as before: \(settings())")

        guard let mic = inputs.first(where: { $0.name.contains("MacBook") }) else { out("No built-in microphone; device-change test skipped"); return }
        var aggregate = AudioObjectID(0)
        let description: [String: Any] = [
            kAudioAggregateDeviceUIDKey: "CueComm.test.\(getpid())", kAudioAggregateDeviceNameKey: "CueComm test device",
            kAudioAggregateDeviceIsPrivateKey: 1, kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: mic.uid]],
        ]
        guard AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate) == noErr else { check(false, "private test device created"); return }
        defer { AudioHardwareDestroyAggregateDevice(aggregate) }
        Thread.sleep(forTimeInterval: 1.0)

        let id = UUID()
        let pipe = SpeechPipe(channelID: id, locale: Locale(identifier: "nb-NO"), onDeviceOnly: true, silence: 1.2)
        let capture = DeviceCapture(deviceID: aggregate)
        let lock = NSLock()
        var latest = DeviceCapture.Report()
        capture.onReport = { r in lock.lock(); latest = r; lock.unlock() }
        capture.set(pipe: pipe, channel: 0, options: .init())
        capture.start()
        func report() -> DeviceCapture.Report { lock.lock(); defer { lock.unlock() }; return latest }
        func waitFor(_ seconds: Double, _ condition: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { if condition() { return true }; Thread.sleep(forTimeInterval: 0.2) }
            return condition()
        }
        Thread.sleep(forTimeInterval: 2.5)
        check(report().failure == nil && !report().stalled && capture.reader.channelCount == 1, "a private device delivers (\(report().failure ?? "no failure"))")
        check(HALReader.listeningReaders == 1, "it is watched for changes (\(HALReader.listeningReaders))")

        // A second input device joins, so the number of channels changes while reading.
        if let other = inputs.first(where: { $0.name.contains("Teams") }), HALReader.nominalRate(other.id) == HALReader.nominalRate(mic.id) {
            check(setMembers(aggregate, [mic.uid, other.uid]), "a second input is added to the test device")
            let grew = waitFor(8) { capture.reader.channelCount == 1 + other.inputChannels }
            check(grew, "the change is noticed and the device reopened (\(capture.reader.channelCount) inputs)")
            Thread.sleep(forTimeInterval: 2.5)
            check(report().failure == nil && !report().stalled, "it delivers again (\(report().failure ?? "no failure"))")
        }
        check(setMembers(aggregate, []), "all inputs are taken away")
        check(waitFor(10) { report().failure != nil }, "the loss is reported: \(report().failure ?? "nothing")")
        check(setMembers(aggregate, [mic.uid]), "the input comes back")
        check(waitFor(12) { report().failure == nil && capture.reader.channelCount == 1 }, "reading resumes by itself (\(report().failure ?? "no failure"))")
        Thread.sleep(forTimeInterval: 2.5)
        check(!report().stalled, "and audio flows")
        check(AudioHardwareDestroyAggregateDevice(aggregate) == noErr, "the device is removed under the capture")
        check(waitFor(10) { report().failure != nil }, "that is reported: \(report().failure ?? "nothing")")
        capture.stop()
        Thread.sleep(forTimeInterval: 1.0)
        check(HALReader.listeningReaders == 0, "nothing is left listening (\(HALReader.listeningReaders))")
        check(settings() == before, "rate and buffer of the real devices are still as before: \(settings())")
        out("\n\(checks - failures) of \(checks) checks passed" + (failures == 0 ? "" : ", \(failures) FAILED"))
    }
}
