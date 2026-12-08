# TurnDown

[English](README_EN.md) | 简体中文

**TurnDown** 是一款轻量级 macOS 实时音频处理工具：当你一边听音乐，一边点开带 BGM 视频时，它可以**只抓取目标应用的音频并自动静音原声，实时消除视频里的背景音乐、保留清晰人声**，告别双重 BGM 冲突。

> 无需虚拟声卡驱动，基于 macOS 原生 `Core Audio Process Tap` + 本地 AI 推理。

---

## 核心特性

- **按应用精准抓取 + 自动静音原声**：只处理选中的 App，其他应用的音频完全不受影响。
- **双本地 AI 引擎热切换**：
  - **DeepFilterNet3**：内置免下载，低延迟低内存。
  - **MossFormer2-SE-48K**：48 kHz 语音增强模型，支持 App 内一键按需下载。
- **零毛刺实时 DSP 管线**：Rust 实现相位对齐干湿比混合、低切滤波、人声稳幅与防爆音淡入淡出。
- **原生菜单栏控制**：随时在顶部菜单栏切换引擎、切换预设（轻度 / 平衡 / 强力）或启停处理。

---

## 系统要求

- **macOS 15.0 及以上**（需要原生 Core Audio Process Tap 与 Swift Synchronization 支持）
- **Apple Silicon (M1 / M2 / M3 / M4)**

---

## 安装与使用

### 方式一：下载 `.dmg` 一键安装（推荐）

1. 前往 [Releases](../../releases) 下载最新的 `TurnDown-x.x.x-arm64.dmg`。
2. 双击打开 `.dmg`，将 **TurnDown.app** 拖入 `Applications` 文件夹。
3. **首次打开前**请在终端执行一次解除隔离属性命令：
   
   ```bash
   xattr -cr /Applications/TurnDown.app
   ```
4. 打开 **TurnDown**，在左侧选择正在播放视频的应用，点击 **「开始处理」**。
5. 首次点击时系统会弹窗请求 **“录屏与系统录音（System Audio Recording）”** 权限，允许后重新点击开始处理即可生效。

### 方式二：从源码编译打包

依赖环境：Xcode（Swift 6+）、Rust / Cargo。

```bash
git clone <your-repo-url>
cd turndown
./scripts/build_dmg.sh
```

脚本会自动完成：
1. 编译 `df-bridge` Rust Release 静态库；
2. 编译 `TurnDown.app` 并执行 Ad-hoc 签名；
3.  `dist/TurnDown-1.0.0-arm64.dmg`。

---

## 项目结构

```text
turndown/
├── df-bridge/                 # Rust 本地 AI 推理 & 实时后级 DSP 静态库
│   ├── include/df_bridge.h    # C FFI 头文件
│   └── src/
│       ├── lib.rs             # 统一 C 接口、DeepFilterNet3、Post-DSP（稳幅/高通/干湿比）
│       └── mossformer2.rs     # MossFormer2-SE-48K ONNX 滑窗流式推理
├── turndown/                  # macOS SwiftUI + Core Audio 原生客户端
│   ├── AudioAppDiscovery.swift
│   ├── ProcessTapEngine.swift # Core Audio Process Tap + 预缓冲门控
│   ├── RingBuffer.swift       # 无锁 SPSC 环形缓冲区
│   ├── ModelManager.swift     # 模型管理与按需下载
│   ├── TurnDownViewModel.swift
│   ├── ContentView.swift
│   └── MyApp.swift            # 主窗口 + 菜单栏
└── scripts/
    └── build_dmg.sh           # 一键 Release 构建与 DMG 打包脚本
```

---

## 开源致谢

- [DeepFilterNet3](https://github.com/Rikorose/DeepFilterNet) / [deep-filter-rt](https://crates.io/crates/deep-filter-rt) (MIT / Apache-2.0)
- [ClearerVoice-Studio MossFormer2_SE_48K](https://github.com/modelscope/ClearerVoice-Studio) & [Oulasong/MossFormer2_SE_48K-ONNX](https://huggingface.co/Oulasong/MossFormer2_SE_48K-ONNX) (Apache-2.0)
- [ort](https://github.com/pykeio/ort) (ONNX Runtime Rust Bindings, MIT / Apache-2.0)

## License

[MIT](LICENSE)
