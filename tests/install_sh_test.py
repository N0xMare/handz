#!/usr/bin/env python3
"""Deterministic local-HTTP E2E test suite for `install.sh`.

Exercises:
  1. POSIX `/bin/sh -n` syntax validation and executable mode (`0755`).
  2. `--help` / `-h` and strict fail-closed CLI / flavor / version validation.
  3. Valid tarball + `SHA256SUMS.txt` download, semver `v`-prefix normalization,
     atomic install, `hz --version` execution, and `$PATH` hint logic.
  4. Tampered tarball (SHA-256 mismatch) fails closed without overwriting an
     existing `hz` binary in `--dir`.
  5. Missing, malformed, and duplicate `SHA256SUMS.txt` entries fail closed.
  6. All 6 release targets (`macos-{arm64,x86_64}`, `linux-{x86_64,aarch64}-{static,gnu}`)
     plus `--gnu` warning/fallback on macOS.
  7. Latest release redirect resolution (`/releases/latest` -> `/releases/tag/vX.Y.Z`)
     without hitting the GitHub REST API, plus invalid redirect rejection.
  8. Fail-closed refusal when neither `sha256sum` nor `shasum` is installed.
  9. Fail-closed rejection of archives missing `<pkg>/hz`, containing a symlink `<pkg>/hz`,
     or containing a symlinked `<pkg>` parent directory.
"""
from __future__ import annotations

import hashlib
import http.server
import io
import os
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
from pathlib import Path
from typing import Callable

REPO_ROOT = Path(__file__).resolve().parents[1]
INSTALL_SH = REPO_ROOT / "install.sh"


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def build_tarball(
    pkg: str,
    hz_bytes: bytes | None = None,
    *,
    symlink_target: str | None = None,
    symlink_parent_target: str | None = None,
) -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        if symlink_parent_target is not None:
            if hz_bytes is not None:
                info = tarfile.TarInfo(name=f"{symlink_parent_target}/hz")
                info.size = len(hz_bytes)
                info.mode = 0o755
                tf.addfile(info, io.BytesIO(hz_bytes))
            pinfo = tarfile.TarInfo(name=pkg)
            pinfo.type = tarfile.SYMTYPE
            pinfo.linkname = symlink_parent_target
            tf.addfile(pinfo)
        else:
            if symlink_target is not None:
                info = tarfile.TarInfo(name=f"{pkg}/hz")
                info.type = tarfile.SYMTYPE
                info.linkname = symlink_target
                tf.addfile(info)
            elif hz_bytes is not None:
                info = tarfile.TarInfo(name=f"{pkg}/hz")
                info.size = len(hz_bytes)
                info.mode = 0o755
                tf.addfile(info, io.BytesIO(hz_bytes))

            readme = b"# handz\n"
            rinfo = tarfile.TarInfo(name=f"{pkg}/README.md")
            rinfo.size = len(readme)
            rinfo.mode = 0o644
            tf.addfile(rinfo, io.BytesIO(readme))
    return buf.getvalue()


def make_stub_hz(label: str) -> bytes:
    return f"#!/bin/sh\necho 'hz {label}'\n".encode("utf-8")


class LocalReleaseServer:
    """In-process deterministic HTTP server serving static payloads and redirects."""

    def __init__(self) -> None:
        self.files: dict[str, bytes] = {}
        self.redirects: dict[str, str] = {}
        self.requests: list[tuple[str, str]] = []
        self._lock = threading.Lock()
        server_ref = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: object) -> None:  # noqa: A002
                pass

            def _serve(self, head_only: bool) -> None:
                path = self.path.split("?", 1)[0]
                with server_ref._lock:
                    server_ref.requests.append((self.command, path))
                    redirect_target = server_ref.redirects.get(path)
                    payload = server_ref.files.get(path)

                if redirect_target is not None:
                    self.send_response(302)
                    self.send_header("Location", redirect_target)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return

                if payload is not None:
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    if not head_only:
                        self.wfile.write(payload)
                    return

                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def do_GET(self) -> None:
                self._serve(head_only=False)

            def do_HEAD(self) -> None:
                self._serve(head_only=True)

        self._httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self._httpd.server_address[1]
        self.base_url = f"http://127.0.0.1:{self.port}"
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._httpd.shutdown()
        self._httpd.server_close()
        self._thread.join(timeout=5)

    def __enter__(self) -> "LocalReleaseServer":
        return self

    def __exit__(self, *exc: object) -> None:
        self.close()


