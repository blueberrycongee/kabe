#!/usr/bin/env python3
"""
Kabe Windows-Reference & Preview Visual Parity Report Generator (MIT License).

Reads `audit.json` produced by `kabe-cli audit` and computes visual parity metrics:
  - Windows reference mode (`--windows-ref-dir/<id>.png` exists):
      Exact SSIM (11x11 Gaussian window), PSNR (dB), MAE (0-255),
      4x amplified pixel-diff PNG (`<id>-diff.png`), and side-by-side comparison (`<id>-compare.png`).
  - Preview comparison mode (fallback to wallpaper's `preview.jpg`/`preview.png`/`preview.gif`):
      Aspect-matched resize to common dimensions, RGB histogram Pearson correlation,
      mean RGB color distance, and luminance/saturation sanity check.

Zero non-stdlib dependencies are required: uses PIL + numpy when available, and falls
back gracefully to macOS `sips` + pure Python stdlib otherwise.

Outputs:
  - `<output-dir>/parity_report.md`
  - `<output-dir>/parity_report.html` (self-contained with embedded thumbnails)
  - `<output-dir>/parity_summary.json`
"""

from __future__ import annotations

import argparse
import base64
import html
import io
import json
import math
import os
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path
from typing import Any

try:
    import numpy as np
    from PIL import Image, ImageDraw
    HAS_PIL_NUMPY = True
except ImportError:
    np = None  # type: ignore
    Image = None  # type: ignore
    ImageDraw = None  # type: ignore
    HAS_PIL_NUMPY = False


# ---------------------------------------------------------------------------
# Pure-Python PNG writer & BMP reader fallback (used only when PIL is absent)
# ---------------------------------------------------------------------------

def _write_png_stdlib(path: Path, rgb_bytes: bytes, width: int, height: int) -> None:
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    raw_rows = bytearray()
    stride = width * 3
    for y in range(height):
        raw_rows.append(0)  # filter type 0
        raw_rows.extend(rgb_bytes[y * stride:(y + 1) * stride])
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw_rows), level=6))
        + chunk(b"IEND", b"")
    )
    path.write_bytes(png)


