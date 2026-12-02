# ARM64MicBroker

A native **Windows ARM64** (`.NET 8`) replacement for the Dictate IT / Swift `DeviceBroker` local microphone service, built for laptops using the built-in microphone without external Olympus or Philips USB hardware.

## Features
- Native `win-arm64` ASP.NET Core SignalR host on `http://127.0.0.1:5000`
- Laptop microphone capture via `NAudio` (`WaveInEvent`, 48 kHz mono 16-bit PCM)
- Real-time 20 ms Opus encoding and Ogg/Opus packaging via `Concentus` & `Concentus.Oggfile`
- Compatible `/michub` SignalR endpoints plus lightweight stub hubs (`/spmhub`, `/pedalhub`, `/dvrhub`)
- Runs silently in the background (`WinExe`) with a system tray icon and **Exit** menu

## Project Structure
- `Arm64MicBroker/` — Main Windows ARM64 tray application & SignalR server
- `MacMicBroker/` — Native macOS Apple Silicon (`arm64`) Swift port with top-right menu bar icon
- `Installer/SetupApp/` — Standalone Windows ARM64 GUI installer (`SwiftArm64MicBroker-Setup.exe`)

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
