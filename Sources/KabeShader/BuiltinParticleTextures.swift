import Foundation

/// Original MIT procedural particle textures and TEXS0003 multi-frame spritesheets.
/// Provides high-craft organic fallbacks for common Wallpaper Engine built-in particle
/// assets (ash/debris flakes, tumbling petals/leaves, fBm fog clouds, flame plumes,
/// seamless smoky rope ribbons, raindrops, luminous bokeh/spark halos, and light shafts)
/// when official Steam `assets/` are not installed.
enum BuiltinParticleTextures {
    // MARK: - Deterministic Smooth Noise (Value Noise + fBm)

    @inline(__always)
    private static func hash2D(_ ix: Int, _ iy: Int, _ seed: UInt32) -> Double {
        var h = UInt32(bitPattern: Int32(ix)) &* 374761393
        h &+= UInt32(bitPattern: Int32(iy)) &* 668265263
        h ^= seed &* 2246822519
        h = (h ^ (h >> 13)) &* 1274126177
        h ^= h >> 16
        return Double(h & 0x00FF_FFFF) / Double(0x0100_0000)
    }

    @inline(__always)
    private static func fade(_ t: Double) -> Double {
        t * t * t * (t * (t * 6.0 - 15.0) + 10.0)
    }

    @inline(__always)
    private static func valueNoise(_ x: Double, _ y: Double, seed: UInt32) -> Double {
        let fx = floor(x), fy = floor(y)
        let ix = Int(fx), iy = Int(fy)
        let u = fade(x - fx), v = fade(y - fy)
        let n00 = hash2D(ix, iy, seed)
        let n10 = hash2D(ix + 1, iy, seed)
        let n01 = hash2D(ix, iy + 1, seed)
        let n11 = hash2D(ix + 1, iy + 1, seed)
        let nx0 = n00 + (n10 - n00) * u
        let nx1 = n01 + (n11 - n01) * u
        return nx0 + (nx1 - nx0) * v
    }

    @inline(__always)
    private static func periodicNoiseY(_ x: Double, _ y: Double, periodY: Int, seed: UInt32) -> Double {
        let fx = floor(x), fy = floor(y)
        let ix = Int(fx)
        let iy0 = ((Int(fy) % periodY) + periodY) % periodY
        let iy1 = (iy0 + 1) % periodY
        let u = fade(x - fx), v = fade(y - fy)
        let n00 = hash2D(ix, iy0, seed)
        let n10 = hash2D(ix + 1, iy0, seed)
        let n01 = hash2D(ix, iy1, seed)
        let n11 = hash2D(ix + 1, iy1, seed)
        let nx0 = n00 + (n10 - n00) * u
        let nx1 = n01 + (n11 - n01) * u
        return nx0 + (nx1 - nx0) * v
    }

    private static func fbm(_ x: Double, _ y: Double, octaves: Int = 5, seed: UInt32 = 17) -> Double {
        var sum = 0.0, amp = 0.5, freq = 1.0, norm = 0.0
        for o in 0..<octaves {
            sum += valueNoise(x * freq, y * freq, seed: seed &+ UInt32(o * 97)) * amp
            norm += amp
            amp *= 0.5
            freq *= 2.02
        }
        return sum / max(1e-6, norm)
    }

    private static func periodicFbmY(_ x: Double, _ y: Double, basePeriodY: Int, octaves: Int = 4, seed: UInt32 = 31) -> Double {
        var sum = 0.0, amp = 0.5, scale = 1, norm = 0.0
        for o in 0..<octaves {
            let f = Double(scale)
            sum += periodicNoiseY(x * f, y * f, periodY: basePeriodY * scale, seed: seed &+ UInt32(o * 131)) * amp
            norm += amp
            amp *= 0.5
            scale *= 2
        }
        return sum / max(1e-6, norm)
    }