def run_installer(
    args: list[str],
    *,
    env_overrides: dict[str, str | None] | None = None,
) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    for k in (
        "HANDZ_REPO",
        "HANDZ_VERSION",
        "HANDZ_FLAVOR",
        "HANDZ_INSTALL_DIR",
        "HANDZ_BASE_URL",
        "HANDZ_GITHUB_URL",
        "HANDZ_OS",
        "HANDZ_ARCH",
        "http_proxy",
        "https_proxy",
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "all_proxy",
        "ALL_PROXY",
    ):
        env.pop(k, None)
    env["NO_PROXY"] = "127.0.0.1,localhost"
    if env_overrides:
        for k, v in env_overrides.items():
            if v is None:
                env.pop(k, None)
            else:
                env[k] = v
    return subprocess.run(
        ["/bin/sh", str(INSTALL_SH), *args],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
    )


def host_suffix() -> str:
    sys_name = os.uname().sysname
    machine = os.uname().machine
    if sys_name == "Darwin":
        arch = "arm64" if machine in ("arm64", "aarch64") else "x86_64"
        return f"macos-{arch}"
    if sys_name == "Linux":
        arch = "aarch64" if machine in ("aarch64", "arm64") else "x86_64"
        return f"linux-{arch}-static"
    raise AssertionError(f"unsupported host OS for test: {sys_name}")


def test_posix_syntax_and_executable() -> None:
    print("  [1/9] POSIX /bin/sh -n syntax & executable mode ...", flush=True)
    assert INSTALL_SH.is_file(), f"missing {INSTALL_SH}"
    mode = INSTALL_SH.stat().st_mode
    assert (mode & stat.S_IXUSR) != 0, f"install.sh is not executable (mode {oct(mode)})"
    res = subprocess.run(["/bin/sh", "-n", str(INSTALL_SH)], capture_output=True, text=True, timeout=10)
    assert res.returncode == 0, f"sh -n failed:\n{res.stderr}"


def test_help_and_cli_validation() -> None:
    print("  [2/9] --help and strict CLI / flavor / version validation ...", flush=True)
    for flag in ("--help", "-h"):
        res = run_installer([flag])
        assert res.returncode == 0, f"{flag} failed: rc={res.returncode} stderr={res.stderr}"
        assert "Usage: install.sh" in res.stdout
        assert "--gnu" in res.stdout
        assert "--dir" in res.stdout

    bad_cases: list[tuple[list[str], dict[str, str | None], str]] = [
        (["--unknown-flag"], {}, "unknown option"),
        (["--version"], {}, "--version requires"),
        (["--dir"], {}, "--dir requires"),
        (["unexpected-pos"], {}, "unexpected positional"),
        (["--version", "v0.0.4"], {"HANDZ_FLAVOR": "musl", "HANDZ_OS": "linux", "HANDZ_ARCH": "x86_64"}, "invalid flavor"),
        (["--version", "v0.0.4"], {"HANDZ_FLAVOR": "bogus", "HANDZ_OS": "darwin", "HANDZ_ARCH": "arm64"}, "invalid flavor"),
        (["--version", "../evil"], {"HANDZ_BASE_URL": "http://127.0.0.1:9"}, "invalid version"),
        (["--version", "latest"], {"HANDZ_BASE_URL": "http://127.0.0.1:9"}, "invalid version"),
        ([], {"HANDZ_BASE_URL": "http://127.0.0.1:9"}, "HANDZ_BASE_URL"),
    ]
    for args, env_ov, needle in bad_cases:
        res = run_installer(args, env_overrides=env_ov)
        assert res.returncode == 2, f"expected rc=2 for {args} {env_ov}, got {res.returncode}: {res.stderr}"
        assert needle in res.stderr, f"expected {needle!r} in stderr, got: {res.stderr}"


