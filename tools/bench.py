#!/usr/bin/env python3
"""Repeatable binary/WASM size, cold-start, 5-seam, and VOPR benchmark runner for `handz`.

Modes:
  --sizes               Measure ReleaseSmall artifact sizes (+ gzip for WASM), cold-start
                        latency (`hz --version`), and peak RSS. Default if no mode is passed.
  --seams               Run `tests/seams_e2e.py` and capture its `SUMMARY: {...}` metrics.
  --sim                 Run `zig build sim -Doptimize=ReleaseSafe` and capture throughput.
  --all                 Enable `--sizes`, `--seams`, and `--sim`.

Options:
  --prebuilt-dir DIR    Inspect already-built artifacts under DIR (e.g. `zig-out`) with
                        zero rebuilds (<0.5s in CI). Local runs without this flag build
                        into an isolated temporary `--prefix` directory.
  --extra-artifact K=P  Include an additional prebuilt artifact path (repeatable, e.g.
                        `hz_no_net=/tmp/hz-nonet/bin/hz`).
  --quick               In local `--sizes` mode, build only `all` + `-Dno-net` chat.
  --sim-seeds N         Number of VOPR seeds for `--sim` (default: 2000).
  --cold-runs N         Number of `hz --version` reps for cold-start median (default: 25).
  --save PATH           Write structured JSON benchmark report to PATH.
  --compare PATH        Compare current results against a baseline JSON report.
  --check-budgets       Enforce binary/WASM size ceilings and exit non-zero on breach.
  --markdown            Output GitHub-flavored Markdown tables (ideal for $GITHUB_STEP_SUMMARY).
"""
from __future__ import annotations

import argparse
import gzip
import json
import os
import platform
import re
import statistics
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[1]

KIB = 1024
MIB = 1024 * 1024

# Hard size ceilings for ReleaseSmall artifacts.
BUDGETS_BYTES: dict[str, int] = {
    "hz_macos": int(1.85 * MIB),       # 1.85 MiB (aarch64-macos full hz)
    "hz_linux": int(1.95 * MIB),       # 1.95 MiB (x86_64-linux full hz)
    "hz_linux_x86_64": int(1.95 * MIB),
    "hz_no_net": 900 * KIB,            # 900 KiB (-Dno-net=true chat hz)
    "handz.wasm": 480 * KIB,           # 480 KiB (wasm32-freestanding all providers)
    "handz-wasi.wasm": 496 * KIB,      # 496 KiB (wasm32-wasi all providers)
}


def read_zon_version() -> str:
    zon = (REPO_ROOT / "build.zig.zon").read_text(encoding="utf-8")
    m = re.search(r'\.version\s*=\s*"([^"]+)"', zon)
    return m.group(1) if m else "unknown"


