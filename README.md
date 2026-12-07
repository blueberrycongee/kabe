# Kabe (壁)

**Native macOS Wallpaper Engine — Full Steam Workshop (Scene / Video / Web) Runtime powered by Metal.**

Kabe brings the Steam Workshop Wallpaper Engine ecosystem natively to Apple Silicon macOS (macOS 15+), combining **Windows-parity visual fidelity** across Scene (2D/3D), Video, and Web wallpapers with **ultra-low power consumption** and native AppKit/SwiftUI integration.

<p align="center">
  <img src="Samples/aurora-scene/preview.png" width="49%" alt="Kabe Metal Scene Renderer — Aurora Borealis" />
  <img src="Samples/reactive-web/preview.png" width="49%" alt="Kabe Reactive Web Engine — Aurora Resonance" />
</p>

---

## Highlights

- **Full Scene Engine (Metal)**:
  - `.pkg` / `.mpkg` (`PKGV0001`/`0002`/`0018`) memory-mapped VFS with traversal protection.
  - `.tex` (`TEXV0001`–`TEXV0005`, `TEXI`, `TEXB`, `TEXS`) with native Apple `Compression` raw LZ4 decoding, BC1/BC2/BC3/BC7/RGBA/RG88/R8 Metal uploads, sprite-sheet frame animations, and embedded PNG/JPG/MP4 textures.
  - `.mdl` / `.mdls` / `.mdla` (`MDLV0001`–`MDLV0023`) 3D meshes and Puppet Warp skeletal skinning (`g_Bones[128]`).
  - WPE GLSL/HLSL-dialect preprocessor (`#include`, `[COMBO]`, `[MATERIAL]`) → **Metal Shading Language (MSL)** transpiler with `MTLBinaryArchive` / `.metallib` disk caching, plus optional `glslangValidator` + `spirv-cross` CLI fallback.
  - **37 built-in MIT-compatible Effects** (`waterwaves`, `waterripple`, `foliage`, `bloom`, `godrays`, `shake`, `blur`, `fire`, `clouds`, `depthparallax`, `cursorripple`, etc.) and 9 base shaders so Workshop scenes run out-of-the-box even without a Windows Steam install (official `assets/` automatically takes precedence when configured).
  - Full 2D/3D particle system (emitters, initializers, operators, sprite/trail/rope renderers, cursor-locked control points), FP16 HDR Bloom, 9 blend modes, camera parallax/shake, CoreText dynamic text layers, and **JavaScriptCore SceneScript VM**.
- **Zero-Copy Hardware Video Engine**:
  - `AVFoundation` / `VideoToolbox` → `CVMetalTextureCache` zero-copy pipeline for MP4 / MOV / M4V (H.264 / HEVC / ProRes / AV1) with seamless `AVPlayerLooper` looping.
  - Streaming `FFmpeg` decoder for WebM (VP8/VP9/AV1) & MKV backed by reusable `CVPixelBufferPool`, terminating child processes immediately on pause.
- **Full Web Wallpaper Engine (`WKWebView`)**:
  - Custom `kabe-local://` `WKURLSchemeHandler` with MIME & HTTP Range support (eliminates `file://` CORS issues).
  - Full `window.wallpaperPropertyListener` (`applyUserProperties`, `applyGeneralProperties`, `setPaused`), `window.wallpaperRegisterAudioListener` (128-bin stereo spectrum), media hooks, cursor event forwarding, and RAF pause hooks.
