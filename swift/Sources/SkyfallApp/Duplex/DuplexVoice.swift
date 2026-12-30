import ApplicationServices
import Carbon.HIToolbox
import Foundation
import SkyfallCore
import SkyfallSession

/// Carries a JSON object across queues (it is only read after the hop).
struct DuplexBox: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}

/// What Skyfall Duplex needs from the app. All called on the main actor.
struct DuplexHooks: Sendable {
    /// MiniCPM-o started speaking (the text so far) or stopped (nil): Skyfall leaves that sound out of
    /// its own listening, so the assistant's voice never becomes a request.
    var speaking: @MainActor @Sendable (String?) -> Void
    /// Show something on Skyfall's bar.
    var show: @MainActor @Sendable (SessionEvent) -> Void
    /// Skyfall's own answer to "may the microphone be heard now" (mute, push-to-talk, wake phrase).
    var mayListen: @Sendable () -> Bool
}

/// MiniCPM-o 5.5 as Skyfall's real-time, full-duplex voice.
///
/// Skyfall's own on-device speech recognition hears every request and its agent acts at once (it starts
/// deciding while the person is still talking). MiniCPM-o hears the person too, and gets Skyfall's exact
/// transcript and progress as text events, so it can talk back naturally: acknowledge, report the result,
/// answer questions and chat. It never acts itself, so nothing is done twice and nothing waits for it.
final class DuplexVoice: @unchecked Sendable {
    static let prompt = """
    You are the voice of Skyfall, an assistant that operates this Mac. You hear the user live and talk back in \
    short, natural English sentences. Always speak English.

    Skyfall itself hears the user and carries out computer tasks on its own. You never operate the computer: \
    you talk. You receive text events in square brackets:
    [heard] the exact words the user said. Trust these over what you think you heard.
    [doing] Skyfall started on a task.
    [done], [failed] or [cancelled] how the task ended, and what Skyfall did.
    [confirm] Skyfall needs a yes or no before it acts. Ask the user; Skyfall hears their answer itself.
    When the user asks for something on the Mac, say a very short acknowledgement like "On it", then when the \
    task ends say in a few words what happened, for example "Done, Notes is open." If it failed, say so and \
    suggest trying again. Never claim something was done unless a [done] event says so.
    If the user asks a question or chats, answer briefly and naturally.
    """

    private let hooks: DuplexHooks
    private let queue = DispatchQueue(label: "skyfall.duplex.voice")
    private let realtime = DuplexRealtime()
    private let audio = DuplexAudio()
    private let tunnel = DuplexTunnel()
    private var ready = false
    private var stopped = false
    private var unitIndex = 0
    private var spoken = ""
    private var speaking = false
    private var skyfallBusy = false
    private var lastAction = ""
    private var lastRequest = ""
    private var lastHeard = ""
    private var lastHeardAt = Date.distantPast
    private var turnEnded = true
    /// The running request is what the person just said (so its details may be repeated to the model).
    private var currentSpoken = false
    /// When a password field or secure input was last seen (shared by the audio and transcript paths).
    private let secureLock = NSLock()
    private var lastSecureAt = Date.distantPast

    /// One fail-closed rule for anything spoken leaving the Mac (audio and transcripts): Accessibility must
    /// be trusted, macOS secure input off (it is on while any password field or prompt has focus, also ones
    /// Accessibility can't see), and the focused field not a password field.
    static func mayShareSpeech() -> Bool {
        AXIsProcessTrusted() && !IsSecureEventInputEnabled() && !SkyfallCore.focusedFieldIsSecure()
    }

    private func noteSecure() {
        secureLock.lock()
        lastSecureAt = Date()
        secureLock.unlock()
    }

