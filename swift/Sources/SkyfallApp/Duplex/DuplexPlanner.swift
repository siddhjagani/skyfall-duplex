import Carbon.HIToolbox
import Foundation
import Security
import SkyfallSession

/// Planner settings (this app's defaults) and the API key (macOS Keychain, never a file).
///   skyfall.duplex.plannerURL        default https://integrate.api.nvidia.com/v1/chat/completions
///   skyfall.duplex.plannerModel      default thinkingmachines/inkling-2-mini
///   skyfall.duplex.plannerExtraBody  JSON merged into each request, default {"reasoning_effort":"low"}
///   Key: security add-generic-password -s skyfall-duplex-nvidia -a planner -w
enum DuplexPlannerSettings {
    static let keychainService = "skyfall-duplex-nvidia"
    static let keychainAccount = "planner"

    static var url: String {
        UserDefaults.standard.string(forKey: "skyfall.duplex.plannerURL") ?? "https://integrate.api.nvidia.com/v1/chat/completions"
    }
    static var model: String {
        UserDefaults.standard.string(forKey: "skyfall.duplex.plannerModel") ?? "thinkingmachines/inkling-2-mini"
    }
    static var extraBody: [String: Any] {
        let text = UserDefaults.standard.string(forKey: "skyfall.duplex.plannerExtraBody") ?? #"{"reasoning_effort":"low"}"#
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    static func apiKey() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        let key = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }
}

/// What the planner needs from the app.
struct DuplexPlannerHooks: Sendable {
    /// Run one Skyfall agent step (look / click / type / press / scroll / open) in this app.
    var step: @Sendable (AgentCall) async -> AgentReply
    /// A request started (the text) — for MiniCPM-o.
    var started: @Sendable (String) -> Void
    /// A request ended: status ("done", "failed", "cancelled") and one sentence of what happened.
    var finished: @Sendable (String, String) -> Void
    /// Show something on Skyfall's bar.
    var show: @MainActor @Sendable (SessionEvent) -> Void
}

/// Plans each request with a hosted model (NVIDIA by default) and carries it out with Skyfall's own agent
/// tools, which act on exactly the control named and keep Skyfall's confirmations for risky steps.
final class DuplexPlanner: @unchecked Sendable {
    static let client = "Skyfall voice"
    static let maxRounds = 8

    static let prompt = """
    You operate the user's Mac through tools that act on the real screen. The user message has the request and \
    the front window's current contents: text and controls, each control with an id like [e12].
    Rules:
    - Do exactly what was asked, in as few steps as possible.
    - open: apps (app) or web addresses (url). open_folder: Downloads, Documents, Desktop, Home, Applications.
    - press: a key or shortcut, with the app it is for (e.g. cmd+t in Safari for a new tab, cmd+w to close).
    - click, type and scroll take ids from the latest window contents. Each result says what is in front now; \
    call look (app, and find with a word or two) when you need fresh ids.
    - When the request is done, answer with one short sentence saying what you did, without a tool call. If it \
    can't be done, say why in one sentence.
    - If the message is a question or chat rather than a task on the Mac, answer only: CHAT
    - Never send, delete, buy, submit or log in unless the user explicitly asked for exactly that.
    """

    /// The person's own requests: follow their own policy instead of asking per app (risky steps still wait for
    /// their click), no pictures, and no local-model second opinion (that model isn't loaded in this build).
    static let agentSettings = AgentSettings(
        isOn: true, access: .act, asksForEachApp: false, takesPictures: false, asksSecondOpinion: false
    )

    private let hooks: DuplexPlannerHooks
    private let lock = NSLock()
    private var running: Task<Void, Never>?
    private let session = UUID().uuidString

    init(hooks: DuplexPlannerHooks) { self.hooks = hooks }

    /// A new request replaces the running one; "stop" just stops it.
    func handle(_ request: String) {
        let stop = Self.isStop(request)
        lock.lock()
        let previous = running
        running = nil
        lock.unlock()
        previous?.cancel()
        if stop {
            if previous != nil { hooks.finished("cancelled", "Stopped.") }
            Task { _ = await hooks.step(AgentCall(tool: .stop, client: Self.client, session: session)) }
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(request)
        }
        lock.lock()
        running = task
        lock.unlock()
    }

