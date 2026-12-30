import AVFoundation
import CoreAudio
import Foundation

// Skyfall Duplex: MiniCPM-o 5.5 as Skyfall's real-time, full-duplex voice.
// Settings live in this app's defaults so nothing machine-specific is in the source:
//   skyfall.duplex.enabled  (default true)
//   skyfall.duplex.url      (default ws://127.0.0.1:8066/v1/realtime?model=MiniCPM-o-5.5&mode=audio&ref_audio_lang=en)
//   skyfall.duplex.sshHost  (optional, e.g. user@studio.local: tunnel port 8066 there when it isn't reachable)
enum DuplexSettings {
    static var enabled: Bool { UserDefaults.standard.object(forKey: "skyfall.duplex.enabled") as? Bool ?? true }
    static var url: String {
        UserDefaults.standard.string(forKey: "skyfall.duplex.url")
            ?? "ws://127.0.0.1:8066/v1/realtime?model=MiniCPM-o-5.5&mode=audio&ref_audio_lang=en"
    }
    static var sshHost: String { UserDefaults.standard.string(forKey: "skyfall.duplex.sshHost") ?? "" }
}

/// Owner-only log at ~/Library/Logs/SkyfallDuplex.log (never screen contents or typed text).
final class DuplexLog: @unchecked Sendable {
    static let shared = DuplexLog()
    private let queue = DispatchQueue(label: "skyfall.duplex.log")
    private let handle: FileHandle?

    private init() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SkyfallDuplex.log")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        handle = try? FileHandle(forWritingTo: url)
        handle?.seekToEndOfFile()
    }

    static func line(_ tag: String, _ text: String) { shared.write(tag, text) }

    private func write(_ tag: String, _ text: String) {
        queue.async {
            let line = "\(Date().formatted(.iso8601))  [duplex/\(tag)] \(text)\n"
            FileHandle.standardError.write(Data(line.utf8))
            self.handle?.write(Data(line.utf8))
        }
    }
}

/// Microphone in (16 kHz mono float32, 1 s units) and speech out (24 kHz mono float32) through one
/// AVAudioEngine. Echo cancellation when the device supports it; Bluetooth headsets use the plain mic.
final class DuplexAudio: @unchecked Sendable {
    static let unitSamples = 16_000
    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    private let unitFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let queue = DispatchQueue(label: "skyfall.duplex.audio")
    private var converter: AVAudioConverter?
    private var monoInput: AVAudioFormat?
    private var collected: [Float] = []
    private(set) var buffersReceived = 0
    var onUnit: (@Sendable ([Float]) -> Void)?
    /// Called (on the audio queue) when every scheduled speech buffer has actually played.
    var onDrained: (@Sendable () -> Void)?
    /// Asked for every captured buffer: false (or unset) turns it into silence before it is used.
    var gate: (@Sendable () -> Bool)?
    private var outstanding = 0

    // Keeping it running: macOS stops an AVAudioEngine whenever the audio devices change (Bluetooth earbuds
    // switching modes, another app taking the mic). Then it is rebuilt, and so is a mic that goes quiet.
    private let state = NSLock()
    private var lastBufferAt = Date()
    private var keepRunning = false
    private var restarting = false
    private var watchdog: DispatchSourceTimer?
    private var observer: NSObjectProtocol?
    private let watchQueue = DispatchQueue(label: "skyfall.duplex.audio.watch")

