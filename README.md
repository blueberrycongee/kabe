# Kabe (壁)

**Native macOS Wallpaper Engine — Full Steam Workshop (Scene / Video / Web) Runtime powered by Metal.**

Kabe brings the full Steam Workshop Wallpaper Engine ecosystem natively to macOS (Apple Silicon) with Windows-parity visuals and ultra-low power consumption.

## Features

- **Scene Wallpapers (Metal)**: Full 2D/3D scene graph, `.pkg` VFS, `.tex` (`TEXV0001`–`TEXV0005` + LZ4 + DXT/BC + sprite animations), `.mdl`/`.mdls`/`.mdla` skeletal puppet warp & 3D meshes, WPE GLSL → Metal shader transpilation with `MTLBinaryArchive` caching, 35+ built-in MIT-compatible effects, 2D/3D particle systems, HDR bloom, camera parallax/shake, and JavaScriptCore-powered SceneScript.
- **Video Wallpapers (VideoToolbox + FFmpeg)**: Zero-copy hardware-decoded MP4/MOV/M4V via `AVFoundation`/`CVMetalTextureCache`, plus WebM (VP8/VP9/AV1) & MKV decoding, seamless looping, playback speed, audio control, and color management.
- **Web Wallpapers (WKWebView)**: Full HTML5/WebGL/Canvas wallpapers with `wallpaperPropertyListener`, `wallpaperRegisterAudioListener`, media hooks, custom local scheme handler (zero CORS issues), and global cursor forwarding.
- **Audio Reactivity**: System audio capture via CoreAudio Process Tap / ScreenCaptureKit with Accelerate vDSP 16/32/64-bin real-time FFT spectrum, plus `AVAudioEngine` sound layers.
- **macOS Native & Low Power**: Multi-display independent/span assignment, desktop window level (`CGWindowLevelForKey(.desktopWindow)`) compatible with Spaces & Mission Control, automatic pause on fullscreen/occluded desktop, battery & Low Power Mode FPS throttling, and near-0% CPU/GPU overhead when paused.

## Architecture

See [ARCHITECTURE.md](ARCHITECTURE.md) for the complete module design, binary format specs, Metal shader conventions, and testing harness.

## Quick Start

```bash
swift build
swift test
swift run kabe-cli --help
```

## License

MIT
