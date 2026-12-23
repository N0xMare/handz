# Security Policy & Threat Model

`handz` (`hz`) is a minimal, zero-dependency coding-agent harness written in Zig. This document summarizes its trust boundaries, built-in hardening controls, and how to report vulnerabilities responsibly.

## Execution Model & Sandboxing

- **Direct OS-user execution:** `handz` executes model-issued `bash` tool calls directly as the invoking OS user. It does **not** include a built-in VM, container, seccomp, or macOS Sandbox isolation layer.
- **Recommended isolation:** When running `hz` against untrusted repositories, untrusted prompts, autonomous lifecycle hooks, or network-facing daemons, run `handz` inside a container, VM, or ephemeral sandbox with least-privilege filesystem and network access.
- **Command interception & recursion limits:**
  - `pre_bash` hooks in `~/.handz/config.json` can inspect, rewrite, or block commands before execution (`pre_bash` defaults to `on_error: "block"` so hook failures fail closed).
  - Nested `hz -p` invocations propagate `HANDZ_DEPTH` into child shell environments and fail closed with exit code `2` once `HANDZ_DEPTH >= HANDZ_MAX_DEPTH` (default `3`, clamped to `1..16`), preventing recursive agent fork bombs.
- **Air-gapped & minimal-OAuth builds:** Compile with `-Dno-net=true` (e.g. `-Dsurfaces=cli,mcp-serve,acp -Dproviders=chat -Dlink-libc=true`) to strip all TCP/HTTP/TLS/WebSocket/DNS/OAuth networking at compile time for strictly local `--engine-plugin` CLI and stdio ACP/MCP deployments. Compile with `-Doauth=all|chatgpt|grok|codex|claude|none` to strip unused OAuth code paths (ChatGPT/Grok/Codex auto-disable whenever `responses` or `net` is off; Claude auto-disables whenever `anthropic` or `net` is off).

## Network & Host Surface Hardening

- **Fail-closed non-loopback binding:** Both `hz serve` and `hz mcp-serve --http` refuse to start (exit code `2`) when bound to a non-loopback `--host` without `--token <SECRET>`, unless `--allow-unauthenticated` is explicitly passed.
- **Loopback `Host` / `Origin` CSRF & DNS-rebinding guard (`403`):** On unauthenticated loopback TCP binds (`hz serve` and `hz mcp-serve --http` without `--token`), `src/host/http_server.zig` (`isLoopbackRequestOriginAllowed`) rejects non-loopback `Host` headers (blocking DNS rebinding such as `Host: evil.com:7842`) and non-loopback or opaque (`Origin: null`) `Origin` headers with `403 Forbidden` (`{"error":"forbidden_origin"}`), while allowing non-browser CLI/curl/SDK/MCP clients that omit `Origin`.
- **Constant-time bearer authentication:** When `--token <SECRET>` is configured, every HTTP route except the unauthenticated `GET /health` liveness probe requires `Authorization: Bearer <SECRET>`, verified using SHA-256 hashing and constant-time comparison (`std.crypto.timing_safe.eql`).
- **Prefer `0600` `AF_UNIX` sockets locally (`BoundUnixListener`):** For local multi-session daemons (`hz serve --socket ~/.handz/daemon.sock`) and warm CodeMode MCP bridges (`hz mcp socket <name>`), prefer `AF_UNIX` sockets created with owner-only `0600` permissions rather than TCP listeners. `BoundUnixListener` (`src/host/http_server.zig`, used by `hz serve --socket`) acquires an exclusive non-blocking `0600` `<socket_path>.lock` lifetime lock *before* unlinking any stale socket (failing closed with `error.AddressInUse` if another live listener holds the path), binds under a mutex-clamped `0077` umask with `chmod 0600`, records the bound `(dev, ino)` identity via `lstat`/`statx` (`SYMLINK_NOFOLLOW`), and unlinks `<socket_path>` on cleanup only when `(dev, ino)` still matches (`hz mcp socket` follows the same lifetime-lock + inode-verified unlink pattern).
- **Connection, timeout & buffer bounds:**
  - Both `hz serve` and `hz mcp-serve --http` enforce a hard concurrency cap of `MAX_CONCURRENT_CONNS = 64` (returning `503 Service Unavailable` when saturated), `30 s` poll-based read timeouts (`net_util.DeadlineIo`), and a `16 MiB` HTTP request body limit.
  - Shared HTTP framing (`src/host/http_server.zig`) enforces RFC 9112 framing checks and rejects header injection (`CR`/`LF`/`NUL`).
  - Streaming parsers bound memory against hostile peers or pipes: `src/core/sse.zig` caps SSE lines at `16 MiB` and accumulated event data at `32 MiB`; `src/host/stdio_rpc.zig` bounds NDJSON lines cleanly across `hz acp` and stdio `hz mcp-serve` without unbounded allocation.

## Credentials, Blobs & Filesystem Confinement

