import AVFoundation
import CoreAudio
import Foundation
import os

/// Reads the inputs of one CoreAudio device directly, every channel of every stream.
///
/// AVAudioEngine cannot do this. For a card with many inputs (an RME interface, Waves SoundGrid, Dante Virtual Soundcard) the
/// engine's input node reports an *output* format with one or two channels, whatever the card has: on this Mac a 64-input
/// SoundGrid reports 64 channels on `inputFormat` and 1 on `outputFormat`. A tap built from that format only ever sees the
/// first inputs, so everything above input 2 was never heard. An IOProc is handed the device's own buffers, so every input
/// is there.
///
/// The IOProc runs on the device's real-time thread. It only copies samples (and, for the level meter, sums them) under an
/// unfair lock held for microseconds: no allocation, no Swift collections that grow, no calls into the speech code. Everything
/// else reads the samples out of per-channel rings from a normal queue.
final class HALReader {
    enum SampleFormat { case float32, int32, int16 }

    struct Stream: Equatable {
        var channels: Int
        var format: SampleFormat
    }

    struct Layout: Equatable {
        var streams: [Stream] = []
        /// Set when the device delivers a sample format this reader does not convert.
        var unsupported: String?
        var total: Int { streams.reduce(0) { $0 + $1.channels } }
    }

    struct Failure: Error, LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    /// One subscribed channel: where it sits in the IOProc's buffer list, and its ring.
    private struct Tap {
        var channel: Int
        var buffer: Int
        var offset: Int
        var stride: Int
        var format: SampleFormat
        var ring: Ring
    }

    /// Single-writer (IOProc) single-reader ring of mono Float samples. Guarded by the reader's lock.
    private final class Ring {
        static let capacity = 1 << 18                       // 5.4 s at 48 kHz, 1.4 s at 192 kHz
        let data = UnsafeMutablePointer<Float>.allocate(capacity: Ring.capacity)
        var written: UInt64 = 0
        var read: UInt64 = 0
        init() { data.initialize(repeating: 0, count: Ring.capacity) }
        deinit { data.deallocate() }
    }

    let deviceID: AudioDeviceID
    /// Also sum every channel's energy and peak, for the level meters in the channel editor.
    let meterAll: Bool

    private let lock: UnsafeMutablePointer<os_unfair_lock_s> = {
        let p = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
        p.initialize(to: os_unfair_lock_s())
        return p
    }()

    // Everything below is guarded by `lock`.
    private var layout = Layout()
    private var rate: Double = 48_000
    private var taps: [Tap] = []
    private var rings: [Int: Ring] = [:]
    private var wanted: Set<Int> = []
    private var meterSum: UnsafeMutablePointer<Float>?
    private var meterPeak: UnsafeMutablePointer<Float>?
    private var meterFrames = 0
    private var meterChannels = 0
    private var lastEnd: Float64?
    private var dropouts = 0
    private var overruns = 0
    private var callbacks = 0
    private var lastCallback = Date.distantPast
    private var startedAt = Date.distantPast

    // Confined to `control` (a serial queue); `deinit` is the one other place, when nothing else can reach the reader.
    private var procID: AudioDeviceIOProcID?
    private var watched: [AudioObjectPropertyAddress] = []
    private var ticket = 0
    private var isOpen = false                           // between start() and stop(): a device change may reopen
    private var resetWork: DispatchWorkItem?
    private let control = DispatchQueue(label: "CueComm.HALReader.control")

    // CoreAudio's *block* listeners cannot be removed from Swift: `AudioObjectRemovePropertyListenerBlock` answers "no error"
    // and goes on calling. The C form does remove. Its context is a ticket number rather than a pointer, so a call that is
    // already under way for a reader that has gone finds nothing.
    private static let registryLock = NSLock()
    private static var registry: [Int: () -> Void] = [:]
    private static var lastTicket = 0
    private static let listener: AudioObjectPropertyListenerProc = { _, _, _, context in
        HALReader.registryLock.lock()
        let call = HALReader.registry[Int(bitPattern: context)]
        HALReader.registryLock.unlock()
        call?()
        return noErr
    }
    /// Tests only: how many readers are listening for device changes.
    static var listeningReaders: Int { registryLock.lock(); defer { registryLock.unlock() }; return registry.count }