def test_valid_install_atomic_and_path_hint() -> None:
    print("  [3/9] Valid tarball + SHA256SUMS.txt atomic install & PATH hint ...", flush=True)
    suffix = host_suffix()
    pkg = f"handz-v0.0.4-{suffix}"
    tarball = f"{pkg}.tar.gz"
    tb_bytes = build_tarball(pkg, make_stub_hz("0.0.4"))
    good_sha = sha256_hex(tb_bytes)

    # Include decoy filenames (including `<tarball>.sig`) and uppercase hex to verify strict parsing.
    sums = (
        f"{'0' * 64}  {tarball}.sig\n"
        f"{good_sha.upper()}  {tarball}\n"
        f"{'f' * 64}  handz-v0.0.4-other.tar.gz\n"
    ).encode("utf-8")

    with LocalReleaseServer() as srv, tempfile.TemporaryDirectory() as tmp:
        srv.files[f"/{tarball}"] = tb_bytes
        srv.files["/SHA256SUMS.txt"] = sums
        install_dir = Path(tmp) / "bin"

        # Pass `0.0.4` (without leading `v`) to verify normalization -> `v0.0.4`.
        res = run_installer(
            ["--version", "0.0.4", "--dir", str(install_dir)],
            env_overrides={"HANDZ_BASE_URL": srv.base_url},
        )
        assert res.returncode == 0, f"install failed: rc={res.returncode}\nstdout={res.stdout}\nstderr={res.stderr}"

        installed = install_dir / "hz"
        assert installed.is_file(), "hz binary was not installed"
        assert (installed.stat().st_mode & 0o777) == 0o755, f"unexpected mode: {oct(installed.stat().st_mode)}"
        assert list(install_dir.glob(".hz.tmp.*")) == [], "leftover temp file in install dir"

        ver = subprocess.run([str(installed), "--version"], capture_output=True, text=True, timeout=10)
        assert ver.returncode == 0 and ver.stdout.strip() == "hz 0.0.4", f"unexpected version output: {ver.stdout!r}"
        assert f"Installed {installed} (hz 0.0.4)" in res.stdout
        assert f'export PATH="{install_dir}:$PATH"' in res.stdout

        # When install_dir is already on PATH and script is piped via stdin (`curl ... | sh -s --`),
        # install succeeds with CRLF + binary-mode `*<filename>` checksums and omits the PATH hint.
        srv.files["/SHA256SUMS.txt"] = f"{good_sha} *{tarball}\r\n".encode("utf-8")
        env2 = os.environ.copy()
        for k in ("HANDZ_REPO", "HANDZ_VERSION", "HANDZ_FLAVOR", "HANDZ_INSTALL_DIR", "HANDZ_GITHUB_URL", "HANDZ_OS", "HANDZ_ARCH"):
            env2.pop(k, None)
        env2["HANDZ_BASE_URL"] = srv.base_url
        env2["PATH"] = f"{install_dir}:{os.environ.get('PATH', '')}"
        res2 = subprocess.run(
            ["/bin/sh", "-s", "--", "--version", "v0.0.4", "--dir", str(install_dir)],
            input=INSTALL_SH.read_text(encoding="utf-8"),
            env=env2,
            capture_output=True,
            text=True,
            timeout=30,
        )
        assert res2.returncode == 0, res2.stderr
        assert "export PATH=" not in res2.stdout