- **Secret storage & prompts:**
  - `~/.handz/auth.json` is written atomically with owner-only `0600` permissions using `SyncMode.full` (`fcntl(F_FULLFSYNC)` on macOS, falling back to `fsync(2)` on Linux/`ENOTSUP`) and guarded by `flock` during OAuth refresh-token rotation.
  - `hz login <service>` disables POSIX TTY echo (`termios` `ECHO = false`) when reading API keys interactively so credentials are not echoed to the terminal.
  - Sign in with ChatGPT (`hz login chatgpt`) uses a remote-compatible paste-URL PKCE flow (binding no local loopback listener), and tokens are strictly origin-pinned (`planSigns` + `isAllowedExplicitOAuthBase`): under `--auth auto` they only sign `https://api.openai.com/v1` (never loopback), and explicit `--auth chatgpt` / `--provider chatgpt` fails closed (`InvalidOAuthEndpoint`) on cross-provider, untrusted remote, non-443, userinfo, query/fragment, or non-loopback plaintext endpoints (loopback is permitted only under explicit `--auth chatgpt` / `--provider chatgpt` for local test mocks). ChatGPT tokens are never sent to the Codex backend.
  - Codex OAuth (`hz login codex`) uses a device-code flow printing a verification URL and one-time code, then polling. Tokens live only in the isolated `codex` object of `~/.handz/auth.json` (never `~/.codex/auth.json`), are strictly origin-pinned under `--auth auto` to `https://chatgpt.com/backend-api/codex` (or exact `https://api.openai.com/v1`, routed to `https://chatgpt.com/backend-api/codex`, only when no ChatGPT login and no `OPENAI_API_KEY` are configured — never sent to loopback under `--auth auto`), and fail closed (`InvalidOAuthEndpoint`) under explicit `--auth codex` / `--provider codex` on cross-provider, untrusted remote, non-443, userinfo, query/fragment, or non-loopback plaintext endpoints (loopback is permitted only under explicit `--auth codex` / `--provider codex` for local test mocks). API keys are never sent to `https://chatgpt.com/backend-api/codex`. Codex logout validates the issuer URL and revokes the refresh token remotely with a concurrent-login guard before clearing local state.
  - Grok OAuth tokens (`hz login grok`, RFC 8628 device-code flow against `https://auth.x.ai`) are strictly isolated in `~/.handz/auth.json` (never reading or writing `~/.grok/auth.json`), strictly origin-pinned to official `https://` xAI/Grok endpoints (`api.x.ai`, `cli-chat-proxy.grok.com`) under `--auth auto` (never loopback), and fail closed (`InvalidOAuthEndpoint`) under explicit `--auth grok` / `--provider grok` on cross-provider, untrusted remote, non-443, userinfo, query/fragment, or non-loopback plaintext endpoints (loopback is permitted only under explicit `--auth grok` / `--provider grok` for local test mocks); refresh-token rotation uses the same `flock`-guarded, atomic `0600` `SyncMode.full` `~/.handz/auth.json` store with issuer scheme/loopback validation and joined background refresh threads.
  - Configured MCP server definitions preserve unexpanded `${VAR}` references on disk and only expand them in memory at runtime.
- **Attachments (`hz attach`) & session forking (`forkSession`):**
  - Source images are opened via a single POSIX descriptor (`O_RDONLY | O_NONBLOCK | O_CLOEXEC`) and validated with `fstat` (regular files only — FIFO-safe, zero TOCTOU), size caps (`4,000,000` bytes default), and 12-byte magic-byte MIME sniffing (PNG, JPEG, GIF, WEBP only) before atomic `0600` storage under `0700` `.state/blobs/<sha256>.<ext>`.
  - `forkSession` verifies `.state/blobs` realpath confinement inside the source session directory and opens the directory and each blob entry with `O_NOFOLLOW` + `O_NONBLOCK` + `O_CLOEXEC`, re-verifying regular-file `fstat` and image magic bytes before copying.
  - Wire image materialization (`loadImageBlob`) and pending attachment drains (`drainPendingAttachments`) strictly enforce realpath confinement to the session's `workdir` and `.state/blobs/` directory.
- **Cross-origin HTTP redirects:** Hop-by-hop `GET` redirect following (capped at 3 hops) automatically strips `Authorization` and `Cookie` headers whenever the target scheme, host, or port differs from the previous origin.
- **Verified release installer (`install.sh`):** Downloads release tarballs and `SHA256SUMS.txt` with explicit timeouts, enforces fail-closed SHA-256 verification (refusing to install if neither `sha256sum` nor `shasum` is available or on missing/duplicate/mismatched checksums), rejects symlinked archive directories/binaries and directory destinations, validates native staged binaries (`--version`) before atomic `mv` replacement, and cleans up temporary staging files on exit/signal.

## Reporting a Vulnerability

Please do **not** open a public GitHub issue for suspected security vulnerabilities.

Instead, report vulnerabilities privately through **GitHub Security Advisories** ("Report a vulnerability" under the repository's **Security** tab). Please include:

1. Affected `handz` version (`hz --version`) and compile-time build profile (e.g. `ReleaseFast`, `-Dsurfaces=...`, OS/architecture).
2. A clear description of the issue and its security impact.
3. Minimal reproduction steps or proof-of-concept input.

Maintainers will acknowledge receipt, investigate, coordinate a fix, and publish a security advisory once a patch is available.
