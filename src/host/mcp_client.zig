//! Public facade for the `hz mcp` client, transports, concurrent multiplexer,
//! `0600` `AF_UNIX` persistent daemon, and parallel NDJSON batch runner.

const std = @import("std");

pub const config = @import("mcp_client/config.zig");
pub const transport = @import("mcp_client/transport.zig");
pub const mux = @import("mcp_client/mux.zig");
pub const daemon = @import("mcp_client/daemon.zig");
pub const batch = @import("mcp_client/batch.zig");
pub const cli = @import("mcp_client/cli.zig");

// Constants
pub const PROTOCOL_VERSION = config.PROTOCOL_VERSION;
pub const CLIENT_NAME = config.CLIENT_NAME;
pub const CLIENT_VERSION = config.CLIENT_VERSION;
pub const DEFAULT_TIMEOUT_MS = config.DEFAULT_TIMEOUT_MS;
pub const DAEMON_IDLE_MS = config.DAEMON_IDLE_MS;
pub const MAX_TOOLS_PAGES = config.MAX_TOOLS_PAGES;
pub const MAX_CONCURRENT_CLIENTS = config.MAX_CONCURRENT_CLIENTS;
pub const DEFAULT_BATCH_CONCURRENCY = config.DEFAULT_BATCH_CONCURRENCY;
pub const MAX_BATCH_CONCURRENCY = config.MAX_BATCH_CONCURRENCY;

// Configuration, validation & formatting
pub const KV = config.KV;
pub const ServerSpec = config.ServerSpec;
pub const NamedServer = config.NamedServer;
pub const isValidServerName = config.isValidServerName;
pub const expandEnvVars = config.expandEnvVars;
pub const loadConfiguredServers = config.loadConfiguredServers;
pub const formatToolResult = config.formatToolResult;

// Transports & unified MCP client
pub const StdioTransport = transport.StdioTransport;
pub const HttpTransport = transport.HttpTransport;
pub const McpClient = transport.McpClient;

// Concurrent upstream multiplexer & persistent AF_UNIX daemon
pub const DaemonMux = mux.DaemonMux;
pub const socketPath = daemon.socketPath;
pub const sockCall = daemon.sockCall;
pub const serveDaemon = daemon.serveDaemon;
pub const PersistentClient = daemon.PersistentClient;

// Parallel NDJSON batch runner & CLI entry point
pub const BatchTarget = batch.BatchTarget;
pub const runBatch = batch.runBatch;
pub const cmdMcp = cli.cmdMcp;

test {
    std.testing.refAllDecls(@This());
    _ = config;
    _ = transport;
    _ = mux;
    _ = daemon;
    _ = batch;
    _ = cli;
    _ = @import("mcp_client/tests.zig");
}
