import CTinyASR
import Darwin
import Foundation

// ---------------------------------------------------------------------------
// TinyASREngine — Skyfall Duplex's on-device speech recognition with TinyASR
// (github.com/dkaraush/tinyasr, Apache-2.0): an int4 Zipformer, ~32 MB on disk
// and ~100 MB in memory, with its own voice detection and end-of-turn head.
//
// It has the same shape as AppleSpeechEngine (StreamingRecognizer), so the
// voice session drives both the same way: partial and final text, and speech /
// non-speech activity.
// ---------------------------------------------------------------------------

/// A streaming recognizer the voice session can drive: Apple's or TinyASR.
public protocol StreamingRecognizer: AnyObject, Sendable {
    var results: AsyncThrowingStream<AppleTranscriptionResult, Error> { get }
    var voiceActivity: AsyncThrowingStream<AppleVoiceActivity, Error> { get }
    func start() async throws
    /// 16 kHz mono float samples.
    func analyze(samples: [Float])
    func stop()
    func updateScreenHints(_ screenTerms: [String])
}

extension AppleSpeechEngine: StreamingRecognizer {}

public enum TinyASREngineError: Error, CustomStringConvertible {
    case modelMissing(String)
    case loadFailed(String)

    public var description: String {
        switch self {
        case .modelMissing(let what): "TinyASR model missing: \(what)"
        case .loadFailed(let why): "TinyASR failed to load: \(why)"
        }
    }
}

/// A TinyASR object pointer handed between threads: TinyASR objects are used from one queue at a time.
private struct Handle: @unchecked Sendable { let pointer: OpaquePointer }

public final class TinyASREngine: StreamingRecognizer, @unchecked Sendable {
    /// English, Spanish, Italian and Portuguese, with an end-of-turn head.
    public static let modelFile = "en-es-it-pt.tzf"
    public static let vadFile = "silero_vad.onnx"
    public static let languages = ["en", "es", "it", "pt"]

    /// Shipped inside the app: Contents/Resources/tinyasr.
    public static var modelDirectory: URL? { Bundle.main.resourceURL?.appendingPathComponent("tinyasr") }

    public static func modelsPresent() -> Bool {
        guard let dir = modelDirectory else { return false }
        return [modelFile, vadFile].allSatisfy {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
        }
    }

    // The models load once per process and serve every session.
    nonisolated(unsafe) private static var loaded: Handle?
    private static let loadLock = NSLock()

    private static func models() throws -> Handle {
        loadLock.lock()
        defer { loadLock.unlock() }
        if let loaded { return loaded }
        guard let dir = modelDirectory, modelsPresent() else {
            throw TinyASREngineError.modelMissing(modelFile)
        }
        var err = [CChar](repeating: 0, count: 512)
        let model = dir.appendingPathComponent(modelFile).path
        let vad = dir.appendingPathComponent(vadFile).path
        guard let models = tinyasr_load_file(model, vad, &err, err.count) else {
            throw TinyASREngineError.loadFailed(String(cString: err))
        }
        tinyasr_set_threads(models, performanceCores())
        loaded = Handle(pointer: models)
        return Handle(pointer: models)
    }