def _read_bmp_rgb(bmp_path: Path) -> tuple[int, int, bytes]:
    data = bmp_path.read_bytes()
    if len(data) < 54 or data[:2] != b"BM":
        raise ValueError(f"Not a BMP file: {bmp_path}")
    pixel_offset = struct.unpack_from("<I", data, 10)[0]
    width = struct.unpack_from("<i", data, 18)[0]
    height_signed = struct.unpack_from("<i", data, 22)[0]
    bpp = struct.unpack_from("<H", data, 28)[0]
    height = abs(height_signed)
    top_down = height_signed < 0
    bytes_per_pixel = bpp // 8
    row_stride = ((width * bytes_per_pixel + 3) // 4) * 4
    out = bytearray(width * height * 3)
    for y in range(height):
        src_y = y if top_down else (height - 1 - y)
        row_start = pixel_offset + src_y * row_stride
        dst_row = y * width * 3
        for x in range(width):
            p = row_start + x * bytes_per_pixel
            b = data[p]
            g = data[p + 1]
            r = data[p + 2]
            d = dst_row + x * 3
            out[d] = r
            out[d + 1] = g
            out[d + 2] = b
    return width, height, bytes(out)


def _sips_load_rgb(path: Path, target_size: tuple[int, int] | None = None) -> tuple[int, int, bytes]:
    with tempfile.TemporaryDirectory(prefix="kabe-sips-") as tmp:
        bmp = Path(tmp) / "img.bmp"
        cmd = ["sips", "-s", "format", "bmp"]
        if target_size is not None:
            cmd.extend(["-z", str(target_size[1]), str(target_size[0])])
        cmd.extend([str(path), "--out", str(bmp)])
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if proc.returncode != 0 or not bmp.exists():
            raise RuntimeError(f"sips failed for {path}: {proc.stderr.strip()}")
        return _read_bmp_rgb(bmp)


def _encode_thumb_data_uri(path: Path | None, max_w: int = 320, max_h: int = 180) -> str | None:
    if path is None or not path.exists():
        return None
    if HAS_PIL_NUMPY:
        try:
            with Image.open(path) as im:
                im = im.convert("RGB")
                im.thumbnail((max_w, max_h), Image.Resampling.LANCZOS)
                buf = io.BytesIO()
                im.save(buf, format="JPEG", quality=82)
                encoded = base64.b64encode(buf.getvalue()).decode("ascii")
                return f"data:image/jpeg;base64,{encoded}"
        except Exception:
            return None
    # Stdlib fallback via sips -> jpeg
    try:
        with tempfile.TemporaryDirectory(prefix="kabe-thumb-") as tmp:
            out_jpg = Path(tmp) / "thumb.jpg"
            proc = subprocess.run(
                ["sips", "-s", "format", "jpeg", "-Z", str(max_w), str(path), "--out", str(out_jpg)],
                capture_output=True,
                check=False,
            )
            if proc.returncode == 0 and out_jpg.exists():
                encoded = base64.b64encode(out_jpg.read_bytes()).decode("ascii")
                return f"data:image/jpeg;base64,{encoded}"
    except Exception:
        pass
    return None


# ---------------------------------------------------------------------------
# Visual Metrics (PIL + numpy fast path, plus pure-Python fallback)
# ---------------------------------------------------------------------------

def _gaussian_kernel_1d(size: int = 11, sigma: float = 1.5) -> Any:
    half = size // 2
    xs = np.arange(-half, half + 1, dtype=np.float64)
    k = np.exp(-(xs * xs) / (2.0 * sigma * sigma))
    k /= k.sum()
    return k


def _convolve_separable_2d(img: Any, kernel: Any) -> Any:
    pad = len(kernel) // 2
    padded = np.pad(img, ((0, 0), (pad, pad)), mode="reflect")
    horiz = np.zeros_like(img, dtype=np.float64)
    for i, w in enumerate(kernel):
        horiz += w * padded[:, i:i + img.shape[1]]
    padded_v = np.pad(horiz, ((pad, pad), (0, 0)), mode="reflect")
    out = np.zeros_like(img, dtype=np.float64)
    for i, w in enumerate(kernel):
        out += w * padded_v[i:i + img.shape[0], :]
    return out


def _compute_ssim_numpy(img_a: Any, img_b: Any) -> float:
    # Convert RGB float64 [0, 255] to Rec.709 luma for standard structural similarity
    luma_a = 0.2126 * img_a[:, :, 0] + 0.7152 * img_a[:, :, 1] + 0.0722 * img_a[:, :, 2]
    luma_b = 0.2126 * img_b[:, :, 0] + 0.7152 * img_b[:, :, 1] + 0.0722 * img_b[:, :, 2]
    kernel = _gaussian_kernel_1d(11, 1.5)
    mu_a = _convolve_separable_2d(luma_a, kernel)
    mu_b = _convolve_separable_2d(luma_b, kernel)
    mu_a2 = mu_a * mu_a
    mu_b2 = mu_b * mu_b
    mu_ab = mu_a * mu_b
    sigma_a2 = np.maximum(0.0, _convolve_separable_2d(luma_a * luma_a, kernel) - mu_a2)
    sigma_b2 = np.maximum(0.0, _convolve_separable_2d(luma_b * luma_b, kernel) - mu_b2)
    sigma_ab = _convolve_separable_2d(luma_a * luma_b, kernel) - mu_ab

    c1 = (0.01 * 255.0) ** 2
    c2 = (0.03 * 255.0) ** 2
    num = (2.0 * mu_ab + c1) * (2.0 * sigma_ab + c2)
    den = (mu_a2 + mu_b2 + c1) * (sigma_a2 + sigma_b2 + c2)
    ssim_map = num / np.maximum(1e-12, den)
    return float(ssim_map.mean())


def _compute_ssim_stdlib(rgb_a: bytes, rgb_b: bytes, width: int, height: int) -> float:
    # 8x8 block SSIM over luma in pure Python
    luma_a = [0.2126 * rgb_a[i] + 0.7152 * rgb_a[i + 1] + 0.0722 * rgb_a[i + 2] for i in range(0, len(rgb_a), 3)]
    luma_b = [0.2126 * rgb_b[i] + 0.7152 * rgb_b[i + 1] + 0.0722 * rgb_b[i + 2] for i in range(0, len(rgb_b), 3)]
    c1 = (0.01 * 255.0) ** 2
    c2 = (0.03 * 255.0) ** 2
    block = 8
    total = 0.0
    blocks = 0
    for by in range(0, height - block + 1, block):
        for bx in range(0, width - block + 1, block):
            sa = sb = sa2 = sb2 = sab = 0.0
            n = block * block
            for dy in range(block):
                row = (by + dy) * width + bx
                for dx in range(block):
                    va = luma_a[row + dx]
                    vb = luma_b[row + dx]
                    sa += va
                    sb += vb
                    sa2 += va * va
                    sb2 += vb * vb
                    sab += va * vb
            ma = sa / n
            mb = sb / n
            va_var = max(0.0, sa2 / n - ma * ma)
            vb_var = max(0.0, sb2 / n - mb * mb)
            cov = sab / n - ma * mb
            num = (2.0 * ma * mb + c1) * (2.0 * cov + c2)
            den = (ma * ma + mb * mb + c1) * (va_var + vb_var + c2)
            total += num / max(1e-12, den)
            blocks += 1
    return total / max(1, blocks)


def _pearson(a: list[float], b: list[float]) -> float:
    n = len(a)
    if n == 0:
        return 0.0
    ma = sum(a) / n
    mb = sum(b) / n
    num = sum((x - ma) * (y - mb) for x, y in zip(a, b))
    da = math.sqrt(sum((x - ma) ** 2 for x in a))
    db = math.sqrt(sum((y - mb) ** 2 for y in b))
    if da < 1e-12 or db < 1e-12:
        return 1.0 if (da < 1e-12 and db < 1e-12) else 0.0
    return num / (da * db)


def _mean_luma_and_sat_numpy(arr: Any) -> tuple[float, float, list[float]]:
    luma = 0.2126 * arr[:, :, 0] + 0.7152 * arr[:, :, 1] + 0.0722 * arr[:, :, 2]
    cmax = arr.max(axis=2)
    cmin = arr.min(axis=2)
    sat = np.where(cmax > 1e-3, (cmax - cmin) / np.maximum(cmax, 1e-3), 0.0)
    mean_rgb = [float(arr[:, :, c].mean()) for c in range(3)]
    return float(luma.mean()), float(sat.mean()), mean_rgb


def _mean_luma_and_sat_stdlib(rgb: bytes) -> tuple[float, float, list[float]]:
    n = max(1, len(rgb) // 3)
    sum_r = sum_g = sum_b = sum_l = sum_s = 0.0
    for i in range(0, len(rgb), 3):
        r, g, b = rgb[i], rgb[i + 1], rgb[i + 2]
        sum_r += r
        sum_g += g
        sum_b += b
        sum_l += 0.2126 * r + 0.7152 * g + 0.0722 * b
        cmax = max(r, g, b)
        cmin = min(r, g, b)
        if cmax > 0:
            sum_s += (cmax - cmin) / cmax
    return sum_l / n, sum_s / n, [sum_r / n, sum_g / n, sum_b / n]


def compare_windows_reference(
    kabe_path: Path, ref_path: Path, out_dir: Path, safe_id: str
) -> dict[str, Any]:
    diff_path = out_dir / f"{safe_id}-diff.png"
    compare_path = out_dir / f"{safe_id}-compare.png"

    if HAS_PIL_NUMPY:
        with Image.open(kabe_path) as k_im, Image.open(ref_path) as r_im:
            k_rgb = k_im.convert("RGB")
            r_rgb = r_im.convert("RGB")
            if r_rgb.size != k_rgb.size:
                r_rgb = r_rgb.resize(k_rgb.size, Image.Resampling.LANCZOS)
            k_arr = np.asarray(k_rgb, dtype=np.float64)
            r_arr = np.asarray(r_rgb, dtype=np.float64)

            abs_diff = np.abs(k_arr - r_arr)
            mae = float(abs_diff.mean())
            mse = float(((k_arr - r_arr) ** 2).mean())
            psnr = 99.99 if mse <= 1e-12 else float(10.0 * math.log10((255.0 * 255.0) / mse))
            ssim = _compute_ssim_numpy(k_arr, r_arr)

            amp_arr = np.clip(abs_diff * 4.0, 0.0, 255.0).astype(np.uint8)
            diff_im = Image.fromarray(amp_arr)
            diff_im.save(diff_path)

            w, h = k_rgb.size
            header_h = 24
            gap = 4
            strip = Image.new("RGB", (w * 3 + gap * 2, h + header_h), (18, 20, 26))
            strip.paste(r_rgb, (0, header_h))
            strip.paste(k_rgb, (w + gap, header_h))
            strip.paste(diff_im, (w * 2 + gap * 2, header_h))
            draw = ImageDraw.Draw(strip)
            draw.text((8, 5), "Windows Reference", fill=(220, 230, 245))
            draw.text((w + gap + 8, 5), "Kabe Metal Render", fill=(160, 240, 190))
            draw.text((w * 2 + gap * 2 + 8, 5), f"4x Amplified Diff (SSIM {ssim:.4f} | PSNR {psnr:.2f} dB | MAE {mae:.2f})", fill=(255, 190, 140))
            strip.save(compare_path)
    else:
        w, h, k_bytes = _sips_load_rgb(kabe_path)
        _, _, r_bytes = _sips_load_rgb(ref_path, target_size=(w, h))
        total_channels = len(k_bytes)
        abs_sum = 0
        sq_sum = 0
        amp = bytearray(total_channels)
        for i in range(total_channels):
            d = abs(k_bytes[i] - r_bytes[i])
            abs_sum += d
            sq_sum += d * d
            amp[i] = min(255, d * 4)
        mae = abs_sum / max(1, total_channels)
        mse = sq_sum / max(1, total_channels)
        psnr = 99.99 if mse <= 1e-12 else 10.0 * math.log10((255.0 * 255.0) / mse)
        ssim = _compute_ssim_stdlib(k_bytes, r_bytes, w, h)
        _write_png_stdlib(diff_path, bytes(amp), w, h)
        # Side-by-side 3-panel PNG in pure stdlib
        combined = bytearray(w * 3 * h * 3)
        for y in range(h):
            s = y * w * 3
            e = s + w * 3
            d0 = y * (w * 3) * 3
            combined[d0:d0 + w * 3] = r_bytes[s:e]
            combined[d0 + w * 3:d0 + w * 6] = k_bytes[s:e]
            combined[d0 + w * 6:d0 + w * 9] = amp[s:e]
        _write_png_stdlib(compare_path, bytes(combined), w * 3, h)

    grade = "pass"
    notes: list[str] = []
    if ssim < 0.70 or psnr < 18.0:
        grade = "warn"
        notes.append(f"Low Windows reference parity (SSIM={ssim:.3f}, PSNR={psnr:.1f}dB)")
    elif ssim < 0.85:
        notes.append(f"Moderate reference delta (SSIM={ssim:.3f}, MAE={mae:.1f})")

    return {
        "mode": "windows-ref",
        "reference_path": str(ref_path),
        "diff_image_path": str(diff_path),
        "compare_image_path": str(compare_path),
        "ssim": round(ssim, 4),
        "psnr_db": round(psnr, 2),
        "mae": round(mae, 2),
        "grade": grade,
        "notes": notes,
    }


def compare_preview(kabe_path: Path, preview_path: Path) -> dict[str, Any]:
    common = 256
    aspect_cropped = False

    if HAS_PIL_NUMPY:
        with Image.open(kabe_path) as k_im, Image.open(preview_path) as p_im:
            k_rgb = k_im.convert("RGB")
            # For animated GIF previews, PIL opens frame 0 by default; convert to RGB
            p_rgb = p_im.convert("RGB")
            kw, kh = k_rgb.size
            pw, ph = p_rgb.size
            k_aspect = kw / max(1, kh)
            p_aspect = pw / max(1, ph)
            # Steam Workshop previews are often 1:1 center crops of 16:9 scenes.
            if abs(k_aspect - p_aspect) / max(0.01, p_aspect) > 0.15:
                aspect_cropped = True
                if k_aspect > p_aspect:
                    crop_w = max(1, int(round(kh * p_aspect)))
                    x0 = (kw - crop_w) // 2
                    k_cmp = k_rgb.crop((x0, 0, x0 + crop_w, kh))
                else:
                    crop_h = max(1, int(round(kw / p_aspect)))
                    y0 = (kh - crop_h) // 2
                    k_cmp = k_rgb.crop((0, y0, kw, y0 + crop_h))
            else:
                k_cmp = k_rgb

            k_small = np.asarray(k_cmp.resize((common, common), Image.Resampling.LANCZOS), dtype=np.float64)
            p_small = np.asarray(p_rgb.resize((common, common), Image.Resampling.LANCZOS), dtype=np.float64)

            corrs: list[float] = []
            for c in range(3):
                hk, _ = np.histogram(k_small[:, :, c], bins=64, range=(0, 256))
                hp, _ = np.histogram(p_small[:, :, c], bins=64, range=(0, 256))
                corrs.append(_pearson(hk.astype(float).tolist(), hp.astype(float).tolist()))
            hist_corr = sum(corrs) / 3.0

            k_luma, k_sat, k_rgb_mean = _mean_luma_and_sat_numpy(k_small)
            p_luma, p_sat, p_rgb_mean = _mean_luma_and_sat_numpy(p_small)
    else:
        _, _, k_bytes = _sips_load_rgb(kabe_path, target_size=(common, common))
        _, _, p_bytes = _sips_load_rgb(preview_path, target_size=(common, common))
        corrs = []
        for c in range(3):
            hk = [0.0] * 64
            hp = [0.0] * 64
            for i in range(c, len(k_bytes), 3):
                hk[k_bytes[i] >> 2] += 1.0
                hp[p_bytes[i] >> 2] += 1.0
            corrs.append(_pearson(hk, hp))
        hist_corr = sum(corrs) / 3.0
        k_luma, k_sat, k_rgb_mean = _mean_luma_and_sat_stdlib(k_bytes)
        p_luma, p_sat, p_rgb_mean = _mean_luma_and_sat_stdlib(p_bytes)

    mean_color_dist = math.sqrt(sum((a - b) ** 2 for a, b in zip(k_rgb_mean, p_rgb_mean)))
    luma_delta = k_luma - p_luma
    sat_delta = k_sat - p_sat

    notes: list[str] = []
    grade = "pass"
    if abs(luma_delta) > 75.0:
        grade = "warn"
        notes.append(f"Large luminance delta vs preview ({luma_delta:+.1f})")
    if mean_color_dist > 95.0:
        grade = "warn"
        notes.append(f"High mean-color distance vs preview ({mean_color_dist:.1f})")
    if hist_corr < 0.20:
        grade = "warn"
        notes.append(f"Low RGB histogram correlation ({hist_corr:.2f})")

    return {
        "mode": "preview",
        "reference_path": str(preview_path),
        "aspect_matched_crop": aspect_cropped,
        "rgb_hist_correlation": round(hist_corr, 4),
        "mean_color_distance": round(mean_color_dist, 2),
        "kabe_mean_luma": round(k_luma, 1),
        "preview_mean_luma": round(p_luma, 1),
        "luma_delta": round(luma_delta, 1),
        "kabe_mean_saturation": round(k_sat, 3),
        "preview_mean_saturation": round(p_sat, 3),
        "saturation_delta": round(sat_delta, 3),
        "grade": grade,
        "notes": notes,
    }


# ---------------------------------------------------------------------------
# Report Generation (Markdown + self-contained HTML)
# ---------------------------------------------------------------------------

def _fmt_num(val: Any, fmt: str = ".2f", suffix: str = "") -> str:
    if val is None:
        return "—"
    return f"{val:{fmt}}{suffix}"


def _build_markdown(audit: dict[str, Any], records: list[dict[str, Any]]) -> str:
    lines: list[str] = []
    lines.append("# Kabe Visual Parity & Compatibility Audit Report")
    lines.append("")
    lines.append(f"- **Generated**: `{audit.get('generatedAt', '')}`")
    lines.append(f"- **Root**: `{audit.get('rootPath', '')}`")
    lines.append(f"- **GPU Device**: `{audit.get('device') or 'N/A'}` ({audit.get('width')}x{audit.get('height')})")
    lines.append(
        f"- **Catalog**: **{audit.get('totalCount', 0)}** total "
        f"({audit.get('sceneCount', 0)} scene, {audit.get('videoCount', 0)} video, {audit.get('webCount', 0)} web)"
    )
    lines.append(
        f"- **Scene Results**: **{audit.get('passedSceneCount', 0)}** ok, "
        f"**{audit.get('flaggedSceneCount', 0)}** flagged (flat/black), "
        f"**{audit.get('failedSceneCount', 0)}** error"
    )
    lines.append(f"- **Image Backend**: `{'PIL + NumPy' if HAS_PIL_NUMPY else 'sips + stdlib'}`")
    lines.append("")

    lines.append("## Summary Table")
    lines.append("")
    lines.append(
        "| ID | Title | Type | Status | Parity Mode | Parity Score | CPU P50/P95 (ms) | GPU P50/P95 (ms) | RAM (MB) | Luma (Std) | Warnings |"
    )
    lines.append("|---|---|---|---|---|---|---:|---:|---:|---:|---:|")

    for rec in records:
        item = rec["item"]
        parity = rec.get("parity")
        wid = item["id"]
        title = (item.get("title") or "(untitled)").replace("|", "\\|")
        if len(title) > 36:
            title = title[:35] + "…"
        wtype = item.get("type", "?")
        status = item.get("status", "?")
        if item.get("hasEmbeddedVideo"):
            status += " (video-tex)"
        if parity:
            mode = parity["mode"]
            if mode == "windows-ref":
                pscore = f"SSIM {parity['ssim']:.3f} / PSNR {parity['psnr_db']:.1f}dB / MAE {parity['mae']:.1f}"
            else:
                pscore = f"Hist r={parity['rgb_hist_correlation']:.2f} / dRGB={parity['mean_color_distance']:.1f} / dL={parity['luma_delta']:+.1f}"
        else:
            mode = "—"
            pscore = "—"

        cpu = (
            f"{item['cpuP50Ms']:.2f} / {item['cpuP95Ms']:.2f}"
            if item.get("cpuP50Ms") is not None
            else "—"
        )
        gpu = (
            f"{item['gpuP50Ms']:.2f} / {item['gpuP95Ms']:.2f}"
            if item.get("gpuP50Ms") is not None
            else "—"
        )
        mem = _fmt_num(item.get("physicalMemoryMB"), ".1f")
        luma = (
            f"{item['averageLuma']:.1f} ({item['lumaStdDev']:.1f})"
            if item.get("averageLuma") is not None
            else "—"
        )
        warns = str(item.get("warningCount")) if item.get("warningCount") is not None else "—"
        lines.append(
            f"| `{wid}` | {title} | {wtype} | **{status}** | {mode} | {pscore} | {cpu} | {gpu} | {mem} | {luma} | {warns} |"
        )

    lines.append("")
    lines.append("## Anomalies, Warnings & Parity Notes")
    lines.append("")
    any_notes = False
    for rec in records:
        item = rec["item"]
        parity = rec.get("parity") or {}
        notes: list[str] = []
        if item.get("error"):
            notes.append(f"**Render error**: `{item['error']}`")
        if item.get("flatFrameFlagged"):
            notes.append(
                f"**Flat/black frame flagged**: mean luma={item.get('averageLuma', 0):.2f}, "
                f"stdDev={item.get('lumaStdDev', 0):.2f} (< 2.0)"
            )
        for n in parity.get("notes", []):
            notes.append(f"**Parity**: {n}")
        for w in item.get("runtimeWarnings") or []:
            notes.append(f"Warning: `{w}`")
        if notes:
            any_notes = True
            lines.append(f"### `{item['id']}` — {item.get('title') or '(untitled)'}")
            for n in notes:
                lines.append(f"- {n}")
            lines.append("")
    if not any_notes:
        lines.append("_No anomalies, flat frames, or runtime warnings detected across all audited scenes._")
        lines.append("")

    return "\n".join(lines)


def _badge_class(item: dict[str, Any], parity: dict[str, Any] | None) -> tuple[str, str]:
    status = item.get("status", "")
    if status == "error":
        return "badge-error", "ERROR"
    if status == "flagged":
        return "badge-flag", "FLAT FRAME"
    if status == "catalog-only":
        return "badge-catalog", item.get("type", "catalog").upper()
    if parity and parity.get("grade") == "warn":
        return "badge-warn", "PARITY WARN"
    if (item.get("warningCount") or 0) > 0:
        return "badge-warn", f"OK ({item['warningCount']} WARN)"
    return "badge-ok", "PASS"


def _build_html(audit: dict[str, Any], records: list[dict[str, Any]]) -> str:
    cards_html: list[str] = []
    for rec in records:
        item = rec["item"]
        parity = rec.get("parity")
        b_cls, b_label = _badge_class(item, parity)
        wid = html.escape(str(item["id"]))
        title = html.escape(str(item.get("title") or "(untitled)"))
        wtype = html.escape(str(item.get("type", "?")))

        ref_thumb = rec.get("ref_thumb")
        kabe_thumb = rec.get("kabe_thumb")
        diff_thumb = rec.get("diff_thumb")

        thumbs: list[str] = []
        if ref_thumb:
            label = "Windows Ref" if (parity and parity["mode"] == "windows-ref") else "Workshop Preview"
            thumbs.append(f'<div class="thumb"><img src="{ref_thumb}" alt="{label}"><div class="cap">{label}</div></div>')
        if kabe_thumb:
            thumbs.append(f'<div class="thumb"><img src="{kabe_thumb}" alt="Kabe Render"><div class="cap">Kabe Render</div></div>')
        if diff_thumb:
            thumbs.append(f'<div class="thumb"><img src="{diff_thumb}" alt="4x Diff"><div class="cap">4x Diff</div></div>')
        thumbs_html = f'<div class="thumb-row">{"".join(thumbs)}</div>' if thumbs else '<div class="muted">No image preview</div>'

        metrics_rows: list[str] = []
        if item.get("type") == "scene" and item.get("status") != "error":
            metrics_rows.append(
                f"<span><b>CPU P50/P95:</b> {item['cpuP50Ms']:.2f} / {item['cpuP95Ms']:.2f} ms</span>"
            )
            metrics_rows.append(
                f"<span><b>GPU P50/P95:</b> {item['gpuP50Ms']:.2f} / {item['gpuP95Ms']:.2f} ms</span>"
            )
            metrics_rows.append(
                f"<span><b>RAM:</b> {item['physicalMemoryMB']:.1f} MB</span>"
            )
            metrics_rows.append(
                f"<span><b>Luma (Std):</b> {item['averageLuma']:.1f} ({item['lumaStdDev']:.1f})</span>"
            )
            if item.get("hasEmbeddedVideo"):
                metrics_rows.append('<span><b>Video Tex:</b> yes (realtime)</span>')
        elif item.get("error"):
            metrics_rows.append(f'<span class="err-text"><b>Error:</b> {html.escape(item["error"])}</span>')
        else:
            metrics_rows.append(f"<span><b>Entry:</b> {html.escape(str(item.get('entryFile', '')))}</span>")
            metrics_rows.append(f"<span><b>Properties:</b> {item.get('propertyCount', 0)}</span>")

        if parity:
            if parity["mode"] == "windows-ref":
                metrics_rows.append(
                    f"<span><b>SSIM:</b> {parity['ssim']:.4f}</span>"
                    f"<span><b>PSNR:</b> {parity['psnr_db']:.2f} dB</span>"
                    f"<span><b>MAE:</b> {parity['mae']:.2f}</span>"
                )
            else:
                metrics_rows.append(
                    f"<span><b>Hist Corr:</b> {parity['rgb_hist_correlation']:.3f}</span>"
                    f"<span><b>Mean dRGB:</b> {parity['mean_color_distance']:.1f}</span>"
                    f"<span><b>dLuma:</b> {parity['luma_delta']:+.1f}</span>"
                    f"<span><b>dSat:</b> {parity['saturation_delta']:+.3f}</span>"
                )

        warn_html = ""
        warnings = item.get("runtimeWarnings") or []
        pnotes = (parity or {}).get("notes") or []
        if warnings or pnotes:
            items_li = "".join(f"<li>{html.escape(n)}</li>" for n in pnotes)
            items_li += "".join(f"<li><code>{html.escape(w)}</code></li>" for w in warnings)
            warn_html = f'<details class="warn-box"><summary>{len(warnings) + len(pnotes)} note(s) / warning(s)</summary><ul>{items_li}</ul></details>'

        cards_html.append(f"""
        <div class="card">
          <div class="card-head">
            <div>
              <span class="wid">{wid}</span>
              <span class="title">{title}</span>
              <span class="type-pill">{wtype}</span>
            </div>
            <span class="badge {b_cls}">{b_label}</span>
          </div>
          {thumbs_html}
          <div class="metrics">{"".join(metrics_rows)}</div>
          {warn_html}
        </div>
        """)

    return f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Kabe Visual Parity &amp; Compatibility Audit</title>
<style>
  :root {{
    --bg: #0f1117; --panel: #171a22; --border: #272c3a; --text: #e6eaf2; --muted: #8f98ad;
    --ok: #2ecc71; --warn: #f1c40f; --err: #e74c3c; --cat: #5dade2;
  }}
  * {{ box-sizing: border-box; }}
  body {{ margin: 0; padding: 28px; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif; background: var(--bg); color: var(--text); }}
  h1 {{ margin: 0 0 8px 0; font-size: 24px; }}
  .sub {{ color: var(--muted); font-size: 13px; margin-bottom: 20px; }}
  .kpi-grid {{ display: grid; grid-template-columns: repeat(auto-fit, minmax(150px, 1fr)); gap: 12px; margin-bottom: 24px; }}
  .kpi {{ background: var(--panel); border: 1px solid var(--border); border-radius: 10px; padding: 14px; }}
  .kpi .val {{ font-size: 24px; font-weight: 700; }}
  .kpi .lbl {{ font-size: 12px; color: var(--muted); margin-top: 4px; }}
  .grid {{ display: grid; grid-template-columns: repeat(auto-fill, minmax(460px, 1fr)); gap: 16px; }}
  .card {{ background: var(--panel); border: 1px solid var(--border); border-radius: 12px; padding: 14px; display: flex; flex-direction: column; gap: 10px; }}
  .card-head {{ display: flex; justify-content: space-between; align-items: center; gap: 8px; }}
  .wid {{ font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; color: var(--muted); margin-right: 8px; }}
  .title {{ font-weight: 600; font-size: 14px; }}
  .type-pill {{ font-size: 11px; color: var(--muted); border: 1px solid var(--border); border-radius: 6px; padding: 1px 6px; margin-left: 6px; }}
  .badge {{ font-size: 11px; font-weight: 700; padding: 3px 8px; border-radius: 999px; white-space: nowrap; }}
  .badge-ok {{ background: rgba(46, 204, 113, 0.16); color: var(--ok); }}
  .badge-warn {{ background: rgba(241, 196, 15, 0.16); color: var(--warn); }}
  .badge-flag, .badge-error {{ background: rgba(231, 76, 60, 0.18); color: var(--err); }}
  .badge-catalog {{ background: rgba(93, 173, 226, 0.16); color: var(--cat); }}
  .thumb-row {{ display: flex; gap: 8px; flex-wrap: nowrap; overflow-x: auto; }}
  .thumb {{ flex: 1 1 0; min-width: 120px; background: #0b0d12; border-radius: 8px; overflow: hidden; border: 1px solid var(--border); }}
  .thumb img {{ width: 100%; height: 140px; object-fit: contain; display: block; background: #000; }}
  .thumb .cap {{ font-size: 11px; color: var(--muted); text-align: center; padding: 4px; }}
  .metrics {{ display: flex; flex-wrap: wrap; gap: 10px 14px; font-size: 12px; color: #cfd6e4; }}
  .metrics b {{ color: var(--muted); font-weight: 500; }}
  .err-text {{ color: var(--err); }}
  .muted {{ color: var(--muted); font-size: 12px; }}
  .warn-box {{ font-size: 12px; background: rgba(241, 196, 15, 0.08); border: 1px solid rgba(241, 196, 15, 0.25); border-radius: 8px; padding: 6px 10px; }}
  .warn-box summary {{ cursor: pointer; color: var(--warn); font-weight: 600; }}
  .warn-box ul {{ margin: 6px 0 0 18px; padding: 0; }}
  .warn-box li {{ margin: 3px 0; word-break: break-word; }}
</style>
</head>
<body>
  <h1>Kabe Visual Parity &amp; Compatibility Audit</h1>
  <div class="sub">
    Device: <b>{html.escape(str(audit.get('device') or 'N/A'))}</b> ({audit.get('width')}x{audit.get('height')}) &middot;
    Root: <code>{html.escape(str(audit.get('rootPath', '')))}</code> &middot;
    Generated: <code>{html.escape(str(audit.get('generatedAt', '')))}</code>
  </div>
  <div class="kpi-grid">
    <div class="kpi"><div class="val">{audit.get('totalCount', 0)}</div><div class="lbl">Total Wallpapers</div></div>
    <div class="kpi"><div class="val">{audit.get('sceneCount', 0)}</div><div class="lbl">Scene Wallpapers</div></div>
    <div class="kpi"><div class="val" style="color:var(--ok)">{audit.get('passedSceneCount', 0)}</div><div class="lbl">Scenes Passed</div></div>
    <div class="kpi"><div class="val" style="color:var(--warn)">{audit.get('flaggedSceneCount', 0)}</div><div class="lbl">Flat/Black Flagged</div></div>
    <div class="kpi"><div class="val" style="color:var(--err)">{audit.get('failedSceneCount', 0)}</div><div class="lbl">Render Errors</div></div>
    <div class="kpi"><div class="val" style="color:var(--cat)">{audit.get('videoCount', 0)} / {audit.get('webCount', 0)}</div><div class="lbl">Video / Web Catalog</div></div>
  </div>
  <div class="grid">
    {"".join(cards_html)}
  </div>
</body>
</html>
"""


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Compute Windows-reference / preview visual parity metrics and generate Markdown + HTML reports."
    )
    parser.add_argument("--audit-json", type=Path, required=True, help="Path to audit.json produced by kabe-cli audit")
    parser.add_argument("--output-dir", type=Path, required=True, help="Directory for parity_report.md, parity_report.html, and diff images")
    parser.add_argument("--windows-ref-dir", type=Path, default=None, help="Optional directory containing Windows Wallpaper Engine <id>.png captures")
    args = parser.parse_args()

    if not args.audit_json.exists():
        print(f"Error: audit JSON not found: {args.audit_json}", file=sys.stderr)
        return 2

    audit = json.loads(args.audit_json.read_text(encoding="utf-8"))
    args.output_dir.mkdir(parents=True, exist_ok=True)

    records: list[dict[str, Any]] = []
    summary_items: list[dict[str, Any]] = []

    for item in audit.get("items", []):
        wid = str(item.get("id", "unknown"))
        safe_id = "".join(c if (c.isalnum() or c in "-_") else "_" for c in wid) or "wallpaper"
        rendered_raw = item.get("renderedImagePath")
        preview_raw = item.get("previewPath")
        rendered_path = Path(rendered_raw) if rendered_raw else None
        preview_path = Path(preview_raw) if preview_raw else None

        win_ref_path: Path | None = None
        if args.windows_ref_dir is not None:
            for candidate in (args.windows_ref_dir / f"{wid}.png", args.windows_ref_dir / f"{safe_id}.png"):
                if candidate.exists():
                    win_ref_path = candidate
                    break

        parity: dict[str, Any] | None = None
        diff_thumb: str | None = None
        ref_thumb: str | None = None
        kabe_thumb: str | None = None

        if rendered_path and rendered_path.exists():
            kabe_thumb = _encode_thumb_data_uri(rendered_path)
            if win_ref_path is not None:
                parity = compare_windows_reference(rendered_path, win_ref_path, args.output_dir, safe_id)
                ref_thumb = _encode_thumb_data_uri(win_ref_path)
                diff_thumb = _encode_thumb_data_uri(Path(parity["diff_image_path"]))
            elif preview_path and preview_path.exists():
                parity = compare_preview(rendered_path, preview_path)
                ref_thumb = _encode_thumb_data_uri(preview_path)
        elif preview_path and preview_path.exists():
            ref_thumb = _encode_thumb_data_uri(preview_path)

        records.append({
            "item": item,
            "parity": parity,
            "ref_thumb": ref_thumb,
            "kabe_thumb": kabe_thumb,
            "diff_thumb": diff_thumb,
        })
        summary_items.append({
            "id": wid,
            "title": item.get("title"),
            "type": item.get("type"),
            "status": item.get("status"),
            "parity": parity,
        })

    md_path = args.output_dir / "parity_report.md"
    html_path = args.output_dir / "parity_report.html"
    summary_path = args.output_dir / "parity_summary.json"

    md_path.write_text(_build_markdown(audit, records), encoding="utf-8")
    html_path.write_text(_build_html(audit, records), encoding="utf-8")
    summary_path.write_text(
        json.dumps(
            {
                "backend": "PIL+numpy" if HAS_PIL_NUMPY else "sips+stdlib",
                "audit_json": str(args.audit_json),
                "windows_ref_dir": str(args.windows_ref_dir) if args.windows_ref_dir else None,
                "items": summary_items,
            },
            indent=2,
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )

    print(f"Wrote {md_path}")
    print(f"Wrote {html_path}")
    print(f"Wrote {summary_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