    static func isStop(_ text: String) -> Bool {
        let words = text.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }.joined(separator: " ")
        return ["stop", "cancel", "never mind", "nevermind", "stop it", "stop that", "cancel that"].contains(words)
    }

    private func show(_ event: SessionEvent) {
        let hooks = hooks
        Task { @MainActor in hooks.show(event) }
    }

    // MARK: The loop

    private func run(_ request: String) async {
        guard let key = DuplexPlannerSettings.apiKey() else {
            DuplexLog.line("planner", "no API key in the Keychain")
            show(.statusText("Add your NVIDIA key: security add-generic-password -s skyfall-duplex-nvidia -a planner -w"))
            hooks.finished("failed", "The planner has no API key yet.")
            return
        }
        // While a password field or prompt has focus, nothing on screen goes to the hosted model.
        if IsSecureEventInputEnabled() {
            hooks.finished("failed", "A password field is active, so I won't read the screen right now.")
            return
        }
        hooks.started(request)
        show(.state(.acting))
        show(.statusText("Working: \(request)"))
        let started = Date()

        let front = await hooks.step(AgentCall(tool: .look, client: Self.client, session: session))
        var messages: [[String: Any]] = [
            ["role": "system", "content": Self.prompt],
            ["role": "user", "content": "Request: \(request)\n\nFront window now:\n\(Self.cut(front.text, 6_000))"],
        ]
        for round in 0..<Self.maxRounds {
            if Task.isCancelled { return }
            let reply: [String: Any]
            do { reply = try await complete(messages, key: key) } catch {
                DuplexLog.line("planner", "request failed: \(error.localizedDescription)")
                finish("failed", "The planner didn't answer (\(error.localizedDescription)).")
                return
            }
            let calls = reply["tool_calls"] as? [[String: Any]] ?? []
            let content = (reply["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if calls.isEmpty {
                if content.uppercased().hasPrefix("CHAT") {
                    DuplexLog.line("planner", "chat, not a task")
                    show(.state(.listening))
                    return
                }
                DuplexLog.line("planner", String(format: "done in %.1f s, %d round(s)", Date().timeIntervalSince(started), round + 1))
                finish("done", content.isEmpty ? "Done." : content)
                return
            }
            var assistant: [String: Any] = ["role": "assistant", "tool_calls": calls]
            assistant["content"] = content.isEmpty ? NSNull() : content
            messages.append(assistant)
            for call in calls {
                if Task.isCancelled { return }
                let id = call["id"] as? String ?? UUID().uuidString
                let function = call["function"] as? [String: Any] ?? [:]
                let name = function["name"] as? String ?? ""
                let argsText = function["arguments"] as? String ?? "{}"
                let args = (try? JSONSerialization.jsonObject(with: Data(argsText.utf8))) as? [String: Any] ?? [:]
                DuplexLog.line("planner", "step \(name)")
                show(.statusText(Self.describe(name, args)))
                let result = await perform(name, args)
                messages.append(["role": "tool", "tool_call_id": id, "content": Self.cut(result, 6_000)])
            }
        }
        finish("failed", "That took too many steps, so I stopped.")
    }

    private func finish(_ status: String, _ summary: String) {
        hooks.finished(status, summary)
        show(.statusText(summary))
        show(.state(.listening))
    }

    /// One planner tool → Skyfall agent steps.
    private func perform(_ name: String, _ args: [String: Any]) async -> String {
        func call(_ tool: AgentCall.Tool, _ fill: (inout AgentCall) -> Void = { _ in }) -> AgentCall {
            var c = AgentCall(tool: tool, client: Self.client, session: session)
            fill(&c)
            return c
        }
        func run(_ calls: [AgentCall]) async -> String {
            var last = AgentReply("")
            for c in calls {
                last = await hooks.step(c)
                if last.isError { return "ERROR: " + last.text }
            }
            return last.text
        }
        let str = { (key: String) in (args[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        switch name {
        case "look":
            return await run([call(.look) { $0.app = str("app"); $0.find = str("find") }])
        case "click":
            return await run([call(.click) { $0.id = str("id") }])
        case "type":
            return await run([call(.type) { $0.id = str("id"); $0.text = args["text"] as? String; $0.submit = args["submit"] as? Bool }])
        case "press":
            var calls: [AgentCall] = []
            if let app = str("app") { calls.append(call(.open) { $0.app = app }) }
            calls.append(call(.press) { $0.keys = str("keys") })
            return await run(calls)
        case "scroll":
            return await run([call(.scroll) {
                $0.id = str("id"); $0.direction = str("direction") ?? "down"; $0.amount = args["amount"] as? Int
            }])
        case "open":
            return await run([call(.open) { $0.app = str("app"); $0.url = str("url") }])
        case "open_folder":
            let keys = ["Downloads": "cmd+option+l", "Documents": "cmd+shift+o", "Desktop": "cmd+shift+d",
                        "Home": "cmd+shift+h", "Applications": "cmd+shift+a"][str("name") ?? ""]
            guard let keys else { return "ERROR: unknown folder" }
            return await run([call(.open) { $0.app = "Finder" }, call(.press) { $0.keys = keys }])
        default:
            return "ERROR: unknown tool \(name)"
        }
    }

    // MARK: Hosted model

    private func complete(_ messages: [[String: Any]], key: String) async throws -> [String: Any] {
        guard let url = URL(string: DuplexPlannerSettings.url) else { throw URLError(.badURL) }
        var body = DuplexPlannerSettings.extraBody
        body["model"] = DuplexPlannerSettings.model
        body["messages"] = messages
        body["tools"] = Self.tools
        body["tool_choice"] = "auto"
        body["temperature"] = 0.2
        body["max_tokens"] = 600
        body["stream"] = false
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let detail = String(decoding: data.prefix(200), as: UTF8.self)
            throw NSError(domain: "planner", code: status, userInfo: [NSLocalizedDescriptionKey: "HTTP \(status): \(detail)"])
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let choice = (json?["choices"] as? [[String: Any]])?.first
        return choice?["message"] as? [String: Any] ?? [:]
    }

    static var tools: [[String: Any]] {
        func tool(_ name: String, _ description: String, _ properties: [String: Any], _ required: [String] = []) -> [String: Any] {
            ["type": "function", "function": ["name": name, "description": description,
                                              "parameters": ["type": "object", "properties": properties, "required": required]]]
        }
        let id: [String: Any] = ["type": "string", "description": "Control id, e.g. e12"]
        return [
            tool("look", "Read an app's window: text and controls with ids.",
                 ["app": ["type": "string"], "find": ["type": "string", "description": "Words to look for"]]),
            tool("click", "Click the control with this id.", ["id": id], ["id"]),
            tool("type", "Type text into the field with this id.",
                 ["id": id, "text": ["type": "string"], "submit": ["type": "boolean", "description": "Press Return after"]],
                 ["id", "text"]),
            tool("press", "Press a key or shortcut in an app.",
                 ["keys": ["type": "string", "description": "e.g. cmd+t, return"], "app": ["type": "string"]], ["keys"]),
            tool("scroll", "Scroll up or down, optionally inside the control with this id.",
                 ["direction": ["type": "string", "enum": ["up", "down"]], "id": id, "amount": ["type": "integer"]], ["direction"]),
            tool("open", "Open an app (app) or a web address (url).",
                 ["app": ["type": "string"], "url": ["type": "string"]]),
            tool("open_folder", "Open a folder in Finder.",
                 ["name": ["type": "string", "enum": ["Downloads", "Documents", "Desktop", "Home", "Applications"]]], ["name"]),
        ]
    }

    static func describe(_ name: String, _ args: [String: Any]) -> String {
        switch name {
        case "open": return "Opening \((args["app"] ?? args["url"]) as? String ?? "")"
        case "open_folder": return "Opening \(args["name"] as? String ?? "the folder")"
        case "press": return "Pressing \(args["keys"] as? String ?? "")"
        case "look": return "Looking at \(args["app"] as? String ?? "the window")"
        case "click": return "Clicking"
        case "type": return "Typing"
        case "scroll": return "Scrolling \(args["direction"] as? String ?? "")"
        default: return "Working"
        }
    }

    static func cut(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "\n…(cut)" : text
    }
}