def test_tampered_tarball_preserves_existing() -> None:
    print("  [4/9] Tampered tarball fails closed without overwriting existing hz ...", flush=True)
    suffix = host_suffix()
    pkg = f"handz-v0.0.4-{suffix}"
    tarball = f"{pkg}.tar.gz"
    good_tb = build_tarball(pkg, make_stub_hz("0.0.4"))
    tampered_tb = build_tarball(pkg, make_stub_hz("0.0.4-tampered"))
    sums = f"{sha256_hex(good_tb)}  {tarball}\n".encode("utf-8")

    with LocalReleaseServer() as srv, tempfile.TemporaryDirectory() as tmp:
        srv.files[f"/{tarball}"] = tampered_tb
        srv.files["/SHA256SUMS.txt"] = sums
        install_dir = Path(tmp) / "bin"
        install_dir.mkdir(parents=True)
        existing = install_dir / "hz"
        sentinel = make_stub_hz("existing-sentinel")
        existing.write_bytes(sentinel)
        existing.chmod(0o755)

        res = run_installer(
            ["--version", "v0.0.4", "--dir", str(install_dir)],
            env_overrides={"HANDZ_BASE_URL": srv.base_url},
        )
        assert res.returncode != 0, "expected tampered tarball to fail closed"
        assert "mismatch" in res.stderr.lower(), f"expected mismatch error, got: {res.stderr}"
        assert existing.read_bytes() == sentinel, "existing hz binary was modified on checksum failure!"
        assert list(install_dir.glob(".hz.tmp.*")) == [], "leftover temp file after failure"


def test_missing_malformed_and_duplicate_checksums() -> None:
    print("  [5/9] Missing, malformed, and duplicate SHA256SUMS.txt entries fail closed ...", flush=True)
    suffix = host_suffix()
    pkg = f"handz-v0.0.4-{suffix}"
    tarball = f"{pkg}.tar.gz"
    tb_bytes = build_tarball(pkg, make_stub_hz("0.0.4"))
    good_sha = sha256_hex(tb_bytes)

    cases: list[tuple[str, bytes, str]] = [
        ("missing", f"{good_sha}  {tarball}.asc\n".encode("utf-8"), "not found"),
        ("malformed-short", f"deadbeef  {tarball}\n".encode("utf-8"), "malformed"),
        ("malformed-nonhex", f"{'z' * 64}  {tarball}\n".encode("utf-8"), "malformed"),
        ("duplicate", f"{good_sha}  {tarball}\n{good_sha}  {tarball}\n".encode("utf-8"), "multiple"),
    ]
    with LocalReleaseServer() as srv, tempfile.TemporaryDirectory() as tmp:
        srv.files[f"/{tarball}"] = tb_bytes
        for name, sums_bytes, expected_err in cases:
            srv.files["/SHA256SUMS.txt"] = sums_bytes
            install_dir = Path(tmp) / f"bin-{name}"
            res = run_installer(
                ["--version", "v0.0.4", "--dir", str(install_dir)],
                env_overrides={"HANDZ_BASE_URL": srv.base_url},
            )
            assert res.returncode != 0, f"case {name}: expected non-zero exit"
            assert expected_err in res.stderr.lower(), f"case {name}: expected {expected_err!r} in {res.stderr!r}"
            assert not (install_dir / "hz").exists(), f"case {name}: hz must not be installed"


