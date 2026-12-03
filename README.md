# LocalModelManager — Native macOS SwiftUI Control Center for Local LLMs

![Swift](https://img.shields.io/badge/Swift-6%20SwiftUI%20%2B%20AppKit-F05138?logo=swift&logoColor=white)
![Platform](https://img.shields.io/badge/Platform-macOS%20Apple%20Silicon-000000?logo=apple)
![Runtimes](https://img.shields.io/badge/Runtimes-llama--server%20%7C%20Ollama%20%7C%20GGUF-2ea44f)
![License](https://img.shields.io/badge/license-MIT-blue)

A lightweight, zero-dependency native SwiftUI macOS desktop application for discovering, launching, and managing local quantized **GGUF** models (`llama-server`), **Ollama** services, and agent runtime endpoints on Apple Silicon — with live unified memory telemetry and one-click RAM release.

<p align="center">
  <img src="docs/assets/local-model-manager.png" alt="LocalModelManager Native SwiftUI Control Center on Apple Silicon" width="760">
</p>

## Key Features

- **Unified Memory Telemetry**: Real-time macOS RAM utilization meter (`used / total GB`) with a single-click **Stop All (Release RAM)** safety button to reclaim GPU/unified memory instantaneously.
- **GGUF / `llama-server` Orchestration**: Auto-discovers `.gguf` weights in `~/models/`, exposes configurable reasoning-effort presets and context-window lengths (e.g., 64K), and surfaces the active local OpenAI-compatible endpoint (`127.0.0.1:8088`).
- **Ollama Service Control**: Live status monitoring and start/stop controls for local Ollama daemons.
- **Agent Quick-Launch Integration**: One-click wiring into local AI agent workflows and real-time `llama-server.log` streaming viewer.
- **Zero External Dependencies**: Compiled directly with `swiftc` against system `SwiftUI` and `AppKit` frameworks, generating a standalone `.app` bundle and programmatic `AppIcon.icns`.

## Build & Install

```bash
chmod +x build.sh
./build.sh
open /Applications/LocalModelManager.app
```

> **Requirements**: macOS 14+ (Apple Silicon recommended), Xcode Command Line Tools (`swiftc`), and `llama.cpp` (`llama-server`) / `ollama` installed in PATH.
