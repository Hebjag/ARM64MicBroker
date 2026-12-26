# ARM64MicBroker

A native **ARM** replacement for the Dictate IT / Swift `DeviceBroker` local microphone service, supporting both **Windows ARM64** (`.NET 8`) and **macOS Apple Silicon (`aarch64` / `arm64`)** laptops using their built-in microphone without external Olympus or Philips USB hardware.

## Supported Platforms
- **Windows ARM64 (`win-arm64`, Rust)** — Lightweight native Rust tray app (`SwiftBrokerWinArmRust/`)
- **Windows ARM64 (`win-arm64`, .NET 8)** — Native `.NET 8` WinForms tray app (`Arm64MicBroker/`)
- **macOS Apple Silicon (`aarch64` / `arm64`)** — Native Swift menu bar app (`MacMicBroker/`), tested for M-series Macs

## Features
- Local SignalR-compatible host on `http://127.0.0.1:5000`
- Compatible `/michub` SignalR endpoints plus lightweight stub hubs (`/spmhub`, `/pedalhub`, `/dvrhub`)
- Real-time 48 kHz mono 16-bit PCM capture, 20 ms Opus encoding, and Ogg/Opus packaging:
  - **Windows ARM64 (Rust):** `cpal` (WASAPI) + `opus2` (pure-Rust `mousiki` backend) & pure-Rust Ogg/Opus framing
  - **Windows ARM64 (.NET 8):** `NAudio` (`WaveInEvent`) + `Concentus` / `Concentus.Oggfile`
  - **macOS AArch64:** `CoreAudio` / `AVAudioEngine` + native `AudioToolbox` (`kAudioFormatOpus`) & pure-Swift Ogg/Opus framing
- Runs silently in the background with a **Windows system tray icon (Exit)** or **macOS top-right menu bar icon (Stop & Quit)**

## Project Structure
- `SwiftBrokerWinArmRust/` — Windows ARM64 native Rust tray application & SignalR server (~2.6 MB)
- `Arm64MicBroker/` — Windows ARM64 `.NET 8` tray application & SignalR server
- `MacMicBroker/` — macOS Apple Silicon (`aarch64` / `arm64`) Swift port & `.pkg`/`.dmg` installer builder
- `Installer/SetupApp/` — Standalone Windows ARM64 `.NET 8` GUI installer (`SwiftArm64MicBroker-Setup.exe`)
- `.github/workflows/release.yml` — Automated GitHub Actions release build for all three targets

## Downloads
Prebuilt releases for **Windows ARM64 (Rust)**, **Windows ARM64 (.NET 8)**, and **macOS Apple Silicon (`.pkg` and `.dmg`)** are published on the [Releases](https://github.com/Hebjag/ARM64MicBroker/releases) page.

## Build & Publish (Windows ARM64)
Requires [.NET 8 SDK (ARM64)](https://dotnet.microsoft.com/download/dotnet/8.0):

```powershell
dotnet publish Arm64MicBroker/Arm64MicBroker.csproj -c Release -r win-arm64 --self-contained true -o Arm64MicBroker/publish
```

## Build & Run (macOS Apple Silicon / M3)
Requires Xcode Command Line Tools (`swiftc`):

```bash
./MacMicBroker/build_app.sh
open MacMicBroker/build/SwiftMacMicBroker.app
```

To build the Apple Silicon installers (`.pkg` and `.dmg`):

```bash
./MacMicBroker/build_installer.sh
```

- Outputs `MacMicBroker/build/SwiftMacMicBroker-1.0.0-arm64.pkg` and `MacMicBroker/build/SwiftMacMicBroker-1.0.0-arm64.dmg`.
- Runs silently as a menu-bar-only app (`LSUIElement`) with a microphone icon in the top-right macOS menu bar and a **Stop & Quit** button.
