import Foundation
import SkyfallSession

/// Carries a JSON object across queues (it is only read after the hop).
struct DuplexBox: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}

/// What Skyfall Duplex needs from the app. All called on the main actor.
struct DuplexHooks: Sendable {
    /// Start a Skyfall request, exactly as if the person had typed it.
    var submit: @MainActor @Sendable (String) -> Void
    /// Answer the pending confirmation or question. Returns what happened, for the model.
    var confirm: @MainActor @Sendable (Bool) -> String
    /// Stop the running request.
    var stop: @MainActor @Sendable () -> Void
    /// Show something on Skyfall's bar.
    var show: @MainActor @Sendable (SessionEvent) -> Void
}

/// MiniCPM-o 5.5 as Skyfall's real-time voice: it listens and talks full-duplex, and hands every
/// computer task to Skyfall's own request pipeline (`do_on_mac`), then tells the person how it went.
final class DuplexVoice: @unchecked Sendable {
    static let prompt = """
    You are the voice of Skyfall, an assistant that operates this Mac. You hear the user live and talk back in \
    short, natural English sentences. Always speak English.

    When the user wants something done on the Mac, wait until they have finished the sentence, say "On it", then \
    call do_on_mac with one clear English instruction for Skyfall, for example "open the Downloads folder", \
    "open Safari and search for the weather in Mumbai", "click the Send button", "close this window", \
    "scroll down". Skyfall does it on screen and replies with the result.
    Wait for the result before saying it is done; then say in a few words what happened. If the result says \
    Skyfall needs a confirmation or asks a question, ask the user; when they answer yes or no, call confirm. \
    If the user says stop or cancel, call stop_task.
    If the user just asks a question or chats, answer without tools. Never do anything the user did not ask for; \
    if you are unsure what they want, ask.
    """

    static var tools: [[String: Any]] { [
        ["type": "function", "function": [
            "name": "do_on_mac",
            "description": "Have Skyfall do one thing on the Mac, described in plain English.",
            "parameters": ["type": "object", "required": ["request"],
                           "properties": ["request": ["type": "string", "description": "What to do, e.g. open the Downloads folder"]]],
        ]],
        ["type": "function", "function": [
            "name": "confirm",
            "description": "Answer Skyfall's pending confirmation or question with yes or no, after the user said so.",
            "parameters": ["type": "object", "required": ["yes"], "properties": ["yes": ["type": "boolean"]]],
        ]],
        ["type": "function", "function": [
            "name": "stop_task",
            "description": "Stop what Skyfall is doing.",
            "parameters": ["type": "object", "properties": [String: Any]()],
        ]],
    ] }

    private let hooks: DuplexHooks
    private let queue = DispatchQueue(label: "skyfall.duplex.voice")
    private let realtime = DuplexRealtime()
    private let audio = DuplexAudio()
    private let tunnel = DuplexTunnel()
    private var ready = false
    private var stopped = false
    private var unitIndex = 0
    private var handled = Set<String>()
    private var spoken = ""
    private var speaking = false

    /// The Skyfall request a do_on_mac call is waiting for.
    private struct Pending {
        var callId: String
        var text: String
        var accepted = false
        var answered = false     // a tool result already went back (confirmation, slow request)
        var status = ""
        var action = ""
    }
    private var pending: Pending?

    init(hooks: DuplexHooks) { self.hooks = hooks }

    // MARK: Lifecycle

    func start() {
        queue.async { self.connect() }
    }

    func stop() {
        queue.async {
            guard !self.stopped else { return }
            self.stopped = true
            self.realtime.send(["type": "session.close"])
            self.audio.stop()
            self.realtime.close()
        }
    }

