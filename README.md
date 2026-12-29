<p align="center">
  <img src="assets/logo.png" width="108" alt="Blueski logo">
</p>

<h1 align="center">Blueski</h1>

<p align="center">
  Talk or type, and your computer does the work. A small native assistant for macOS (~9 MB, Swift and Rust) and Windows (Rust).
</p>

<p align="center">
  <a href="https://github.com/gvbytes/BlueSki/releases/latest">Download V1.1.0 (macOS & Windows)</a> ·
  <a href="#build-from-source">Build from source</a> ·
  <a href="windows/README.md">Windows guide</a> ·
  <a href="#inside-blueski">Screenshots</a> ·
  <a href="#what-is-tested">What is tested</a> ·
  <a href="docs/BENCHMARKS.md">Benchmarks</a> ·
  <a href="SECURITY.md">Security</a> ·
  <a href="docs/INTEGRATIONS.md">MCP setup</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

https://github.com/user-attachments/assets/5e3638f7-4983-4d76-8018-960926fdd03b

---

Blueski is a native macOS app built on AppKit/SwiftUI, ScreenCaptureKit, Apple Vision, Accessibility APIs, and a 15-tool Rust MCP server. There is no Electron wrapper and no Python needed just to run the app.

**On Windows**, Blueski is a separate app with the same features, written in Rust with UI Automation, Windows' own text recognition and a small WebView2 interface. It lives in [`windows/`](windows) and uses the same MCP server. Hold **Alt + Space** instead of Option + Space. The rest of this page describes the Mac app unless it says otherwise, and the [Windows guide](windows/README.md) lists what differs.

It sits under your notch (or top center) as a small orb. Hold **Option + Space**, say what you want, and let go. Simple things like opening apps/tabs, scrolling (`0 ms` partial smooth scroll + 10s scroll flow), snapping windows (`tile left`, `maximize`), volume/playback keys, copying links, or `"rewind that"` run locally right away without hitting a model. For harder tasks it keeps a live `ScreenCaptureKit` frame queue, streams actions line-by-line (plus buffered Turn-1 speculation), masks detected secrets/prompt injections before screenshots leave your Mac, and runs a Two-Tier safety check unless you turn on **Unleash**.

## What is tested

Right now I have only tested **Codex** (`codex app-server`) and **Antigravity** (`agy acp`) properly on my Mac, along with the local built-in commands and on-device live hand/face tracking.

**Claude Code** and the other providers wired into Settings (**Gemini**, **Gemini Live**, **OpenAI**, **OpenRouter**, **Ollama / LM Studio / vLLM**, and **Apple Intelligence**) are **not tested yet**. They build and pass offline unit/fixture checks, so any reviews, bug reports, or PRs if you test them on your own setup are very welcome.

**On Windows 11**, **Codex** and **Claude Code** have been tested with real accounts, along with the built-in commands, local Whisper speech and the desktop controls. **Antigravity**, **Gemini**, **OpenAI**, **OpenRouter**, local servers, real-account live voice, and a real microphone and camera are **not tested yet**.

## Inside Blueski

<table>
  <tr>
    <td width="50%"><img src="assets/screenshot-drawer.jpg" alt="Blueski orb and glass command drawer over Finder"></td>
    <td width="50%"><img src="assets/screenshot-settings.jpg" alt="Blueski Brain settings showing Antigravity, Claude Code, Codex, and API/local options"></td>
  </tr>
  <tr>
    <td align="center">Click the orb or tap Option + Space to open the command bar.</td>
    <td align="center">Switch between subscription CLIs (no API key), direct API keys, or local models.</td>
  </tr>
  <tr>
    <td width="50%" align="center"><img src="assets/windows-drawer.jpg" alt="Blueski orb and command drawer on Windows"></td>
    <td width="50%" align="center"><img src="assets/windows-settings.jpg" width="330" alt="Blueski Brain settings on Windows"></td>
  </tr>
  <tr>
    <td align="center">The drawer on Windows. Tap Alt + Space to open it.</td>
    <td align="center">The same brains and settings on Windows.</td>
  </tr>