def git_short_sha() -> str:
    try:
        res = subprocess.run(
            ["git", "rev-parse", "--short", "HEAD"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=5,
        )
        if res.returncode == 0:
            return res.stdout.strip()
    except OSError:
        pass
    return "unknown"


def budget_for(name: str) -> int | None:
    if name == "hz":
        return BUDGETS_BYTES["hz_macos"] if sys.platform == "darwin" else BUDGETS_BYTES["hz_linux"]
    return BUDGETS_BYTES.get(name)


def fmt_bytes(n: int) -> str:
    if n >= MIB:
        return f"{n / MIB:.2f} MiB ({n:,} B)"
    return f"{n / KIB:.1f} KiB ({n:,} B)"


def fmt_delta_bytes(cur: int, base: int) -> str:
    diff = cur - base
    pct = (diff / base * 100.0) if base else 0.0
    sign = "+" if diff > 0 else ""
    return f"{sign}{diff:,} B ({sign}{pct:.2f}%)"


def inspect_artifact(path: Path, *, compute_gzip: bool = False) -> dict[str, Any]:
    raw = path.read_bytes()
    info: dict[str, Any] = {
        "path": str(path.relative_to(REPO_ROOT)) if path.is_relative_to(REPO_ROOT) else str(path),
        "bytes": len(raw),
        "kib": round(len(raw) / KIB, 2),
    }
    if compute_gzip:
        gz = gzip.compress(raw, compresslevel=9)
        info["gzip_bytes"] = len(gz)
        info["gzip_kib"] = round(len(gz) / KIB, 2)
    return info


def measure_cold_start(hz_bin: Path, reps: int) -> dict[str, Any]:
    if reps <= 0 or not hz_bin.is_file():
        return {}

    # Warm filesystem/dyld caches with 1 throwaway invocation, then time `reps` runs.
    probe = subprocess.run([str(hz_bin), "--version"], capture_output=True, text=True, timeout=10)
    if probe.returncode != 0:
        raise RuntimeError(f"{hz_bin} --version failed ({probe.returncode}): {probe.stderr}")

    samples_ms: list[float] = []
    for _ in range(reps):
        t0 = time.perf_counter()
        res = subprocess.run([str(hz_bin), "--version"], capture_output=True, timeout=10)
        elapsed = (time.perf_counter() - t0) * 1000.0
        if res.returncode != 0:
            raise RuntimeError(f"{hz_bin} --version exited {res.returncode}")
        samples_ms.append(elapsed)

    # Measure isolated child peak RSS in a fresh helper process so prior `zig` children
    # never contaminate `RUSAGE_CHILDREN`.
    rss_kib: float | None = None
    rss_probe = subprocess.run(
        [
            sys.executable,
            "-c",
            (
                "import resource, subprocess, sys; "
                "subprocess.run([sys.argv[1], '--version'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True); "
                "print(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss)"
            ),
            str(hz_bin),
        ],
        capture_output=True,
        text=True,
        timeout=10,
    )
    if rss_probe.returncode == 0 and rss_probe.stdout.strip().isdigit():
        raw_rss = int(rss_probe.stdout.strip())
        # macOS reports ru_maxrss in bytes; Linux reports KiB.
        rss_kib = round(raw_rss / KIB, 1) if sys.platform == "darwin" else float(raw_rss)

    samples_sorted = sorted(samples_ms)
    p95_idx = min(len(samples_sorted) - 1, max(0, int(len(samples_sorted) * 0.95) - 1))
    out: dict[str, Any] = {
        "version_output": probe.stdout.strip(),
        "reps": reps,
        "median_ms": round(statistics.median(samples_sorted), 2),
        "min_ms": round(samples_sorted[0], 2),
        "p95_ms": round(samples_sorted[p95_idx], 2),
    }
    if rss_kib is not None:
        out["peak_rss_kib"] = rss_kib
    return out


def collect_prebuilt_sizes(
    prebuilt_dir: Path,
    extra_artifacts: list[tuple[str, Path]],
    cold_runs: int,
) -> tuple[dict[str, dict[str, Any]], dict[str, Any]]:
    artifacts: dict[str, dict[str, Any]] = {}
    lib_ext = ".dylib" if sys.platform == "darwin" else ".so"

    candidates: list[tuple[str, Path, bool]] = [
        ("hz", prebuilt_dir / "bin" / "hz", False),
        ("hz_linux_x86_64", prebuilt_dir / "linux-x86_64" / "hz", False),
        (f"libhandz{lib_ext}", prebuilt_dir / "lib" / f"libhandz{lib_ext}", False),
        ("libhandz.a", prebuilt_dir / "lib" / "libhandz.a", False),
        ("handz.wasm", prebuilt_dir / "wasm" / "handz.wasm", True),
        ("handz-wasi.wasm", prebuilt_dir / "wasi" / "handz-wasi.wasm", True),
    ]
    for name, path in extra_artifacts:
        candidates.append((name, path, path.suffix == ".wasm"))

    for name, path, is_wasm in candidates:
        if path.is_file():
            artifacts[name] = inspect_artifact(path, compute_gzip=is_wasm)

    cold: dict[str, Any] = {}
    hz_bin = prebuilt_dir / "bin" / "hz"
    if hz_bin.is_file() and cold_runs > 0:
        cold = measure_cold_start(hz_bin, cold_runs)

    return artifacts, cold


def run_zig_build(args: list[str], prefix: Path) -> None:
    cmd = ["zig", "build", *args, "--prefix", str(prefix)]
    res = subprocess.run(cmd, cwd=str(REPO_ROOT), capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(
            f"Command failed ({res.returncode}): {' '.join(cmd)}\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )


def collect_local_sizes(
    *,
    quick: bool,
    cold_runs: int,
    extra_artifacts: list[tuple[str, Path]],
) -> tuple[dict[str, dict[str, Any]], dict[str, Any]]:
    artifacts: dict[str, dict[str, Any]] = {}
    cold: dict[str, Any] = {}
    lib_ext = ".dylib" if sys.platform == "darwin" else ".so"

    with tempfile.TemporaryDirectory(prefix="hz-bench-") as td:
        tmp = Path(td)

        # 1. Full native `all` profile (hz + clib + wasm + wasi)
        p_all = tmp / "all"
        run_zig_build(["all", "-Doptimize=ReleaseSmall"], p_all)
        for name, rel, is_wasm in (
            ("hz", Path("bin/hz"), False),
            (f"libhandz{lib_ext}", Path(f"lib/libhandz{lib_ext}"), False),
            ("libhandz.a", Path("lib/libhandz.a"), False),
            ("handz.wasm", Path("wasm/handz.wasm"), True),
            ("handz-wasi.wasm", Path("wasi/handz-wasi.wasm"), True),
        ):
            fp = p_all / rel
            if fp.is_file():
                artifacts[name] = inspect_artifact(fp, compute_gzip=is_wasm)

        hz_bin = p_all / "bin" / "hz"
        if hz_bin.is_file() and cold_runs > 0:
            cold = measure_cold_start(hz_bin, cold_runs)

        # 2. Zero-network chat profile (-Dno-net=true)
        p_nonet = tmp / "no-net"
        run_zig_build(
            ["-Dsurfaces=cli", "-Dproviders=chat", "-Dno-net=true", "-Doptimize=ReleaseSmall"],
            p_nonet,
        )
        if (p_nonet / "bin" / "hz").is_file():
            artifacts["hz_no_net"] = inspect_artifact(p_nonet / "bin" / "hz")

        if not quick:
            # 3. CLI-only full providers
            p_cli = tmp / "cli-only"
            run_zig_build(["-Dcli-only=true", "-Doptimize=ReleaseSmall"], p_cli)
            if (p_cli / "bin" / "hz").is_file():
                artifacts["hz_cli_only"] = inspect_artifact(p_cli / "bin" / "hz")

            # 4. Local-GPU HTTP/AF_UNIX profile
            p_gpu = tmp / "local-gpu"
            run_zig_build(
                [
                    "-Dsurfaces=cli",
                    "-Dproviders=chat",
                    "-Dno-tls=true",
                    "-Dno-oauth=true",
                    "-Doptimize=ReleaseSmall",
                ],
                p_gpu,
            )
            if (p_gpu / "bin" / "hz").is_file():
                artifacts["hz_local_gpu"] = inspect_artifact(p_gpu / "bin" / "hz")

            # 5. Single-provider WASM profiles
            p_wasm_resp = tmp / "wasm-responses"
            run_zig_build(["wasm", "-Dproviders=responses", "-Doptimize=ReleaseSmall"], p_wasm_resp)
            if (p_wasm_resp / "wasm" / "handz.wasm").is_file():
                artifacts["handz.wasm (responses)"] = inspect_artifact(
                    p_wasm_resp / "wasm" / "handz.wasm", compute_gzip=True
                )

            p_wasm_chat = tmp / "wasm-chat"
            run_zig_build(["wasm", "-Dproviders=chat", "-Doptimize=ReleaseSmall"], p_wasm_chat)
            if (p_wasm_chat / "wasm" / "handz.wasm").is_file():
                artifacts["handz.wasm (chat)"] = inspect_artifact(
                    p_wasm_chat / "wasm" / "handz.wasm", compute_gzip=True
                )

    for name, path in extra_artifacts:
        if path.is_file():
            artifacts[name] = inspect_artifact(path, compute_gzip=path.suffix == ".wasm")

    return artifacts, cold


def run_seams_bench() -> dict[str, Any]:
    res = subprocess.run(
        [sys.executable, str(REPO_ROOT / "tests" / "seams_e2e.py")],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=300,
    )
    if res.returncode != 0:
        raise RuntimeError(
            f"tests/seams_e2e.py failed ({res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )
    for line in reversed(res.stdout.splitlines()):
        if line.startswith("SUMMARY:"):
            return json.loads(line[len("SUMMARY:") :].strip())
    raise RuntimeError(f"Could not find SUMMARY JSON line in seams_e2e.py output:\n{res.stdout}")


def run_sim_bench(seeds: int) -> dict[str, Any]:
    t0 = time.perf_counter()
    res = subprocess.run(
        ["zig", "build", "sim", "-Doptimize=ReleaseSafe", "--", "--seeds", str(seeds)],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=300,
    )
    wall_ms = round((time.perf_counter() - t0) * 1000.0, 1)
    if res.returncode != 0:
        raise RuntimeError(
            f"zig build sim failed ({res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )
    combined = res.stdout + "\n" + res.stderr
    m = re.search(
        r"VOPR sim PASS:\s*(\d+)\s+seeds\s*\|\s*(.*?)\|\s*(\d+)ms",
        combined,
    )
    if not m:
        raise RuntimeError(f"Could not parse VOPR sim summary line:\n{combined}")
    parsed_seeds = int(m.group(1))
    elapsed_ms = int(m.group(3))
    stats: dict[str, int] = {}
    for k, v in re.findall(r"([a-z_]+)=(\d+)", m.group(2)):
        stats[k] = int(v)
    seeds_per_sec = round(parsed_seeds / (elapsed_ms / 1000.0), 1) if elapsed_ms > 0 else 0.0
    return {
        "seeds": parsed_seeds,
        "elapsed_ms": elapsed_ms,
        "wall_ms": wall_ms,
        "seeds_per_sec": seeds_per_sec,
        "stats": stats,
    }


def check_budgets(artifacts: dict[str, dict[str, Any]]) -> tuple[list[dict[str, Any]], list[str]]:
    checks: list[dict[str, Any]] = []
    failures: list[str] = []
    for name, info in artifacts.items():
        limit = budget_for(name)
        if limit is None:
            continue
        actual = int(info["bytes"])
        ok = actual <= limit
        checks.append(
            {
                "artifact": name,
                "bytes": actual,
                "budget_bytes": limit,
                "headroom_bytes": limit - actual,
                "ok": ok,
            }
        )
        if not ok:
            failures.append(
                f"{name}: {fmt_bytes(actual)} exceeds budget {fmt_bytes(limit)} "
                f"(+{actual - limit:,} B)"
            )
    if not checks:
        failures.append("no budgeted artifacts found to verify")
    return checks, failures


def render_markdown(
    report: dict[str, Any],
    baseline: dict[str, Any] | None,
    budget_checks: list[dict[str, Any]],
) -> str:
    lines: list[str] = []
    meta = report["meta"]
    lines.append(
        f"### `handz` Benchmark & Size Report (`{meta['version']}`, `{meta['platform']}`, `{meta['git_sha']}`)"
    )
    lines.append("")

    artifacts: dict[str, Any] = report.get("sizes", {})
    base_artifacts: dict[str, Any] = (baseline or {}).get("sizes", {})
    if artifacts:
        header = "| Artifact | Size | Gzip | Budget |"
        sep = "| --- | ---: | ---: | ---: |"
        if baseline is not None:
            header += " Delta |"
            sep += " ---: |"
        lines.append(header)
        lines.append(sep)
        for name, info in artifacts.items():
            size_str = fmt_bytes(info["bytes"])
            gz_str = fmt_bytes(info["gzip_bytes"]) if "gzip_bytes" in info else "—"
            limit = budget_for(name)
            if limit is not None:
                status = "PASS" if info["bytes"] <= limit else "FAIL"
                bud_str = f"`{status}` <= {limit / KIB:.0f} KiB" if limit < MIB else f"`{status}` <= {limit / MIB:.2f} MiB"
            else:
                bud_str = "—"
            row = f"| `{name}` | {size_str} | {gz_str} | {bud_str} |"
            if baseline is not None:
                if name in base_artifacts:
                    row += f" {fmt_delta_bytes(info['bytes'], base_artifacts[name]['bytes'])} |"
                else:
                    row += " — |"
            lines.append(row)
        lines.append("")

    cold = report.get("cold_start") or {}
    if cold:
        rss_part = f" | Peak RSS: **{cold['peak_rss_kib']:.1f} KiB**" if "peak_rss_kib" in cold else ""
        base_cold = (baseline or {}).get("cold_start") or {}
        delta_part = ""
        if "median_ms" in base_cold:
            diff = cold["median_ms"] - base_cold["median_ms"]
            delta_part = f" ({'+' if diff > 0 else ''}{diff:.2f} ms vs baseline)"
        lines.append(
            f"**Cold start (`hz --version`, n={cold['reps']}):** "
            f"median **{cold['median_ms']:.2f} ms**{delta_part} "
            f"(min {cold['min_ms']:.2f} ms, p95 {cold['p95_ms']:.2f} ms){rss_part}"
        )
        lines.append("")

    seams = report.get("seams")
    if seams:
        lines.append("#### 5-Seam Runtime Summary")
        lines.append("```json")
        lines.append(json.dumps(seams, indent=2))
        lines.append("```")
        lines.append("")

    sim = report.get("sim")
    if sim:
        lines.append(
            f"**VOPR simulator (`ReleaseSafe`):** `{sim['seeds']}` seeds in "
            f"**{sim['elapsed_ms']} ms** (**{sim['seeds_per_sec']:.1f} seeds/s**)"
        )
        lines.append("")

    if budget_checks:
        passed = sum(1 for c in budget_checks if c["ok"])
        lines.append(f"**Size budgets:** {passed}/{len(budget_checks)} passed")
        lines.append("")

    return "\n".join(lines)


def render_text(
    report: dict[str, Any],
    baseline: dict[str, Any] | None,
    budget_checks: list[dict[str, Any]],
) -> str:
    lines: list[str] = []
    meta = report["meta"]
    lines.append(
        f"handz bench ({meta['version']} | {meta['platform']} | git {meta['git_sha']})"
    )

    artifacts: dict[str, Any] = report.get("sizes", {})
    base_artifacts: dict[str, Any] = (baseline or {}).get("sizes", {})
    if artifacts:
        lines.append("\n[Sizes]")
        for name, info in artifacts.items():
            gz = f" | gz {info['gzip_kib']:.1f} KiB" if "gzip_kib" in info else ""
            limit = budget_for(name)
            bud = ""
            if limit is not None:
                tag = "PASS" if info["bytes"] <= limit else "FAIL"
                bud = f" | budget[{tag}] <= {limit / KIB:.0f} KiB"
            delta = ""
            if baseline is not None and name in base_artifacts:
                delta = f" | delta {fmt_delta_bytes(info['bytes'], base_artifacts[name]['bytes'])}"
            lines.append(f"  {name:24s} {fmt_bytes(info['bytes']):>26s}{gz}{bud}{delta}")

    cold = report.get("cold_start") or {}
    if cold:
        rss = f" | rss={cold['peak_rss_kib']:.1f} KiB" if "peak_rss_kib" in cold else ""
        lines.append(
            f"\n[Cold Start] hz --version (n={cold['reps']}): "
            f"median={cold['median_ms']:.2f}ms min={cold['min_ms']:.2f}ms p95={cold['p95_ms']:.2f}ms{rss}"
        )

    seams = report.get("seams")
    if seams:
        lines.append(f"\n[Seams] {json.dumps(seams)}")

    sim = report.get("sim")
    if sim:
        lines.append(
            f"\n[VOPR Sim] {sim['seeds']} seeds in {sim['elapsed_ms']}ms ({sim['seeds_per_sec']:.1f} seeds/s)"
        )

    if budget_checks:
        passed = sum(1 for c in budget_checks if c["ok"])
        lines.append(f"\n[Budgets] {passed}/{len(budget_checks)} passed")

    return "\n".join(lines)


def parse_extra_artifacts(raw_items: list[str]) -> list[tuple[str, Path]]:
    parsed: list[tuple[str, Path]] = []
    for item in raw_items:
        if "=" not in item:
            raise SystemExit(f"Invalid --extra-artifact '{item}': expected NAME=PATH")
        name, path_str = item.split("=", 1)
        name = name.strip()
        path_str = path_str.strip()
        if not name or not path_str:
            raise SystemExit(f"Invalid --extra-artifact '{item}': empty name or path")
        parsed.append((name, Path(path_str)))
    return parsed


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="handz repeatable benchmark & size-budget tool")
    p.add_argument("--sizes", action="store_true", help="Measure artifact sizes, cold-start, and peak RSS (default)")
    p.add_argument("--seams", action="store_true", help="Run tests/seams_e2e.py and collect SUMMARY metrics")
    p.add_argument("--sim", action="store_true", help="Run ReleaseSafe VOPR simulator throughput benchmark")
    p.add_argument("--all", action="store_true", help="Run --sizes, --seams, and --sim")
    p.add_argument("--prebuilt-dir", type=Path, default=None, help="Inspect prebuilt artifacts directory (0 rebuilds)")
    p.add_argument(
        "--extra-artifact",
        action="append",
        default=[],
        metavar="NAME=PATH",
        help="Additional prebuilt artifact to measure/check (repeatable)",
    )
    p.add_argument("--quick", action="store_true", help="In local --sizes mode, build only all + no-net chat")
    p.add_argument("--sim-seeds", type=int, default=2000, help="Seed count for --sim (default: 2000)")
    p.add_argument("--cold-runs", type=int, default=25, help="Repetitions for hz --version cold start (default: 25)")
    p.add_argument("--save", type=Path, default=None, help="Save structured JSON report to PATH")
    p.add_argument("--compare", type=Path, default=None, help="Compare against baseline JSON report at PATH")
    p.add_argument("--check-budgets", action="store_true", help="Fail non-zero if any size budget is exceeded")
    p.add_argument("--markdown", action="store_true", help="Format output as GitHub-flavored Markdown")
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    run_sizes = args.sizes or args.all or not (args.sizes or args.seams or args.sim)
    run_seams = args.seams or args.all
    run_sim = args.sim or args.all
    extra_artifacts = parse_extra_artifacts(args.extra_artifact)

    report: dict[str, Any] = {
        "meta": {
            "version": read_zon_version(),
            "git_sha": git_short_sha(),
            "platform": f"{platform.system().lower()}-{platform.machine().lower()}",
            "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        },
    }

    if run_sizes:
        if args.prebuilt_dir is not None:
            prebuilt = args.prebuilt_dir
            if not prebuilt.is_absolute():
                prebuilt = REPO_ROOT / prebuilt
            if not prebuilt.is_dir():
                raise SystemExit(f"Prebuilt directory not found: {prebuilt}")
            sizes, cold = collect_prebuilt_sizes(prebuilt, extra_artifacts, args.cold_runs)
        else:
            sizes, cold = collect_local_sizes(
                quick=args.quick,
                cold_runs=args.cold_runs,
                extra_artifacts=extra_artifacts,
            )
        report["sizes"] = sizes
        if cold:
            report["cold_start"] = cold

    if run_seams:
        report["seams"] = run_seams_bench()

    if run_sim:
        report["sim"] = run_sim_bench(args.sim_seeds)

    budget_checks: list[dict[str, Any]] = []
    budget_failures: list[str] = []
    if args.check_budgets:
        budget_checks, budget_failures = check_budgets(report.get("sizes", {}))
        report["budgets"] = budget_checks

    baseline: dict[str, Any] | None = None
    if args.compare is not None:
        baseline = json.loads(args.compare.read_text(encoding="utf-8"))

    if args.save is not None:
        args.save.parent.mkdir(parents=True, exist_ok=True)
        args.save.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    output = (
        render_markdown(report, baseline, budget_checks)
        if args.markdown
        else render_text(report, baseline, budget_checks)
    )
    print(output)

    if budget_failures:
        for msg in budget_failures:
            print(f"BUDGET FAIL: {msg}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
