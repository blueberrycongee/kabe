# Kabe (壁)

**专为 Apple Silicon macOS 打造的原生动态壁纸引擎，兼容 Steam 创意工坊 Wallpaper Engine 壁纸。**

*Native macOS Wallpaper Engine runtime — built in pure Swift 6 + Metal for extreme performance and minimal battery impact.*

<p align="center">
  <img src="Samples/aurora-scene/preview.png" width="49%" alt="Kabe Metal Scene Renderer — Aurora Borealis" />
  <img src="Samples/reactive-web/preview.png" width="49%" alt="Kabe Reactive Web Engine — Aurora Resonance" />
</p>

---

## 核心特性

- **极致性能，低占用不掉电**
  - 纯原生 Swift + Metal 构建，安装包仅 **14 MB**，不含 Electron / Chromium 壳层。
  - 播放 1080p 交互式场景壁纸时，单帧 CPU 编码耗时仅 **0.24–0.48 ms**（60 FPS 下仅占约 2%–3% 单核）。
  - 切换至其他应用窗口、全屏、遮挡或锁屏时真正挂起渲染与解码，后台静默占用 **0.0% CPU**。
- **开箱即用，告别「下载一个错一个」**
  - 完整兼容 **场景（Scene）**、**视频（Video）**、**网页（Web）** 三大类壁纸。
  - 内置 37+ 常见特效与基础着色器，无需 Windows 版共享资源目录即可直接运行绝大多数创意工坊壁纸；也支持关联官方 `assets/` 目录。
  - 内置工坊组件路径自动重映射与单图层/单特效/单脚本故障隔离，单个坏部件不会导致整张壁纸无法打开。
- **为 macOS 单屏与多屏工作流设计**
  - **前台应用自动暂停（默认开启）**：在笔记本单屏用浮窗软件办公时，背后壁纸自动定格不干扰视线；点一下桌面空白处即刻恢复流动；在 Kabe 窗口内选壁纸时保持实时预览。
  - **灵活的多屏控制**：支持多显示器独立壁纸、跨屏拼接或镜像，独立按屏检测全屏与遮挡。
  - **原生 macOS 体验**：菜单栏快捷控制、壁纸属性实时调节、定时轮播、收藏管理、开机自启。
- **应用内逛 Steam 创意工坊**
  - 内置创意工坊浏览页与 Steam 下载助手，登录已购 Wallpaper Engine 的 Steam 账号即可直接搜索、下载并一键设为壁纸。

---

## 我们支持什么

| 类别 | 支持范围 |
|---|---|
| **场景壁纸 (Scene)** | 2D/3D 图层、水波/波纹/景深/色散/模糊/发光/胶片颗粒等特效、2D/3D 粒子系统（雨雪/火焰/烟雾/星尘/鼠标跟随）、骨骼蒙皮动画（Puppet Warp）、实时时钟与动态文字、鼠标视差与点击交互、音频频谱响应、昼夜自动切换、内嵌 4K 视频纹理 |
| **视频壁纸 (Video)** | MP4、MOV、M4V（H.264 / HEVC / ProRes / AV1 硬件解码无缝循环），以及 WebM（VP8/VP9/AV1）与 MKV 流式播放 |
| **网页壁纸 (Web)** | HTML/CSS/JS 交互式壁纸、音频可视化频谱、自定义参数实时同步、鼠标事件转发、暂停时自动冻结动画 |
| **系统音频响应** | 捕获 macOS 系统播放音频驱动壁纸频谱与特效（自动排除 Kabe 自身声音），支持其他应用发声时自动静音壁纸 |
| **节能与防打扰** | 前台应用获得焦点 / 全屏 / 桌面被遮挡 / 低电量模式 / 锁屏与息屏分别可设为「暂停 / 降帧 / 继续」，电池模式下可独立限帧与缩放渲染分辨率 |
| **导入方式** | 内置 Steam 创意工坊直接下载、自动扫描本地 Steam 431960 目录、自定义文件夹扫描、直接拖入壁纸文件夹 |

---

## 快速开始

### 系统要求
- Apple Silicon Mac（M1 及以上）
- macOS 15.0+
- 从源码构建需要 Xcode 16+ / Swift 6.0+（可选：`xcodegen` 用于打包 `Kabe.app`，`ffmpeg` 用于 WebM/MKV 播放）

### 构建并安装 `Kabe.app`

```bash
git clone https://github.com/blueberrycongee/kabe.git
cd kabe

# 构建并安装到 /Applications/Kabe.app
./scripts/release_notarize.sh --install --skip-notarize
```

或者直接用 `xcodegen` + `xcodebuild` 本地构建：

```bash
xcodegen generate
xcodebuild -project Kabe.xcodeproj -scheme Kabe -configuration Release CODE_SIGNING_ALLOWED=NO build
```

### 体验内置开源示例（无需 Steam）