    /// Start, and keep it running until `stop()`. With no microphone yet, it keeps trying every few seconds.
    func startKept() throws {
        do {
            try start()
        } catch {
            DuplexLog.line("audio", "microphone not started (\(error.localizedDescription)); trying again shortly")
        }
        state.withLock { keepRunning = true; lastBufferAt = Date() }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil
        ) { [weak self] note in
            guard let self, let changed = note.object as? AVAudioEngine,
                  changed === self.state.withLock({ self.engine }) else { return }
            self.watchQueue.async { self.restart("the audio devices changed") }
        }
        let timer = DispatchSource.makeTimerSource(queue: watchQueue)
        timer.schedule(deadline: .now() + 2, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let (keep, quiet) = self.state.withLock { (self.keepRunning, Date().timeIntervalSince(self.lastBufferAt)) }
            if keep, quiet > 3 { self.restart("no microphone audio for \(Int(quiet)) s") }
        }
        timer.resume()
        watchdog = timer
    }

    /// Rebuild the engine (on the watch queue). Speech that was playing is dropped and reported as played.
    private func restart(_ reason: String) {
        guard state.withLock({ keepRunning && !restarting }) else { return }
        state.withLock { restarting = true }
        defer { state.withLock { restarting = false; lastBufferAt = Date() } }
        if Self.hasInputDevice() { DuplexLog.line("audio", "audio stopped (\(reason)), restarting") }
        teardown()
        queue.sync {
            collected = []
            if outstanding > 0 { outstanding = 0; onDrained?() }
        }
        do {
            try start()
        } catch {
            if Self.hasInputDevice() {
                DuplexLog.line("audio", "restart failed, trying again shortly: \(error.localizedDescription)")
            }
        }
    }

    private func teardown() {
        state.withLock {
            engine.inputNode.removeTap(onBus: 0)
            player.stop()
            engine.stop()
            engine.reset()
            engine = AVAudioEngine()
            player = AVAudioPlayerNode()
            buffersReceived = 0
        }
    }

    func start() throws {
        // No microphone connected (the Mac mini has none built in): wait for one instead of starting an engine
        // with no input, which AVAudioEngine answers with an exception.
        guard Self.hasInputDevice() else {
            throw NSError(domain: "duplex.audio", code: -4, userInfo: [NSLocalizedDescriptionKey: "no microphone connected"])
        }
        // Echo cancellation (voice processing) is left off: macOS refuses it on many inputs, and Skyfall's own
        // echo filter and the speaking gate already keep MiniCPM-o from hearing itself.
        let attempts: [Bool] = [false, false]
        DuplexLog.line("audio", Self.defaultInputIsBluetooth() ? "Bluetooth microphone" : "microphone")
        var lastError: Error?
        for voiceProcessing in attempts {
            do {
                try configure(voiceProcessing: voiceProcessing)
                let deadline = Date().addingTimeInterval(1.5)
                while buffersReceived == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
                guard buffersReceived > 0 else {
                    throw NSError(domain: "duplex.audio", code: -3, userInfo: [NSLocalizedDescriptionKey: "the microphone delivered no audio"])
                }
                DuplexLog.line("audio", "microphone running, echo cancellation \(voiceProcessing ? "on" : "off")")
                return
            } catch {
                lastError = error
                DuplexLog.line("audio", "audio start failed: \(error.localizedDescription)")
                teardown()
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
        throw lastError ?? NSError(domain: "duplex.audio", code: -1)
    }

    private func configure(voiceProcessing: Bool) throws {
        let input = engine.inputNode
        if voiceProcessing { try input.setVoiceProcessingEnabled(true) }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "duplex.audio", code: -2, userInfo: [NSLocalizedDescriptionKey: "no microphone input"])
        }
        let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false)!
        monoInput = mono
        converter = format.sampleRate == 16_000 ? nil : AVAudioConverter(from: mono, to: unitFormat)
        // nil: the bus's own format, so the tap can't mismatch the hardware.
        input.installTap(onBus: 0, bufferSize: 1_600, format: nil) { [weak self] buffer, _ in
            self?.receive(buffer)
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        player.play()
    }

    func stop() {
        state.withLock { keepRunning = false }
        watchdog?.cancel()
        watchdog = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        state.withLock {
            engine.inputNode.removeTap(onBus: 0)
            player.stop()
            engine.stop()
        }
    }

    func play(_ samples: [Float]) {
        let (engine, player) = state.withLock { (self.engine, self.player) }
        guard engine.isRunning, !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        queue.sync { outstanding += 1 }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                self.outstanding = max(0, self.outstanding - 1)
                if self.outstanding == 0 { self.onDrained?() }
            }
        }
    }

    /// True while scheduled speech is still playing.
    var isPlaying: Bool { queue.sync { outstanding > 0 } }

    private func receive(_ buffer: AVAudioPCMBuffer) {
        buffersReceived += 1
        state.withLock { lastBufferAt = Date() }
        guard let channel = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        var samples: [Float]
        if let converter, let monoInput,
           let mono = AVAudioPCMBuffer(pcmFormat: monoInput, frameCapacity: AVAudioFrameCount(count)) {
            mono.frameLength = AVAudioFrameCount(count)
            mono.floatChannelData![0].update(from: channel, count: count)
            let capacity = AVAudioFrameCount(Double(count) * 16_000 / monoInput.sampleRate + 64)
            guard let out = AVAudioPCMBuffer(pcmFormat: unitFormat, frameCapacity: capacity) else { return }
            nonisolated(unsafe) var fed = false
            converter.convert(to: out, error: nil) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return mono
            }
            samples = Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
        } else {
            samples = Array(UnsafeBufferPointer(start: channel, count: count))
        }
        // Decided now, at capture time: muted, push-to-talk not held, or a password moment. A closed gate
        // also wipes what is waiting to be sent from this second.
        if gate?() != true {
            samples = [Float](repeating: 0, count: samples.count)
            queue.async { [weak self] in
                guard let self else { return }
                self.collected = [Float](repeating: 0, count: self.collected.count)
            }
        }
        let ready = samples
        queue.async { [weak self] in
            guard let self else { return }
            self.collected.append(contentsOf: ready)
            while self.collected.count >= Self.unitSamples {
                let unit = Array(self.collected.prefix(Self.unitSamples))
                self.collected.removeFirst(Self.unitSamples)
                self.onUnit?(unit)
            }
        }
    }

    /// Whether a default input device with at least one input channel exists.
    static func hasInputDevice() -> Bool {
        var device = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != AudioObjectID(kAudioObjectUnknown) else { return false }
        address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                             mScope: kAudioDevicePropertyScopeInput,
                                             mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        let list = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { list.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, list) == noErr else { return false }
        let buffers = UnsafeMutableAudioBufferListPointer(list.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    static func defaultInputIsBluetooth() -> Bool {
        var device = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return false }
        var transport = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyTransportType
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }
}