    private static func performanceCores() -> UInt32 {
        var cores: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, nil, 0) == 0, cores > 0 { return UInt32(cores) }
        return 4
    }

    public let name = "tinyasr"
    private let language: String
    private let hints: [String]
    private var screenTerms: [String] = []

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "skyfall.tinyasr", qos: .userInteractive)
    private var session: Handle?
    private var running = false
    /// Set by stop(): a session created after it is freed instead of used.
    private var stopped = false
    /// Final words of the sentence being said.
    private var committed: [[String: Any]] = []
    private var speaking = false

    private var resultsStream: AsyncThrowingStream<AppleTranscriptionResult, Error>?
    private var resultsContinuation: AsyncThrowingStream<AppleTranscriptionResult, Error>.Continuation?
    private var vadStream: AsyncThrowingStream<AppleVoiceActivity, Error>?
    private var vadContinuation: AsyncThrowingStream<AppleVoiceActivity, Error>.Continuation?

    /// - Parameters:
    ///   - language: a BCP 47 tag ("en-IN"); its language must be one of the model's, else English.
    ///   - hints: names to bias recognition toward (the apps on this Mac).
    public init(language: String = "en", hints: [String] = []) {
        let code = language.split(separator: "-").first.map { $0.lowercased() } ?? "en"
        self.language = Self.languages.contains(code) ? code : "en"
        self.hints = hints
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    public var results: AsyncThrowingStream<AppleTranscriptionResult, Error> {
        withLock {
            if let resultsStream { return resultsStream }
            let (stream, continuation) = AsyncThrowingStream<AppleTranscriptionResult, Error>.makeStream()
            resultsStream = stream
            resultsContinuation = continuation
            return stream
        }
    }

    public var voiceActivity: AsyncThrowingStream<AppleVoiceActivity, Error> {
        withLock {
            if let vadStream { return vadStream }
            let (stream, continuation) = AsyncThrowingStream<AppleVoiceActivity, Error>.makeStream()
            vadStream = stream
            vadContinuation = continuation
            return stream
        }
    }

    public func start() async throws {
        let models = try await Task.detached(priority: .userInitiated) { try Self.models() }.value
        let language = language
        let made: Handle? = queue.sync {
            var err = [CChar](repeating: 0, count: 512)
            return tinyasr_session_new(models.pointer, language, nil, 0, 0, &err, err.count).map(Handle.init(pointer:))
        }
        guard let made else { throw TinyASREngineError.loadFailed("no session for \(language)") }
        let published = withLock { () -> Bool in
            guard !stopped else { return false }
            session = made
            running = true
            return true
        }
        guard published else {
            queue.async { tinyasr_session_free(made.pointer) }
            return
        }
        applyContext()
    }

    public func updateScreenHints(_ screenTerms: [String]) {
        withLock { self.screenTerms = Array(screenTerms.prefix(60)) }
        applyContext()
    }

    /// App names as the "title" (highest priority), what is on screen as the "description".
    /// The session is looked up on the queue, like every other use: stop() clears it before it queues the free.
    private func applyContext() {
        queue.async { [weak self] in
            guard let self else { return }
            let (session, title, description) = self.withLock {
                (self.running ? self.session : nil, self.hints.prefix(100).joined(separator: ", "),
                 self.screenTerms.joined(separator: ", "))
            }
            guard let session else { return }
            tinyasr_session_set_context(session.pointer, title, description, nil, 0)
        }
    }

    public func analyze(samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            guard let session = self.withLock({ self.running ? self.session : nil }) else { return }
            let json = samples.withUnsafeBufferPointer { tinyasr_session_push(session.pointer, $0.baseAddress, $0.count) }
            self.handle(json)
        }
    }

    public func stop() {
        let session = withLock { () -> Handle? in
            running = false
            stopped = true
            let s = self.session
            self.session = nil
            resultsContinuation?.finish()
            vadContinuation?.finish()
            return s
        }
        if let session { queue.async { tinyasr_session_free(session.pointer) } }
    }

    // MARK: Events (on the queue)

    private func handle(_ json: UnsafePointer<CChar>?) {
        guard let json else { return }
        let data = Data(bytes: json, count: strlen(json))
        guard let events = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return }
        // The end of a turn comes before its final words in the same batch: end it after the batch.
        var turnEnds = false
        for event in events {
            let words = event["words"] as? [[String: Any]] ?? []
            switch event["type"] as? String {
            case "commit":
                committed += words
                if !words.isEmpty { markSpeech() }
                yield(Self.render(committed), isFinal: false)
            case "replace":
                committed = words
            case "partial":
                let open = (event["open"] as? [[String: Any]] ?? []) + (event["tail"] as? [[String: Any]] ?? [])
                if !open.isEmpty { markSpeech() }
                yield(Self.render(committed + open), isFinal: false)
            case "eou":
                let p = (event["p"] as? NSNumber)?.doubleValue ?? 0
                if p > 0.5 { turnEnds = true }
            default:
                break
            }
        }
        if turnEnds { endTurn() }
    }

    private func markSpeech() {
        guard !speaking else { return }
        speaking = true
        let vad = withLock { vadContinuation }
        vad?.yield(.speech)
    }

    private func endTurn() {
        var text = Self.render(committed)
        while text.hasSuffix(".") && text.hasSuffix("...") { text.removeLast(3) }
        if text.hasSuffix("\u{2026}") { text.removeLast() }
        committed = []
        if !text.trimmingCharacters(in: .whitespaces).isEmpty { yield(text, isFinal: true) }
        if speaking {
            speaking = false
            let vad = withLock { vadContinuation }
            vad?.yield(.nonSpeech)
        }
    }

    private func yield(_ text: String, isFinal: Bool) {
        let results = withLock { resultsContinuation }
        results?.yield(AppleTranscriptionResult(text: text, isFinal: isFinal))
    }

    /// Words joined by spaces; a word marked `join` attaches to the one before.
    static func render(_ words: [[String: Any]]) -> String {
        var out = ""
        for word in words {
            guard let text = word["text"] as? String, !text.isEmpty else { continue }
            if word["join"] as? Bool == true || out.isEmpty { out += text } else { out += " " + text }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