    private func connect() {
        guard !stopped else { return }
        show(.statusText("Connecting to MiniCPM-o…"))
        guard let url = URL(string: DuplexSettings.url) else { return fail("Bad MiniCPM-o address") }
        do {
            try tunnel.ensure(port: url.port ?? 8066, sshHost: DuplexSettings.sshHost)
        } catch {
            return fail(error.localizedDescription)
        }
        realtime.onEvent = { [weak self] event in
            guard let self else { return }
            let box = DuplexBox(event)
            self.queue.async { self.handle(box.value) }
        }
        realtime.onClose = { [weak self] reason in
            guard let self else { return }
            self.queue.async {
                guard !self.stopped else { return }
                DuplexLog.line("realtime", "connection ended: \(reason)")
                self.reconnect()
            }
        }
        realtime.connect(url)
        audio.onUnit = { [weak self] unit in
            guard let self else { return }
            self.queue.async { self.send(unit) }
        }
        do { try audio.start() } catch { fail("The microphone didn't start: \(error.localizedDescription)") }
    }

    private func reconnect() {
        ready = false
        audio.stop()
        show(.statusText("MiniCPM-o disconnected — reconnecting…"))
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.connect() }
    }

    private func fail(_ message: String) {
        DuplexLog.line("duplex", "⚠︎ \(message)")
        show(.error(message))
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in self?.connect() }
    }

    private func show(_ event: SessionEvent) {
        let hooks = hooks
        Task { @MainActor in hooks.show(event) }
    }

    // MARK: Audio

    private func send(_ unit: [Float]) {
        guard ready, !stopped else { return }
        var peak: Float = 0
        for sample in unit { peak = max(peak, abs(sample)) }
        show(.inputLevel(Double(min(1, peak * 3))))
        realtime.send(["type": "input.append",
                       "input": ["input_id": String(format: "u%06d", unitIndex), "audio_base64": DuplexRealtime.encode(unit)]])
        unitIndex += 1
    }

    // MARK: Session events

    private func handle(_ event: [String: Any]) {
        guard let type = event["type"] as? String, !stopped else { return }
        switch type {
        case "session.queue_done":
            realtime.send(["type": "session.init", "payload": [
                "fc_duplex": true, "generate_audio": true,
                "system": ["segments": [["kind": "text", "text": Self.prompt]], "tools": Self.tools],
            ]])
            DuplexLog.line("realtime", "session.init sent")
        case "session.created":
            ready = true
            DuplexLog.line("realtime", "ready")
            show(.state(.listening))
            show(.statusText("Listening — MiniCPM-o voice"))
        case "response.spoken.delta":
            let steps = event["steps"] as? [Any] ?? []
            spoken += steps.map { ($0 as? String) ?? (($0 as? [String: Any])?["text"] as? String ?? "") }.joined()
            if let audioText = event["audio"] as? String {
                let samples = DuplexRealtime.decode(audioText)
                audio.play(samples)
                if !speaking, !samples.isEmpty {
                    speaking = true
                    show(.state(.speaking))
                }
            }
        case "response.spoken.end":
            let reason = event["reason"] as? String ?? ""
            if reason == "turn_eos" || reason == "listen" {
                let said = spoken.trimmingCharacters(in: .whitespaces)
                if !said.isEmpty {
                    DuplexLog.line("voice", "said \(said.count) chars")
                    show(.statusText(said))
                }
                spoken = ""
                speaking = false
                show(.state(pending == nil ? .listening : .acting))
            }
        case "response.tool_call.done":
            toolCall(event)
        case "session.closed":
            let reason = event["reason"] as? String ?? ""
            DuplexLog.line("realtime", "session closed: \(reason)")
            if reason == "local_model_busy" {
                fail("The Mac Studio is busy with another voice session")
            } else if !stopped {
                reconnect()
            }
        default:
            break
        }
    }

    private func toolCall(_ event: [String: Any]) {
        guard let id = event["tool_call_id"] as? String, !handled.contains(id) else { return }
        if let error = event["error"] as? String {
            DuplexLog.line("tool", "call did not parse: \(error)")
            return
        }
        guard let call = event["call"] as? [String: Any], let name = call["name"] as? String else { return }
        handled.insert(id)
        var args: [String: Any] = [:]
        if let dict = call["arguments"] as? [String: Any] { args = dict }
        else if let text = call["arguments"] as? String,
                let dict = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] { args = dict }
        DuplexLog.line("tool", name)
        let hooks = hooks
        switch name {
        case "do_on_mac":
            let request = (args["request"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !request.isEmpty else { return result(id, "ERROR: empty request") }
            if pending != nil { return result(id, "Skyfall is still doing the previous request. Wait, or say stop.") }
            pending = Pending(callId: id, text: request)
            show(.state(.acting))
            Task { @MainActor in hooks.submit(request) }
            // Skyfall ignores a request while another one runs: notice that.
            queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, let p = self.pending, p.callId == id, !p.accepted else { return }
                self.pending = nil
                self.result(id, "Skyfall didn't start it (it may be busy). Try again in a moment.")
            }
            // A slow request: tell the model it is still going; the outcome follows as an event.
            queue.asyncAfter(deadline: .now() + 45) { [weak self] in
                guard let self, var p = self.pending, p.callId == id, !p.answered else { return }
                p.answered = true
                self.pending = p
                self.result(id, "Still working on it: \(p.status.isEmpty ? p.action : p.status)")
            }
        case "confirm":
            let yes = args["yes"] as? Bool ?? false
            Task { @MainActor in
                let outcome = hooks.confirm(yes)
                self.queue.async { self.result(id, outcome) }
            }
        case "stop_task":
            Task { @MainActor in
                hooks.stop()
                self.queue.async { self.result(id, "Stopped.") }
            }
        default:
            result(id, "ERROR: unknown tool \(name)")
        }
    }

    private func result(_ id: String, _ content: String) {
        realtime.send(["type": "input.tool_result", "tool_call_id": id, "content": content])
    }

    private func standalone(_ content: String) {
        realtime.send(["type": "input.standalone_event", "event_id": UUID().uuidString, "content": content])
    }

    // MARK: Skyfall's events (called on the main actor by the app)

    func observe(_ event: SessionEvent) {
        queue.async { self.observeOnQueue(event) }
    }

    private func observeOnQueue(_ event: SessionEvent) {
        guard var p = pending else { return }
        switch event {
        case .requestStarted:
            p.accepted = true
        case .statusText(let text):
            p.status = text
        case .proposedAction(let action):
            p.action = Self.describe(action)
        case .confirmRequest, .permissionRequest:
            if !p.answered {
                p.answered = true
                result(p.callId, "Waiting for the person: Skyfall wants a confirmation before it does this: "
                    + "\(p.action.isEmpty ? p.text : p.action). Ask the user, then call confirm.")
            }
        case .responseDone(let status):
            let detail = [p.action, p.status].filter { !$0.isEmpty }.joined(separator: " — ")
            let text = "Skyfall \(status.rawValue): \(detail.isEmpty ? p.text : detail)"
            if p.answered { standalone(text) } else { result(p.callId, text) }
            pending = nil
            show(.state(speaking ? .speaking : .listening))
            return
        default:
            break
        }
        pending = p
    }

    static func describe(_ action: ProposedAction) -> String {
        switch action.kind {
        case .open: return "opened \(action.app ?? action.label ?? "the app")"
        case .openURL: return "opened \(action.label ?? "the page")"
        case .click: return "clicked \(action.label ?? "it")"
        case .type: return "typed into \(action.label ?? "the field")"
        case .key: return "pressed \(action.keys ?? "the keys")"
        case .scroll: return "scrolled"
        case .answer: return "answered: \(action.text ?? "")"
        case .decline: return "declined: \(action.text ?? "")"
        case .ask: return "asks: \(action.question ?? "")"
        default: return action.label ?? action.kind.rawValue
        }
    }
}