def test_all_six_targets_and_flavor_selection() -> None:
    print("  [6/9] All 6 OS/arch/flavor release tarballs & macOS --gnu handling ...", flush=True)
    targets = [
        ("Darwin", "arm64", [], {}, "macos-arm64", False),
        ("Darwin", "x86_64", [], {}, "macos-x86_64", False),
        ("Darwin", "arm64", ["--gnu"], {}, "macos-arm64", True),
        ("Linux", "x86_64", [], {}, "linux-x86_64-static", False),
        ("Linux", "x86_64", ["--static"], {}, "linux-x86_64-static", False),
        ("Linux", "x86_64", ["--gnu"], {}, "linux-x86_64-gnu", False),
        ("Linux", "aarch64", [], {}, "linux-aarch64-static", False),
        ("Linux", "aarch64", [], {"HANDZ_FLAVOR": "gnu"}, "linux-aarch64-gnu", False),
    ]

    with LocalReleaseServer() as srv, tempfile.TemporaryDirectory() as tmp:
        sum_lines: list[str] = []
        unique_suffixes = sorted({t[4] for t in targets})
        for sfx in unique_suffixes:
            pkg = f"handz-v0.0.4-{sfx}"
            tb = build_tarball(pkg, make_stub_hz(f"0.0.4-{sfx}"))
            srv.files[f"/{pkg}.tar.gz"] = tb
            sum_lines.append(f"{sha256_hex(tb)}  {pkg}.tar.gz\n")
        srv.files["/SHA256SUMS.txt"] = "".join(sum_lines).encode("utf-8")

        for idx, (os_name, arch_name, cli_args, extra_env, expected_sfx, expect_note) in enumerate(targets):
            install_dir = Path(tmp) / f"target-{idx}"
            env_ov: dict[str, str | None] = {
                "HANDZ_BASE_URL": srv.base_url,
                "HANDZ_OS": os_name,
                "HANDZ_ARCH": arch_name,
                **extra_env,
            }
            before_count = len(srv.requests)
            res = run_installer(["--version", "v0.0.4", "--dir", str(install_dir), *cli_args], env_overrides=env_ov)
            assert res.returncode == 0, f"target {expected_sfx} failed: {res.stderr}"
            if expect_note:
                assert "linux-only" in res.stderr.lower(), f"expected macOS --gnu note, got: {res.stderr!r}"

            expected_path = f"/handz-v0.0.4-{expected_sfx}.tar.gz"
            recent_paths = [p for _, p in srv.requests[before_count:]]
            assert expected_path in recent_paths, f"expected request {expected_path}, saw {recent_paths}"

            ver = subprocess.run([str(install_dir / "hz"), "--version"], capture_output=True, text=True, timeout=10)
            assert ver.stdout.strip() == f"hz 0.0.4-{expected_sfx}", f"unexpected stub output: {ver.stdout!r}"


def test_latest_release_redirect_resolution() -> None:
    print("  [7/9] Latest release HTTP redirect resolution & invalid redirect rejection ...", flush=True)
    suffix = host_suffix()
    pkg = f"handz-v0.0.4-{suffix}"
    tarball = f"{pkg}.tar.gz"
    tb_bytes = build_tarball(pkg, make_stub_hz("0.0.4-latest"))
    sums = f"{sha256_hex(tb_bytes)}  {tarball}\n".encode("utf-8")

    with LocalReleaseServer() as srv, tempfile.TemporaryDirectory() as tmp:
        srv.redirects["/N0xMare/handz/releases/latest"] = f"{srv.base_url}/N0xMare/handz/releases/tag/v0.0.4"
        srv.files["/N0xMare/handz/releases/tag/v0.0.4"] = b"<html>v0.0.4</html>"
        srv.files[f"/N0xMare/handz/releases/download/v0.0.4/{tarball}"] = tb_bytes
        srv.files["/N0xMare/handz/releases/download/v0.0.4/SHA256SUMS.txt"] = sums

        install_dir = Path(tmp) / "bin-latest"
        res = run_installer(
            ["--dir", str(install_dir)],
            env_overrides={"HANDZ_GITHUB_URL": srv.base_url},
        )
        assert res.returncode == 0, f"latest install failed: rc={res.returncode}\nstderr={res.stderr}"
        ver = subprocess.run([str(install_dir / "hz"), "--version"], capture_output=True, text=True, timeout=10)
        assert ver.stdout.strip() == "hz 0.0.4-latest", f"unexpected output: {ver.stdout!r}"

        # Bad redirects must fail closed (e.g. redirect to `/releases` or `/releases/tag/latest`).
        for bad_target in (
            f"{srv.base_url}/N0xMare/handz/releases",
            f"{srv.base_url}/N0xMare/handz/releases/tag/latest",
        ):
            srv.redirects["/N0xMare/handz/releases/latest"] = bad_target
            srv.files[bad_target.removeprefix(srv.base_url)] = b"ok"
            bad_dir = Path(tmp) / "bin-bad-redirect"
            bad_res = run_installer(
                ["--dir", str(bad_dir)],
                env_overrides={"HANDZ_GITHUB_URL": srv.base_url},
            )
            assert bad_res.returncode != 0, f"expected bad redirect {bad_target} to fail"
            assert not (bad_dir / "hz").exists()


