#!/usr/bin/env python3
"""
Kabe Differential Verification & Performance Benchmark Suite (MIT License).

Audits real Steam Workshop Scene wallpapers for:
  1. Visual sanity (non-black frame coverage, dynamic range, contact-sheet filmstrip).
  2. Multi-frame motion smoothness (detects sawtooth jumps / frozen animations).
  3. Metal performance & memory (FPS, CPU P50/P95 ms, GPU P50/P95 ms, RSS MB).
  4. Optional live process head-to-head comparison (Kabe.app vs black-box reference app).

Usage:
  python3 scripts/diff_benchmark.py --cli .build/release/kabe-cli \
      --workshops "$HOME/Library/Application Support/Kabe/Workshops" \
      --out /tmp/kabe-diff-report
  python3 scripts/diff_benchmark.py --live-process Kabe --seconds 10
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

try:
    import numpy as np
    from PIL import Image
except ImportError:
    np = None  # type: ignore
    Image = None  # type: ignore


BENCH_RE = re.compile(
    r"(?P<fps>[0-9.]+)\s+FPS\s+\|\s+CPU P50/P95\s+(?P<cpu_p50>[0-9.]+)/(?P<cpu_p95>[0-9.]+)\s+ms\s+\|\s+"
    r"GPU P50/P95\s+(?P<gpu_p50>[0-9.]+)/(?P<gpu_p95>[0-9.]+)\s+ms\s+\|\s+"
    r"(?P<wall>[0-9.]+)\s+s wall\s+\|\s+(?P<mem>[0-9.]+)\s+MB"
)


def discover_scene_wallpapers(root: Path) -> list[tuple[str, str, Path]]:
    found: list[tuple[str, str, Path]] = []
    if not root.exists():
        return found
    for entry in sorted(root.iterdir()):
        if not entry.is_dir():
            continue
        pj = entry / "project.json"
        if not pj.exists():
            continue
        try:
            meta = json.loads(pj.read_text(encoding="utf-8", errors="ignore"))
        except Exception:
            continue
        if str(meta.get("type", "")).lower() == "scene":
            found.append((entry.name, str(meta.get("title", entry.name)), entry))
    return found


def run_benchmark(cli: Path, wallpaper: Path, width: int, height: int, frames: int) -> dict[str, Any]:
    proc = subprocess.run(
        [str(cli), "benchmark", str(wallpaper), "--width", str(width), "--height", str(height), "--frames", str(frames)],
        capture_output=True,
        text=True,
        check=False,
    )
    out = (proc.stdout or "") + "\n" + (proc.stderr or "")
    m = BENCH_RE.search(out)
    if proc.returncode != 0 or not m:
        return {"ok": False, "returncode": proc.returncode, "output": out.strip()[:400]}
    return {
        "ok": True,
        "fps": float(m.group("fps")),
        "cpu_p50_ms": float(m.group("cpu_p50")),
        "cpu_p95_ms": float(m.group("cpu_p95")),
        "gpu_p50_ms": float(m.group("gpu_p50")),
        "gpu_p95_ms": float(m.group("gpu_p95")),
        "wall_s": float(m.group("wall")),
        "memory_mb": float(m.group("mem")),
    }


def run_motion_audit(
    cli: Path, wallpaper: Path, out_dir: Path, wid: str, width: int, height: int, sample_frames: list[int]
) -> dict[str, Any]:
    if np is None or Image is None:
        return {"ok": False, "error": "PIL/numpy unavailable"}
    arrays = []
    images = []
    for fr in sample_frames:
        png = out_dir / f"{wid}-f{fr}.png"
        proc = subprocess.run(
            [str(cli), "render", str(wallpaper), "--output", str(png), "--width", str(width), "--height", str(height), "--frames", str(fr)],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0 or not png.exists():
            return {"ok": False, "error": proc.stderr.strip()[:300]}
        im = Image.open(png).convert("RGB")
        images.append(im)
        arrays.append(np.asarray(im, dtype=np.float32))

    # Build horizontal 4-frame filmstrip for quick visual inspection
    strip = Image.new("RGB", (width * len(images), height))
    for i, im in enumerate(images):
        strip.paste(im, (i * width, 0))
    strip_path = out_dir / f"{wid}-filmstrip.png"
    strip.save(strip_path)

    deltas = [float(np.abs(arrays[i + 1] - arrays[i]).mean()) for i in range(len(arrays) - 1)]
    nonzero_ratio = float((arrays[-1].max(axis=2) > 5).mean())
    smoothness_ratio = (max(deltas) / max(0.05, min(deltas))) if deltas else 1.0
    # Second-derivative jerk metric normalized by mean delta
    jerks = [abs(deltas[i + 1] - deltas[i]) for i in range(len(deltas) - 1)]
    mean_delta = sum(deltas) / max(1, len(deltas))
    max_jerk_ratio = (max(jerks) / max(0.05, mean_delta)) if jerks else 0.0

    return {
        "ok": True,
        "frames": sample_frames,
        "frame_deltas": [round(d, 3) for d in deltas],
        "smoothness_ratio": round(smoothness_ratio, 2),
        "max_jerk_ratio": round(max_jerk_ratio, 2),
        "non_black_coverage": round(nonzero_ratio, 4),
        "filmstrip": str(strip_path),
    }


def sample_live_process(name: str, seconds: int) -> dict[str, Any]:
    pids = subprocess.run(["pgrep", "-x", name], capture_output=True, text=True).stdout.strip().splitlines()
    if not pids:
        return {"ok": False, "error": f"Process '{name}' not running"}
    pid = pids[0].strip()
    cpus: list[float] = []
    rss_mbs: list[float] = []
    for _ in range(max(1, seconds)):
        ps = subprocess.run(["ps", "-o", "%cpu=,rss=", "-p", pid], capture_output=True, text=True).stdout.strip()
        parts = ps.split()
        if len(parts) >= 2:
            cpus.append(float(parts[0]))
            rss_mbs.append(float(parts[1]) / 1024.0)
        time.sleep(1.0)
    footprint_mb = None
    vm = subprocess.run(["vmmap", "--summary", pid], capture_output=True, text=True)
    for line in vm.stdout.splitlines():
        if line.startswith("Physical footprint:"):
            val = line.split(":", 1)[1].strip()
            if val.endswith("G"):
                footprint_mb = float(val[:-1]) * 1024.0
            elif val.endswith("M"):
                footprint_mb = float(val[:-1])
            elif val.endswith("K"):
                footprint_mb = float(val[:-1]) / 1024.0
            break
    return {
        "ok": True,
        "process": name,
        "pid": int(pid),
        "cpu_avg_pct": round(sum(cpus) / max(1, len(cpus)), 2),
        "cpu_min_pct": round(min(cpus), 2) if cpus else 0.0,
        "cpu_max_pct": round(max(cpus), 2) if cpus else 0.0,
        "rss_avg_mb": round(sum(rss_mbs) / max(1, len(rss_mbs)), 1),
        "physical_footprint_mb": round(footprint_mb, 1) if footprint_mb is not None else None,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Kabe differential verification & benchmark suite")
    ap.add_argument("--cli", type=Path, default=Path(".build/release/kabe-cli"))
    ap.add_argument("--workshops", type=Path, default=Path.home() / "Library/Application Support/Kabe/Workshops")
    ap.add_argument("--out", type=Path, default=Path("/tmp/kabe-diff-report"))
    ap.add_argument("--bench-width", type=int, default=1920)
    ap.add_argument("--bench-height", type=int, default=1080)
    ap.add_argument("--bench-frames", type=int, default=60)
    ap.add_argument("--live-process", type=str, default=None, help="Sample a live process (e.g. Kabe or WallpaperMachine)")
    ap.add_argument("--seconds", type=int, default=8)
    args = ap.parse_args()

    if args.live_process:
        res = sample_live_process(args.live_process, args.seconds)
        print(json.dumps(res, indent=2))
        return 0 if res.get("ok") else 1

    args.out.mkdir(parents=True, exist_ok=True)
    scenes = discover_scene_wallpapers(args.workshops)
    if not scenes:
        print(f"No scene wallpapers found in {args.workshops}", file=sys.stderr)
        return 1

    results: list[dict[str, Any]] = []
    print(f"{'ID':18s} | {'FPS':>7s} | {'CPU P50':>8s} | {'GPU P50':>8s} | {'RAM MB':>7s} | {'Smooth':>6s} | {'Jerk':>5s} | Title")
    print("-" * 105)
    for wid, title, path in scenes:
        bench = run_benchmark(args.cli, path, args.bench_width, args.bench_height, args.bench_frames)
        motion = run_motion_audit(args.cli, path, args.out, wid, 480, 270, [30, 45, 60, 75, 90])
        entry = {"id": wid, "title": title, "benchmark": bench, "motion": motion}
        results.append(entry)
        if bench.get("ok") and motion.get("ok"):
            print(
                f"{wid:18s} | {bench['fps']:7.1f} | {bench['cpu_p50_ms']:6.3f}ms | "
                f"{bench['gpu_p50_ms']:6.3f}ms | {bench['memory_mb']:7.1f} | "
                f"{motion['smoothness_ratio']:6.2f} | {motion['max_jerk_ratio']:5.2f} | {title[:32]}"
            )
        else:
            print(f"{wid:18s} | FAIL bench={bench.get('ok')} motion={motion.get('ok')} | {title[:32]}")

    report_path = args.out / "report.json"
    report_path.write_text(json.dumps(results, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"\nSaved full differential report to {report_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