/// MiniCPM-o 5.5 realtime session (semantic-v5 over WebSocket).
final class DuplexRealtime: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    var onEvent: (@Sendable ([String: Any]) -> Void)?
    var onClose: (@Sendable (String) -> Void)?

    func connect(_ url: URL) {
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.webSocketTask(with: url, protocols: ["map.realtime"])
        task.maximumMessageSize = 16 << 20
        self.task = task
        task.resume()
        receive()
    }

    func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(text)) { error in
            if let error { DuplexLog.line("realtime", "send failed: \(error.localizedDescription)") }
        }
    }

    func close() { task?.cancel(with: .normalClosure, reason: nil) }

    private func receive() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                var data: Data?
                switch message {
                case .string(let text): data = text.data(using: .utf8)
                case .data(let raw): data = raw
                @unknown default: data = nil
                }
                if let data, let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    self.onEvent?(event)
                }
                self.receive()
            case .failure(let error):
                self.onClose?(error.localizedDescription)
            }
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        onClose?("closed (\(closeCode.rawValue))")
    }

    static func encode(_ samples: [Float]) -> String {
        samples.withUnsafeBufferPointer { Data(buffer: $0) }.base64EncodedString()
    }

    static func decode(_ text: String) -> [Float] {
        guard let data = Data(base64Encoded: text) else { return [] }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}

/// Keeps the session address reachable: if the gateway doesn't answer on localhost and an SSH host is
/// configured, forward the port over SSH (key authentication only).
final class DuplexTunnel: @unchecked Sendable {
    private var process: Process?

    func gatewayAnswers(port: Int) -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/models") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.5
        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var ok = false
        URLSession.shared.dataTask(with: request) { data, response, _ in
            ok = (response as? HTTPURLResponse)?.statusCode == 200
                && (data.map { String(decoding: $0, as: UTF8.self).contains("MiniCPM") } ?? false)
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 2)
        return ok
    }

    func ensure(port: Int, sshHost: String) throws {
        if gatewayAnswers(port: port) { return }
        guard !sshHost.isEmpty else {
            throw NSError(domain: "duplex.tunnel", code: -1, userInfo: [NSLocalizedDescriptionKey:
                "MiniCPM-o isn't reachable on 127.0.0.1:\(port), and no SSH host is set (skyfall.duplex.sshHost)."])
        }
        if process?.isRunning != true {
            let ssh = Process()
            ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            ssh.arguments = ["-N", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes", "-o", "ServerAliveInterval=15",
                             "-o", "ConnectTimeout=8", "-L", "127.0.0.1:\(port):127.0.0.1:\(port)", sshHost]
            ssh.standardOutput = FileHandle.nullDevice
            ssh.standardError = FileHandle.nullDevice
            try ssh.run()
            process = ssh
            DuplexLog.line("tunnel", "started ssh tunnel")
        }
        for _ in 0..<20 {
            if gatewayAnswers(port: port) { return }
            if process?.isRunning == false { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw NSError(domain: "duplex.tunnel", code: -2, userInfo: [NSLocalizedDescriptionKey: "Can't reach MiniCPM-o through the SSH tunnel."])
    }

    func stop() {
        if process?.isRunning == true { process?.terminate() }
        process = nil
    }
}