</table>

## How it works

```mermaid
flowchart LR
    U[Voice or text] --> R{Local command or cached reflex?}
    R -->|Yes| D[Run directly on your computer]
    R -->|No| O[Read window controls, OCR and screen]
    O --> B[Chosen AI brain]
    B --> S[Safety check and mode gate]
    S --> D
    D -->|Fresh frame| V[Verify and cache repeatable steps]
```

### Four modes

- **Drive:** Moves the cursor, clicks, types, and sends shortcuts. Pauses right away if you move the mouse yourself, or stops completely if you press `Esc` twice.
- **Background:** Uses Accessibility directly on controls inside the target window without taking over your mouse pointer.
- **Guide:** Answers questions and draws floating highlight boxes, circles, arrows, or labels over a window without clicking anything.
- **Dry-run:** Shows the planned action so you can preview it without touching anything on screen.

Turn on **Private Session** (lock icon in the bar) whenever you do not want Blueski saving local reflexes, recent context, or per-app notes. Choose your **Safety Level** in Settings (**Balanced** default, **Strict**, or **Unleashed**) — Balanced stays out of your way on everyday shortcuts while still guarding password fields, payments, account deletion, `⌘Q`, and destructive shell commands.

## Supported brains

- **Subscription CLIs (no API key):** Codex (`codex app-server`), Antigravity (`agy acp`), Claude Code (`claude`)
- **API keys:** Gemini (including Gemini Live), OpenAI (Responses WebSocket + Realtime WebRTC `Opus`/`H.264`), OpenRouter
- **Local:** Ollama, LM Studio, vLLM, Apple Intelligence (Mac only, on macOS 26+ SDK builds)

## Voice, live tracking, and MCP

- **Downloadable on-device voice platforms:** Uses on-device **Apple Speech** out of the box, with one-click in-app downloads in **Settings → Voice** for **Local Whisper (MLX)** (Base EN, Small, Large v3 Turbo), **NVIDIA Parakeet TDT 0.6B v2 (MLX)**, and **Moonshine (ONNX)** (Base, Tiny) — all running locally with zero cloud audio transmission. On Windows, Whisper runs on your PC by default.
- **Live Vision tracking:** For requests like tracking fingers or pinning a floating label onto your forehead in a camera window, the model only picks a short rule once and Apple Vision handles the ~15 fps loop locally on your Mac. Windows uses MediaPipe, also locally.
- **15-tool Rust MCP server:** Bundled inside `Blueski.app` (`engine/src/main.rs`) so other MCP clients can inspect windows and run actions through the same permission and safety checks. See [docs/INTEGRATIONS.md](docs/INTEGRATIONS.md).

### Shortcuts

- **Hold `Option + Space`** (`Alt + Space` on Windows): Push-to-talk voice input
- **Tap `Option + Space`** (`Alt + Space` on Windows): Expand or collapse the drawer
- **Double-press `Esc`:** Emergency stop for any active run

## Download V1.1.0

