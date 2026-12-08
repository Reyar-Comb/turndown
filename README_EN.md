# TurnDown

English | [简体中文](README.md)

**TurnDown** is a lightweight real-time macOS audio utility: when you're listening to music and open a video with background music (BGM), it **captures audio only from the selected app, automatically mutes its original output, and strips out the BGM in real time while preserving clear vocals** — ending double-BGM clashes for good.

> No virtual audio drivers required. Built on native macOS `Core Audio Process Tap` + on-device AI inference.

---

## Key Features

- **Per-App Audio Capture + Auto-Mute**: Processes only the app you select; your music player and all other apps remain completely untouched.
- **Hot-Swappable Local AI Engines**:
  - **DeepFilterNet3**: Built-in with zero download, ultra-low latency and minimal memory usage.
  - **MossFormer2-SE-48K**: 48 kHz speech enhancement model with one-click on-demand download inside the app.
- **Glitch-Free Real-Time DSP Pipeline**: Written in Rust with phase-aligned Dry/Wet mixing, high-pass filtering, vocal leveler, and anti-click fade-in/out.
- **Native Menu Bar Controls**: Switch engines, pick presets (Light / Balanced / Strong), or start/stop processing right from the menu bar.

---

## Requirements

- **macOS 15.0 or later** (requires native Core Audio Process Tap & Swift Synchronization)
- **Apple Silicon (M1 / M2 / M3 / M4)**

---

## Installation & Usage

### Option 1: Download `.dmg` (Recommended)

1. Download the latest `TurnDown-x.x.x-arm64.dmg` from [Releases](../../releases).
2. Open the `.dmg` and drag **TurnDown.app** into your `Applications` folder.
3. **Before launching for the first time**, clear the quarantine attribute in Terminal:

   ```bash
   xattr -cr /Applications/TurnDown.app
   ```

4. Launch **TurnDown**, select an app playing video audio on the left, and click **Start**.
5. On first use, macOS will prompt for **Screen & System Audio Recording** permission. Grant access and click **Start** again.

### Option 2: Build from Source

Prerequisites: Xcode (Swift 6+), Rust / Cargo.

```bash
git clone <your-repo-url>
cd turndown
./scripts/build_dmg.sh
```

The script automatically:
1. Builds the `df-bridge` Rust Release static library;
2. Builds `TurnDown.app` and applies ad-hoc code signing;
3. Packages `dist/TurnDown-1.0.0-arm64.dmg`.

---

## Project Structure

```text
turndown/
├── df-bridge/                 # Rust local AI inference & real-time Post-DSP static library
│   ├── include/df_bridge.h    # C FFI header
│   └── src/
│       ├── lib.rs             # Unified C API, DeepFilterNet3, Post-DSP (leveler/HPF/Dry-Wet)
│       └── mossformer2.rs     # MossFormer2-SE-48K ONNX sliding-window streaming engine
├── turndown/                  # Native macOS SwiftUI + Core Audio app
│   ├── AudioAppDiscovery.swift
│   ├── ProcessTapEngine.swift # Core Audio Process Tap + pre-roll jitter buffer
│   ├── RingBuffer.swift       # Lock-free SPSC ring buffer
│   ├── ModelManager.swift     # Model management & on-demand downloader
│   ├── TurnDownIcons.swift    # Animated menu bar & brand icons
│   ├── TurnDownViewModel.swift
│   ├── ContentView.swift
│   └── MyApp.swift            # Main window + menu bar extra
└── scripts/
    └── build_dmg.sh           # One-click Release build & DMG packager
```

---

## Credits

- [DeepFilterNet3](https://github.com/Rikorose/DeepFilterNet) / [deep-filter-rt](https://crates.io/crates/deep-filter-rt) (MIT / Apache-2.0)
- [ClearerVoice-Studio MossFormer2_SE_48K](https://github.com/modelscope/ClearerVoice-Studio) & [Oulasong/MossFormer2_SE_48K-ONNX](https://huggingface.co/Oulasong/MossFormer2_SE_48K-ONNX) (Apache-2.0)
- [ort](https://github.com/pykeio/ort) (ONNX Runtime Rust Bindings, MIT / Apache-2.0)

## License

[MIT](LICENSE)
