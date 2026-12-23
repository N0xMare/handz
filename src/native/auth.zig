pub const util = @import("auth/util.zig");
const auth_store = @import("auth/store.zig");
pub const chatgpt = @import("auth/chatgpt.zig");
pub const grok = @import("auth/grok.zig");
pub const codex = @import("auth/codex.zig");
pub const claude = @import("auth/claude.zig");

pub const Value = util.Value;

pub const AGENT_NAME = chatgpt.AGENT_NAME;
pub const DYNAMIC_CLIENT_ID = chatgpt.DYNAMIC_CLIENT_ID;
pub const RESOURCE = chatgpt.RESOURCE;
pub const PLAN_SCOPE = chatgpt.PLAN_SCOPE;
pub const SCOPE = chatgpt.SCOPE;
pub const CALLBACK_PATH = chatgpt.CALLBACK_PATH;
pub const DEFAULT_PORT = chatgpt.DEFAULT_PORT;
pub const USAGE_URL = chatgpt.USAGE_URL;

pub const SYNC_REFRESH_MARGIN_S = util.SYNC_REFRESH_MARGIN_S;
pub const ASYNC_REFRESH_MARGIN_S = util.ASYNC_REFRESH_MARGIN_S;
pub const ASYNC_REFRESH_FAIL_COOLDOWN_S = util.ASYNC_REFRESH_FAIL_COOLDOWN_S;
pub const ASYNC_REFRESH_SUCCESS_COOLDOWN_S = util.ASYNC_REFRESH_SUCCESS_COOLDOWN_S;
pub const OAUTH_HTTP_TIMEOUT_MS = util.OAUTH_HTTP_TIMEOUT_MS;

pub const GROK_ISSUER = grok.GROK_ISSUER;
pub const GROK_CLIENT_ID = grok.GROK_CLIENT_ID;
pub const GROK_SCOPE = grok.GROK_SCOPE;
pub const GROK_PROXY_API_BASE = grok.GROK_PROXY_API_BASE;
pub const GROK_API_BASE = grok.GROK_API_BASE;
pub const GROK_DEVICE_GRANT_TYPE = grok.GROK_DEVICE_GRANT_TYPE;

pub const CODEX_CLIENT_ID = codex.CODEX_CLIENT_ID;
pub const CODEX_AUTH_BASE = codex.CODEX_AUTH_BASE;
pub const CODEX_API_BASE = codex.CODEX_API_BASE;
pub const CODEX_VERIFICATION_URL = codex.CODEX_VERIFICATION_URL;
pub const CODEX_DEVICE_REDIRECT = codex.CODEX_DEVICE_REDIRECT;

pub const CLAUDE_CLIENT_ID = claude.CLAUDE_CLIENT_ID;
pub const CLAUDE_API_BASE = claude.CLAUDE_API_BASE;

pub const TERMINAL_REFRESH_ERRORS = util.TERMINAL_REFRESH_ERRORS;
pub const AuthError = util.AuthError;
pub const GrokLoginError = util.GrokLoginError;

pub const AuthStore = auth_store.AuthStore;
pub const ResolvedCreds = auth_store.ResolvedCreds;

pub const AccountSummary = chatgpt.AccountSummary;
pub const LoginOptions = chatgpt.LoginOptions;
pub const LoginResult = chatgpt.LoginResult;
pub const IdTokenClaims = chatgpt.IdTokenClaims;
pub const checkIdToken = chatgpt.checkIdToken;

pub const GrokAccountStatus = grok.GrokAccountStatus;
pub const GrokLoginResult = grok.GrokLoginResult;

pub const CodexLoginResult = codex.CodexLoginResult;
pub const CodexAccountStatus = codex.CodexAccountStatus;
pub const CodexLogoutResult = codex.CodexLogoutResult;

pub const ClaudeLoginResult = claude.ClaudeLoginResult;
pub const ClaudeAccountStatus = claude.ClaudeAccountStatus;
pub const ClaudeLoginOptions = claude.ClaudeLoginOptions;

pub const isTerminalRefreshError = util.isTerminalRefreshError;
pub const isGrokTerminalRefreshError = util.isGrokTerminalRefreshError;
pub const urlEncode = util.urlEncode;

pub const isAsyncRefreshInflight = auth_store.isAsyncRefreshInflight;
pub const waitForAsyncRefresh = auth_store.waitForAsyncRefresh;

test {
    _ = @import("auth/tests.zig");
}