Prebuilt binaries for **macOS** and **Windows** (with separate `SHA256SUMS-Mac.txt` and `SHA256SUMS-Windows.txt` checksums) are published together on [GitHub Releases](https://github.com/gvbytes/BlueSki/releases/latest).

| Platform | Recommended Download | Alternative | Requirements |
| :--- | :--- | :--- | :--- |
| **macOS** | `Blueski-1.1.0-Mac.dmg` | `Blueski-1.1.0-Mac.zip` or Homebrew Cask | macOS 14+ (Apple Silicon) |
| **Windows** | `Blueski-1.1.0-Windows.zip` *(includes `blueski.exe` + `blueski-mcp.exe`)* | `Blueski-1.1.0-Windows-x64.exe` *(standalone app)* | Windows 10 (19041+) / 11 (64-bit x86-64) |

### macOS

#### Recommended: Install via Homebrew Cask

If macOS blocks the direct DMG with an Apple verification warning, install via Homebrew instead:

```bash
brew tap gvbytes/blueski https://github.com/gvbytes/BlueSki
brew install --cask gvbytes/blueski/blueski
```

This pulls `Blueski-1.1.0-Mac.dmg`, installs `Blueski.app` into `/Applications`, and clears `com.apple.quarantine` so macOS lets it launch without Gatekeeper complaints. (To uninstall later: `brew uninstall --cask blueski`.)

#### Direct DMG / ZIP

Download `Blueski-1.1.0-Mac.dmg` or `Blueski-1.1.0-Mac.zip` (verified by `SHA256SUMS-Mac.txt`) from [Releases](https://github.com/gvbytes/BlueSki/releases/latest).

Because this build is not notarized with a paid Apple Developer ID yet, browsers tag downloaded files with `com.apple.quarantine`. If you download the DMG manually, drag **Blueski.app** into `/Applications` and clear the flag once in Terminal:

```bash
xattr -dr com.apple.quarantine /Applications/Blueski.app
```

Alternatively, open it once, go to **System Settings -> Privacy & Security**, and click **Open Anyway** (or build locally from source below).

### Windows

Download **`Blueski-1.1.0-Windows.zip`** (recommended — contains `blueski.exe`, `blueski-mcp.exe`, `README.md`, and `LICENSE`) or **`Blueski-1.1.0-Windows-x64.exe`** (standalone app without MCP) from [Releases](https://github.com/gvbytes/BlueSki/releases/latest), verified by `SHA256SUMS-Windows.txt`.

- Extract the zip to any folder and launch **`blueski.exe`** (statically linked MSVC runtime — no Visual C++ Redistributable required).
- Because the executable is not Authenticode-signed yet, Windows SmartScreen may show a warning on first run (**More info -> Run anyway**).
- Hold **Alt + Space** to talk, tap to open the drawer, and press **Esc** twice to stop. See [windows/README.md](windows/README.md) for details.

## Build from source

### macOS

Requires macOS 14+, Xcode / Swift Command Line Tools, and Rust (`cargo`). Tested on Apple Silicon.

```bash
git clone https://github.com/gvbytes/BlueSki
cd BlueSki

# Build Blueski.app and install it into /Applications
./scripts/install.sh --install-applications --open

# Or build right beside the repo without touching /Applications
./scripts/build.sh
open ../Blueski.app
```

When macOS asks for **Accessibility**, **Screen Recording**, **Microphone**, and **Speech Recognition**, grant them to **Blueski.app** (permissions given to Terminal or your editor do not apply to the app). To check everything from the command line:

```bash
/Applications/Blueski.app/Contents/MacOS/Blueski --doctor
```

Note on local signing: `./scripts/build.sh` creates a local signing identity (`scripts/local-identity.sh`) with Hardened Runtime so macOS keeps your permissions across rebuilds on your own Mac.

### Windows

Requires Windows 10 (build 19041) or later, Rust, Python, and the Visual Studio Build Tools with "Desktop development with C++".

```powershell
git clone https://github.com/gvbytes/BlueSki
cd BlueSki
.\windows\build.ps1 -Install
```

This adds Blueski to your Start menu. See the [Windows guide](windows/README.md) for everything else.

## Tests and benchmarks

```bash
./scripts/ci-check.sh
./scripts/test.sh --ui
./scripts/bridge-test.sh
./scripts/model-test.sh
./scripts/bench.sh
cargo test --locked --manifest-path engine/Cargo.toml
```

On Windows, run `.\windows\build.ps1 -Check`.

Details on local vs. live provider latency are in [docs/BENCHMARKS.md](docs/BENCHMARKS.md), and security boundaries are in [SECURITY.md](SECURITY.md).

## License

MIT. See [LICENSE](LICENSE).