def test_missing_sha256_tool_fails_closed() -> None:
    print("  [8/9] Missing sha256sum/shasum fails closed (never skips verification) ...", flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        fake_bin = Path(tmp) / "fakebin"
        fake_bin.mkdir()
        for tool in ("sh", "curl", "wget", "uname", "tar", "mktemp", "cp", "chmod", "mv", "rm", "mkdir", "tr", "sed", "awk", "tail", "cat"):
            resolved = shutil.which(tool)
            if resolved:
                os.symlink(resolved, fake_bin / tool)

        install_dir = Path(tmp) / "bin"
        res = run_installer(
            ["--version", "v0.0.4", "--dir", str(install_dir)],
            env_overrides={
                "HANDZ_BASE_URL": "http://127.0.0.1:9",
                "PATH": str(fake_bin),
            },
        )
        assert res.returncode != 0, "expected refusal when neither sha256sum nor shasum is present"
        assert "sha256sum or shasum" in res.stderr.lower(), f"unexpected stderr: {res.stderr!r}"


def test_symlink_or_missing_binary_in_archive_fails_closed() -> None:
    print("  [9/9] Archive missing <pkg>/hz or containing symlinked <pkg> dir / <pkg>/hz fails closed ...", flush=True)
    suffix = host_suffix()
    pkg = f"handz-v0.0.4-{suffix}"
    tarball = f"{pkg}.tar.gz"

    bad_archives: list[tuple[str, bytes, str]] = [
        ("missing-bin", build_tarball(pkg, hz_bytes=None), "regular file"),
        ("symlink-bin", build_tarball(pkg, symlink_target="/bin/sh"), "regular file"),
        ("symlink-dir", build_tarball(pkg, make_stub_hz("evil"), symlink_parent_target="evil"), "directory"),
    ]
    with LocalReleaseServer() as srv, tempfile.TemporaryDirectory() as tmp:
        for label, tb, expected_err in bad_archives:
            srv.files[f"/{tarball}"] = tb
            srv.files["/SHA256SUMS.txt"] = f"{sha256_hex(tb)}  {tarball}\n".encode("utf-8")
            install_dir = Path(tmp) / f"bin-{label}"
            res = run_installer(
                ["--version", "v0.0.4", "--dir", str(install_dir)],
                env_overrides={"HANDZ_BASE_URL": srv.base_url},
            )
            assert res.returncode != 0, f"{label}: expected failure"
            assert expected_err in res.stderr.lower(), f"{label}: unexpected stderr: {res.stderr!r}"
            assert not (install_dir / "hz").exists()


def test_destination_dir_unrunnable_binary_and_tmpdir_cleanup() -> None:
    print("  [10/10] Empty flag values, directory destination, unrunnable binary guard, and TMPDIR cleanup ...", flush=True)
    for bad_args in (["--version", ""], ["--dir", ""]):
        res = run_installer(bad_args)
        assert res.returncode == 2, f"expected exit 2 for {bad_args}, got {res.returncode}"

    suffix = host_suffix()
    pkg = f"handz-v0.0.4-{suffix}"
    tarball = f"{pkg}.tar.gz"
    broken_bin = b"#!/bin/sh\nexit 127\n"
    broken_tb = build_tarball(pkg, broken_bin)
    good_tb = build_tarball(pkg, make_stub_hz("0.0.4-good"))

    with LocalReleaseServer() as srv, tempfile.TemporaryDirectory() as tmp:
        priv_tmp = Path(tmp) / "priv_tmp"
        priv_tmp.mkdir()

        # 1. Existing directory at <dir>/hz is rejected cleanly.
        srv.files[f"/{tarball}"] = good_tb
        srv.files["/SHA256SUMS.txt"] = f"{sha256_hex(good_tb)}  {tarball}\n".encode("utf-8")
        dir_dest = Path(tmp) / "bin-dir-collision"
        (dir_dest / "hz").mkdir(parents=True)
        res_dir = run_installer(
            ["--version", "v0.0.4", "--dir", str(dir_dest)],
            env_overrides={"HANDZ_BASE_URL": srv.base_url, "TMPDIR": str(priv_tmp)},
        )
        assert res_dir.returncode != 0 and "directory" in res_dir.stderr.lower(), (
            f"expected directory destination error, got rc={res_dir.returncode} stderr={res_dir.stderr!r}"
        )
        assert (dir_dest / "hz").is_dir()
        assert list(priv_tmp.iterdir()) == [], f"TMPDIR leaked files after dir error: {list(priv_tmp.iterdir())}"

        # 2. Unrunnable native binary fails pre-mv validation and preserves existing hz.
        srv.files[f"/{tarball}"] = broken_tb
        srv.files["/SHA256SUMS.txt"] = f"{sha256_hex(broken_tb)}  {tarball}\n".encode("utf-8")
        keep_dir = Path(tmp) / "bin-keep"
        keep_dir.mkdir()
        existing = keep_dir / "hz"
        existing.write_bytes(make_stub_hz("0.0.3-existing"))
        existing.chmod(0o755)
        res_bad = run_installer(
            ["--version", "v0.0.4", "--dir", str(keep_dir)],
            env_overrides={"HANDZ_BASE_URL": srv.base_url, "TMPDIR": str(priv_tmp)},
        )
        assert res_bad.returncode != 0 and "failed to execute" in res_bad.stderr.lower(), (
            f"expected unrunnable binary rejection, got rc={res_bad.returncode} stderr={res_bad.stderr!r}"
        )
        assert "0.0.3-existing" in existing.read_text(encoding="utf-8")
        assert list(priv_tmp.iterdir()) == [], f"TMPDIR leaked files after bad binary: {list(priv_tmp.iterdir())}"
        assert [p.name for p in keep_dir.iterdir()] == ["hz"], f"staged temp file leaked: {list(keep_dir.iterdir())}"

        # 3. Clean install leaves private TMPDIR empty.
        srv.files[f"/{tarball}"] = good_tb
        srv.files["/SHA256SUMS.txt"] = f"{sha256_hex(good_tb)}  {tarball}\n".encode("utf-8")
        res_ok = run_installer(
            ["--version", "v0.0.4", "--dir", str(keep_dir)],
            env_overrides={"HANDZ_BASE_URL": srv.base_url, "TMPDIR": str(priv_tmp)},
        )
        assert res_ok.returncode == 0, f"expected clean upgrade, got stderr={res_ok.stderr!r}"
        assert "0.0.4-good" in existing.read_text(encoding="utf-8")
        assert list(priv_tmp.iterdir()) == [], f"TMPDIR leaked files after clean install: {list(priv_tmp.iterdir())}"


def main() -> int:
    tests: list[Callable[[], None]] = [
        test_posix_syntax_and_executable,
        test_help_and_cli_validation,
        test_valid_install_atomic_and_path_hint,
        test_tampered_tarball_preserves_existing,
        test_missing_malformed_and_duplicate_checksums,
        test_all_six_targets_and_flavor_selection,
        test_latest_release_redirect_resolution,
        test_missing_sha256_tool_fails_closed,
        test_symlink_or_missing_binary_in_archive_fails_closed,
        test_destination_dir_unrunnable_binary_and_tmpdir_cleanup,
    ]
    print("Running install.sh deterministic local-HTTP E2E suite...")
    for fn in tests:
        fn()
    print(f"PASS: all {len(tests)} install.sh E2E tests succeeded.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