```bash
# 直接在桌面运行内置极光场景或音频响应网页示例
swift run kabe-cli run Samples/aurora-scene
swift run kabe-cli run Samples/reactive-web
```

---

## 实测性能与实际占用

以下数据均在 **Apple Silicon M5 / macOS / Release 构建** 上实测获得，未做任何裁剪或伪造。

### 日常占用概览

| 指标 | 实测结果 | 说明 |
|---|---|---|
| 应用体积（`Kabe.app`） | **14 MB** | 纯原生 Swift + Metal，无 Electron / CEF 运行时 |
| 前台办公自动暂停时 | **0.0% CPU / ~167 MB 内存** | `ps` 实测驻留 `Kabe.app`，渲染器与解码器完全挂起 |
| 1080p 常规场景 @ 60 FPS | **CPU 0.24–0.48 ms / GPU 0.9–1.9 ms** | 仅占单帧预算（16.67 ms）的约 **1.5%–3% CPU**、**5%–11% GPU** |
| 4K 交互场景（3840×2160） | **CPU 0.29 ms / GPU 3.27 ms** | 极限吞吐可达 **198 FPS**，轻松稳跑 60/120 Hz 显示屏 |

### 多场景实测基准（`kabe-cli benchmark`，Release 构建）

| 测试场景 | 分辨率 | 极限吞吐 | CPU P50 / P95 | GPU P50 / P95 | 物理内存 |
|---|---|---:|---:|---:|---:|
| `Samples/aurora-scene`（内置极光：水波 + 发光 + Bloom + 180 粒子 + 实时时钟） | 1920×1080 | **134.1 FPS** | 0.242 / 0.386 ms | 1.024 / 3.526 ms | 187.2 MB |
| `Samples/aurora-scene`（4K 压力测试） | 3840×2160 | **198.5 FPS** | 0.292 / 0.386 ms | 3.270 / 5.306 ms | 375.0 MB |
| Steam 工坊：`Rebecca At Bar`（色散 + 高斯模糊 + 实时时钟 + 64 柱频谱） | 1920×1080 | **447.3 FPS** | 0.418 / 0.938 ms | 0.895 / 3.352 ms | 208.7 MB |
| Steam 工坊：`THEATER KOBENI`（骨骼蒙皮 + 多重特效 + 音频响应） | 1920×1080 | **189.2 FPS** | 0.479 / 0.618 ms | 1.864 / 3.316 ms | 199.9 MB |
| Steam 工坊：`rain`（水面涟漪 + 4 层暴雨粒子 + 折射 + 合成层） | 1920×1080 | **139.8 FPS** | 0.919 / 1.507 ms | 3.651 / 5.103 ms | 238.0 MB |

你可以在自己的 Mac 上直接复现：

```bash
swift run -c release kabe-cli benchmark Samples/aurora-scene --width 1920 --height 1080 --frames 180
swift run -c release kabe-cli benchmark Samples/aurora-scene --width 3840 --height 2160 --frames 120
```

---

## 底层实现原理

Kabe 采用干净无环的 Swift 6 多模块架构（详见 [ARCHITECTURE.md](ARCHITECTURE.md)），从零用 MIT 协议独立实现 Wallpaper Engine 运行时规范，不依赖任何 Windows 转译层或 GPL 代码。

### 1. 原生 Metal 场景渲染管线（`KabeScene` / `KabeShader` / `KabeAssets`）
- **资产零拷贝读取**：`.pkg` / `.mpkg` 归档使用内存映射（`mmap`）虚拟文件系统并做路径穿越校验；`.tex`（`TEXV0001`–`TEXV0005`）通过 Apple 原生 `Compression` 解码 LZ4，直接上传 BC1/BC2/BC3/BC7/RGBA/RG88/R8 压缩格式到 Metal 纹理，并支持精灵图帧动画与内嵌 PNG/JPG/4K MP4 视频纹理；`.mdl` / `.mdls` / `.mdla` 支持 128 骨骼矩阵（`g_Bones[128]`）实时蒙皮。
- **着色器转译与管线缓存**：将 Wallpaper Engine 的 GLSL/HLSL 混合方言（`#include`、`[COMBO]`、`[MATERIAL]`、HLSL 混合向量宽度截断、双参 `atan` 等）直接转译为原生 **Metal Shading Language (MSL)**，配合 `MTLBinaryArchive` 磁盘二进制缓存实现二次秒开；同时保留可选的 `glslangValidator` + `spirv-cross` 回退路径。
- **高性能渲染图**：简单无特效图层直接走硬件混合 Fast Path 跳过离屏 FBO；后处理与局部特效采用纹理池复用与 FP16 HDR Bloom，Apple Silicon 上深度缓冲自动使用 `memoryless` 零显存占用；对异常图层、特效和脚本做独立故障隔离，确保单点异常不拖垮整张壁纸。

