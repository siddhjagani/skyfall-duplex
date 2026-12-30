# Skyfall Duplex

A fork of [Skyfall](https://github.com/PycKamil/skyfall) (MIT / Apache-2.0) that uses
[MiniCPM-o 5.5](https://huggingface.co/openbmb/MiniCPM-o-5_5) as Skyfall's **real-time, full-duplex voice**.

- **Skyfall's own on-device speech recognition runs the requests.** It is accurate on exact words and starts
  deciding while you are still talking, so actions happen right after you finish.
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

The MiniCPM-o engine runs separately (llama.cpp-omni with LES 2.0 plus a semantic-v5 gateway).
Builds: GitHub Actions on the public `xcode-27` runner (`.github/workflows/duplex.yml`).