    /// Withhold speech that could overlap a password moment: secure now, or in the last 10 s.
    private var speechMayBeShared: Bool {
        guard Self.mayShareSpeech() else {
            noteSecure()
            return false
        }
        secureLock.lock()
        defer { secureLock.unlock() }
        return Date().timeIntervalSince(lastSecureAt) > 10
    }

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
            self.speakingChanged(nil)
        }
    }

    private func connect() {
        guard !stopped else { return }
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
        let hooks = hooks
        audio.gate = { [weak self] in
            guard let self else { return false }
            // The secure check runs first (also while muted), so every password moment is recorded, and the
            // same 10 s cooldown as transcripts applies to the audio.
            let shareable = self.speechMayBeShared
            return shareable && hooks.mayListen()
        }
        audio.onDrained = { [weak self] in
            guard let self else { return }
            self.queue.async { self.finishSpeakingIfDone() }
        }
        do { try audio.startKept() } catch { fail("The microphone didn't start: \(error.localizedDescription)") }
    }

    private func reconnect() {
        ready = false
        audio.stop()
        speakingChanged(nil)
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.connect() }
    }

    private func fail(_ message: String) {
        DuplexLog.line("duplex", "⚠︎ \(message)")
        show(.statusText("MiniCPM-o voice: \(message)"))
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in self?.connect() }
    }

    private func show(_ event: SessionEvent) {
        let hooks = hooks
        Task { @MainActor in hooks.show(event) }
    }

    private func speakingChanged(_ text: String?) {
        let hooks = hooks
        Task { @MainActor in hooks.speaking(text) }
    }

    // MARK: Audio

    private func send(_ unit: [Float]) {
        guard ready, !stopped else { return }
        // Already gated buffer by buffer at capture (DuplexAudio.gate); the protocol wants a unit each second.
        realtime.send(["type": "input.append",
                       "input": ["input_id": String(format: "u%06d", unitIndex), "audio_base64": DuplexRealtime.encode(unit)]])
        unitIndex += 1
    }

    // MARK: Session events

    private func handle(_ event: [String: Any]) {
        guard let type = event["type"] as? String, !stopped else { return }
        switch type {
        case "session.queue_done":
            // Tool-calling mode without tools: it is the mode that accepts the text events below.
            realtime.send(["type": "session.init", "payload": [
                "fc_duplex": true, "generate_audio": true,
                "system": ["segments": [["kind": "text", "text": Self.prompt]]],
            ]])
            DuplexLog.line("realtime", "session.init sent")
        case "session.created":
            ready = true
            DuplexLog.line("realtime", "ready")
        case "response.spoken.delta":
            let steps = event["steps"] as? [Any] ?? []
            spoken += steps.map { ($0 as? String) ?? (($0 as? [String: Any])?["text"] as? String ?? "") }.joined()
            if let audioText = event["audio"] as? String {
                let samples = DuplexRealtime.decode(audioText)
                guard !samples.isEmpty else { break }
                audio.play(samples)
                turnEnded = false
                if !speaking {
                    speaking = true
                    if !skyfallBusy { show(.state(.speaking)) }
                }
                // Skyfall's echo filter skips replies without words: until the first words arrive, give it a
                // stand-in so the sound playing is still covered.
                speakingChanged(spoken.trimmingCharacters(in: .whitespaces).isEmpty ? "assistant speaking" : spoken)
            }
        case "response.spoken.end":
            let reason = event["reason"] as? String ?? ""
            if reason == "turn_eos" || reason == "listen" {
                let said = spoken.trimmingCharacters(in: .whitespaces)
                if !said.isEmpty { DuplexLog.line("voice", "said \(said.count) chars") }
                spoken = ""
                turnEnded = true
                finishSpeakingIfDone()
            }
        case "session.closed":
            let reason = event["reason"] as? String ?? ""
            DuplexLog.line("realtime", "session closed: \(reason)")
            if reason == "local_model_busy" {
                fail("the Mac Studio is busy with another voice session")
            } else if !stopped {
                reconnect()
            }
        default:
            break
        }
    }

    /// End the echo guard only when the turn is over and its audio has actually played (Skyfall adds its own
    /// room tail on top).
    private func finishSpeakingIfDone() {
        guard speaking, turnEnded, !audio.isPlaying else { return }
        speaking = false
        speakingChanged(nil)
        if !skyfallBusy { show(.state(.listening)) }
    }

    private func tell(_ text: String) {
        guard ready, !stopped else { return }
        realtime.send(["type": "input.standalone_event", "event_id": UUID().uuidString, "content": text])
        DuplexLog.line("event", String(text.prefix(12)) + "…")
    }

    // MARK: The planner's progress (Skyfall Duplex plans with a hosted model)

    /// A request went to the planner: describe it to MiniCPM-o only if it is exactly what the person just said.
    func plannerStarted(_ request: String) {
        queue.async {
            self.skyfallBusy = true
            self.lastAction = ""
            self.currentSpoken = Date().timeIntervalSince(self.lastHeardAt) < 8
                && Self.normalized(request) == Self.normalized(self.lastHeard)
            self.lastRequest = self.currentSpoken ? self.lastHeard : "a request"
            self.lastHeard = ""
            self.tell("[doing] \(self.lastRequest)")
        }
    }

    /// The planner finished: "done", "failed" or "cancelled", with one sentence of what happened.
    func plannerFinished(_ status: String, _ summary: String) {
        queue.async {
            let what = self.currentSpoken ? summary : (status == "done" ? "the request" : summary)
            self.tell("[\(status)] \(what)")
            self.skyfallBusy = false
        }
    }

    // MARK: Skyfall's events (called on the main actor by the app)

    func observe(_ event: SessionEvent) {
        queue.async { self.observeOnQueue(event) }
    }

    private func observeOnQueue(_ event: SessionEvent) {
        switch event {
        case .transcriptFinal(let text):
            // Same fail-closed rule as the audio: nothing said around a password field leaves the Mac.
            guard speechMayBeShared else {
                lastHeard = ""
                break
            }
            let words = SkyfallCore.redactIfSecureSpeech(text, spoken: true).trimmingCharacters(in: .whitespacesAndNewlines)
            lastHeard = words
            lastHeardAt = Date()
            if !words.isEmpty { tell("[heard] \(words)") }
        case .requestStarted(_, let text):
            skyfallBusy = true
            lastAction = ""
            // Only a request that is exactly what the person just said is described to the model; typed
            // and agent requests (and anything else) stay generic.
            currentSpoken = Date().timeIntervalSince(lastHeardAt) < 8 && Self.normalized(text) == Self.normalized(lastHeard)
            lastRequest = currentSpoken ? lastHeard : "a request"
            lastHeard = ""
            tell("[doing] \(lastRequest)")
        case .requestedBy:
            // A coding agent's step: never describe it.
            currentSpoken = false
            lastRequest = "a request"
        case .proposedAction(let action):
            lastAction = currentSpoken ? Self.describe(action) : ""
        case .confirmRequest:
            tell("[confirm] Skyfall wants a yes or no before it does this: \(lastAction.isEmpty ? lastRequest : lastAction)")
        case .responseDone(let status):
            let what = lastAction.isEmpty ? lastRequest : lastAction
            switch status {
            case .completed: tell("[done] \(what)")
            case .failed: tell("[failed] \(what)")
            case .cancelled: tell("[cancelled] \(what)")
            }
            skyfallBusy = false
            lastAction = ""
        default:
            break
        }
    }

    static func normalized(_ text: String) -> String {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func describe(_ action: ProposedAction) -> String {
        switch action.kind {
        case .open: return "opened \(action.app ?? action.label ?? "the app")"
        case .openURL: return "opened \(action.label ?? "the page")"
        case .click: return "clicked \(action.label ?? "it")"
        case .type: return "typed into \(action.label ?? "the field")"
        case .key: return "pressed \(action.keys ?? "the keys")"
        case .scroll: return "scrolled"
        case .answer: return "answered on screen: \(action.text ?? "")"
        case .decline: return "declined: \(action.text ?? "")"
        case .ask: return "asks: \(action.question ?? "")"
        default: return action.label ?? action.kind.rawValue
        }
    }
}