### 2. SceneScript v2 脚本虚拟机（`KabeScript`）
- 基于 macOS 原生 **JavaScriptCore**，提供完整的 `Vec2/3/4`、`Mat4`、`WEMath`、`WEColor`、`WEVector`、`engine`、`thisScene`、`thisLayer`、`thisEffect`、`input`、`shared`、`localStorage` 与音频缓冲接口。
- 支持 `engine.registerAsset()`、`engine.timeOfDay`、`layer.getVideoTexture()`、`thisScene.getInitialLayerConfig()`、`thisScene.createLayer(config)` 动态图层克隆、`__workshopId` 工坊预设路径重映射，以及 `scriptProperties` 内的用户属性实时联动。

### 3. 硬件视频、网页与实时音频（`KabeVideo` / `KabeWeb` / `KabeAudio`）
- **视频引擎**：MP4 / MOV / M4V 走 `AVFoundation` / `VideoToolbox` → `CVMetalTextureCache` 零拷贝金属纹理通道，大体积 `.tex` 内嵌 4K 视频自动落盘 `mmap` 避免常驻百兆堆内存；WebM / MKV 由流式 `FFmpeg` 解码到可复用 `CVPixelBufferPool`，暂停瞬间终止子进程。
- **网页引擎**：基于透明 `WKWebView` 与自定义 `kabe-local://` `WKURLSchemeHandler`（支持 MIME 与 HTTP Range，避免 `file://` CORS 报错），完整桥接 `wallpaperPropertyListener`、128 频段音频回调、鼠标交互和 `requestAnimationFrame` 暂停钩子。
- **系统音频**：通过 `ScreenCaptureKit` 采集系统音频（排除 Kabe 自身），经 `Accelerate` vDSP 计算 16/32/64 频段对数立体声 FFT；场景内音效由 `AVAudioEngine` 多轨混音驱动。

### 4. 事件驱动桌面集成与电源治理（`KabeDesktop` / `KabeApp`）
- 桌面窗口锚定在 `CGWindowLevelForKey(.desktopWindow)`，配合 `.canJoinAllSpaces`、`.stationary`、`.ignoresCycle` 无缝融入全桌面与多空间。
- 电源与焦点监控完全由 `NSWorkspace`、锁屏/息屏、电源状态通知事件驱动（零高频轮询），结合 `CGWindowListCopyWindowInfo` 精确识别前台焦点窗口、点击桌面空白处（避免误判后台访达窗口）、全屏与遮挡状态；暂停时同时停掉 Metal 渲染循环、视频解码器、网页动画、场景音频与全局鼠标监听。

### 模块一览

| 模块 | 职责 |
|---|---|
| `KabeCore` | 虚拟文件系统（VFS）、`.pkg`/`.mpkg` 解析、项目与用户属性配置、工坊扫描与 Steam 下载服务 |
| `KabeAssets` | `.tex` 纹理与视频流解析上传、`.mdl`/`.mdls`/`.mdla` 3D 网格与骨骼动画 |
| `KabeShader` | WPE 预处理、GLSL/HLSL → MSL 转译、`MTLBinaryArchive` 编译缓存、37+ 内置 MIT 特效 |
| `KabeScript` | JavaScriptCore SceneScript v2 运行时与标准库 |
| `KabeAudio` | `ScreenCaptureKit` 系统音频采集、`Accelerate` vDSP FFT、`AVAudioEngine` 场景音效 |
| `KabeVideo` | `VideoToolbox` 零拷贝视频播放 + `FFmpeg` WebM/MKV 流式解码 |
| `KabeScene` | Metal 渲染图、特效链、HDR Bloom、2D/3D 粒子、骨骼蒙皮、文字渲染、离屏渲染器 |
| `KabeWeb` | 透明 `WKWebView` 运行时、`kabe-local://` 协议与 WPE JS 桥接 |
| `KabeDesktop` | 多屏桌面窗口管理、前台焦点/全屏/遮挡/电源状态机、全局输入与性能遥测 |
| `KabeApp` | 原生 SwiftUI 控制中心、创意工坊浏览页与菜单栏应用（`Kabe.app`） |
| `kabe-cli` | 命令行工具（扫描、解包、着色器编译、离屏出图、性能压测、音频自检、直接运行） |

### 开发者与测试

```bash
# 运行全部 240 项自动化测试（Metal 着色器编译、离屏像素验证、视频解码、FFT、脚本与电源策略）
swift test

# 常用 CLI 调试命令
swift run kabe-cli scan Samples
swift run kabe-cli render Samples/aurora-scene --output aurora.png --width 1920 --height 1080 --frames 30
swift run kabe-cli inspect Samples/aurora-scene
swift run kabe-cli audio-check
```

---

## 开源协议

MIT License — 详见 [LICENSE](LICENSE)。
