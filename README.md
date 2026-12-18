# Glimmer Launcher

A small native macOS app to **load, unload and configure Meta's Muse Glimmer models** on Apple silicon – no terminal commands to remember.

It drives Meta's official [`muse-inference`](https://github.com/meta-models/muse-inference) runtime and exposes the model as an **OpenAI-compatible API** for editors and coding agents (Zoo Code, Roo Code, Cline, Continue, Open WebUI, …).

> **Unofficial.** This project is not affiliated with, endorsed by or supported by Meta. "Muse Glimmer" is Meta's model; this is only a launcher for Meta's own runtime.

<p align="center"><img src="docs/screenshot.png" width="420" alt="Glimmer Launcher window"></p>

## Features

- **Load / Unload** with one click – unloading frees the RAM (~18 GB for Glimmer 1.5).
- **Model picker** – every Glimmer model Meta's runtime offers on Mac (Glimmer 1.5, Glimmer 1.0 variants). Switch between downloaded models or download new ones with live progress and cancel.
- **Live status** – running / loading / off, real RAM use, the model ID and context the server actually reports.
- **Engine settings** – context, reply limit, concurrency, prompt cache, DFlash-2 speculative decoding, 4-bit KV cache. Written to `glimmer.toml`, which stays the single source of truth (you can still edit it by hand).
- **Connection** – editable base URL (host/port) and API key with copy buttons. The API key is hidden by default and stored in the macOS Keychain.
- **Quits cleanly** – ⌘Q stops the server and its worker. Closing the window keeps the model running; click the Dock icon to bring it back.
- **Lightweight** – ~100 MB RAM, steady over time: no log kept in memory, status read via kernel calls instead of subprocesses, slow polling while the window is hidden.

## Requirements

- Apple silicon Mac (M-series)
- **macOS 26.2 or newer** (required by Meta's runtime)
- ~20 GB free disk space per model, 32 GB RAM or more recommended
- [`uv`](https://docs.astral.sh/uv/) to install the runtime; [`gh`](https://cli.github.com/) optional, for verifying Meta's package provenance

## Install

### 1. Install Meta's runtime

```sh
git clone https://github.com/FarerLander/glimmer-launcher.git
cd glimmer-launcher
./runtime/install-runtime.sh          # add --pull to also download Glimmer 1.5 (~16 GB)
```

This creates `~/Muse-Glimmer` with a Python environment, installs Meta's official macOS wheel (`muse-inference 0.1.0rc5`) straight from Meta's GitHub release, verifies its build provenance when `gh` is available, and copies `glimmer.toml` and `start.sh`. Existing settings are kept.

### 2. Install the app

Download **`Glimmer-Launcher-macOS.zip`** from [Releases](https://github.com/FarerLander/glimmer-launcher/releases), unzip it and move **Glimmer Launcher** to your Applications folder.

The app is ad-hoc signed, not notarized. On first launch macOS will block it:
open **System Settings → Privacy & Security**, scroll down and click **Open Anyway**. Or, in Terminal:

```sh
xattr -dr com.apple.quarantine "/Applications/Glimmer Launcher.app"
```

Prefer to build it yourself? See [Build from source](#build-from-source).

## Use

1. Open **Glimmer Launcher**.
2. Pick a model. If it is not downloaded yet, click **Download**.
3. Click **Load**. The status turns green after a few seconds.
4. Point your client at the server:

| Field    | Value                                                 |
| -------- | ----------------------------------------------------- |
| Provider | OpenAI Compatible                                     |
| Base URL | `http://127.0.0.1:8000/v1`                            |
| API key  | any value (the server does not check it)              |
| Model    | the **Model ID** shown in the app, e.g. `glimmer_1_5` |

## Settings

| Setting             | What it does                                                                        | Default |
| ------------------- | ----------------------------------------------------------------------------------- | ------- |
| Context             | Tokens per conversation                                                             | 128K    |
| Max. reply tokens   | Reply limit if the client sets none                                                 | 16384   |
| Concurrent requests | Parallel sessions; more uses more RAM                                               | 1       |
| Prompt cache        | Cached prompt prefixes – big speed-up for agents that resend the same system prompt | 8       |
| DFlash drafts       | Speculative tokens per step                                                         | 7       |
| DFlash-2            | Speculative decoding with Meta's draft model                                        | on      |
| 4-bit KV cache      | ~⅓ of the KV memory, enables 4-bit Helion attention                                 | on      |

Sampling (temperature etc.) comes from your client.

## Measured on a MacBook Pro M5 Pro, 64 GB

Glimmer 1.5, INT4 Metal export, DFlash-2 on, 4-bit KV cache, three coding prompts:

|                                     | Result                  |
| ----------------------------------- | ----------------------- |
| Decode speed                        | **41–44 tokens/s**      |
| Time to first token (short prompts) | 0.2–0.3 s               |
| RAM while loaded                    | ~18 GB                  |
| Model load time                     | ~3 s (after first load) |

For comparison, a 35B-A3B mixture-of-experts model runs considerably faster on the same machine; Glimmer 1.5 is a 30B dense model. Meta reports ~50–55 tokens/s on an M5 Max.

## Known limits (muse-inference 0.1.0rc5 on Mac)

- **Max context is 838,848 tokens (~819K), not 1M.** The Metal executor caps sequence storage at 4 GB; 1M fails with `sequence storage: allocation exceeds 4GB limit`. The 1M figure applies to Meta's CUDA builds. Glimmer 1.0 exports are limited to 128K; the app caps the context automatically.
- **Glimmer 1.5 is text-only on Mac.** Meta ships vision variants for CUDA and ROCm only so far. The recommended Glimmer 1.0 Mac variant (`…-text-image-dflash2-metal`) accepts images.
- **No API key enforcement** in `muse-inference`. Keep the host at `127.0.0.1` unless you trust your network.
- Chip-specific kernels are exported for the M5 Max; other chips use the generic Metal INT4 kernels.

## Files

| Path                          | Purpose                                                        |
| ----------------------------- | -------------------------------------------------------------- |
| `~/Muse-Glimmer/glimmer.toml` | Engine settings (the app edits this)                           |
| `~/Muse-Glimmer/start.sh`     | Starts the server with those settings – usable without the app |
| `~/Muse-Glimmer/serve.log`    | Server log of the current run ("Show log")                     |
| `~/.cache/huggingface/hub/`   | Downloaded models                                              |

## Build from source

Needs the Xcode Command Line Tools (`xcode-select --install`).

```sh
./build.sh            # → build/Glimmer Launcher.app
./build.sh --install  # also copies it to /Applications
./build.sh --zip      # also creates the release zip
```

The whole app is a single Swift file: [`Sources/main.swift`](Sources/main.swift) (SwiftUI + AppKit, no dependencies).

## Privacy

Everything runs locally. The app makes no network requests except to your local server and, when you click **Download**, Meta's runtime fetches model files from Hugging Face. No telemetry.

## License

Glimmer Launcher is released under the [MIT License](LICENSE).
Muse Glimmer model weights and `muse-inference` are published by Meta under Apache 2.0 with Meta's usage policy – see [Meta's model card](https://huggingface.co/meta-models/Muse-Glimmer-1.5-30B).
