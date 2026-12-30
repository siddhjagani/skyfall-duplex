# Skyfall Duplex

A fork of [Skyfall](https://github.com/PycKamil/skyfall) (MIT / Apache-2.0) that uses
[MiniCPM-o 5.5](https://huggingface.co/openbmb/MiniCPM-o-5_5) as Skyfall's **real-time, full-duplex voice**.

- MiniCPM-o listens and talks continuously (you can interrupt it) and decides what to do.
- Every computer task goes to Skyfall's own request pipeline (`do_on_mac`), with Skyfall's bar, card,
  cursor and confirmations. Skyfall reports the outcome back and MiniCPM-o says what happened.
- Skyfall's own speech recognition and spoken replies are off in this build; the auto-updater is disabled.

Code: `swift/Sources/SkyfallApp/Duplex/` and a few lines in `App.swift` / `Updates.swift`.

## Settings (`defaults write io.github.siddhjagani.skyfall-duplex <key> <value>`)

| Key | Default | Meaning |
| --- | --- | --- |
| `skyfall.duplex.enabled` | `true` | Use MiniCPM-o as the voice |
| `skyfall.duplex.url` | `ws://127.0.0.1:8066/v1/realtime?model=MiniCPM-o-5.5&mode=audio&ref_audio_lang=en` | semantic-v5 realtime endpoint |
| `skyfall.duplex.sshHost` | empty | `user@host` to tunnel port 8066 from when it isn't reachable locally |

The MiniCPM-o engine runs separately (llama.cpp-omni with LES 2.0 plus a semantic-v5 gateway).
Builds: GitHub Actions on the public `xcode-27` runner (`.github/workflows/duplex.yml`).