    /// Called on the main queue after the device changed (rate, streams) and reading was restarted.
    var onReset: (() -> Void)?
    /// Called on the main queue when the device went away or could not be restarted.
    var onFailure: ((String) -> Void)?

    init(deviceID: AudioDeviceID, meterAll: Bool = false) {
        self.deviceID = deviceID
        self.meterAll = meterAll
    }

    deinit {
        stopIO()
        os_unfair_lock_lock(lock)
        meterSum?.deallocate(); meterPeak?.deallocate()
        os_unfair_lock_unlock(lock)
        lock.deallocate()
    }

    // MARK: Device facts

    static func readLayout(_ device: AudioDeviceID) -> Layout {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                              mScope: kAudioObjectPropertyScopeInput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return Layout() }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return Layout() }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        let channels = list.map { Int($0.mNumberChannels) }

        // The buffers of the IOProc follow the order of the device's input streams; take each stream's sample format.
        var formats: [SampleFormat] = []
        var unsupported: String?
        var saddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                                               mElement: kAudioObjectPropertyElementMain)
        var ssize: UInt32 = 0
        if AudioObjectGetPropertyDataSize(device, &saddr, 0, nil, &ssize) == noErr, ssize > 0 {
            var ids = [AudioStreamID](repeating: 0, count: Int(ssize) / MemoryLayout<AudioStreamID>.size)
            if AudioObjectGetPropertyData(device, &saddr, 0, nil, &ssize, &ids) == noErr, ids.count == channels.count {
                for id in ids {
                    var faddr = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyVirtualFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                                           mElement: kAudioObjectPropertyElementMain)
                    var asbd = AudioStreamBasicDescription()
                    var fsize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                    guard AudioObjectGetPropertyData(id, &faddr, 0, nil, &fsize, &asbd) == noErr else { formats.append(.float32); continue }
                    if let f = sampleFormat(asbd) { formats.append(f) }
                    else {
                        formats.append(.float32)
                        unsupported = "The soundcard delivers a sample format CueComm cannot read (\(asbd.mBitsPerChannel)-bit, flags \(asbd.mFormatFlags))."
                    }
                }
            }
        }
        if formats.count != channels.count { formats = Array(repeating: .float32, count: channels.count) }   // the HAL's normal format
        return Layout(streams: zip(channels, formats).map { Stream(channels: $0, format: $1) }, unsupported: unsupported)
    }

    static func sampleFormat(_ d: AudioStreamBasicDescription) -> SampleFormat? {
        guard d.mFormatID == kAudioFormatLinearPCM else { return nil }
        let isFloat = d.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isSigned = d.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0
        let packedBytes = d.mChannelsPerFrame > 0 ? Int(d.mBytesPerFrame / d.mChannelsPerFrame) : 0
        if isFloat && d.mBitsPerChannel == 32 && packedBytes == 4 { return .float32 }
        if isSigned && d.mBitsPerChannel == 32 && packedBytes == 4 { return .int32 }
        if isSigned && d.mBitsPerChannel == 16 && packedBytes == 2 { return .int16 }
        return nil
    }

    static func nominalRate(_ device: AudioDeviceID) -> Double {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var r: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &r) == noErr && r > 0 ? r : 0
    }

    static func isAlive(_ device: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &alive) == noErr && alive != 0
    }

    static func describe(_ status: OSStatus) -> String {
        let n = UInt32(bitPattern: status)
        let bytes = [UInt8((n >> 24) & 255), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255)]
        if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) { return "'\(String(bytes: bytes, encoding: .ascii) ?? "?")' (\(status))" }
        return "\(status)"
    }

    // MARK: Subscriptions

    /// Which channels (0-based, counted across all of the device's streams) are kept in rings for `drain()`.
    func subscribe(_ channels: Set<Int>) {
        os_unfair_lock_lock(lock)
        wanted = channels
        rebuildTapsLocked()
        os_unfair_lock_unlock(lock)
    }

    private func rebuildTapsLocked() {
        for c in rings.keys where !wanted.contains(c) { rings[c] = nil }
        var table: [Tap] = []
        var base = 0
        for (b, s) in layout.streams.enumerated() {
            for o in 0..<s.channels where wanted.contains(base + o) {
                let ring = rings[base + o] ?? Ring()
                rings[base + o] = ring
                table.append(Tap(channel: base + o, buffer: b, offset: o, stride: s.channels, format: s.format, ring: ring))
            }
            base += s.channels
        }
        taps = table
    }

    private func prepareMetersLocked() {
        guard meterAll else { return }
        let n = layout.total
        if n != meterChannels {
            meterSum?.deallocate(); meterPeak?.deallocate()
            meterSum = UnsafeMutablePointer<Float>.allocate(capacity: max(1, n))
            meterPeak = UnsafeMutablePointer<Float>.allocate(capacity: max(1, n))
            meterChannels = n
        }
        meterSum?.initialize(repeating: 0, count: max(1, n))
        meterPeak?.initialize(repeating: 0, count: max(1, n))
        meterFrames = 0
    }

    // MARK: Start / stop

    /// Opens the device and starts reading. Throws with a message a person can act on.
    func start() throws {
        try control.sync {
            try startLocked()
            isOpen = true
        }
    }

    private func startLocked() throws {
        guard procID == nil else { return }
        guard HALReader.isAlive(deviceID) else { throw Failure(message: "The input device is not available.") }
        let found = HALReader.readLayout(deviceID)
        if let why = found.unsupported { throw Failure(message: why) }
        guard found.total > 0 else { throw Failure(message: "The device has no inputs.") }
        let sr = HALReader.nominalRate(deviceID)
        guard sr > 0 else { throw Failure(message: "The device reports no sample rate.") }

        os_unfair_lock_lock(lock)
        layout = found
        rate = sr
        lastEnd = nil
        callbacks = 0
        lastCallback = Date.distantPast
        startedAt = Date()
        rebuildTapsLocked()
        prepareMetersLocked()
        os_unfair_lock_unlock(lock)

        var pid: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcIDWithBlock(&pid, deviceID, nil) { [weak self] _, input, inTime, output, _ in
            // weak, not unowned: a last callback while the reader is being released must find nothing, not trap.
            guard let self else { HALReader.silence(output); return }
            self.render(input: input, output: output, sampleTime: inTime.pointee.mSampleTime,
                        timeValid: inTime.pointee.mFlags.contains(.sampleTimeValid))
        }
        guard status == noErr, let created = pid else { throw Failure(message: "Could not open the device (\(HALReader.describe(status))).") }
        status = AudioDeviceStart(deviceID, created)
        guard status == noErr else {
            AudioDeviceDestroyIOProcID(deviceID, created)
            throw Failure(message: "Could not start the device (\(HALReader.describe(status))).")
        }
        procID = created
        addListeners()
    }

    /// Tests only: pretend the device has this layout, so `render` can be fed hand-made buffer lists.
    func setLayoutForTesting(_ l: Layout, rate: Double) {
        os_unfair_lock_lock(lock)
        layout = l
        self.rate = rate
        lastEnd = nil
        startedAt = Date()
        rebuildTapsLocked()
        prepareMetersLocked()
        os_unfair_lock_unlock(lock)
    }

    func stop() { control.sync { isOpen = false; stopIO() } }

    private func stopIO() {
        resetWork?.cancel(); resetWork = nil
        removeListeners()
        if let pid = procID {
            AudioDeviceStop(deviceID, pid)
            AudioDeviceDestroyIOProcID(deviceID, pid)
            procID = nil
        }
    }

    // MARK: Device changes

    private func addListeners() {
        let queue = control
        HALReader.registryLock.lock()
        HALReader.lastTicket += 1
        ticket = HALReader.lastTicket
        // CoreAudio calls on a thread of its own: only hop to `control`, and hold the reader weakly until there.
        HALReader.registry[ticket] = { [weak self] in queue.async { self?.deviceChanged() } }
        HALReader.registryLock.unlock()

        let selectors: [(AudioObjectPropertySelector, AudioObjectPropertyScope)] = [
            (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
            (kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput),
            (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal),
        ]
        for (selector, scope) in selectors {
            var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            if AudioObjectAddPropertyListener(deviceID, &addr, HALReader.listener, UnsafeMutableRawPointer(bitPattern: ticket)) == noErr {
                watched.append(addr)
            }
        }
    }

    private func removeListeners() {
        guard ticket != 0 else { return }
        for addr in watched {
            var a = addr
            AudioObjectRemovePropertyListener(deviceID, &a, HALReader.listener, UnsafeMutableRawPointer(bitPattern: ticket))
        }
        watched = []
        HALReader.registryLock.lock()
        HALReader.registry[ticket] = nil
        HALReader.registryLock.unlock()
        ticket = 0
    }

    /// The rate, the streams or the life of the device changed. Wait for it to settle, then read it again from scratch.
    private func deviceChanged() {
        guard isOpen else { return }
        resetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restart() }
        resetWork = work
        control.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func restart() {
        guard isOpen else { return }
        stopIO()
        do {
            try startLocked()
            DispatchQueue.main.async { self.onReset?() }
        } catch {
            let message = (error as? Failure)?.message ?? error.localizedDescription
            DispatchQueue.main.async { self.onFailure?(message) }
        }
    }

    // MARK: The IOProc

    /// Real-time path. Also called directly by the tests with a hand-made buffer list.
    func render(input: UnsafePointer<AudioBufferList>?, output: UnsafeMutablePointer<AudioBufferList>?, sampleTime: Float64, timeValid: Bool) {
        HALReader.silence(output)
        guard let input else { return }
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard ins.count > 0 else { return }

        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }

        callbacks += 1
        lastCallback = Date()

        var frames = 0
        let streams = layout.streams
        for b in 0..<min(ins.count, streams.count) {
            let ch = max(1, Int(ins[b].mNumberChannels))
            let f = Int(ins[b].mDataByteSize) / (ch * Self.bytes(streams[b].format))
            frames = frames == 0 ? f : min(frames, f)
        }
        guard frames > 0 else { return }

        // Lost audio shows up as a jump in the device's sample clock.
        if timeValid {
            if let expected = lastEnd, abs(sampleTime - expected) > 8 { dropouts += 1 }
            lastEnd = sampleTime + Float64(frames)
        }

        for i in 0..<taps.count {
            let t = taps[i]
            guard t.buffer < ins.count, let raw = ins[t.buffer].mData else { continue }
            let ring = t.ring
            var w = ring.written
            let mask = UInt64(Ring.capacity - 1)
            switch t.format {
            case .float32:
                let p = raw.assumingMemoryBound(to: Float.self)
                for f in 0..<frames { ring.data[Int(w & mask)] = p[f * t.stride + t.offset]; w &+= 1 }
            case .int32:
                let p = raw.assumingMemoryBound(to: Int32.self)
                for f in 0..<frames { ring.data[Int(w & mask)] = Float(p[f * t.stride + t.offset]) * (1.0 / 2_147_483_648.0); w &+= 1 }
            case .int16:
                let p = raw.assumingMemoryBound(to: Int16.self)
                for f in 0..<frames { ring.data[Int(w & mask)] = Float(p[f * t.stride + t.offset]) * (1.0 / 32_768.0); w &+= 1 }
            }
            ring.written = w
            if w - ring.read > UInt64(Ring.capacity) {                       // the reader fell behind: drop the oldest audio
                overruns += Int(w - ring.read) - Ring.capacity
                ring.read = w - UInt64(Ring.capacity)
            }
        }

        if meterAll, let sum = meterSum, let peak = meterPeak {
            var base = 0
            for b in 0..<min(ins.count, streams.count) {
                let s = streams[b]
                if let raw = ins[b].mData, base + s.channels <= meterChannels {
                    for f in 0..<frames {
                        for o in 0..<s.channels {
                            let v: Float
                            switch s.format {
                            case .float32: v = raw.assumingMemoryBound(to: Float.self)[f * s.channels + o]
                            case .int32: v = Float(raw.assumingMemoryBound(to: Int32.self)[f * s.channels + o]) * (1.0 / 2_147_483_648.0)
                            case .int16: v = Float(raw.assumingMemoryBound(to: Int16.self)[f * s.channels + o]) * (1.0 / 32_768.0)
                            }
                            sum[base + o] += v * v
                            let a = abs(v)
                            if a > peak[base + o] { peak[base + o] = a }
                        }
                    }
                }
                base += s.channels
            }
            meterFrames += frames
        }
    }

    /// A duplex device (Dante Virtual Soundcard has 64 out as well) hands over output buffers. They must carry silence,
    /// never whatever happened to be in memory: they go to the network.
    private static func silence(_ output: UnsafeMutablePointer<AudioBufferList>?) {
        guard let output else { return }
        let outs = UnsafeMutableAudioBufferListPointer(output)
        for i in 0..<outs.count { if let p = outs[i].mData { memset(p, 0, Int(outs[i].mDataByteSize)) } }
    }

    private static func bytes(_ f: SampleFormat) -> Int {
        switch f {
        case .float32, .int32: return 4
        case .int16: return 2
        }
    }

    // MARK: Reading out

    var sampleRate: Double { os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }; return rate }
    var channelCount: Int { os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }; return layout.total }

    /// Everything the subscribed channels received since the last call, per channel number.
    /// Arrays are allocated outside the lock: the IOProc waits on it.
    func drain() -> [Int: [Float]] {
        os_unfair_lock_lock(lock)
        let counts = rings.map { ($0.key, Int($0.value.written - $0.value.read)) }.filter { $0.1 > 0 }
        os_unfair_lock_unlock(lock)
        guard !counts.isEmpty else { return [:] }
        var buffers: [(channel: Int, samples: [Float])] = counts.map { ($0.0, [Float](repeating: 0, count: $0.1)) }

        let mask = UInt64(Ring.capacity - 1)
        os_unfair_lock_lock(lock)
        for i in 0..<buffers.count {
            guard let ring = rings[buffers[i].channel] else { continue }
            let n = min(buffers[i].samples.count, Int(ring.written - ring.read))
            var r = ring.read
            buffers[i].samples.withUnsafeMutableBufferPointer { dst in
                for k in 0..<n { dst[k] = ring.data[Int(r & mask)]; r &+= 1 }
            }
            ring.read = r
            if n < buffers[i].samples.count { buffers[i].samples.removeLast(buffers[i].samples.count - n) }
        }
        os_unfair_lock_unlock(lock)
        var out: [Int: [Float]] = [:]
        for b in buffers where !b.samples.isEmpty { out[b.channel] = b.samples }
        return out
    }

    /// Energy and peak of every channel since the last call (only with `meterAll`). RMS and peak are linear.
    func takeMeters() -> (rms: [Float], peak: [Float]) {
        guard meterAll else { return ([], []) }
        os_unfair_lock_lock(lock)
        let n = meterChannels
        os_unfair_lock_unlock(lock)
        guard n > 0 else { return ([], []) }
        var rms = [Float](repeating: 0, count: n)
        var pk = [Float](repeating: 0, count: n)
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        guard let sum = meterSum, let peak = meterPeak, meterChannels == n else { return ([], []) }
        let frames = max(1, meterFrames)
        for c in 0..<n {
            rms[c] = (sum[c] / Float(frames)).squareRoot()
            pk[c] = peak[c]
            sum[c] = 0; peak[c] = 0
        }
        meterFrames = 0
        return (rms, pk)
    }

    struct Stats {
        var dropouts = 0
        var overruns = 0
        var callbacks = 0
        /// Seconds since the last IOProc call, or since the start if there has been none.
        var silenceOfDevice: Double = 0
    }

    func takeStats() -> Stats {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let reference = callbacks > 0 ? lastCallback : startedAt
        let s = Stats(dropouts: dropouts, overruns: overruns, callbacks: callbacks, silenceOfDevice: Date().timeIntervalSince(reference))
        dropouts = 0; overruns = 0
        return s
    }
}