- **Real-Time System Audio Reactivity**:
  - `ScreenCaptureKit` system audio capture (excluding Kabe's own audio) + `Accelerate` vDSP 16/32/64-bin logarithmic stereo FFT + `AVAudioEngine` multi-track scene sound layers.
- **macOS Desktop Integration & Power Governance**:
  - Multi-display independent/span/clone desktop windows anchored at `CGWindowLevelForKey(.desktopWindow)` with `.canJoinAllSpaces`, `.stationary`, and `.ignoresCycle`.
  - Per-display fullscreen and window-occlusion detection (`CGWindowListCopyWindowInfo`), app rules (`.alwaysPause` / `.alwaysIgnore` / `.keepRunning`), Low Power Mode & battery FPS throttling, lock-screen suspension, and automatic audio muting when other apps play sound.
  - **Pause truly suspends**: `MTKView`, embedded scene video decoders, scene sound engines, video decoders, WebView RAF hooks, and global mouse monitors all pause cleanly.

---

## Performance Benchmarks (Apple Silicon M5, Release Build)

Measured via `kabe-cli benchmark Samples/aurora-scene --width 1920 --height 1080 --frames 120` (multi-layer 1080p Scene with `waterwaves`, `tint`, additive glow, HDR Bloom, 180+ active particles, mouse parallax, and live SceneScript clock text):

| Metric | Measured Result |
|---|---|
| Throughput (1080p, unthrottled) | **474.35 FPS** (120 frames in 0.253 s) |
| CPU Frame Encode Time (P50 / P95) | **0.514 ms / 0.602 ms** (~3% single core at 60 FPS) |
| GPU Frame Time (P50 / P95) | **1.005 ms / 1.189 ms** (~6% GPU budget at 60 FPS) |
| Physical Memory Footprint | **187.6 MB** |

---

## Architecture

Kabe is structured as a strict Swift 6 acyclic multi-module package (see [ARCHITECTURE.md](ARCHITECTURE.md)):

| Module | Responsibility |
|---|---|
| `KabeCore` | VFS, `.pkg`/`.mpkg` mmap parser & writer, `project.json` & user properties, Workshop scanner, `KabeConfigStore` |
| `KabeAssets` | `.tex` (`TEXV0001`–`0005` + LZ4 + BC/PNG/MP4 + sprites + Metal upload), `.mdl`/`.mdls`/`.mdla` skeletal pose evaluator |
| `KabeShader` | WPE preprocessor, GLSL→MSL transpiler, `ShaderCompiler` (`MTLBinaryArchive` cache), 37 built-in effects |
| `KabeScript` | JavaScriptCore SceneScript VM (`Vec2/3/4`, `Mat4`, `WEMath`, `WEColor`, `engine`, `thisScene`, `thisLayer`, `input`, `shared`, `localStorage`) |
| `KabeAudio` | `Accelerate` vDSP FFT spectrum analyzer, `ScreenCaptureKit` system audio capture, `AVAudioEngine` sound layers |
| `KabeVideo` | `AVFoundation`/VideoToolbox `CVMetalTextureCache` zero-copy player + `FFmpeg` WebM/MKV decoder |
| `KabeScene` | Metal Render Graph, Effects pipeline, HDR Bloom, 2D/3D particles, Puppet Warp skinning, Text, `HeadlessSceneRenderer` |
| `KabeWeb` | Transparent `WKWebView` engine, `kabe-local://` scheme handler, `wallpaperPropertyListener` & 128-bin audio JS bridge |
| `KabeDesktop` | Multi-display desktop windows, per-display fullscreen/occlusion/battery power monitor, global input tracker, telemetry, coordinator |
| `KabeApp` | Native macOS SwiftUI Control Center & Menu Bar app (`Kabe.app`) |
| `kabe-cli` | CLI for scanning, inspecting, unpacking, shader compiling, headless PNG rendering, benchmarking, and running wallpapers |

---

## Quick Start

### Requirements
- Apple Silicon Mac (M1 or later)
- macOS 15.0+
- Xcode 16+ / Swift 6.0+
- Optional: `xcodegen` (for generating `Kabe.app`), `ffmpeg` (for WebM/MKV playback)

### Build & Run Tests

```bash
swift build
swift test
```

All **147 automated tests** (120 XCTest + 27 Swift Testing, including real Metal shader compilation, ABI readback, headless scene pixel assertions, H.264/VP9 video decoding, vDSP FFT verification, WebKit bridge, and multi-display power policies) pass with zero warnings.

### Build Native `Kabe.app`

```bash
xcodegen generate
xcodebuild -project Kabe.xcodeproj -scheme Kabe -configuration Release CODE_SIGNING_ALLOWED=NO build
```

### Try the Included Open-Source Samples via `kabe-cli`

```bash
# Scan bundled samples (or your local Steam Workshop 431960 directory)
swift run kabe-cli scan Samples

# Run a Scene or Web wallpaper directly on your macOS desktop
swift run kabe-cli run Samples/aurora-scene
swift run kabe-cli run Samples/reactive-web

# Render a 1080p PNG offscreen with Metal
swift run kabe-cli render Samples/aurora-scene --output aurora.png --width 1920 --height 1080 --frames 30

# Benchmark Metal performance on your Mac
swift run -c release kabe-cli benchmark Samples/aurora-scene --width 1920 --height 1080 --frames 120

# Inspect packages, textures, models, or compile shaders on Metal
swift run kabe-cli inspect Samples/aurora-scene
swift run kabe-cli list-builtin-effects
swift run kabe-cli compile-shader shaders/effects/waterwaves.vert shaders/effects/waterwaves.frag
swift run kabe-cli audio-check
```

### Using Steam Workshop Wallpapers

1. Point Kabe (via **Kabe.app → Settings** or `kabe-cli scan <dir>`) to your Steam Workshop folder (`steamapps/workshop/content/431960`), or drag-and-drop any wallpaper folder into the library.
2. Optionally point Kabe to your official Wallpaper Engine `assets/` folder for 100% original built-in shaders; if omitted, Kabe automatically uses its built-in MIT-compatible shader & 37-effect library.
3. Need to fetch a subscribed Workshop item from macOS? Use the built-in **SteamCMD Assistant** inside `Kabe.app`.

---

## License

MIT — see [LICENSE](LICENSE).