    @inline(__always)
    private static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = max(0.0, min(1.0, (x - edge0) / max(1e-6, edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    @inline(__always)
    private static func u8(_ v: Double) -> UInt8 {
        UInt8(max(0, min(255, Int((v * 255.0).rounded()))))
    }

    // MARK: - TEXV0005 Binary Encoding

    private static func encodeTex(width: Int, height: Int, flags: Int32, pixels: [UInt8]) -> Data {
        var d = Data("TEXV0005\0TEXI0001\0".utf8)
        func ints(_ a: [Int32]) { for n in a { withUnsafeBytes(of: n.littleEndian) { d.append(contentsOf: $0) } } }
        let w = Int32(width), h = Int32(height)
        ints([0, flags, w, h, w, h, 0])
        d.append(contentsOf: "TEXB0001\0".utf8)
        ints([1, 1, w, h, w * h * 4])
        d.append(contentsOf: pixels)
        return d
    }

    private static func encodeSpritesheetTex(
        cols: Int, rows: Int, cellWidth: Int, cellHeight: Int, frameTime: Float = 0.1, pixels: [UInt8]
    ) -> Data {
        let width = cols * cellWidth
        let height = rows * cellHeight
        // flags = clampUVs (2) | animated (4) = 6
        var d = encodeTex(width: width, height: height, flags: 6, pixels: pixels)
        d.append(contentsOf: "TEXS0003\0".utf8)
        func int32(_ v: Int32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func float32(_ v: Float) { withUnsafeBytes(of: v.bitPattern.littleEndian) { d.append(contentsOf: $0) } }
        int32(Int32(cols * rows))
        int32(Int32(cellWidth))
        int32(Int32(cellHeight))
        for row in 0..<rows {
            for col in 0..<cols {
                int32(0) // imageId
                float32(frameTime)
                float32(Float(col * cellWidth))
                float32(Float(row * cellHeight))
                float32(Float(cellWidth))
                float32(0)
                float32(0)
                float32(Float(cellHeight))
            }
        }
        return d
    }

    // MARK: - Procedural Generators

    /// 4x2 spritesheet (256x128, 64x64/cell) of 8 distinct jagged ash/cinder/debris flakes.
    static func debrisSpritesheet() -> Data {
        let cols = 4, rows = 2, cell = 64
        let width = cols * cell, height = rows * cell
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for frame in 0..<(cols * rows) {
            let col = frame % cols, row = frame / cols
            let seed = UInt32(41 + frame * 73)
            let aspectX = 0.55 + hash2D(frame, 1, seed) * 0.65
            let aspectY = 0.40 + hash2D(frame, 2, seed) * 0.55
            let angle = hash2D(frame, 3, seed) * .pi * 2.0
            let ca = cos(angle), sa = sin(angle)
            let baseRadius = 0.24 + hash2D(frame, 4, seed) * 0.22
            for cy in 0..<cell {
                let ny = (Double(cy) + 0.5) / Double(cell) * 2.0 - 1.0
                for cx in 0..<cell {
                    let nx = (Double(cx) + 0.5) / Double(cell) * 2.0 - 1.0
                    let rx = (nx * ca - ny * sa) / aspectX
                    let ry = (nx * sa + ny * ca) / aspectY
                    let r = hypot(rx, ry)
                    let theta = atan2(ry, rx)
                    // Jagged organic flake boundary using angular harmonics + fBm
                    let harmonic =
                        0.22 * sin(theta * 3.0 + Double(frame) * 1.3) +
                        0.16 * cos(theta * 5.0 - Double(frame) * 2.1) +
                        0.10 * sin(theta * 7.0 + Double(frame) * 0.7)
                    let edgeNoise = (fbm(rx * 3.8 + Double(frame) * 3.1, ry * 3.8 - 1.7, octaves: 4, seed: seed) - 0.5) * 0.42
                    let boundary = baseRadius * (1.0 + harmonic) + edgeNoise * baseRadius
                    let dist = r - boundary
                    let edgeAlpha = 1.0 - smoothstep(-0.04, 0.045, dist)
                    guard edgeAlpha > 0.002 else { continue }
                    // Subtle surface crinkle and paper/ash thickness shading
                    let grain = fbm(nx * 5.5 + Double(frame) * 7.0, ny * 5.5 + 2.0, octaves: 3, seed: seed &+ 19)
                    let shade = 0.68 + 0.32 * grain
                    let idx = ((row * cell + cy) * width + (col * cell + cx)) * 4
                    let lum = u8(shade)
                    pixels[idx] = lum
                    pixels[idx + 1] = lum
                    pixels[idx + 2] = lum
                    pixels[idx + 3] = u8(edgeAlpha * (0.78 + 0.22 * grain))
                }
            }
        }
        return encodeSpritesheetTex(cols: cols, rows: rows, cellWidth: cell, cellHeight: cell, pixels: pixels)
    }

    /// 4x2 spritesheet (256x128, 64x64/cell) of 8 organic curved leaves/petals at varied 3D tilt angles.
    static func petalsSpritesheet() -> Data {
        let cols = 4, rows = 2, cell = 64
        let width = cols * cell, height = rows * cell
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let specs: [(len: Double, wid: Double, bend: Double, tilt: Double, shadeBias: Double)] = [
            (0.68, 0.28, 0.16,  0.35, 1.00),
            (0.62, 0.22, -0.20, -0.55, 0.92),
            (0.72, 0.16, 0.22,  0.85, 0.85), // foreshortened fluttering leaf
            (0.56, 0.32, 0.10, -0.25, 0.96), // broader rose petal
            (0.66, 0.12, -0.18, 1.15, 0.78), // edge-on leaf silhouette
            (0.60, 0.26, 0.24, -0.90, 0.94),
            (0.70, 0.20, -0.12, 0.12, 0.88),
            (0.54, 0.30, -0.15, 0.62, 0.98),
        ]
        for (frame, spec) in specs.enumerated() {
            let col = frame % cols, row = frame / cols
            let ca = cos(spec.tilt), sa = sin(spec.tilt)
            let seed = UInt32(193 + frame * 59)
            for cy in 0..<cell {
                let ny = (Double(cy) + 0.5) / Double(cell) * 2.0 - 1.0
                for cx in 0..<cell {
                    let nx = (Double(cx) + 0.5) / Double(cell) * 2.0 - 1.0
                    let lx = nx * ca - ny * sa
                    let ly = nx * sa + ny * ca
                    // Curved spine along lx in [-len, +len]
                    let t = lx / spec.len
                    guard abs(t) < 1.12 else { continue }
                    let curveOffset = spec.bend * (1.0 - t * t)
                    let cyLocal = ly - curveOffset
                    // Pointed leaf / tapered petal half-width envelope
                    let u = max(0.0, min(1.0, (t + 1.0) * 0.5))
                    let profile = pow(sin(u * .pi), 0.78) * (0.85 + 0.30 * (1.0 - u))
                    let halfW = spec.wid * profile
                    let edgePerturb = (valueNoise(lx * 6.0 + Double(frame) * 4.0, ly * 6.0, seed: seed) - 0.5) * 0.025
                    let dist = abs(cyLocal) - (halfW + edgePerturb)
                    let tipFade = 1.0 - smoothstep(0.92, 1.04, abs(t))
                    let bodyAlpha = (1.0 - smoothstep(-0.035, 0.035, dist)) * tipFade
                    guard bodyAlpha > 0.002 else { continue }
                    // Soft 3D curvature & central midrib lighting
                    let across = cyLocal / max(0.02, halfW)
                    let midrib = exp(-abs(across) * 6.0) * 0.12
                    let lighting = spec.shadeBias * (0.76 + 0.16 * (1.0 - across * across) + 0.10 * u - midrib)
                    let idx = ((row * cell + cy) * width + (col * cell + cx)) * 4
                    let r = u8(min(1.0, lighting * 1.02))
                    let g = u8(min(1.0, lighting * 0.99))
                    let b = u8(min(1.0, lighting * 0.95))
                    pixels[idx] = r
                    pixels[idx + 1] = g
                    pixels[idx + 2] = b
                    pixels[idx + 3] = u8(bodyAlpha)
                }
            }
        }
        return encodeSpritesheetTex(cols: cols, rows: rows, cellWidth: cell, cellHeight: cell, pixels: pixels)
    }

    /// 128x128 organic multi-octave fBm cloud/mist puff (zero circular outline).
    static func fogTexture(variant: Int) -> Data {
        let size = 128
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let seed = UInt32(variant == 0 ? 503 : 919)
        let stretchY = variant == 0 ? 1.0 : 1.45
        for y in 0..<size {
            let ny = (Double(y) + 0.5) / Double(size) * 2.0 - 1.0
            for x in 0..<size {
                let nx = (Double(x) + 0.5) / Double(size) * 2.0 - 1.0
                let wx = (fbm(nx * 2.2 + 3.1, ny * 2.2 + 1.4, octaves: 3, seed: seed) - 0.5) * 0.65
                let wy = (fbm(nx * 2.2 - 2.4, ny * 2.2 + 4.7, octaves: 3, seed: seed &+ 37) - 0.5) * 0.65
                let r = hypot(nx + wx * 0.35, (ny + wy * 0.35) * stretchY)
                let envelope = pow(max(0.0, 1.0 - smoothstep(0.15, 0.98, r)), 1.6)
                guard envelope > 0.001 else { continue }
                let cloud = fbm((nx + wx) * 2.8 + 5.0, (ny + wy) * 2.8 * stretchY + 2.0, octaves: 5, seed: seed &+ 71)
                let wisp = smoothstep(0.24, 0.82, cloud)
                let alpha = envelope * (0.28 + 0.72 * wisp) * 0.85
                let idx = (y * size + x) * 4
                let lum = u8(0.88 + 0.12 * wisp)
                pixels[idx] = lum
                pixels[idx + 1] = lum
                pixels[idx + 2] = lum
                pixels[idx + 3] = u8(alpha)
            }
        }
        return encodeTex(width: size, height: size, flags: 2, pixels: pixels)
    }

    /// 128x128 organic turbulent flame plume for fire/torch particle presets.
    static func fireTexture() -> Data {
        let size = 128
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        for y in 0..<size {
            let v = (Double(y) + 0.5) / Double(size) // 0 = top, 1 = bottom
            let ny = v * 2.0 - 1.0
            for x in 0..<size {
                let nx = (Double(x) + 0.5) / Double(size) * 2.0 - 1.0
                let warpX = (fbm(nx * 3.0 + 2.1, v * 4.0 + 1.7, octaves: 4, seed: 701) - 0.5) * 0.55
                let warpY = (fbm(nx * 3.0 - 1.3, v * 4.0 - 2.9, octaves: 4, seed: 733) - 0.5) * 0.35
                // Teardrop flame envelope: fuller near lower-middle, tapering upward
                let taper = 0.22 + 0.65 * pow(sin(v * .pi), 0.75) * (0.55 + 0.45 * v)
                let dx = (nx + warpX * (1.0 - v * 0.4)) / max(0.12, taper)
                let dy = (ny - 0.12 + warpY) / 0.85
                let r = hypot(dx, dy)
                let base = pow(max(0.0, 1.0 - smoothstep(0.05, 1.0, r)), 1.5)
                guard base > 0.002 else { continue }
                let licks = fbm((nx + warpX) * 4.2, (v + warpY) * 5.0, octaves: 4, seed: 769)
                let density = base * smoothstep(0.18, 0.85, licks * 0.8 + base * 0.45)
                let idx = (y * size + x) * 4
                let rCh = u8(min(1.0, 0.95 + 0.05 * density))
                let gCh = u8(min(1.0, 0.72 + 0.28 * density))
                let bCh = u8(min(1.0, 0.45 + 0.55 * density * density))
                pixels[idx] = rCh
                pixels[idx + 1] = gCh
                pixels[idx + 2] = bCh
                pixels[idx + 3] = u8(density)
            }
        }
        return encodeTex(width: size, height: size, flags: 2, pixels: pixels)
    }

    /// 64x128 vertically seamless organic wispy smoke/vapor ribbon for `rope` renderers (`particle/beam/beam_1`).
    static func beamSmokeRibbonTexture() -> Data {
        let width = 64, height = 128
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let periodY = 4
        for y in 0..<height {
            let v = (Double(y) + 0.5) / Double(height) * Double(periodY)
            for x in 0..<width {
                let u = (Double(x) + 0.5) / Double(width) * 2.0 - 1.0 // [-1, 1]
                let warp = (periodicFbmY(u * 2.0 + 4.3, v, basePeriodY: periodY, octaves: 3, seed: 311) - 0.5) * 0.48
                let dist = abs(u + warp * (1.0 - abs(u) * 0.4))
                let crossSection = exp(-dist * dist * 4.2) * pow(max(0.0, 1.0 - abs(u)), 1.35)
                guard crossSection > 0.002 else { continue }
                let filament = periodicFbmY((u + warp) * 3.2 + 1.5, v * 1.0, basePeriodY: periodY, octaves: 4, seed: 353)
                let density = crossSection * (0.48 + 0.52 * smoothstep(0.22, 0.85, filament))
                let idx = (y * width + x) * 4
                let lum = u8(0.90 + 0.10 * filament)
                pixels[idx] = lum
                pixels[idx + 1] = lum
                pixels[idx + 2] = lum
                pixels[idx + 3] = u8(density * 0.90)
            }
        }
        // flags = 0 (repeat vertically along rope strips without clamping seams)
        return encodeTex(width: width, height: height, flags: 0, pixels: pixels)
    }

    /// 32x128 crisp tapered translucent raindrop streak (`particle/drop`).
    static func raindropTexture() -> Data {
        let width = 32, height = 128
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let v = (Double(y) + 0.5) / Double(height) // 0 = tail, 1 = leading droplet tip
            let tailProfile = smoothstep(0.0, 0.85, v) * (1.0 - smoothstep(0.88, 1.0, v))
            let halfWidth = 0.18 + 0.62 * pow(v, 2.2)
            for x in 0..<width {
                let u = abs((Double(x) + 0.5) / Double(width) * 2.0 - 1.0)
                let across = max(0.0, 1.0 - u / max(0.05, halfWidth))
                let streak = pow(across, 1.8) * tailProfile
                let headDist = hypot(u / 0.65, (v - 0.88) / 0.10)
                let head = exp(-headDist * headDist * 3.2) * 0.95
                let alpha = min(1.0, max(streak * 0.75, head))
                guard alpha > 0.002 else { continue }
                let idx = (y * width + x) * 4
                pixels[idx] = 235
                pixels[idx + 1] = 245
                pixels[idx + 2] = 255
                pixels[idx + 3] = u8(alpha)
            }
        }
        return encodeTex(width: width, height: height, flags: 2, pixels: pixels)
    }

    /// 256x256 sparse fine rain-streak sheet (`particle/nature/rain1`) for large raindownpour sprites.
    /// Keeps fill factor very low (~2%) so dozens of overlapping 800-1600px additive sheets look like crisp pouring rain.
    static func rainSheetTexture(size: Int = 256) -> Data {
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let streakCount = 26
        struct Streak { let cx, cy, len, width, brightness: Double }
        var streaks: [Streak] = []
        streaks.reserveCapacity(streakCount)
        for i in 0..<streakCount {
            let cx = 0.08 + 0.84 * hash2D(i, 1, 913)
            let cy = 0.14 + 0.72 * hash2D(i, 2, 913)
            let len = 0.08 + 0.16 * hash2D(i, 3, 913)
            let width = 0.0022 + 0.0024 * hash2D(i, 4, 913)
            let brightness = 0.25 + 0.55 * hash2D(i, 5, 913)
            streaks.append(Streak(cx: cx, cy: cy, len: len, width: width, brightness: brightness))
        }
        for y in 0..<size {
            let v = (Double(y) + 0.5) / Double(size)
            let edgeY = smoothstep(0.0, 0.12, v) * smoothstep(1.0, 0.88, v)
            for x in 0..<size {
                let u = (Double(x) + 0.5) / Double(size)
                let edgeX = smoothstep(0.0, 0.10, u) * smoothstep(1.0, 0.90, u)
                var a = 0.0
                for s in streaks {
                    let dx = abs(u - s.cx)
                    guard dx < s.width * 3.0 else { continue }
                    let dy = (v - s.cy) / s.len
                    guard abs(dy) < 0.5 else { continue }
                    let profileX = exp(-(dx * dx) / (s.width * s.width))
                    let profileY = sin((dy + 0.5) * .pi)
                    a = max(a, profileX * profileY * s.brightness)
                }
                let alpha = min(1.0, a * edgeX * edgeY)
                guard alpha > 0.003 else { continue }
                let idx = (y * size + x) * 4
                pixels[idx] = 220
                pixels[idx + 1] = 235
                pixels[idx + 2] = 255
                pixels[idx + 3] = u8(alpha)
            }
        }
        return encodeTex(width: size, height: size, flags: 2, pixels: pixels)
    }

    /// 128x128 luminous halo orb (`sharpCore == false` for atmospheric bokeh `halo`,
    /// `sharpCore == true` for incandescent ember/firefly/spark `halo_2`).
    static func haloTexture(size: Int = 128, sharpCore: Bool) -> Data {
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let half = Double(size - 1) * 0.5
        for y in 0..<size {
            let dy = (Double(y) - half) / half
            for x in 0..<size {
                let dx = (Double(x) - half) / half
                let r = min(1.0, hypot(dx, dy))
                let alpha: Double
                if sharpCore {
                    let core = exp(-r * r * 26.0) * 1.0
                    let mid = exp(-r * r * 6.5) * 0.42
                    let aura = pow(max(0.0, 1.0 - r), 3.2) * 0.22
                    alpha = min(1.0, core + mid + aura)
                } else {
                    let core = exp(-r * r * 7.5) * 0.72
                    let aura = pow(max(0.0, 1.0 - r), 2.4) * 0.48
                    alpha = min(1.0, core + aura)
                }
                guard alpha > 0.001 else { continue }
                let idx = (y * size + x) * 4
                pixels[idx] = 255
                pixels[idx + 1] = 255
                pixels[idx + 2] = 255
                pixels[idx + 3] = u8(alpha)
            }
        }
        return encodeTex(width: size, height: size, flags: 2, pixels: pixels)
    }

    /// 128x256 volumetric multi-ray light shafts (`particle/light/light_shafts_6`).
    static func lightShaftTexture(width: Int = 128, height: Int = 256) -> Data {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let v = (Double(y) + 0.5) / Double(height)
            let vFade = pow(sin(v * .pi), 1.35) * (1.0 - 0.25 * v)
            for x in 0..<width {
                let u = (Double(x) + 0.5) / Double(width) * 2.0 - 1.0
                let env = pow(max(0.0, 1.0 - abs(u)), 2.2)
                // Multiple soft crepuscular rays with gentle noise modulation
                let rays =
                    0.50 * exp(-pow((u + 0.30) / 0.22, 2.0)) +
                    0.85 * exp(-pow((u - 0.02) / 0.28, 2.0)) +
                    0.45 * exp(-pow((u - 0.34) / 0.20, 2.0))
                let streak = 0.78 + 0.22 * fbm(u * 5.0 + 1.2, v * 1.4, octaves: 3, seed: 827)
                let alpha = min(1.0, env * rays * streak * vFade)
                guard alpha > 0.001 else { continue }
                let idx = (y * width + x) * 4
                pixels[idx] = 255
                pixels[idx + 1] = 255
                pixels[idx + 2] = 255
                pixels[idx + 3] = u8(alpha)
            }
        }
        return encodeTex(width: width, height: height, flags: 2, pixels: pixels)
    }

    /// 64x64 silky smooth soft circular puff (generic fallback).
    static func softParticleTexture(size: Int = 64) -> Data {
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let half = Double(size - 1) * 0.5
        for y in 0..<size {
            let dy = (Double(y) - half) / half
            for x in 0..<size {
                let dx = (Double(x) - half) / half
                let r = min(1.0, hypot(dx, dy))
                let alpha = exp(-r * r * 5.2) * pow(max(0.0, 1.0 - r), 1.4)
                let idx = (y * size + x) * 4
                pixels[idx] = 255
                pixels[idx + 1] = 255
                pixels[idx + 2] = 255
                pixels[idx + 3] = u8(alpha)
            }
        }
        return encodeTex(width: size, height: size, flags: 2, pixels: pixels)
    }
}
