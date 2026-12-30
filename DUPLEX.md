# Skyfall Duplex

A fork of [Skyfall](https://github.com/PycKamil/skyfall) (MIT / Apache-2.0) that uses
[MiniCPM-o 5.5](https://huggingface.co/openbmb/MiniCPM-o-5_5) as Skyfall's **real-time, full-duplex voice**.

- **Skyfall's own on-device speech recognition hears the requests** (Apple's recognizer).
- **A hosted planner decides the steps** (NVIDIA `thinkingmachines/inkling-2-mini` by default) and carries
  them out with Skyfall's own agent tools (look / click / type / press / scroll / open), which act on exactly
  the control named and keep Skyfall's confirmations for risky steps. Skyfall's local Gemma model is never
  loaded in this build.
- **MiniCPM-o is the voice.** It hears you full-duplex (you can interrupt it), and gets Skyfall's exact
  transcript (`[heard]`), progress (`[doing]`) and outcome (`[done]` / `[failed]` / `[confirm]`) as text events,
  so it acknowledges, reports results, and answers questions and chat. It never acts itself.
- While MiniCPM-o speaks, Skyfall leaves that sound out of its listening (the hook Skyfall's own spoken replies use),
  so the assistant's voice never becomes a request. Skyfall's own spoken replies are off; the updater is disabled.

Code: `swift/Sources/SkyfallApp/Duplex/` and a few lines in `App.swift` / `Updates.swift`.

## Settings (`defaults write io.github.siddhjagani.skyfall-duplex <key> <value>`)

| Key | Default | Meaning |
| --- | --- | --- |
| `skyfall.duplex.enabled` | `true` | Use MiniCPM-o as the voice |
| `skyfall.duplex.url` | `ws://127.0.0.1:8066/v1/realtime?model=MiniCPM-o-5.5&mode=audio&ref_audio_lang=en` | semantic-v5 realtime endpoint |
| `skyfall.duplex.sshHost` | empty | `user@host` to tunnel port 8066 from when it isn't reachable locally |
| `skyfall.duplex.plannerModel` | `thinkingmachines/inkling-2-mini` | Planner model (e.g. `nvidia/nemotron-3.5-lightning-30b-a3b`) |
| `skyfall.duplex.plannerURL` | `https://integrate.api.nvidia.com/v1/chat/completions` | OpenAI-compatible endpoint |
| `skyfall.duplex.plannerExtraBody` | `{"reasoning_effort":"low"}` | JSON merged into each request |

The planner's API key lives in the macOS Keychain (never in a file):
`security add-generic-password -s skyfall-duplex-nvidia -a planner -w` (it asks for the key).

The MiniCPM-o engine runs separately (llama.cpp-omni with LES 2.0 plus a semantic-v5 gateway).
Builds: GitHub Actions on the public `xcode-27` runner (`.github/workflows/duplex.yml`).

## Speech recognition: TinyASR

Skyfall Duplex adds TinyASR (github.com/dkaraush/tinyasr, Apache-2.0) as a speech engine: the English
model (~32 MB, ~100 MB of memory) ships inside the app. CI builds the pinned library and fetches the model.
Select it with `defaults write io.github.siddhjagani.skyfall-duplex skyfall.voiceEngine tinyASR`.
