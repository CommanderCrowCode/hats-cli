#!/usr/bin/env bash
# hats — Switch between Claude Code and Codex accounts like changing hats
# https://github.com/CommanderCrowCode/hats

VERSION="1.2.0"
COMMIT="dev"
set -euo pipefail

# Guard: force bash to read the entire script into memory before executing,
# so a mid-session install/upgrade can't corrupt a running instance.
# shellcheck disable=SC2317
{

# Non-interactive callers do not load the operator's interactive shell files.
# Source the canonical runtime PATH, when present, before resolving any harness
# binary. The explicit existence guard is required for bash 3.2: sourcing a
# missing file here can trip errexit even when the source command is followed by
# `|| true`.
_hats_agent_runtime_path_file="${AGENT_RUNTIME_PATH_FILE:-$HOME/.config/agent-runtime-path.sh}"
if [ -f "$_hats_agent_runtime_path_file" ]; then
  # shellcheck disable=SC1090
  source "$_hats_agent_runtime_path_file" 2>/dev/null || true
fi
unset _hats_agent_runtime_path_file

HATS_DIR="${HATS_DIR:-$HOME/.hats}"
HATS_CONFIG="$HATS_DIR/config.toml"
# Audit log: opt-in via HATS_AUDIT=1 (default path $HATS_DIR/audit.log) OR
# HATS_AUDIT_LOG=/custom/path. Records account-mutating + swap events as
# one JSON object per line (JSONL). Read-only commands (list/doctor/help/
# version/status/completion/providers) are NOT logged — they don't mutate
# state and would otherwise dwarf the signal on shared machines.
HATS_AUDIT="${HATS_AUDIT:-0}"
HATS_AUDIT_LOG="${HATS_AUDIT_LOG:-$HATS_DIR/audit.log}"
HATS_LOG="${HATS_LOG:-$HATS_DIR/hats.log}"
HATS_USAGE="${HATS_USAGE:-$HATS_DIR/usage.json}"
HATS_USAGE_CACHE="${HATS_USAGE_CACHE:-$HATS_DIR/usage-cache.json}"
HATS_USAGE_TTL_SECONDS="${HATS_USAGE_TTL_SECONDS:-300}"
# Short TTL for TRANSIENT fetch-failures (network/HTTP-5xx/rate-limit/timeout)
# so a momentary blip self-heals in <1min instead of being served stale for the
# full success-TTL (MSH-1466: a single 11:29 codex fetch-fail amplified into a
# 5-min false "all-codex blackout"). By-design/persistent unknowns (kimi
# not-web-exposed, auth/token-expired) keep the normal TTL — re-hammering them
# does not help.
HATS_USAGE_FAIL_TTL_SECONDS="${HATS_USAGE_FAIL_TTL_SECONDS:-45}"
HATS_CLAUDE_USAGE_URL="${HATS_CLAUDE_USAGE_URL:-https://api.anthropic.com/api/oauth/usage}"
HATS_CODEX_USAGE_URL="${HATS_CODEX_USAGE_URL:-https://chatgpt.com/backend-api/wham/usage}"
# kimi-code (kimi-cli HARNESS, OAuth) usage + token-refresh (MSH-1432). The
# usages endpoint sits under the coding API base; the OAuth token endpoint +
# device-flow client_id live on auth.kimi.com. All env-overridable.
HATS_KIMI_USAGE_URL="${HATS_KIMI_USAGE_URL:-https://api.kimi.com/coding/v1/usages}"
HATS_KIMI_OAUTH_TOKEN_URL="${HATS_KIMI_OAUTH_TOKEN_URL:-https://auth.kimi.com/api/oauth/token}"
HATS_KIMI_OAUTH_CLIENT_ID="${HATS_KIMI_OAUTH_CLIENT_ID:-17e5f671-d194-4dfb-9706-5516cb48c098}"

# antigravity (Gemini via the `agy` CLI) usage (MSH-1572). The Code Assist
# backend at cloudcode-pa.googleapis.com is reachable as JSON-over-HTTPS
# (gRPC-JSON transcoding); retrieveUserQuota returns per-model remainingFraction
# buckets. v1internal (undocumented) — the fetch degrades to usage-unknown on
# any non-200/parse change, never erroring. Env-overridable (smoke points it at
# a bad URL to exercise the degrade path).
HATS_ANTIGRAVITY_QUOTA_URL="${HATS_ANTIGRAVITY_QUOTA_URL:-https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota}"

# ── Kimi backend-alias credential ────────────────────────────────────────────
# Kimi (Moonshot) provides an Anthropic-compatible endpoint, so the stock
# `claude` binary works against it via ANTHROPIC_BASE_URL + ANTHROPIC_API_KEY.
# Kimi accounts use the Claude account layout with their own launch environment.
# Scope ANTHROPIC_BASE_URL and ANTHROPIC_API_KEY to the `claude` invocation.
HATS_KIMI_ACCOUNT_NAME="${HATS_KIMI_ACCOUNT_NAME:-lorrain}"
HATS_KIMI_LEGACY_ACCOUNT_NAME="${HATS_KIMI_LEGACY_ACCOUNT_NAME:-kimi}"
# Kimi's official third-party-agents doc prescribes api.kimi.com/coding/ as
# the Anthropic-compatible endpoint. The prior default (api.moonshot.ai/
# anthropic) is Moonshot's general-purpose inference endpoint and fails the
# canary because it doesn't host the coding-agent-specific routes. See
# https://www.kimi.com/code/docs/en/more/third-party-agents.html.
HATS_KIMI_BASE_URL="${HATS_KIMI_BASE_URL:-https://api.kimi.com/coding/}"
# Kimi's OpenAI-compatible endpoint for codex (OPENAI-compat sibling to the
# Anthropic-compat /coding/ path used by claude). Kimi's Roo Code recipe in
# the same third-party-agents doc points at /coding/v1 on the same host;
# operators can override to api.moonshot.ai/v1 if their subscription routes
# differently.
HATS_KIMI_CODEX_BASE_URL="${HATS_KIMI_CODEX_BASE_URL:-https://api.kimi.com/coding/v1}"
# Default model for the codex-kimi provider block. INTENTIONALLY EMPTY:
# Kimi's release cadence (K2 → K2.5 → K2.6 in a few months) makes any hardcoded
# model default a staleness liability. hats owns credential + transport; the
# provider owns model selection. When empty, _ensure_kimi_codex_config_toml
# omits the `model` field entirely so codex routes to the endpoint's provider
# default. Operators override explicitly via HATS_KIMI_CODEX_MODEL or at call
# time with `codex -m <name>`.
HATS_KIMI_CODEX_MODEL="${HATS_KIMI_CODEX_MODEL:-}"
# codex-kimi first-class account name (2026-05-17). Distinct from
# HATS_KIMI_ACCOUNT_NAME ("kimi") which stays bound to the claude-kimi
# alias. The codex-kimi alias graduates to a first-class registered
# codex credential — `hats list` shows it alongside astartes/slaanesh,
# `hats swap nurgle` Just Works. Default name "nurgle" matches the
# existing Warhammer-themed codex pool (astartes/slaanesh). Backed by
# the SAME Infisical KIMI_API_KEY at /apps/hats (shared with
# yutu and any other kimi-cli pool account).
HATS_KIMI_CODEX_ACCOUNT_NAME="${HATS_KIMI_CODEX_ACCOUNT_NAME:-nurgle}"
HATS_KIMI_INFISICAL_SECRET_NAME="${HATS_KIMI_INFISICAL_SECRET_NAME:-KIMI_API_KEY}"
HATS_KIMI_INFISICAL_PATH="${HATS_KIMI_INFISICAL_PATH:-}"
HATS_KIMI_INFISICAL_PROJECT_ID="${HATS_KIMI_INFISICAL_PROJECT_ID:-}"
HATS_KIMI_ENV_FILE="${HATS_KIMI_ENV_FILE:-$HOME/.infisical.env}"
HATS_RELAY_MESH_DIR="${HATS_RELAY_MESH_DIR:-$HOME/relay-mesh}"
# Optional MCP integration. An empty URL leaves the provider configuration alone.
HATS_RELAY_MESH_MCP_URL="${HATS_RELAY_MESH_MCP_URL:-}"

# codex-kimi LiteLLM proxy (MSH-647, 2026-05-16). codex v0.118.0+ rejects
# wire_api="chat"; Kimi only serves /chat/completions. hats bundles a
# LiteLLM proxy that exposes /v1/responses on localhost and bridges to
# Kimi's /v1/chat/completions upstream, so codex_kimi works end-to-end
# without operator-side LiteLLM lifecycle management.
HATS_KIMI_CODEX_PROXY_VENV="${HATS_KIMI_CODEX_PROXY_VENV:-$HOME/.local/share/litellm-hats/.venv}"
HATS_KIMI_CODEX_PROXY_PORT="${HATS_KIMI_CODEX_PROXY_PORT:-4717}"
HATS_KIMI_CODEX_PROXY_HOST="${HATS_KIMI_CODEX_PROXY_HOST:-127.0.0.1}"
HATS_KIMI_CODEX_PROXY_RUNTIME="${HATS_KIMI_CODEX_PROXY_RUNTIME:-$HATS_DIR/codex/$HATS_KIMI_CODEX_ACCOUNT_NAME/proxy}"

# kimi-cli account naming pool — Chinese lunar/space mission + mythology theme,
# fits MoonshotAI's brand and avoids the `kimi` name collision with the
# kimi-via-claude flow (which owns ~/.hats/claude/lorrain/). Each name maps to a
# real Chinese spacecraft / lunar mission / related mythology, picked for
# being shell-safe (lowercase ASCII, short, no English-word collisions).
# Pool order (use top-down when adding new accounts):
#   yutu     — 玉兔 Jade Rabbit (Chang'e's companion + Chinese lunar rover)
#   change   — 嫦娥 Chang'e (moon goddess + Chinese lunar mission series)
#   xihe     — 羲和 sun goddess (Chinese solar-observation satellite 2021)
#   tianwen  — 天问 sky-question (Chinese Mars mission)
#   beidou   — 北斗 Big Dipper (Chinese GNSS constellation)
#   wukong   — 悟空 Monkey King (Chinese dark-matter satellite 2015)
#   mozi     — 墨子 philosopher (Chinese quantum-comms satellite 2016)
# Default for `hats kimi-cli init`: `yutu` — short, shell-safe, no collision
# with the English verb `change` (which would read awkwardly in CLI docs).
# See docs/kimi-cli-naming.md for the full pool + ratification thread.
HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME="${HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME:-yutu}"

CURRENT_PROVIDER="claude"
PROVIDER_TITLE=""
PROVIDER_DIR=""
BASE_DIR=""
RUNTIME_DIR=""
RUNTIME_COMMAND=""
RUNTIME_ENV_VAR=""
DEFAULT_KEY=""
PRIMARY_AUTH_FILE=""
ISOLATED_PATTERNS=()
SHARED_ALLOWLIST=()

# ── Helpers ──────────────────────────────────────────────────────

die() {
  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "$*" <<'PYEOF' 2>/dev/null || printf '{"error":"%s","rc":1}\n' "$*"
import json, sys
print(json.dumps({"error": sys.argv[1], "rc": 1}))
PYEOF
  else
    echo "Error: $*" >&2
  fi
  exit 1
}

_hats_timeout() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "$@"
    return
  fi
  python3 -c '
import subprocess, sys
try:
    sys.exit(subprocess.run(sys.argv[2:], timeout=float(sys.argv[1])).returncode)
except subprocess.TimeoutExpired:
    sys.exit(124)
except FileNotFoundError:
    sys.exit(127)
' "$@"
}

log_warn() { echo "Warning: $*" >&2; }

_verbose() {
  [ "${HATS_VERBOSE:-0}" -gt 0 ] 2>/dev/null || return 0
  echo "hats[$1] ${*:2}" >&2
}

_is_macos() {
  [ "$(uname -s 2>/dev/null || echo unknown)" = "Darwin" ]
}

_detect_platform_capabilities() {
  local platform_file="$HATS_DIR/platform.json"
  [ -f "$platform_file" ] && return 0
  mkdir -p "$HATS_DIR"
  local platform="linux"
  _is_macos && platform="darwin"
  local gnu_stat=false gnu_sed=false gnu_date=false
  stat --version >/dev/null 2>&1 && gnu_stat=true
  sed --version >/dev/null 2>&1 && gnu_sed=true
  date --version >/dev/null 2>&1 && gnu_date=true
  local oauth_token_file=false
  _is_macos && oauth_token_file=true
  python3 - "$platform" "$gnu_stat" "$gnu_sed" "$gnu_date" "$oauth_token_file" "$platform_file" <<'PYEOF'
import json, sys
platform, gnu_stat, gnu_sed, gnu_date, oauth_token_file, path = sys.argv[1:]
data = {
    "platform": platform,
    "gnu_stat": gnu_stat == "true",
    "gnu_sed": gnu_sed == "true",
    "gnu_date": gnu_date == "true",
    "oauth_token_file": oauth_token_file == "true"
}
with open(path, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PYEOF
}

_claude_uses_oauth_token_file() {
  [ "$CURRENT_PROVIDER" = "claude" ] || return 1
  _detect_platform_capabilities
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("oauth_token_file") else 1)' "$HATS_DIR/platform.json" 2>/dev/null
}

# Append one JSON line to the audit log. No-op unless HATS_AUDIT=1. Keys
# are passed as alternating name/value args after the event string. Values
# are shell-escaped by python3 (same argv-via-stdin pattern as _token_info_*
# to avoid shell-meta injection from $USER / account names). Errors are
# swallowed — audit failure must never break the user's command.
_audit_log() {
  [ "$HATS_AUDIT" = "1" ] || return 0
  local event="$1"; shift
  local logdir
  logdir=$(dirname "$HATS_AUDIT_LOG")
  mkdir -p "$logdir" 2>/dev/null || return 0
  python3 - "$HATS_AUDIT_LOG" "$event" "$CURRENT_PROVIDER" "${USER:-unknown}" "$@" <<'PYEOF' 2>/dev/null || true
import datetime, json, os, sys
log_path, event, provider, user = sys.argv[1:5]
kv_args = sys.argv[5:]
entry = {
    "ts": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "event": event,
    "provider": provider,
    "user": user,
}
# Alternating key/value pairs after the fixed prefix
for i in range(0, len(kv_args) - 1, 2):
    entry[kv_args[i]] = kv_args[i + 1]
line = json.dumps(entry, separators=(",", ":"))
# Append is atomic under POSIX for writes <= PIPE_BUF (4KB); each JSONL
# line stays well under that limit.
with open(log_path, "a", encoding="utf-8") as f:
    f.write(line + "\n")
PYEOF
}

_rotate_hats_log_if_needed() {
  local log_path="$1"
  [ -f "$log_path" ] || return 0
  python3 - "$log_path" <<'PYEOF' 2>/dev/null || true
import os, sys
path = sys.argv[1]
try:
    if os.path.getsize(path) <= 10 * 1024 * 1024:
        raise SystemExit(0)
    for i in range(5, 0, -1):
        src = f"{path}.{i}"
        dst = f"{path}.{i + 1}"
        if i == 5 and os.path.exists(src):
            os.remove(src)
        elif os.path.exists(src):
            os.replace(src, dst)
    os.replace(path, f"{path}.1")
except FileNotFoundError:
    pass
PYEOF
}

_log() {
  local level="$1" msg="$2"; shift 2
  local logdir
  logdir=$(dirname "$HATS_LOG")
  mkdir -p "$logdir" 2>/dev/null || return 0
  _rotate_hats_log_if_needed "$HATS_LOG"
  python3 - "$HATS_LOG" "$level" "$msg" "${1:-}" "$CURRENT_PROVIDER" "${USER:-unknown}" "$@" <<'PYEOF' 2>/dev/null || true
import datetime, json, os, sys
log_path, level, msg, _unused, provider, user = sys.argv[1:7]
kv_args = sys.argv[7:]
entry = {
    "t": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "lvl": level,
    "msg": msg,
    "provider": provider,
    "user": user,
    "pid": os.getpid(),
}
for i in range(0, len(kv_args) - 1, 2):
    entry[kv_args[i]] = kv_args[i + 1]
with open(log_path, "a", encoding="utf-8") as f:
    f.write(json.dumps(entry, separators=(",", ":")) + "\n")
PYEOF
}

_usage_record_swap() {
  local name="$1"
  local usage_dir
  usage_dir=$(dirname "$HATS_USAGE")
  mkdir -p "$usage_dir" 2>/dev/null || return 0
  python3 - "$HATS_USAGE" "$name" <<'PYEOF' 2>/dev/null || true
import datetime, json, os, sys
path, name = sys.argv[1:3]
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
        if not isinstance(data, dict):
            data = {}
except Exception:
    data = {}
entry = data.setdefault(name, {})
entry["swaps"] = int(entry.get("swaps") or 0) + 1
entry["last_swap"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
entry.setdefault("errors", 0)
tmp = f"{path}.tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
os.replace(tmp, path)
PYEOF
}

_usage_record_error() {
  local name="$1"
  local usage_dir
  usage_dir=$(dirname "$HATS_USAGE")
  mkdir -p "$usage_dir" 2>/dev/null || return 0
  python3 - "$HATS_USAGE" "$name" <<'PYEOF' 2>/dev/null || true
import json, os, sys
path, name = sys.argv[1:3]
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
        if not isinstance(data, dict):
            data = {}
except Exception:
    data = {}
entry = data.setdefault(name, {})
entry["errors"] = int(entry.get("errors") or 0) + 1
tmp = f"{path}.tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
os.replace(tmp, path)
PYEOF
}

_usage_record_duration() {
  local name="$1" dur_ms="${2:-0}"
  local usage_dir
  usage_dir=$(dirname "$HATS_USAGE")
  mkdir -p "$usage_dir" 2>/dev/null || return 0
  python3 - "$HATS_USAGE" "$name" "$dur_ms" <<'PYEOF' 2>/dev/null || true
import json, os, sys
path, name, dur_s = sys.argv[1:4]
try:
    dur = max(0, int(float(dur_s)))
except Exception:
    dur = 0
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
        if not isinstance(data, dict):
            data = {}
except Exception:
    data = {}
entry = data.setdefault(name, {})
entry["last_dur_ms"] = dur
entry["total_dur_ms"] = int(entry.get("total_dur_ms") or 0) + dur
tmp = f"{path}.tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
os.replace(tmp, path)
PYEOF
}

_usage_cache_key() {
  printf '%s:%s' "$CURRENT_PROVIDER" "$1"
}

_usage_cache_get() {
  local name="$1" key ttl fail_ttl
  key=$(_usage_cache_key "$name")
  ttl="${HATS_USAGE_TTL_SECONDS:-300}"
  fail_ttl="${HATS_USAGE_FAIL_TTL_SECONDS:-45}"
  python3 - "$HATS_USAGE_CACHE" "$key" "$ttl" "$fail_ttl" <<'PYEOF' 2>/dev/null || true
import json, sys, time

path, key, ttl_s, fail_ttl_s = sys.argv[1:5]
try:
    ttl = max(0, int(float(ttl_s)))
except Exception:
    ttl = 300
try:
    fail_ttl = max(0, int(float(fail_ttl_s)))
except Exception:
    fail_ttl = 45
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    entry = data.get(key)
    if not isinstance(entry, dict):
        raise KeyError(key)
except Exception:
    raise SystemExit(0)
fetched_epoch = entry.get("_fetched_epoch")
try:
    fetched_epoch = float(fetched_epoch)
except Exception:
    fetched_epoch = 0
payload = dict(entry.get("usage") or {})
if not payload:
    raise SystemExit(0)
# MSH-1466: TRANSIENT fetch-failures use a short TTL so a momentary blip
# self-heals in <1min instead of being served stale for the full success-TTL.
# Only retryable failures qualify (network fetch-fail / HTTP 5xx / rate-limit /
# timeout); by-design or persistent unknowns (kimi "not web-exposed",
# auth/token-expired) keep the normal TTL — re-hammering them does not help.
_note = str(payload.get("note") or "").lower()
_transient_fail = str(payload.get("confidence") or "") != "ok" and (
    "fetch failed" in _note
    or "rate limited" in _note
    or "timed out" in _note
    or "timeout" in _note
    or "http 5" in _note
)
eff_ttl = fail_ttl if _transient_fail else ttl
payload["stale"] = bool(payload.get("stale")) or (eff_ttl > 0 and fetched_epoch > 0 and time.time() - fetched_epoch > eff_ttl)
print(json.dumps(payload, separators=(",", ":"), sort_keys=True))
PYEOF
}

_usage_cache_put_json() {
  local name="$1" json="$2" key
  key=$(_usage_cache_key "$name")
  mkdir -p "$HATS_DIR" 2>/dev/null || return 0
  python3 - "$HATS_USAGE_CACHE" "$key" "$json" <<'PYEOF' 2>/dev/null || true
import json, os, stat, sys, tempfile, time

path, key, usage_s = sys.argv[1:4]
try:
    usage = json.loads(usage_s)
    if not isinstance(usage, dict):
        raise ValueError("usage payload is not an object")
except Exception:
    raise SystemExit(0)
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        data = {}
except Exception:
    data = {}
# Don't-overwrite-good-with-null (quota-source-reliability family, sister to the
# MSH-1539 lock-reclaim). A WALLED openai-oauth codex cred — and generic probe
# flakiness — returns a non-confident payload from `hats list --usage`. Clobbering
# a prior CONFIDENT reading with it makes the dashboard show a blank "unknown"
# instead of the real last-known state. So: if the incoming payload is not
# confident (confidence != "ok") AND the existing entry IS confident, RETAIN the
# last-good usage + mark stale=true (keep the prior _fetched_epoch so its age
# honestly reflects the last actually-good read). A confident reading always
# overwrites (un-stales on recovery). By-design unknowns (kimi not-web-exposed, a
# never-yet-good cred) have NO confident prior -> normal unknown-write, unchanged.
new_ok = str(usage.get("confidence") or "") == "ok"
prior = data.get(key)
prior_usage = prior.get("usage") if isinstance(prior, dict) else None
prior_ok = isinstance(prior_usage, dict) and str(prior_usage.get("confidence") or "") == "ok"
if (not new_ok) and prior_ok:
    retained = dict(prior_usage)
    retained["stale"] = True
    data[key] = {"_fetched_epoch": prior.get("_fetched_epoch", time.time()), "usage": retained}
else:
    data[key] = {"_fetched_epoch": time.time(), "usage": usage}
dirn = os.path.dirname(path) or "."
os.makedirs(dirn, exist_ok=True)
fd, tmp = tempfile.mkstemp(prefix=".usage-cache.", dir=dirn)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, sort_keys=True)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, stat.S_IRUSR | stat.S_IWUSR)
    os.replace(tmp, path)
    try:
        os.chmod(path, stat.S_IRUSR | stat.S_IWUSR)
    except Exception:
        pass
except Exception:
    try:
        os.unlink(tmp)
    except FileNotFoundError:
        pass
    raise
PYEOF
}

_usage_json_is_fresh() {
  local json="${1:-}"
  [ -n "$json" ] || return 1
  python3 - "$json" <<'PYEOF' 2>/dev/null
import json, sys
d = json.loads(sys.argv[1])
raise SystemExit(1 if d.get("stale") else 0)
PYEOF
}

_usage_cache_refresh_lock() {
  local name="$1" lock_dir="$HATS_DIR/.usage-cache-locks" key_path
  mkdir -p "$lock_dir" 2>/dev/null || return 1
  key_path="$lock_dir/$(_usage_cache_key "$name" | tr '/:' '__')"
  if mkdir "$key_path" 2>/dev/null; then
    return 0
  fi
  # Stale-lock reclaim (case-law B-31, fail-safe-default): a lock taken around a
  # KILLABLE operation without holder-death reclaim is a fail-UNSAFE default — a
  # killed holder wedges the resource forever. Reclaim-on-stale makes it fail-safe.
  # This lock is held only for the duration of ONE usage
  # re-fetch (urlopen timeout 20s). If a `hats list --usage` is KILLED mid-
  # refresh (e.g. an outer timeout SIGKILLs the process), the matching
  # _usage_cache_unlock rmdir never runs and the lock dir persists — every
  # later refresh then fails to acquire, waits, and serves the last cache
  # FOREVER (observed: kimi-cli/yutu frozen 4 days on a 06-19 snapshot while
  # the real quota moved on). Reclaim a lock older than the stale threshold
  # (well beyond any real refresh) and retry once, so a killed refresh self-
  # heals instead of wedging the account's usage permanently.
  #
  # Failure-direction (R-10): on ANY uncertainty — the lock can't be stat'd, or
  # it is younger than the threshold — we do NOT reclaim and return non-zero
  # (caller waits, then serves the honestly stale-flagged cache for one more
  # cycle). That direction is least-harmful: a false reclaim would break the
  # mutual-exclusion and let two refreshes race / double-fetch, whereas the
  # conservative path only costs one extra cache-cycle of (clearly flagged,
  # never presented-as-live) staleness that self-corrects on the next pass.
  local stale_s="${HATS_USAGE_LOCK_STALE_SECONDS:-60}"
  if python3 - "$key_path" "$stale_s" <<'PYEOF' 2>/dev/null
import os, sys, time
path, stale_s = sys.argv[1], int(sys.argv[2])
try:
    age = time.time() - os.path.getmtime(path)
except Exception:
    sys.exit(1)
sys.exit(0 if age > stale_s else 1)
PYEOF
  then
    rmdir "$key_path" 2>/dev/null || true
    mkdir "$key_path" 2>/dev/null && return 0
  fi
  return 1
}

_usage_cache_unlock() {
  local name="$1" lock_dir="$HATS_DIR/.usage-cache-locks"
  rmdir "$lock_dir/$(_usage_cache_key "$name" | tr '/:' '__')" 2>/dev/null || true
}

_usage_json_to_suffix() {
  local json="${1:-}"
  [ -n "$json" ] || return 0
  python3 - "$json" <<'PYEOF' 2>/dev/null || true
import json, sys

try:
    u = json.loads(sys.argv[1])
except Exception:
    raise SystemExit(0)
if not isinstance(u, dict):
    raise SystemExit(0)
source = u.get("source") or "unknown"
if source == "none":
    note = u.get("note") or "quota unknown"
    print(f" [usage {note}]")
    raise SystemExit(0)
parts = []
for label, key in [("5h", "five_hour"), ("7d", "seven_day"), ("gem", "gemini")]:
    remaining_pct = u.get(f"{key}_remaining_pct")
    pct = remaining_pct if remaining_pct is not None else u.get(f"{key}_pct")
    if pct is None:
        continue
    try:
        pct_s = f"{float(pct):.0f}%"
    except Exception:
        continue
    pct_label = " left" if remaining_pct is not None else ""
    resets = u.get(f"{key}_resets")
    if resets:
        parts.append(f"{label} {pct_s}{pct_label} reset {str(resets)[:16]}")
    else:
        parts.append(f"{label} {pct_s}{pct_label}")
if not parts:
    confidence = u.get("confidence") or "unknown"
    parts.append(f"{source} {confidence}")
if u.get("stale"):
    parts.append("stale")
print(" [usage " + " | ".join(parts) + "]")
PYEOF
}

_usage_unknown_json() {
  local source="$1" note="${2:-usage unavailable}"
  python3 - "$source" "$note" <<'PYEOF'
import datetime, json, sys
source, note = sys.argv[1:3]
print(json.dumps({
    "source": source,
    "note": note,
    "confidence": "unknown",
    "fetched_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "stale": False,
}, separators=(",", ":"), sort_keys=True))
PYEOF
}

_usage_fetch_claude() {
  local name="$1" cfile="$2" info="${3:-}" claude_version
  if ! grep -q '^expired=False$' <<< "$info"; then
    _usage_unknown_json "anthropic-oauth" "token expired or unavailable"
    return 0
  fi
  claude_version=$(claude --version </dev/null 2>/dev/null | awk '{print $1}' | head -1)
  [ -n "$claude_version" ] || claude_version="2.1.0"
  python3 - "$cfile" "$HATS_CLAUDE_USAGE_URL" "$claude_version" <<'PYEOF' 2>/dev/null || _usage_unknown_json "anthropic-oauth" "usage fetch failed"
import datetime, json, sys, urllib.error, urllib.request

path, url, claude_version = sys.argv[1:4]
try:
    d = json.load(open(path, encoding="utf-8"))
    auth = d.get("claudeAiOauth") or {}
    token = auth.get("accessToken") or auth.get("access_token") or ""
    if not token:
        raise RuntimeError("missing access token")
except Exception as e:
    raise SystemExit(f"credential read failed: {e}")
req = urllib.request.Request(
    url,
    headers={
        "Accept": "application/json",
        "Authorization": f"Bearer {token}",
        "Content-Type": "application/json",
        "User-Agent": f"claude-code/{claude_version}",
        "anthropic-beta": "oauth-2025-04-20",
    },
    method="GET",
)
try:
    with urllib.request.urlopen(req, timeout=20) as resp:
        raw = resp.read()
except urllib.error.HTTPError as e:
    note = "usage rate limited" if e.code == 429 else f"usage HTTP {e.code}"
    print(json.dumps({
        "source": "anthropic-oauth",
        "note": note,
        "confidence": "unknown",
        "fetched_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "stale": False,
    }, separators=(",", ":"), sort_keys=True))
    raise SystemExit(0)
data = json.loads(raw.decode("utf-8"))
out = {
    "source": "anthropic-oauth",
    "confidence": "ok",
    "fetched_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "stale": False,
}
def add_window(src, prefix):
    if not isinstance(src, dict):
        return
    if src.get("utilization") is not None:
        used = float(src["utilization"])
        remaining = max(0.0, min(100.0, 100.0 - used))
        out[f"{prefix}_pct"] = remaining
        out[f"{prefix}_remaining_pct"] = remaining
        out[f"{prefix}_used_pct"] = used
    if src.get("resets_at"):
        out[f"{prefix}_resets"] = str(src["resets_at"])
for key, prefix in [
    ("five_hour", "five_hour"),
    ("seven_day", "seven_day"),
    ("seven_day_opus", "seven_day_opus"),
    ("seven_day_sonnet", "seven_day_sonnet"),
]:
    add_window(data.get(key), prefix)
extra = data.get("extra_usage")
if isinstance(extra, dict):
    for src, dst in [("used_credits", "extra_credits_used"), ("monthly_limit", "extra_credits_limit"), ("currency", "extra_credits_currency")]:
        if extra.get(src) is not None:
            out[dst] = extra[src]
print(json.dumps(out, separators=(",", ":"), sort_keys=True))
PYEOF
}

_usage_fetch_codex() {
  local name="$1" cfile="$2"
  python3 - "$cfile" "$HATS_CODEX_USAGE_URL" <<'PYEOF' 2>/dev/null || _usage_unknown_json "openai-oauth" "usage fetch failed"
import datetime, json, sys, urllib.error, urllib.request

path, url = sys.argv[1:3]
try:
    d = json.load(open(path, encoding="utf-8"))
    tokens = d.get("tokens") or {}
    token = tokens.get("access_token") or tokens.get("accessToken") or ""
    account_id = tokens.get("account_id") or tokens.get("accountId") or ""
    if not token:
        raise RuntimeError("missing access token")
except Exception as e:
    raise SystemExit(f"credential read failed: {e}")
headers = {
    "Accept": "application/json",
    "Authorization": f"Bearer {token}",
    "User-Agent": "hats-codex-usage/1",
}
if account_id:
    headers["ChatGPT-Account-Id"] = account_id
req = urllib.request.Request(url, headers=headers, method="GET")
try:
    with urllib.request.urlopen(req, timeout=20) as resp:
        raw = resp.read()
except urllib.error.HTTPError as e:
    note = "usage rate limited" if e.code == 429 else f"usage HTTP {e.code}"
    print(json.dumps({
        "source": "openai-oauth",
        "note": note,
        "confidence": "unknown",
        "fetched_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "stale": False,
    }, separators=(",", ":"), sort_keys=True))
    raise SystemExit(0)
data = json.loads(raw.decode("utf-8"))
rate = data.get("rate_limit") or {}
out = {
    "source": "openai-oauth",
    "confidence": "ok",
    "fetched_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "stale": False,
}
def add_window(src, prefix):
    if not isinstance(src, dict):
        return
    pct = src.get("used_percent")
    if pct is not None:
        used = float(pct)
        remaining = max(0.0, min(100.0, 100.0 - used))
        out[f"{prefix}_pct"] = remaining
        out[f"{prefix}_remaining_pct"] = remaining
        out[f"{prefix}_used_pct"] = used
    reset = src.get("reset_at")
    if reset is not None:
        try:
            out[f"{prefix}_resets"] = datetime.datetime.fromtimestamp(float(reset), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        except Exception:
            out[f"{prefix}_resets"] = str(reset)
def classify_window(w):
    # Do NOT assume primary=five_hour/secondary=seven_day positionally - some
    # plans (observed: astartes/pro) report only ONE window in primary_window
    # whose limit_window_seconds is 604800 (7 days), with secondary_window
    # null. Treating it as "five_hour" mislabels the real weekly quota and
    # leaves seven_day_pct permanently unset even though the data exists.
    # Classify by the window's own reported duration instead.
    try:
        secs = float(w.get("limit_window_seconds") or 0)
    except Exception:
        secs = 0
    return "seven_day" if secs > 86400 else "five_hour"
for _w in (rate.get("primary_window"), rate.get("secondary_window")):
    if isinstance(_w, dict):
        add_window(_w, classify_window(_w))
# MSH-1475: CREDIT-DEPLETION axis, distinct from the rate %% windows above. A
# workspace can be credit-DEPLETED ("out of credits" modal) independent of rate.
# The AUTHORITATIVE signal is rate_limit_reached_type.type containing "credit"
# (e.g. "workspace_member_credits_depleted" on credit-billed/team workspaces) —
# NOT credits.has_credits, which is benignly false on rate-governed SUBSCRIPTION
# plans (pro/plus) and would FALSE-GATE them (verified 2026-06-17: astartes=pro
# has_credits=false but rate_limit_reached_type="rate_limit_reached" + live
# sessions clean = usable; slaanesh=team has type="workspace_member_credits_depleted"
# = genuinely blocked). Resolver: available = rate-ok AND NOT credits_out.
rlrt = data.get("rate_limit_reached_type")
rlrt_type = rlrt.get("type") if isinstance(rlrt, dict) else (rlrt if isinstance(rlrt, str) else None)
if rlrt_type:
    out["rate_limit_reached_type"] = rlrt_type
credits_depleted = bool(rlrt_type) and "credit" in str(rlrt_type).lower()
out["credits_out"] = credits_depleted
out["credit_state"] = "exhausted" if credits_depleted else "ok"
credits = data.get("credits")
if isinstance(credits, dict):
    # Informational only (NOT the gate — has_credits=false is benign on subs).
    if credits.get("balance") is not None:
        out["credits_balance"] = credits.get("balance")
    if credits.get("has_credits") is not None:
        out["credits_has_credits"] = bool(credits.get("has_credits"))
    if credits.get("unlimited") is not None:
        out["credits_unlimited"] = bool(credits.get("unlimited"))
    if credits.get("overage_limit_reached") is not None:
        out["overage_limit_reached"] = bool(credits.get("overage_limit_reached"))
# spend_control.reached: future budget-gate signal (surfaced when present).
spend_control = data.get("spend_control")
if isinstance(spend_control, dict) and spend_control.get("reached") is not None:
    out["spend_control_reached"] = bool(spend_control.get("reached"))
print(json.dumps(out, separators=(",", ":"), sort_keys=True))
PYEOF
}

_usage_fetch_kimi() {
  _usage_unknown_json "none" "shared Kimi quota - not web-exposed"
}

_usage_fetch_kimi-cli() {
  # kimi-cli HARNESS = native kimi-code agent (MSH-1432). REAL per-account usage
  # via OAuth: GET $HATS_KIMI_USAGE_URL with a fresh Bearer token. kimi-code
  # access tokens are short-lived (~15 min), so unlike claude/codex we refresh
  # in-line (POST $HATS_KIMI_OAUTH_TOKEN_URL grant_type=refresh_token) and
  # persist the rotated tokens back to credentials/kimi-code.json so the
  # operator's own binary keeps working. The usage-cache TTL gates how often
  # this runs. HATS_KIMI_USAGE_NO_REFRESH=1 disables hats-side refresh (then
  # usage shows "unknown" when the on-disk token is stale — binary stays sole
  # token manager). This supersedes the old "shared Kimi quota - not
  # web-exposed" fallback (that was the legacy API-key model with no endpoint).
  local name="$1" cfile="$2"
  python3 - "$cfile" "$HATS_KIMI_USAGE_URL" "$HATS_KIMI_OAUTH_TOKEN_URL" "$HATS_KIMI_OAUTH_CLIENT_ID" "${HATS_KIMI_USAGE_NO_REFRESH:-0}" <<'PYEOF' 2>/dev/null || _usage_unknown_json "kimi-oauth" "usage fetch failed"
import datetime, json, os, sys, tempfile, time, urllib.error, urllib.parse, urllib.request
cred, usage_url, token_url, client_id, no_refresh = sys.argv[1:6]
def now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
def unknown(note):
    print(json.dumps({"source": "kimi-oauth", "note": note, "confidence": "unknown",
                      "fetched_at": now(), "stale": False}, separators=(",", ":"), sort_keys=True))
    raise SystemExit(0)
try:
    d = json.load(open(cred, encoding="utf-8"))
except Exception as e:
    unknown(f"credential read failed: {e}")
tok = d.get("access_token") or ""
exp = d.get("expires_at") or 0
rt = d.get("refresh_token") or ""
try:
    near_expiry = time.time() > float(exp) - 60
except Exception:
    near_expiry = True
if no_refresh != "1" and rt and (not tok or near_expiry):
    try:
        body = urllib.parse.urlencode({"grant_type": "refresh_token", "refresh_token": rt,
                                       "client_id": client_id}).encode()
        rq = urllib.request.Request(token_url, data=body,
                                    headers={"Content-Type": "application/x-www-form-urlencoded"})
        with urllib.request.urlopen(rq, timeout=20) as r:
            j = json.loads(r.read().decode("utf-8"))
        tok = j.get("access_token") or tok
        d["access_token"] = tok
        if j.get("refresh_token"):
            d["refresh_token"] = j["refresh_token"]
        if j.get("expires_in"):
            d["expires_in"] = j["expires_in"]
            d["expires_at"] = int(time.time()) + int(j["expires_in"])
        if j.get("token_type"):
            d["token_type"] = j["token_type"]
        if j.get("scope"):
            d["scope"] = j["scope"]
        # Resolve symlinks before atomic replace so a credentials file that is a
        # symlink to a SHARED login (e.g. the operator's ~/.kimi-code, used to
        # migrate an existing account without a second device-code login)
        # refreshes the REAL file in place instead of breaking the link and
        # diverging — which would rotate the refresh_token out from under the
        # shared login. (Same hazard class as MSH-766 codex auth.json symlink.)
        real = os.path.realpath(cred)
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(real) or ".")
        with os.fdopen(fd, "w") as f:
            json.dump(d, f)
        os.chmod(tmp, 0o600)
        os.replace(tmp, real)
    except Exception as e:
        unknown(f"token refresh failed: {e}")
if not tok:
    unknown("token expired or unavailable")
if near_expiry and no_refresh == "1":
    unknown("token expired or unavailable")
rq = urllib.request.Request(usage_url, headers={"Accept": "application/json",
                            "Authorization": f"Bearer {tok}", "User-Agent": "hats-kimi-usage/1"}, method="GET")
try:
    with urllib.request.urlopen(rq, timeout=20) as resp:
        raw = resp.read()
except urllib.error.HTTPError as e:
    unknown("usage rate limited" if e.code == 429 else f"usage HTTP {e.code}")
except Exception as e:
    unknown(f"usage fetch failed: {e}")
data = json.loads(raw.decode("utf-8"))
out = {"source": "kimi-oauth", "confidence": "ok", "fetched_at": now(), "stale": False}
def pct(rem, lim):
    try:
        lim = float(lim); rem = float(rem)
        return None if lim <= 0 else max(0.0, min(100.0, rem / lim * 100.0))
    except Exception:
        return None
def add(prefix, lim, rem, reset):
    p = pct(rem, lim)
    if p is not None:
        out[f"{prefix}_pct"] = round(p, 4)
        out[f"{prefix}_remaining_pct"] = round(p, 4)
        out[f"{prefix}_used_pct"] = round(100.0 - p, 4)
    if reset:
        out[f"{prefix}_resets"] = str(reset)
def resolve_remaining(o):
    # limits[].detail objects report "remaining" directly; the top-level
    # "usage" (weekly) object instead reports "used" only, so remaining must
    # be derived (limit - used) or the weekly pct silently never gets set
    # (seven_day_resets present, seven_day_remaining_pct missing).
    if o.get("remaining") is not None:
        return o.get("remaining")
    try:
        return float(o.get("limit")) - float(o.get("used"))
    except (TypeError, ValueError):
        return None
def win_minutes(w):
    mult = {"TIME_UNIT_SECOND": 1 / 60, "TIME_UNIT_MINUTE": 1, "TIME_UNIT_HOUR": 60, "TIME_UNIT_DAY": 1440}
    try:
        return float(w.get("duration") or 0) * mult.get(w.get("timeUnit") or "", 1)
    except Exception:
        return 1e9
# five_hour = shortest rolling window in limits[] (kimi-code 300min window).
limits = data.get("limits") or []
if limits:
    fh = min(limits, key=lambda w: win_minutes(w.get("window") or {}))
    det = fh.get("detail") or {}
    add("five_hour", det.get("limit"), det.get("remaining"), det.get("resetTime"))
# seven_day = top-level rolling 'usage' window (kimi-code multi-day window).
u = data.get("usage") or {}
if isinstance(u, dict):
    add("seven_day", u.get("limit"), resolve_remaining(u), u.get("resetTime"))
tq = data.get("totalQuota") or {}
if isinstance(tq, dict) and tq.get("limit") is not None:
    out["total_quota_limit"] = tq.get("limit")
    out["total_quota_remaining"] = tq.get("remaining")
print(json.dumps(out, separators=(",", ":"), sort_keys=True))
PYEOF
}

_usage_fetch_opencode() {
  _usage_unknown_json "none" "usage unavailable"
}

_usage_fetch_antigravity() {
  # Google Gemini via the `agy` CLI (MSH-1572). The Code Assist backend
  # (cloudcode-pa.googleapis.com) serves quota as JSON over HTTPS (gRPC-JSON
  # transcoding): retrieveUserQuota -> buckets[] of per-model remainingFraction.
  # We read the agy-maintained OAuth access token from the credential file
  # (agy refreshes it whenever its agent runs) and POST for the real number.
  # hats does NOT refresh the token itself — agy uses an internal/PKCE client
  # flow we don't replicate — so an expired on-disk token DEGRADES to
  # usage-unknown (honest note). v1internal is undocumented, so ANY non-200 /
  # parse change ALSO degrades cleanly: `hats list --usage` never crashes.
  local name="$1" cfile="$2"
  python3 - "$cfile" "$HATS_ANTIGRAVITY_QUOTA_URL" <<'PYEOF' 2>/dev/null || _usage_unknown_json "gemini-oauth" "usage fetch failed"
import datetime, json, re, sys, urllib.error, urllib.request
cred, quota_url = sys.argv[1:3]
def now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
def unknown(note):
    print(json.dumps({"source": "gemini-oauth", "note": note, "confidence": "unknown",
                      "fetched_at": now(), "stale": False}, separators=(",", ":"), sort_keys=True))
    raise SystemExit(0)
try:
    d = json.load(open(cred, encoding="utf-8"))
except Exception as e:
    unknown(f"credential read failed: {e}")
tok_obj = d.get("token") if isinstance(d.get("token"), dict) else d
tok = (tok_obj or {}).get("access_token") or ""
exp = (tok_obj or {}).get("expiry") or ""
if not tok:
    unknown("token unavailable")
# Expiry is ISO8601 (e.g. 2026-06-29T04:59:44.099+07:00). If it has passed the
# agy-maintained token is stale (agy refreshes on its own runs) — degrade rather
# than fire a doomed request. Unparseable expiry -> let the request decide.
try:
    e = re.sub(r"\.\d+", "", exp.strip().replace("Z", "+00:00"))
    expdt = datetime.datetime.fromisoformat(e)
    if expdt.tzinfo is None:
        expdt = expdt.replace(tzinfo=datetime.timezone.utc)
    if datetime.datetime.now(datetime.timezone.utc) >= expdt:
        unknown("agy token expired (refreshes when agy runs)")
except SystemExit:
    raise
except Exception:
    pass
req = urllib.request.Request(quota_url, data=b"{}",
        headers={"Authorization": f"Bearer {tok}", "Content-Type": "application/json",
                 "x-goog-api-client": "hats-antigravity-usage/1"}, method="POST")
try:
    with urllib.request.urlopen(req, timeout=20) as resp:
        raw = resp.read()
except urllib.error.HTTPError as e:
    unknown("usage rate limited" if e.code == 429 else (
        "agy token expired (refreshes when agy runs)" if e.code in (401, 403) else f"usage HTTP {e.code}"))
except Exception as e:
    unknown(f"usage fetch failed: {e}")
try:
    data = json.loads(raw.decode("utf-8"))
    fracs, models = [], {}
    for b in (data.get("buckets") or []):
        rf = b.get("remainingFraction")
        if rf is None:
            continue
        rf = float(rf)
        models[b.get("modelId") or "?"] = round(rf * 100.0, 2)
        fracs.append((rf, b.get("resetTime")))
    if not fracs:
        unknown("no quota buckets in response")
    fracs.sort(key=lambda x: x[0])  # most-depleted model first = headline
    min_rf, min_reset = fracs[0]
    rem = round(max(0.0, min(100.0, min_rf * 100.0)), 4)
    out = {"source": "gemini-oauth", "confidence": "ok", "fetched_at": now(), "stale": False,
           "gemini_pct": rem, "gemini_remaining_pct": rem, "gemini_used_pct": round(100.0 - rem, 4),
           "gemini_models": models}
    if min_reset:
        out["gemini_resets"] = str(min_reset)
    print(json.dumps(out, separators=(",", ":"), sort_keys=True))
except SystemExit:
    raise
except Exception as e:
    unknown(f"usage parse failed: {e}")
PYEOF
}

_usage_fetch() {
  _call_provider_variant usage_fetch "$@"
}

_usage_for_account_json() {
  local name="$1" live="${2:-0}" cfile info cached payload
  _is_foundry_account "$(_account_dir "$name")" && return 0
  cached=$(_usage_cache_get "$name")
  if [ -n "$cached" ] && { [ "$live" != "1" ] || _usage_json_is_fresh "$cached"; }; then
    printf '%s\n' "$cached"
    return 0
  fi
  [ "$live" = "1" ] || return 0
  if ! _usage_cache_refresh_lock "$name"; then
    local waited=0
    while [ "$waited" -lt 50 ]; do
      sleep 0.1
      cached=$(_usage_cache_get "$name")
      if [ -n "$cached" ]; then
        printf '%s\n' "$cached"
        return 0
      fi
      waited=$((waited + 1))
    done
    _usage_cache_get "$name"
    return 0
  fi
  cached=$(_usage_cache_get "$name")
  if [ -n "$cached" ] && _usage_json_is_fresh "$cached"; then
    _usage_cache_unlock "$name"
    printf '%s\n' "$cached"
    return 0
  fi
  cfile=$(_credential_file "$name")
  info=""
  [ -f "$cfile" ] && info=$(_token_info "$cfile" 2>/dev/null || true)
  if [ "$CURRENT_PROVIDER" = "codex" ] && [ "$name" = "$HATS_KIMI_CODEX_ACCOUNT_NAME" ]; then
    payload=$(_usage_fetch_kimi)
  else
    payload=$(_usage_fetch "$name" "$cfile" "$info" 2>/dev/null || true)
  fi
  [ -n "$payload" ] || payload=$(_usage_unknown_json "none" "usage unavailable")
  _usage_cache_put_json "$name" "$payload"
  _usage_cache_unlock "$name"
  printf '%s\n' "$payload"
}

_is_supported_provider() {
  case "$1" in
    claude|codex|kimi|kimi-cli|opencode|antigravity) return 0 ;;
    *) return 1 ;;
  esac
}

_supported_providers_words() {
  echo "claude codex kimi kimi-cli opencode antigravity"
}

# Generic provider-aware dispatch. Given a base function name, look up and
# invoke `_<base>_<provider>` with the remaining args. Centralizes the
# per-provider-function naming convention so callers don't need a case
# statement for each dispatch site. Caller guarantees coverage at source
# time — missing variants fail loudly via die, and the fleet-symmetry-check
# script mechanizes the coverage rule at commit time.
#
# Example:
#   _token_info() { _call_provider_variant token_info "$@"; }
# resolves to _token_info_claude or _token_info_codex per CURRENT_PROVIDER.
#
# This is Phase 1 of roadmap #6 provider-abstraction work — introduces the
# dispatch primitive without mass-migrating the existing case statements.
# Future Phase 2 work can collapse additional per-provider case blocks
# onto this helper as the naming convention gets adopted project-wide.
_call_provider_variant() {
  local base="$1"; shift
  local fn="_${base}_${CURRENT_PROVIDER}"
  if declare -f "$fn" >/dev/null 2>&1; then
    "$fn" "$@"
  else
    die "no ${CURRENT_PROVIDER} implementation registered for ${base} (expected function ${fn})"
  fi
}

_hats_cmd_prefix() {
  echo "hats $CURRENT_PROVIDER"
}

_configure_provider() {
  local provider="${1:-claude}"
  _is_supported_provider "$provider" || die "Unsupported provider '$provider'. Supported: $(_supported_providers_words)"

  CURRENT_PROVIDER="$provider"
  PROVIDER_DIR="$HATS_DIR/$CURRENT_PROVIDER"
  BASE_DIR="$PROVIDER_DIR/base"

  case "$CURRENT_PROVIDER" in
    claude)
      PROVIDER_TITLE="Claude Code"
      RUNTIME_DIR="$HOME/.claude"
      RUNTIME_COMMAND="claude"
      RUNTIME_ENV_VAR="CLAUDE_CONFIG_DIR"
      DEFAULT_KEY="default_claude"
      if _claude_uses_oauth_token_file; then
        PRIMARY_AUTH_FILE=".oauth-token"
      else
        PRIMARY_AUTH_FILE=".credentials.json"
      fi
      ISOLATED_PATTERNS=(
        ".credentials.json" ".claude.json" ".oauth-token"
        # MSH-1662: per-instance state that must stay per-account, never shared.
        # These were fail-open-shared (empty SHARED_ALLOWLIST + deny-list
        # default), bleeding session/history/telemetry state across creds —
        # verified live on the fleet. session-env verified = per-session UUID
        # env captures. (Option B deny-list expansion; remaining unclassified
        # base entries are surfaced by the doctor guard for the eventual
        # fail-closed allow-list migration.)
        "history.jsonl" "projects" "sessions" "todos" "tasks"
        "statsig" "telemetry" "shell-snapshots" "cache"
        "stats-cache.json" "security_warnings_state_*.json" "session-env"
        # backups: secret-ADJACENT — holds .claude.json.backup.<ts> snapshots,
        # which bleed the very content .claude.json already isolates. file-
        # history: per-session file-edit snapshots holding actual edited file
        # CONTENT (session-UUID keyed, like session-env but with content). Both
        # confirmed shared-bleeding on the live fleet (review-canon RP, PR #41).
        "backups" "file-history"
        # vault: isolated fail-closed (risk-asymmetry — name implies a
        # secret-store; wrong-SHARE >> wrong-ISOLATE; empty now). Reclassify
        # when non-empty per MSH-1675.
        "vault"
      )
      SHARED_ALLOWLIST=()
      ;;
    kimi)
      PROVIDER_TITLE="Kimi (Moonshot via Claude Code)"
      PROVIDER_DIR="$HATS_DIR/claude"
      BASE_DIR="$PROVIDER_DIR/base"
      RUNTIME_DIR="$HOME/.claude"
      RUNTIME_COMMAND="claude"
      RUNTIME_ENV_VAR="CLAUDE_CONFIG_DIR"
      DEFAULT_KEY="default_kimi"
      PRIMARY_AUTH_FILE=""
      ISOLATED_PATTERNS=(
        ".credentials.json" ".claude.json" ".oauth-token"
        # MSH-1662: per-instance state that must stay per-account, never shared.
        # These were fail-open-shared (empty SHARED_ALLOWLIST + deny-list
        # default), bleeding session/history/telemetry state across creds —
        # verified live on the fleet. session-env verified = per-session UUID
        # env captures. (Option B deny-list expansion; remaining unclassified
        # base entries are surfaced by the doctor guard for the eventual
        # fail-closed allow-list migration.)
        "history.jsonl" "projects" "sessions" "todos" "tasks"
        "statsig" "telemetry" "shell-snapshots" "cache"
        "stats-cache.json" "security_warnings_state_*.json" "session-env"
        # backups: secret-ADJACENT — holds .claude.json.backup.<ts> snapshots,
        # which bleed the very content .claude.json already isolates. file-
        # history: per-session file-edit snapshots holding actual edited file
        # CONTENT (session-UUID keyed, like session-env but with content). Both
        # confirmed shared-bleeding on the live fleet (review-canon RP, PR #41).
        "backups" "file-history"
        # vault: isolated fail-closed (risk-asymmetry — name implies a
        # secret-store; wrong-SHARE >> wrong-ISOLATE; empty now). Reclassify
        # when non-empty per MSH-1675.
        "vault"
      )
      SHARED_ALLOWLIST=()
      ;;
    codex)
      PROVIDER_TITLE="Codex"
      RUNTIME_DIR="$HOME/.codex"
      RUNTIME_COMMAND="codex"
      RUNTIME_ENV_VAR="CODEX_HOME"
      DEFAULT_KEY="default_codex"
      PRIMARY_AUTH_FILE="auth.json"
      ISOLATED_PATTERNS=(
        "auth.json"
        "history.jsonl"
        "memories"
        "cache"
        "sessions"
        "shell_snapshots"
        "log"
        ".tmp"
        "tmp"
        "models_cache.json"
        "state_*.sqlite*"
        "logs_*.sqlite*"
      )
      SHARED_ALLOWLIST=(
        "config.toml"
        "plugins"
        "prompts"
        "rules"
        "skills"
        "version.json"
        ".personality_migration"
      )
      ;;
    kimi-cli)
      # Harness key stays "kimi-cli" (back-compat: existing accounts like yutu
      # are registered as harness=kimi-cli; the user command `hats kimi-cli ...`
      # is unchanged). INTERNALS migrated to the new kimi-code binary (MSH-1432):
      # OAuth (was API-key/Infisical), single binary `kimi` (was Python
      # `kimi-cli`), config dir ~/.kimi-code via KIMI_CODE_HOME (was ~/.kimi via
      # KIMI_CONFIG_DIR). OAuth credentials live in credentials/kimi-code.json.
      PROVIDER_TITLE="Kimi Code"
      RUNTIME_DIR="$HOME/.kimi-code"
      RUNTIME_COMMAND="kimi"
      RUNTIME_ENV_VAR="KIMI_CODE_HOME"
      DEFAULT_KEY="default_kimi_cli"
      PRIMARY_AUTH_FILE="credentials/kimi-code.json"
      ISOLATED_PATTERNS=(
        "config.toml"
        "credentials"
        "device_id"
        "kimi-code.json"
        "kimi.json"
        "latest_version.txt"
        "logs"
        "sessions"
      )
      SHARED_ALLOWLIST=(
        "plugins"
        "skills"
      )
      ;;
    opencode)
      PROVIDER_TITLE="OpenCode"
      RUNTIME_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
      RUNTIME_COMMAND="opencode"
      RUNTIME_ENV_VAR="OPENCODE_CONFIG_DIR"
      DEFAULT_KEY="default_opencode"
      PRIMARY_AUTH_FILE=""
      ISOLATED_PATTERNS=(
        "auth.json"
        "credentials.json"
        "state"
        "sessions"
        "logs"
        "cache"
        ".tmp"
        "tmp"
      )
      SHARED_ALLOWLIST=(
        "opencode.json"
        "opencode.jsonc"
        "agents"
        "commands"
        "modes"
        "plugins"
        "rules"
        "prompts"
      )
      ;;
    antigravity)
      # Google Gemini via the `agy` CLI (MSH-1572). SINGLE-account harness: agy
      # has NO config-dir-redirection env var, so it uses ONE fixed config at
      # ~/.gemini/antigravity-cli/ (auth file antigravity-oauth-token). Unlike
      # claude/codex/kimi there is no per-account isolation tree — the hats
      # account dir ($HATS_DIR/antigravity/<name>/) just holds a symlink to the
      # real token so the account is listable + present-checkable. Quota is not
      # web-exposed (see _usage_fetch_antigravity → usage-unknown).
      PROVIDER_TITLE="Antigravity (Gemini)"
      RUNTIME_DIR="$HOME/.gemini/antigravity-cli"
      RUNTIME_COMMAND="agy"
      RUNTIME_ENV_VAR=""
      DEFAULT_KEY="default_antigravity"
      PRIMARY_AUTH_FILE="antigravity-oauth-token"
      ISOLATED_PATTERNS=(
        "antigravity-oauth-token"
      )
      SHARED_ALLOWLIST=()
      ;;
  esac
}

_config_get() {
  # Key match MUST anchor on `key<sp>=`, NOT bare `^key`, otherwise prefix
  # collisions silently win the wrong row. The discovered failure mode:
  # `_config_get "default_kimi"` returned "yutu" (from `default_kimi_cli`)
  # because that line precedes `default_kimi` in config.toml and head -1
  # takes the first match. Effect: hats kimi verify operated on the wrong
  # account, masking real kimi-via-claude (lorrain) verification gaps.
  local key="$1"
  if [ -f "$HATS_CONFIG" ]; then
    grep -A20 '^\[hats\]' "$HATS_CONFIG" 2>/dev/null | grep -E "^${key}[[:space:]]*=" | head -1 | sed -E 's/^[^=]*=[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/' | tr -d '[:space:]' || true
  fi
}

_ensure_config() {
  mkdir -p "$HATS_DIR"
  if [ ! -f "$HATS_CONFIG" ]; then
    cat > "$HATS_CONFIG" <<EOF
[hats]
version = "$VERSION"
default_provider = "claude"
EOF
  fi
}

_sed_i() {
  # Portable sed -i across GNU (Linux) and BSD (macOS) sed.
  # GNU: `sed -i '<expr>' file`; BSD: `sed -i '' '<expr>' file`.
  # Both accept `-i.bak` with an extension — use that + remove the backup.
  local expr="$1" file="$2"
  sed -i.bak "$expr" "$file"
  rm -f "$file.bak"
}

_portable_stat_mode() {
  # Portable file mode extraction. GNU stat uses -c '%a'; BSD stat uses -f '%Lp'.
  # Falls back to "?" if neither works.
  local file="$1"
  stat -c '%a' "$file" 2>/dev/null || stat -f '%Lp' "$file" 2>/dev/null || echo "?"
}

_portable_date_iso() {
  # Portable ISO-like timestamp. GNU and BSD date both support -u +format.
  date -u +%Y%m%d-%H%M%S
}

_portable_grep_binary() {
  # Portable grep for binary data. BSD grep (macOS) treats binary input
  # differently from GNU grep unless LC_ALL=C is set.
  local pattern="$1"
  shift
  LC_ALL=C grep "$pattern" "$@"
}

_realpath() {
  # Portable equivalent of GNU `readlink -f`: BSD (macOS) readlink lacks -f.
  # python3 is already a hats dependency.
  python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1" 2>/dev/null
}

_should_color() {
  # Color is on when: stdout is a TTY, NO_COLOR env var is unset, and --no-color
  # flag wasn't passed. Honors the NO_COLOR standard (https://no-color.org).
  [ "${HATS_NO_COLOR:-0}" = "0" ] || return 1
  [ -z "${NO_COLOR:-}" ] || return 1
  [ -t 1 ] || return 1
  return 0
}

_colorize_stream() {
  # Read stdin and color the leading OK/WARN/FAIL tokens on each line.
  # Matches only the token at the start of the line (after indent), so prose
  # that happens to contain these words downstream isn't affected.
  if ! _should_color; then
    cat
    return 0
  fi
  local esc
  esc=$'\033'
  sed -E "
    s/^([[:space:]]*)OK([[:space:]])/\\1${esc}[32mOK${esc}[0m\\2/
    s/^([[:space:]]*)WARN([[:space:]])/\\1${esc}[33mWARN${esc}[0m\\2/
    s/^([[:space:]]*)FAIL([[:space:]])/\\1${esc}[31mFAIL${esc}[0m\\2/
  "
}

_config_set() {
  local key="$1" value="$2"
  _ensure_config
  # Python handles read/modify/write with proper string escaping so that
  # `value` can contain sed/awk metacharacters (`#`, `&`, `\`, `\n`) without
  # corrupting the config file. Closes audit finding #2 / issue #5.
  python3 - "$HATS_CONFIG" "$key" "$value" <<'PYEOF'
import sys, re, json, os, tempfile
path, key, val = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path) as f:
    lines = f.readlines()
pat = re.compile(r"^" + re.escape(key) + r"\s*=")
new_line = f"{key} = {json.dumps(val)}\n"
out = []
found = False
for ln in lines:
    if pat.match(ln):
        out.append(new_line)
        found = True
    else:
        out.append(ln)
if not found:
    final = []
    inserted = False
    for ln in out:
        final.append(ln)
        if not inserted and ln.strip() == "[hats]":
            final.append(new_line)
            inserted = True
    out = final
dirn = os.path.dirname(path) or "."
fd, tmp = tempfile.mkstemp(prefix=".hatscfg.", dir=dirn)
try:
    with os.fdopen(fd, "w") as f:
        f.writelines(out)
    os.replace(tmp, path)
except Exception:
    os.unlink(tmp)
    raise
PYEOF
}

_migrate_legacy_default() {
  # v0.x used a bare `default = "..."` key for the Claude account; v1.1 switched
  # to provider-scoped `default_claude` / `default_codex`. On upgraded configs the
  # legacy key is dead state — read it once, promote to `default_claude` when no
  # provider-specific default is set, then drop the legacy line.
  [ -f "$HATS_CONFIG" ] || return 0

  # Match `^default` followed by whitespace or `=`, NOT `default_claude` / `default_codex` / `default_provider`.
  grep -qE '^default[[:space:]]*=' "$HATS_CONFIG" 2>/dev/null || return 0

  local legacy
  # POSIX-portable sed regex: BSD sed doesn't recognize `\s` or BRE `\?`.
  # Use `[[:space:]]*` and ERE via `-E` for the optional quote.
  legacy=$(grep -E '^default[[:space:]]*=' "$HATS_CONFIG" | head -1 | sed -E 's/^[^=]*=[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/' | tr -d '[:space:]')
  if [ -n "$legacy" ]; then
    local cur_claude
    cur_claude=$(_config_get "default_claude")
    [ -z "$cur_claude" ] && _config_set "default_claude" "$legacy"
  fi

  _sed_i '/^default[[:space:]]*=/d' "$HATS_CONFIG"
}

_should_skip_permissions() {
  [ "${_hats_force_skip_permissions:-0}" = 1 ] && return 0
  [ "${HATS_NO_SKIP_PERMISSIONS:-0}" = "1" ] && return 1
  [ "${HATS_SKIP_PERMISSIONS:-0}" = "1" ] && return 0
  local val
  val=$(_config_get "skip_permissions")
  [ "$val" = "true" ]
}

_skip_permissions_flag() {
  local harness
  harness=$(_provider_to_harness "$CURRENT_PROVIDER")
  local flag
  flag=$(_harness_field "$harness" "skip_permission_flag")
  [ -n "$flag" ] && echo "$flag"
  return 0
}

_default_provider() {
  local val
  val=$(_config_get "default_provider")
  [ -n "$val" ] && echo "$val" || echo "claude"
}

_matches_any_pattern() {
  local value="$1"
  shift || true
  local pattern
  for pattern in "$@"; do
    # shellcheck disable=SC2053
    # Intentional glob match: `$pattern` is a glob like `.credentials*.json`,
    # not a literal — unquoted RHS is required for `[[ == ]]` to glob-match.
    [[ "$value" == $pattern ]] && return 0
  done
  return 1
}

_is_isolated() {
  case "$1" in
    .hats-foundry|.hats-foundry.lock|.azure) return 0 ;;
  esac
  # Bash 3.2 (macOS default) + set -u: "${arr[@]}" on an empty array
  # triggers "unbound variable". Use ${arr[@]+"${arr[@]}"} to expand
  # only when set. Some providers (kimi, kimi-cli, opencode) leave
  # both ISOLATED_PATTERNS and SHARED_ALLOWLIST empty.
  _matches_any_pattern "$1" ${ISOLATED_PATTERNS[@]+"${ISOLATED_PATTERNS[@]}"}
}

_is_doctor_noise() {
  # Provider-agnostic noise allowlist for `hats <p> doctor` resource-presence
  # checks (4c missing-shared + 4d locally-overridden). These patterns name
  # files that operators legitimately leave in base/ but never expect to
  # mirror to account dirs — flagging them as "missing shared resource" is
  # pure noise.
  #
  # Patterns:
  #   *.backup-*    — one-off timestamped backups (CLAUDE.md.backup-YYYY-MM-DD-…)
  #   *.bak         — standard backup convention
  #   security_warnings_state_*.json
  #                 — Claude Code per-instance UUID state file; should be
  #                   per-account (isolated), but old migrations leaked
  #                   into base/. Not real shared state.
  local bn="$1"
  case "$bn" in
    *.backup-*|*.bak|security_warnings_state_*.json) return 0 ;;
    *) return 1 ;;
  esac
}

_is_shared_by_default() {
  local resource="$1"

  if [ "$CURRENT_PROVIDER" = "claude" ]; then
    _is_isolated "$resource" && return 1
    return 0
  fi

  _matches_any_pattern "$resource" ${SHARED_ALLOWLIST[@]+"${SHARED_ALLOWLIST[@]}"}
}

_validate_name() {
  local name="$1"
  [[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || die "Invalid account name '$name'. Use alphanumeric, dots, hyphens, underscores."
  [ "$name" = "base" ] && die "'base' is reserved for the template directory."
  return 0
}

_accounts() {
  [ -d "$PROVIDER_DIR" ] || return 0
  if [ "$CURRENT_PROVIDER" = "kimi" ]; then
    {
      _accounts_for_provider "kimi"
      if [ -d "$PROVIDER_DIR/$HATS_KIMI_ACCOUNT_NAME" ] && [ -z "$(_account_provider_from_registry "$HATS_KIMI_ACCOUNT_NAME")" ]; then
        echo "$HATS_KIMI_ACCOUNT_NAME"
      fi
    } | awk '!seen[$0]++' | sort
    return 0
  fi
  for d in "$PROVIDER_DIR"/*/; do
    [ -d "$d" ] || continue
    local name
    name=$(basename "$d")
    [ "$name" = "base" ] && continue
    local reg_provider
    reg_provider=$(_account_provider_from_registry "$name")
    if [ -n "$reg_provider" ] && [ "$reg_provider" != "$CURRENT_PROVIDER" ]; then
      # codex-kimi exemption: the codex-kimi acct is registered with
      # provider=kimi but lives under PROVIDER_DIR=codex and surfaces in
      # codex listings (it IS a first-class codex credential — the kimi
      # provider tag just routes it through the LiteLLM proxy).
      if [ "$CURRENT_PROVIDER" = "codex" ] \
         && { [ "$name" = "$HATS_KIMI_CODEX_ACCOUNT_NAME" ] || [ "$name" = "$HATS_KIMI_ACCOUNT_NAME" ]; }; then
        :  # codex-kimi alias — keep this account in the loop
      else
        continue
      fi
    fi
    echo "$name"
  done | sort
}

_account_dir() { echo "$PROVIDER_DIR/$1"; }

_account_exists() { [ -d "$(_account_dir "$1")" ]; }

_account_uses_canonical_dir() {
  local acct_dir
  acct_dir=$(_account_dir "$1")
  [ -L "$acct_dir" ] && [ "$(readlink "$acct_dir")" = "../credentials/$1" ]
}

_create_new_account_dir() {
  local name="$1" acct_dir canonical="$HATS_DIR/credentials/$1" existing_provider
  acct_dir=$(_account_dir "$name")
  existing_provider=$(_account_provider_from_registry "$name")
  [ -z "$existing_provider" ] || die "Account '$name' already exists under $existing_provider. Account names must be unique across all providers."
  [[ ! -e "$acct_dir" && ! -L "$acct_dir" ]] || die "Account '$name' already exists under $CURRENT_PROVIDER."
  mkdir -p "$HATS_DIR/credentials"
  # A canonical directory is a filesystem-level claim across all harnesses.
  mkdir -m 700 "$canonical" 2>/dev/null || die "Account name '$name' is already in use."
  if ! ln -s "../credentials/$name" "$acct_dir"; then
    rmdir "$canonical"
    die "Cannot create account '$name'."
  fi
}

_remove_account_dirs() {
  local name="$1"
  if _account_uses_canonical_dir "$name"; then
    rm -rf -- "$HATS_DIR/credentials/$name"
  fi
  rm -rf -- "$(_account_dir "$name")"
}

_shared_dir() { echo "$HATS_DIR/shared"; }

_shared_managed_resources() {
  printf '%s\n' AGENTS.md CLAUDE.md .mcp.json mcp_config.json skills agents
}

_is_shared_managed_resource() {
  local resource="$1" item
  while IFS= read -r item; do
    [ "$resource" = "$item" ] && return 0
  done < <(_shared_managed_resources)
  return 1
}

_sync_shared_resource_mirrors() {
  local shared
  shared="$(_shared_dir)"
  [ -d "$shared" ] || return 0

  local resource src provider base dest harness
  while IFS= read -r resource; do
    [ -n "$resource" ] || continue
    src="$shared/$resource"
    [ -e "$src" ] || [ -L "$src" ] || continue

    for provider in claude codex opencode; do
      base="$HATS_DIR/$provider/base"
      [ -d "$base" ] || continue
      dest="$base/$resource"
      if [ -e "$dest" ] && [ ! -L "$dest" ]; then
        continue
      fi
      rm -f "$dest"
      ln -s "../../shared/$resource" "$dest"
    done

    for harness in claude-code codex opencode kimi-cli; do
      base="$HATS_DIR/harnesses/$harness/base"
      [ -d "$base" ] || continue
      dest="$base/$resource"
      if [ -e "$dest" ] && [ ! -L "$dest" ]; then
        continue
      fi
      rm -f "$dest"
      ln -s "../../../shared/$resource" "$dest"
    done
  done < <(_shared_managed_resources)
}

_ensure_shared_dir() {
  mkdir -p "$(_shared_dir)" "$(_shared_dir)/skills" "$(_shared_dir)/agents"
  _ensure_catalog_skeletons
  _sync_shared_resource_mirrors
}

_ensure_account_shared_link() {
  local acct_dir="$1"
  _ensure_shared_dir
  if [ -L "$acct_dir/shared" ]; then
    return 0
  fi
  if [ -e "$acct_dir/shared" ]; then
    return 1
  fi
  ln -s "../../shared" "$acct_dir/shared"
}

_default_account() {
  local val
  val=$(_config_get "$DEFAULT_KEY")
  [ -n "$val" ] && echo "$val" && return
  _accounts | head -1
}

_sync_runtime_symlink() {
  local name="$1"
  _is_foundry_account "$(_account_dir "$name")" && return 0
  if [ -L "$RUNTIME_DIR" ]; then
    [[ "$(readlink "$RUNTIME_DIR")" == "$PROVIDER_DIR/"* ]] || return 0
  elif [ -e "$RUNTIME_DIR" ]; then
    return 0
  fi
  mkdir -p "$(dirname "$RUNTIME_DIR")"
  ln -sfn "$PROVIDER_DIR/$name" "$RUNTIME_DIR"
}

_runtime_links_to_account() {
  [ -L "$RUNTIME_DIR" ] && [ "$(readlink "$RUNTIME_DIR")" = "$(_account_dir "$1")" ]
}

_set_default() {
  local name="$1"
  _config_set "version" "$VERSION"
  _config_set "default_provider" "$CURRENT_PROVIDER"
  _config_set "$DEFAULT_KEY" "$name"
  _sync_runtime_symlink "$name"
}

_load_harnesses() {
  # Default harness catalog — embedded so the single-file script is self-contained.
  cat <<'EOF'
{"claude-code":{"command":"claude","config_dir_env":"CLAUDE_CONFIG_DIR","skip_permission_flag":"--dangerously-skip-permissions","supported_providers":["anthropic","kimi"]},"codex":{"command":"codex","config_dir_env":"CODEX_HOME","skip_permission_flag":"--yolo","supported_providers":["openai","kimi"]},"opencode":{"command":"opencode","config_dir_env":"OPENCODE_CONFIG_DIR","skip_permission_flag":"","supported_providers":["opencode"]},"kimi-cli":{"command":"kimi","config_dir_env":"KIMI_CODE_HOME","skip_permission_flag":"--yolo","supported_providers":["kimi-code"]},"antigravity":{"command":"agy","config_dir_env":"","skip_permission_flag":"--dangerously-skip-permissions","supported_providers":["antigravity"]}}
EOF
}

_load_providers() {
  # Default provider catalog — embedded so the single-file script is self-contained.
  cat <<'EOF'
{"anthropic":{"auth_type":"oauth","token_file":".credentials.json","api_base_url_env":"ANTHROPIC_BASE_URL","api_key_env":"ANTHROPIC_API_KEY"},"kimi":{"auth_type":"api_key_infisical","token_file":null,"api_base_url_env":"ANTHROPIC_BASE_URL","api_key_env":"ANTHROPIC_API_KEY","infisical_secret_name":"KIMI_API_KEY"},"openai":{"auth_type":"oauth","token_file":"auth.json","api_base_url_env":"OPENAI_BASE_URL","api_key_env":"OPENAI_API_KEY"},"opencode":{"auth_type":"oauth","token_file":"auth.json","api_base_url_env":"OPENAI_BASE_URL","api_key_env":"OPENAI_API_KEY"},"kimi-code":{"auth_type":"oauth","token_file":"credentials/kimi-code.json","api_base_url_env":"KIMI_CODE_BASE_URL","api_key_env":null}}
EOF
}

_harness_field() {
  local harness="$1" field="$2"
  python3 -c 'import json,sys; d=json.load(sys.stdin); h=d.get(sys.argv[1],{}); print(h.get(sys.argv[2],""))' "$harness" "$field" <<< "$(_load_harnesses)"
}

_provider_field() {
  local provider="$1" field="$2"
  python3 -c 'import json,sys; d=json.load(sys.stdin); p=d.get(sys.argv[1],{}); print(p.get(sys.argv[2],""))' "$provider" "$field" <<< "$(_load_providers)"
}

_provider_to_harness() {
  # Back-compat mapping from legacy provider names to harness names.
  case "$1" in
    claude) echo "claude-code" ;;
    codex)  echo "codex" ;;
    opencode) echo "opencode" ;;
    kimi)   echo "claude-code" ;;
    *)      echo "$1" ;;
  esac
}

_harness_to_provider() {
  # Default provider for a harness when not explicitly specified.
  case "$1" in
    claude-code) echo "anthropic" ;;
    codex)       echo "openai" ;;
    opencode)    echo "opencode" ;;
    kimi-cli)    echo "kimi-code" ;;
    *)           echo "$1" ;;
  esac
}

_catalog_provider_to_legacy_provider() {
  local harness="$1" provider="$2"
  case "$provider" in
    anthropic) echo "claude" ;;
    openai)    echo "codex" ;;
    kimi)
      case "$harness" in
        codex) echo "codex" ;;
        *)     echo "kimi" ;;
      esac
      ;;
    kimi-code) echo "kimi-cli" ;;
    claude|codex|opencode) echo "$provider" ;;
    *) echo "$provider" ;;
  esac
}

_legacy_provider_to_catalog_provider() {
  case "$1" in
    claude)   echo "anthropic" ;;
    codex)    echo "openai" ;;
    opencode) echo "opencode" ;;
    kimi)     echo "kimi" ;;
    kimi-cli) echo "kimi-code" ;;
    *)        echo "$1" ;;
  esac
}

_ensure_catalog_skeletons() {
  mkdir -p "$HATS_DIR/harnesses" "$HATS_DIR/providers" "$HATS_DIR/credentials"
  if [ ! -f "$HATS_DIR/harnesses.json" ]; then
    _load_harnesses > "$HATS_DIR/harnesses.json"
  fi
  if [ ! -f "$HATS_DIR/providers.json" ]; then
    _load_providers > "$HATS_DIR/providers.json"
  fi
  local harness
  for harness in claude-code codex opencode kimi-cli; do
    mkdir -p "$HATS_DIR/harnesses/$harness/base"
  done
  local provider
  for provider in anthropic openai kimi opencode; do
    mkdir -p "$HATS_DIR/providers/$provider"
  done
}

_account_base_link_target() {
  local name="$1" resource="$2"
  local acct_dir acct_real provider_real
  acct_dir=$(_account_dir "$name")
  acct_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$acct_dir" 2>/dev/null || echo "$acct_dir")
  provider_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$PROVIDER_DIR" 2>/dev/null || echo "$PROVIDER_DIR")
  case "$acct_real" in
    "$provider_real"/*) echo "../base/$resource" ;;
    *)                  echo "../../$CURRENT_PROVIDER/base/$resource" ;;
  esac
}

_canonicalize_account_dir() {
  local name="$1" acct_dir="$2"
  local cred_dir="$HATS_DIR/credentials/$name"
  _ensure_catalog_skeletons

  if [ -L "$cred_dir" ]; then
    rm -f "$cred_dir"
  fi

  if [ -d "$cred_dir" ]; then
    if [ ! -e "$acct_dir" ] && [ ! -L "$acct_dir" ]; then
      mkdir -p "$(dirname "$acct_dir")"
      ln -sfn "../credentials/$name" "$acct_dir"
    fi
    return 0
  fi

  if [ -L "$acct_dir" ]; then
    local acct_real
    acct_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$acct_dir" 2>/dev/null || true)
    if [ -n "$acct_real" ] && [ -d "$acct_real" ]; then
      mkdir -p "$cred_dir"
      (cd "$acct_real" && tar cf - .) | (cd "$cred_dir" && tar xf -) 2>/dev/null || true
    fi
    rm -f "$acct_dir"
  elif [ -d "$acct_dir" ]; then
    mv "$acct_dir" "$cred_dir"
  else
    mkdir -p "$cred_dir"
  fi

  mkdir -p "$(dirname "$acct_dir")"
  ln -sfn "../credentials/$name" "$acct_dir"
}

_ensure_account_metadata_links() {
  local name="$1" acct_dir="$2"
  local meta harness legacy_provider catalog_provider
  meta=$(_credential_metadata "$name")
  harness="${meta%% *}"
  legacy_provider="${meta#* }"
  catalog_provider=$(_legacy_provider_to_catalog_provider "$legacy_provider")

  _canonicalize_account_dir "$name" "$acct_dir"
  local cred_dir="$HATS_DIR/credentials/$name"
  ln -sfn "../../harnesses/$harness" "$cred_dir/harness"
  ln -sfn "../../providers/$catalog_provider" "$cred_dir/provider"
}

_account_registry_path() {
  echo "$HATS_DIR/accounts.json"
}

_ensure_account_registry() {
  local reg
  reg="$(_account_registry_path)"
  [ -f "$reg" ] || echo '{}' > "$reg"
  python3 - "$HATS_DIR" "$reg" <<'PYEOF'
import json, os, sys
hats_dir, reg_path = sys.argv[1], sys.argv[2]
try:
    with open(reg_path) as f:
        registry = json.load(f)
except Exception:
    registry = {}

# Migrate v1 flat registry {name: provider} -> v2 {name: {harness, provider}}
v1_migrated = False
for name, val in list(registry.items()):
    if isinstance(val, str):
        provider = val
        harness = {
            "claude": "claude-code",
            "codex": "codex",
            "opencode": "opencode",
            "kimi": "claude-code",
        }.get(provider, provider)
        registry[name] = {"harness": harness, "provider": provider}
        v1_migrated = True

collisions = []
stages = [name for name in registry if name.startswith(".foundry-login.")]
for name in stages:
    del registry[name]
changed = v1_migrated or bool(stages)

for provider in ("claude", "codex", "opencode"):
    pdir = os.path.join(hats_dir, provider)
    if not os.path.isdir(pdir):
        continue
    for name in os.listdir(pdir):
        path = os.path.join(pdir, name)
        if not os.path.isdir(path) or name == "base" or name.startswith("."):
            continue
        foundry = os.path.lexists(os.path.join(path, ".hats-foundry"))
        if provider == "claude" and not foundry and os.path.exists(os.path.join(path, ".hats-provider-kimi")):
            if name in registry:
                existing = registry[name]
                existing_provider = existing.get("provider") if isinstance(existing, dict) else existing
                if existing_provider != "kimi":
                    collisions.append(f"  '{name}' found under both {existing_provider} and kimi")
            else:
                registry[name] = {"harness": "claude-code", "provider": "kimi"}
                changed = True
            continue
        if provider in ("claude", "codex") and name == "kimi" and not foundry:
            continue
        if name in registry:
            existing = registry[name]
            existing_provider = existing.get("provider") if isinstance(existing, dict) else existing
            if provider == "claude" and existing_provider == "kimi":
                continue
            # codex-kimi (nurgle, MSH-647): codex acct dir whose registry
            # row marks it as kimi-backed (proxied via LiteLLM) — that's
            # by design, not a name collision.
            if provider == "codex" and existing_provider == "kimi":
                continue
            if existing_provider != provider:
                collisions.append(f"  '{name}' found under both {existing_provider} and {provider}")
        else:
            harness = {
                "claude": "claude-code",
                "codex": "codex",
                "opencode": "opencode",
            }.get(provider, provider)
            registry[name] = {"harness": harness, "provider": provider}
            changed = True

# Kimi special case
kimi_dir = os.path.join(hats_dir, "claude", "kimi")
if os.path.isdir(kimi_dir) and not os.path.lexists(os.path.join(kimi_dir, ".hats-foundry")):
    if "kimi" in registry:
        existing = registry["kimi"]
        existing_provider = existing.get("provider") if isinstance(existing, dict) else existing
        if existing_provider != "kimi":
            collisions.append(f"  'kimi' found under both {existing_provider} and kimi")
    else:
        registry["kimi"] = {"harness": "claude-code", "provider": "kimi"}
        changed = True

if collisions:
    print("ERROR: Account name collisions detected. Account names must be unique across all providers.", file=sys.stderr)
    print("Please rename one of each conflicting pair before continuing:", file=sys.stderr)
    for c in collisions:
        print(c, file=sys.stderr)
    sys.exit(1)

if changed:
    with open(reg_path, "w") as f:
        json.dump(registry, f, indent=2, sort_keys=True)
        f.write("\n")
PYEOF
}

_account_provider_from_registry() {
  local name="$1"
  [ -d "$HATS_DIR" ] || return 0
  _ensure_account_registry
  local provider
  provider=$(python3 - "$(_account_registry_path)" "$name" <<'PYEOF'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    name = sys.argv[2]
    entry = d.get(name, "")
    if isinstance(entry, dict):
        print(entry.get("provider", ""))
    elif isinstance(entry, str):
        print(entry)
    else:
        print("")
except Exception:
    print("")
PYEOF
)
  echo "$provider"
}

_credential_metadata() {
  local name="$1"
  _ensure_account_registry
  python3 - "$(_account_registry_path)" "$name" <<'PYEOF'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    name = sys.argv[2]
    entry = d.get(name, "")
    if isinstance(entry, dict):
        print(entry.get("harness", ""), entry.get("provider", ""))
    elif isinstance(entry, str):
        # v1 back-compat
        prov = entry
        harness = {"claude": "claude-code", "codex": "codex", "opencode": "opencode", "kimi": "claude-code"}.get(prov, prov)
        print(harness, prov)
    else:
        print("", "")
except Exception:
    print("", "")
PYEOF
}

_resolve_account_provider() {
  local name="$1"
  local provider
  provider=$(_account_provider_from_registry "$name")
  [ -n "$provider" ] || die "Account '$name' not found."
  echo "$provider"
}

_register_account() {
  # Idempotent for matching (name, harness, provider). Rejects an attempt
  # to register an existing account-name against a DIFFERENT harness — the
  # registry is keyed by name and tracks one harness per row, so quietly
  # overwriting the harness field corrupts other flows (caught in MSH-1102
  # follow-up: kimi-cli init was silently rewriting the kimi-via-claude
  # registry entry from claude-code → kimi-cli). Pick a different name
  # from the appropriate pool (see HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME pool
  # comment for kimi-cli candidates).
  local name="$1" provider="$2"
  local harness="${3:-$(_provider_to_harness "$provider")}"
  _ensure_account_registry
  local existing_meta existing_harness existing_provider
  existing_meta=$(_credential_metadata "$name" 2>/dev/null)
  existing_harness="${existing_meta%% *}"
  existing_provider="${existing_meta##* }"
  if [ -n "$existing_harness" ] && [ "$existing_harness" != "$harness" ]; then
    die "Account '$name' is already registered as harness='$existing_harness' (provider='$existing_provider'). Refusing to overwrite with harness='$harness' (provider='$provider'). Pick a different account name (kimi-cli pool: yutu / change / xihe / tianwen / beidou / wukong / mozi)."
  fi
  python3 - "$(_account_registry_path)" "$name" "$provider" "$harness" <<'PYEOF'
import json, sys
path, name, provider, harness = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
try:
    with open(path) as f:
        data = json.load(f)
except Exception:
    data = {}
data[name] = {"harness": harness, "provider": provider}
with open(path, "w") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
PYEOF
}

_deregister_account() {
  local name="$1"
  _ensure_account_registry
  python3 - "$(_account_registry_path)" "$name" <<'PYEOF'
import json, sys
path, name = sys.argv[1], sys.argv[2]
try:
    with open(path) as f:
        data = json.load(f)
except Exception:
    data = {}
data.pop(name, None)
with open(path, "w") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
PYEOF
}

_accounts_for_provider() {
  local provider="${1:-$CURRENT_PROVIDER}"
  _ensure_account_registry
  python3 - "$(_account_registry_path)" "$provider" "$HATS_DIR" <<'PYEOF'
import json, os, sys
try:
    d = json.load(open(sys.argv[1]))
    provider = sys.argv[2]
    hats_dir = sys.argv[3]
    for name in sorted(d.keys()):
        entry = d[name]
        entry_provider = entry.get("provider") if isinstance(entry, dict) else entry
        if entry_provider == provider:
            pdir = os.path.join(hats_dir, provider)
            if provider == "kimi":
                pdir = os.path.join(hats_dir, "claude")
            if os.path.isdir(os.path.join(pdir, name)):
                print(name)
except Exception:
    pass
PYEOF
}

_all_registered_accounts() {
  _ensure_account_registry
  python3 - "$(_account_registry_path)" <<'PYEOF'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    for name in sorted(d.keys()):
        print(name)
except Exception:
    pass
PYEOF
}

_ensure_codex_base_config() {
  [ "$CURRENT_PROVIDER" = "codex" ] || return 0

  mkdir -p "$BASE_DIR"
  if [ ! -f "$BASE_DIR/config.toml" ]; then
    cat > "$BASE_DIR/config.toml" <<EOF
# Shared Codex config managed by hats.
cli_auth_credentials_store = "file"

[features]
goals = true
EOF
    return 0
  fi

  if grep -q '^cli_auth_credentials_store' "$BASE_DIR/config.toml" 2>/dev/null; then
    _sed_i 's#^cli_auth_credentials_store.*#cli_auth_credentials_store = "file"#' "$BASE_DIR/config.toml"
  else
    printf '\ncli_auth_credentials_store = "file"\n' >> "$BASE_DIR/config.toml"
  fi

  if ! grep -q '^[[:space:]]*goals[[:space:]]*=[[:space:]]*true' "$BASE_DIR/config.toml" 2>/dev/null; then
    if grep -q '^\[features\]' "$BASE_DIR/config.toml" 2>/dev/null; then
      python3 - "$BASE_DIR/config.toml" <<'PYEOF'
import os, re, sys, tempfile

path = sys.argv[1]
with open(path) as f:
    text = f.read()

if re.search(r'(?m)^[ \t]*goals[ \t]*=[ \t]*true[ \t]*$', text):
    sys.exit(0)

lines = text.splitlines()
insert_at = None
in_features = False
for i, line in enumerate(lines):
    if re.match(r'^\[features\]\s*$', line):
        in_features = True
        insert_at = i + 1
        continue
    if in_features and re.match(r'^\[.+\]\s*$', line):
        insert_at = i
        break
if insert_at is None:
    lines.extend(["", "[features]", "goals = true"])
else:
    lines.insert(insert_at, "goals = true")

out = "\n".join(lines) + "\n"
tmp = tempfile.NamedTemporaryFile("w", dir=os.path.dirname(path) or ".", delete=False)
tmp.write(out)
tmp.flush(); os.fsync(tmp.fileno()); tmp.close()
os.replace(tmp.name, path)
PYEOF
    else
      printf '\n[features]\ngoals = true\n' >> "$BASE_DIR/config.toml"
    fi
  fi
}

_ensure_provider_defaults() {
  _ensure_shared_dir
  [ "$CURRENT_PROVIDER" = "codex" ] && _ensure_codex_base_config
  _sync_shared_resource_mirrors
  # Always return 0. Under `set -euo pipefail` the trailing short-circuited
  # `[ ... ] && ...` returns the test's exit code (1) for provider=claude, and
  # bash errexit would terminate any caller that doesn't wrap the call in a
  # conditional — in particular `cmd_fix`, which was silently aborting after
  # the header line on fresh sandboxes before any base symlinks existed.
  return 0
}

_ensure_account_defaults_claude() {
  local acct_dir="$1"
  [ -f "$acct_dir/.claude.json" ] || echo '{}' > "$acct_dir/.claude.json"
}

_ensure_account_defaults_codex() {
  # No-op. Codex has no per-account default-state file analogous to
  # .claude.json; `_ensure_codex_base_config` already handles base-level
  # defaults. Kept as an explicit function so _call_provider_variant's
  # missing-variant guard stays meaningful.
  :
}

_ensure_account_defaults_kimi() {
  _ensure_account_defaults_claude "$@"
}

_ensure_account_defaults_opencode() {
  :
}

_ensure_account_defaults_kimi-cli() {
  # No-op. kimi-cli has no per-account default-state file analogous to
  # .claude.json — the binary reads its own config.toml directly. Kept as
  # an explicit function so _call_provider_variant's missing-variant guard
  # stays meaningful.
  :
}

_ensure_account_defaults() {
  _call_provider_variant ensure_account_defaults "$@"
}

_dedupe_claude_hook_registrations() {
  # Rewrite base/settings.json with duplicate hook entries collapsed to one
  # per (event, matcher, command-set) fingerprint. First occurrence wins;
  # remaining order is preserved. Silent no-op when absent / unreadable /
  # already deduped. Emits one tab-separated line per event+matcher that had
  # removals so the caller can report.
  [ "$CURRENT_PROVIDER" = "claude" ] || return 0
  [ -f "$BASE_DIR/settings.json" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0

  python3 - "$BASE_DIR/settings.json" <<'PY' 2>/dev/null || true
import json, os, sys, tempfile
from collections import Counter

path = sys.argv[1]
try:
    with open(path) as f:
        d = json.load(f)
except Exception:
    sys.exit(0)

hooks = d.get("hooks") or {}
if not isinstance(hooks, dict):
    sys.exit(0)

any_change = False
report_lines = []
for event_name, event_items in hooks.items():
    if not isinstance(event_items, list):
        continue
    fps = []
    for item in event_items:
        if not isinstance(item, dict):
            fps.append(None)
            continue
        matcher = item.get("matcher", "") or ""
        cmds = tuple(sorted(
            (h.get("command") or "") for h in (item.get("hooks") or [])
            if isinstance(h, dict)
        ))
        fps.append((matcher, cmds))
    counts = Counter(fp for fp in fps if fp is not None)
    if not any(n > 1 for n in counts.values()):
        continue
    seen = set()
    unique = []
    for item, fp in zip(event_items, fps):
        if fp is None:
            unique.append(item)
            continue
        if fp in seen:
            continue
        seen.add(fp)
        unique.append(item)
    hooks[event_name] = unique
    any_change = True
    for (matcher, _cmds), n in sorted(counts.items()):
        if n <= 1:
            continue
        disp = matcher if matcher else "(no-matcher)"
        report_lines.append(f"{event_name}\t{disp}\t{n - 1}")

if any_change:
    dirn = os.path.dirname(path) or "."
    tmp = tempfile.NamedTemporaryFile(
        mode="w", delete=False, dir=dirn, prefix=".settings.", suffix=".tmp"
    )
    try:
        json.dump(d, tmp, indent=2)
        tmp.write("\n")
        tmp.flush()
        os.fsync(tmp.fileno())
        tmp.close()
        os.replace(tmp.name, path)
    except Exception:
        try:
            os.unlink(tmp.name)
        except Exception:
            pass
        sys.exit(0)

for line in report_lines:
    print(line)
PY
}

_provider_login_hint_claude() {
  # auth_mode arg ignored — claude login is single-flow on Linux/Windows.
  if _claude_uses_oauth_token_file; then
    echo "macOS uses Keychain-backed Claude auth. hats will mint a per-account token via 'claude setup-token', then prompt you to paste it."
  else
    echo "Run /login inside the session to authenticate, then /exit when done."
  fi
}

_provider_login_hint_codex() {
  local auth_mode="${1:-}"
  case "$auth_mode" in
    api-key)     echo "Codex login will read OPENAI_API_KEY and store file-backed credentials in the account directory." ;;
    device-auth) echo "Codex device auth will run with file-backed credentials stored in the account directory." ;;
    chatgpt|"")  echo "Codex ChatGPT login will run with file-backed credentials stored in the account directory." ;;
    *)           echo "Codex login will run with file-backed credentials stored in the account directory." ;;
  esac
}

_provider_login_hint_kimi() {
  echo "Kimi is API-key backed via Infisical; hats will provision the fixed 'kimi' account and fetch the key per invocation."
}

_provider_login_hint_kimi-cli() {
  echo "kimi-cli (native kimi-code agent) is OAuth-backed; hats provisions the account dir + config.toml, then runs the kimi device-code login (a URL + code) on a TTY. Credentials are stored in credentials/kimi-code.json and refreshed by the kimi binary."
}

_provider_login_hint_opencode() {
  echo "OpenCode will run with OPENCODE_CONFIG_DIR pointed at this account directory. Authenticate inside OpenCode if your provider config requires it."
}

_provider_login_hint() {
  _call_provider_variant provider_login_hint "$@"
}

_provider_add_failure_hint_claude() { echo "Run: hats claude add $1"; }
_provider_add_failure_hint_codex()  { echo "Run: hats codex add $1"; }
_provider_add_failure_hint_kimi()   { echo "Run: hats kimi init"; }
_provider_add_failure_hint_kimi-cli() { echo "Run: hats kimi-cli add $1"; }
_provider_add_failure_hint_opencode() { echo "Run: hats opencode add $1"; }
_provider_add_failure_hint() { _call_provider_variant provider_add_failure_hint "$@"; }

_credential_file() {
  [ -n "$PRIMARY_AUTH_FILE" ] || { echo ""; return 0; }
  echo "$(_account_dir "$1")/$PRIMARY_AUTH_FILE"
}

_claude_auth_status_with_token_file() {
  local token_file="$1" acct_dir="$2"
  [ -f "$token_file" ] || return 1
  local token
  token=$(cat "$token_file" 2>/dev/null || true)
  [ -n "$token" ] || return 1
  CLAUDE_CODE_OAUTH_TOKEN="$token" CLAUDE_CONFIG_DIR="$acct_dir" claude auth status 2>/dev/null
}

_seed_claude_oauth_account_from_status() {
  local acct_dir="$1"
  [ "$CURRENT_PROVIDER" = "claude" ] || return 0
  _claude_uses_oauth_token_file || return 0
  command -v python3 >/dev/null 2>&1 || return 0

  local token_file="$acct_dir/$PRIMARY_AUTH_FILE"
  [ -f "$token_file" ] || return 0

  local status
  status=$(_claude_auth_status_with_token_file "$token_file" "$acct_dir") || return 0

  # Build donor list so we can copy mcpServers from existing creds.
  local _donors=()
  local _preferred _d _name
  for _preferred in shannon monet debussy; do
    [ -f "$PROVIDER_DIR/$_preferred/.claude.json" ] && _donors+=("$PROVIDER_DIR/$_preferred/.claude.json")
  done
  if [ -d "$PROVIDER_DIR" ]; then
    for _d in "$PROVIDER_DIR"/*; do
      [ -d "$_d" ] || continue
      _name=$(basename "$_d")
      [ "$_name" = "$(basename "$acct_dir")" ] && continue
      [ "$_name" = "base" ] && continue
      case "$_name" in shannon|monet|debussy) continue ;; esac
      [ -f "$_d/.claude.json" ] && _donors+=("$_d/.claude.json")
    done
  fi
  # Global Claude Code config (relay-mesh install-all writes here).
  [ -f "$HOME/.claude.json" ] && _donors+=("$HOME/.claude.json")

  python3 - "$acct_dir/.claude.json" "$status" "${_donors[@]}" <<'PYEOF' 2>/dev/null || true
import json, os, sys, tempfile

target = sys.argv[1]
try:
    status = json.loads(sys.argv[2])
except Exception:
    sys.exit(0)
if not status.get("loggedIn"):
    sys.exit(0)

donors = sys.argv[3:]

try:
    with open(target) as f:
        data = json.load(f)
        if not isinstance(data, dict):
            data = {}
except Exception:
    data = {}

changed = False
if data.get("hasCompletedOnboarding") is not True:
    data["hasCompletedOnboarding"] = True
    changed = True

oa = data.get("oauthAccount")
if not isinstance(oa, dict) or not oa.get("accountUuid"):
    email = status.get("email") or ""
    org_id = status.get("orgId") or ""
    org_name = status.get("orgName") or ""
    sub = status.get("subscriptionType") or ""
    account_uuid = org_id or email or "macos-oauth-token"
    data["oauthAccount"] = {
        "accountUuid": account_uuid,
        "emailAddress": email,
        "organizationUuid": org_id,
        "billingType": sub,
        "displayName": email,
        "organizationName": org_name,
        "organizationRole": "member",
        "workspaceRole": "member",
        "hasExtraUsageEnabled": False,
        "accountCreatedAt": "",
        "subscriptionCreatedAt": "",
    }
    changed = True

for key, value in (
    ("migrationVersion", 11),
    ("opusProMigrationComplete", True),
    ("sonnet1m45MigrationComplete", True),
):
    if data.get(key) != value:
        data[key] = value
        changed = True

# Copy mcpServers (and related fields) from the first donor that has them.
MCP_FIELDS = ["mcpServers", "enabledMcpjsonServers", "disabledMcpjsonServers", "mcpContextUris"]
for dp in donors:
    try:
        with open(dp) as f:
            donor_data = json.load(f)
    except Exception:
        continue
    if not isinstance(donor_data, dict):
        continue
    if not isinstance(donor_data.get("mcpServers"), dict) or not donor_data["mcpServers"]:
        continue
    for field in MCP_FIELDS:
        if field in data:
            continue
        src = donor_data.get(field)
        if src is not None:
            data[field] = src
            changed = True
    break

if not changed:
    sys.exit(0)

dirn = os.path.dirname(target) or "."
tmp = tempfile.NamedTemporaryFile("w", dir=dirn, delete=False)
try:
    json.dump(data, tmp, indent=2, sort_keys=True)
    tmp.write("\n")
    tmp.flush()
    os.fsync(tmp.fileno())
    tmp.close()
    os.replace(tmp.name, target)
except Exception:
    try:
        os.unlink(tmp.name)
    except Exception:
        pass
PYEOF
}

_setup_account_dir() {
  local name="$1"
  local acct_dir
  acct_dir=$(_account_dir "$name")

  mkdir -p "$acct_dir"
  _ensure_provider_defaults
  _ensure_account_shared_link "$acct_dir" || true
  _ensure_account_metadata_links "$name" "$acct_dir"

  for item in "$BASE_DIR"/* "$BASE_DIR"/.*; do
    [ -e "$item" ] || [ -L "$item" ] || continue
    local basename
    basename=$(basename "$item")

    [[ "$basename" == "." || "$basename" == ".." ]] && continue
    _is_isolated "$basename" && continue
    _is_shared_by_default "$basename" || continue

    if [ -e "$acct_dir/$basename" ] || [ -L "$acct_dir/$basename" ]; then
      continue
    fi

    ln -s "$(_account_base_link_target "$name" "$basename")" "$acct_dir/$basename"
  done

  _ensure_account_defaults "$acct_dir"
}

_validate_resource() {
  local resource="$1"
  # Accept dot-prefixed names (e.g. .mcp.json, .credentials.json) but disallow
  # path separators, globs, and `..` traversal so that `hats link/unlink` can
  # only target files directly under $BASE_DIR.
  case "$resource" in
    ''|*/*|*\**|*\?*|..|.) die "Invalid resource name '$resource'." ;;
  esac
  [[ "$resource" =~ ^\.?[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || die "Invalid resource name '$resource'."
}

_link_resource() {
  local name="$1" resource="$2"
  local acct_dir
  acct_dir=$(_account_dir "$name")

  _validate_resource "$resource"
  _is_isolated "$resource" && die "'$resource' is always isolated and cannot be linked."
  [ -e "$BASE_DIR/$resource" ] || [ -L "$BASE_DIR/$resource" ] || die "Resource '$resource' not found in base."

  if [ -L "$acct_dir/$resource" ]; then
    local target
    target=$(readlink "$acct_dir/$resource")
    [[ "$target" == *"base/$resource"* ]] && die "'$resource' is already linked to base."
  fi

  # `:?` guards ensure rm -rf never expands to / even if vars are ever empty.
  # `_validate_resource` + `_account_dir` should make that impossible, but
  # defensive.
  rm -rf "${acct_dir:?}/${resource:?}"
  ln -s "$(_account_base_link_target "$name" "$resource")" "$acct_dir/$resource"
  echo "Linked $CURRENT_PROVIDER/$name/$resource -> base/$resource"
}

_unlink_resource() {
  local name="$1" resource="$2"
  local acct_dir
  acct_dir=$(_account_dir "$name")

  _validate_resource "$resource"
  _is_isolated "$resource" && die "'$resource' is always isolated."
  [ -L "$acct_dir/$resource" ] || die "'$resource' is already isolated for '$name'."

  local real_path
  real_path=$(realpath "$acct_dir/$resource")

  rm "$acct_dir/$resource"
  cp -a "$real_path" "$acct_dir/$resource"
  echo "Unlinked $CURRENT_PROVIDER/$name/$resource (now isolated)"
}

_token_info_claude() {
  local file="$1"
  # OAuth token file path is macOS-only; fall back to JSON parsing when the
  # token file doesn't exist (e.g. smoke-test sandboxes, mixed environments).
  if _claude_uses_oauth_token_file && [ -f "$file" ]; then
    local acct_dir
    acct_dir=$(dirname "$file")
    python3 - "$file" "$acct_dir" <<'PYEOF' 2>/dev/null
import json, os, subprocess, sys
token_path, acct_dir = sys.argv[1], sys.argv[2]
try:
    token = open(token_path).read().strip()
except Exception as e:
    print(f'error=cannot read oauth token file: {e}')
    sys.exit(0)
if not token:
    print('error=empty oauth token')
    sys.exit(0)
env = os.environ.copy()
env['CLAUDE_CODE_OAUTH_TOKEN'] = token
env['CLAUDE_CONFIG_DIR'] = acct_dir
try:
    proc = subprocess.run(
        ['claude', 'auth', 'status'],
        capture_output=True,
        text=True,
        env=env,
    )
except Exception as e:
    print(f"error=cannot run 'claude auth status': {e}")
    sys.exit(0)
raw = (proc.stdout or '').strip()
if not raw:
    err = (proc.stderr or '').strip().replace('\n', ' ')[:160]
    print(f'error={err or ("claude auth status rc=%d with empty output" % proc.returncode)}')
    sys.exit(0)
try:
    data = json.loads(raw)
except Exception as e:
    print(f'error=invalid auth status JSON: {e}')
    sys.exit(0)
print(f'logged_in={bool(data.get("loggedIn"))}')
print(f'auth_method={data.get("authMethod", "unknown")}')
print(f'api_provider={data.get("apiProvider", "unknown")}')
print(f'email={data.get("email", "")}')
print('remote_control=False')
print('expired=False')
PYEOF
    return
  fi
  # File path passed via argv, not string-interpolated into the python source,
  # so a path containing quotes / shell metacharacters cannot break out into
  # Python code execution.
  python3 - "$file" <<'PYEOF' 2>/dev/null
import json, datetime, sys
try:
    d = json.load(open(sys.argv[1]))
    auth = d.get('claudeAiOauth', {})
    if not auth:
        print('error=no claudeAiOauth key')
        sys.exit(0)
    exp = datetime.datetime.fromtimestamp(auth['expiresAt'] / 1000)
    now = datetime.datetime.now()
    has_refresh = bool(auth.get('refreshToken'))
    scopes = auth.get('scopes', [])
    has_rc = 'user:sessions:claude_code' in scopes
    expired = now > exp
    print(f'expires={exp:%Y-%m-%d %H:%M}')
    print(f'horizon_hours={(exp - now).total_seconds() / 3600:.1f}')
    print(f'refresh={has_refresh}')
    print(f'remote_control={has_rc}')
    print(f'expired={expired}')
except Exception as e:
    print(f'error=cannot parse credentials file: {e}')
PYEOF
}

_token_info_codex() {
  local file="$1"
  local acct_dir
  acct_dir=$(dirname "$file")
  local store="unknown"
  if [ -f "$acct_dir/config.toml" ]; then
    store=$(grep '^cli_auth_credentials_store' "$acct_dir/config.toml" 2>/dev/null | head -1 | sed -E 's/^[^=]*=[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/' | tr -d '[:space:]')
  fi
  [ -n "$store" ] || store="unset"

  # File path passed via argv, not string-interpolated (see _token_info_claude).
  python3 - "$file" <<'PYEOF' 2>/dev/null
import base64, json, sys, time
try:
    d = json.load(open(sys.argv[1]))
    tokens = d.get('tokens') or {}
    print('present=True')
    print(f"account_id={tokens.get('account_id', 'unknown')}")
    # Decode JWT id_token payload to surface expiry + refresh parity with
    # _token_info_claude. Mirrors the verify-arm logic (hats:3136-3176).
    idt = tokens.get('id_token') or ''
    parts = idt.split('.')
    if len(parts) == 3:
        b64 = parts[1] + '=' * (-len(parts[1]) % 4)
        try:
            payload = json.loads(base64.urlsafe_b64decode(b64))
            exp = payload.get('exp')
            if isinstance(exp, (int, float)):
                print(f'expired={time.time() > exp}')
                print(f'horizon_hours={(exp - time.time()) / 3600:.1f}')
        except Exception:
            pass
    print(f'refresh={bool(tokens.get("refresh_token"))}')
except Exception as e:
    print(f'error=cannot parse credentials file: {e}')
PYEOF
  echo "store=$store"
}

_token_info_kimi() {
  echo "present=True"
}

_token_info_kimi-cli() {
  # kimi-cli HARNESS (native kimi-code agent) — OAuth credentials at
  # credentials/kimi-code.json: {access_token, refresh_token, expires_at(unix
  # seconds), scope, token_type}. Emit the same key=value contract the
  # claude OAuth path uses (expired / refresh / expires / horizon_hours) so
  # _show_account_status + _refresh_if_needed read it uniformly. File path via
  # argv (not interpolated) — a path with shell metacharacters cannot break
  # into the Python source.
  local file="$1"
  python3 - "$file" <<'PYEOF' 2>/dev/null
import json, datetime, sys
try:
    d = json.load(open(sys.argv[1]))
    tok = d.get('access_token')
    if not tok:
        print('error=no access_token')
        sys.exit(0)
    exp_ts = d.get('expires_at')
    has_refresh = bool(d.get('refresh_token'))
    now = datetime.datetime.now()
    if isinstance(exp_ts, (int, float)) and exp_ts > 0:
        exp = datetime.datetime.fromtimestamp(exp_ts)
        print(f'expires={exp:%Y-%m-%d %H:%M}')
        print(f'horizon_hours={(exp_ts - now.timestamp()) / 3600:.1f}')
        print(f'expired={now.timestamp() > exp_ts}')
    else:
        # No expiry recorded — token present, treat as live.
        print('expires=unknown')
        print('expired=False')
    print(f'refresh={has_refresh}')
    print('remote_control=False')
except Exception as e:
    print(f'error=cannot parse credentials file: {e}')
PYEOF
}

_token_info_opencode() {
  echo "present=True"
}

_token_info_antigravity() {
  # agy (Gemini) token: {auth_method, token:{access_token, expiry, ...}}. Surface
  # presence + expiry. MUST exist (like every provider's variant) so the generic
  # _token_info dispatch never falls through to `die` — a die here fires inside
  # the usage-fetch path AFTER the refresh-lock is taken, wedging a stale lock
  # (the agy account would then read usage-unknown despite a live endpoint).
  local file="$1"
  python3 - "$file" <<'PYEOF' 2>/dev/null || echo "present=True"
import json, sys
d = json.load(open(sys.argv[1]))
t = d.get("token") if isinstance(d.get("token"), dict) else d
print("present=True")
exp = (t or {}).get("expiry")
if exp:
    print(f"expires={exp}")
PYEOF
}

_token_info() {
  # Dispatches to `_token_info_<provider>` via the generic helper — see
  # _call_provider_variant for the convention. Replaces an explicit case
  # statement; adding a new provider now only requires writing the
  # provider-suffixed helper, not touching this dispatch site.
  _call_provider_variant token_info "$@"
}

_show_account_status() {
  local name="$1"
  local default="${2:-}"
  local usage_json="${3:-}"
  local health_suffix
  health_suffix=$(_credential_health_suffix "$name")
  local usage_suffix
  usage_suffix=$(_usage_json_to_suffix "$usage_json")
  local cfile
  cfile=$(_credential_file "$name")

  local marker=" "
  [ "$name" = "$default" ] && marker="*"

  printf "  %s %-12s " "$marker" "$name"

  if _is_foundry_account "$(_account_dir "$name")"; then
    local config
    if config=$(_foundry_config "$(_account_dir "$name")"); then
      echo "Microsoft Foundry (Entra ID; ${config%% *})$health_suffix"
    else
      echo "Microsoft Foundry (invalid account configuration)"
    fi
    return
  fi

  if [ -z "$PRIMARY_AUTH_FILE" ]; then
    echo "configured ($RUNTIME_ENV_VAR=$(_account_dir "$name"))$health_suffix$usage_suffix"
    return
  fi

  if [ ! -f "$cfile" ]; then
    # codex-kimi (nurgle): credential lives in the LiteLLM proxy's env
    # (KIMI_API_KEY fetched from Infisical on `proxy start`), NOT in an
    # auth.json file. Surface that state honestly instead of misleadingly
    # reporting "NO CREDENTIALS".
    if [ "$CURRENT_PROVIDER" = "codex" ] && [ "$name" = "$HATS_KIMI_CODEX_ACCOUNT_NAME" ]; then
      if _kimi_codex_proxy_alive 2>/dev/null; then
        echo "kimi-backed (proxy running on ${HATS_KIMI_CODEX_PROXY_HOST}:${HATS_KIMI_CODEX_PROXY_PORT})$health_suffix$usage_suffix"
      else
        echo "kimi-backed (proxy stopped — auto-starts on next swap)$health_suffix$usage_suffix"
      fi
      return
    fi
    echo "NO CREDENTIALS$health_suffix$usage_suffix"
    return
  fi

  local info
  info=$(_token_info "$cfile")

  # Parse the key=value lines from _token_info using bash built-ins — BSD
  # grep has no -P / \K so the prior `grep -oP 'key=\K...'` pattern only
  # worked on GNU grep. Reading into variables via a while-read loop keeps
  # parsing portable while preserving existing semantics (exp_date keeps the
  # date portion only, matching the old `[^ ]+` boundary).
  local expired="" has_refresh="" has_rc="" exp_date="" store="" account_id="" error=""
  local logged_in="" auth_method="" api_provider="" email=""
  local _key _val
  while IFS='=' read -r _key _val; do
    case "$_key" in
      error)           error="$_val" ;;
      expired)         expired="$_val" ;;
      refresh)         has_refresh="$_val" ;;
      remote_control)  has_rc="$_val" ;;
      expires)         exp_date="${_val%% *}" ;;
      store)           store="$_val" ;;
      account_id)      account_id="$_val" ;;
      logged_in)       logged_in="$_val" ;;
      auth_method)     auth_method="$_val" ;;
      api_provider)    api_provider="$_val" ;;
      email)           email="$_val" ;;
    esac
  done <<< "$info"

  if [ -n "$error" ]; then
    echo "ERROR: $error"
    return
  fi

  # Genuine data asymmetry, not dispatch asymmetry — each arm reads a
  # different set of _token_info fields (claude: expired/has_refresh/has_rc/
  # exp_date; codex: store/account_id). Not migrated onto
  # _call_provider_variant because a shared dispatch signature would force a
  # heterogeneous arg list across providers. See commit 529b6bb for the full
  # Phase 2 rationale.
  case "$CURRENT_PROVIDER" in
    claude)
      if _claude_uses_oauth_token_file; then
        local status=""
        if [ "$logged_in" = "True" ]; then
          status="ok (oauth token; ${auth_method:-unknown}; ${api_provider:-unknown}"
          [ -n "$email" ] && status="$status; $email"
          status="$status) [no-rc]"
        else
          status="INVALID OAUTH TOKEN (run '$(_hats_cmd_prefix) add $name' to mint a new token)"
        fi
        echo "$status$health_suffix$usage_suffix"
        return
      fi
      local status=""
      if [ "$expired" = "True" ]; then
        if [ "$has_refresh" = "True" ]; then
          status="ok (access expired, will auto-refresh)"
        else
          status="EXPIRED (needs /login)"
        fi
      else
        status="ok (expires $exp_date)"
      fi

      [ "$has_rc" = "True" ] && status="$status [rc]" || status="$status [no-rc]"
      echo "$status$health_suffix$usage_suffix"
      ;;
    codex)
      local status=""
      if [ "$expired" = "True" ]; then
        if [ "$has_refresh" = "True" ]; then
          status="ok (id_token expired, will auto-refresh)"
        else
          status="EXPIRED (needs re-login)"
        fi
      else
        if [ "$store" = "file" ]; then
          status="ok (auth.json present; store=file; account $account_id)"
        else
          status="ok (auth.json present; store=$store, expected file; account $account_id)"
        fi
      fi
      echo "$status$health_suffix$usage_suffix"
      ;;
    kimi-cli)
      # kimi-cli HARNESS = native kimi-code agent, OAuth (MSH-1432).
      local status=""
      if [ "$expired" = "True" ]; then
        if [ "$has_refresh" = "True" ]; then
          status="ok (access expired, will auto-refresh)"
        else
          status="EXPIRED (run '$(_hats_cmd_prefix) add $name')"
        fi
      else
        status="ok (oauth; expires $exp_date)"
      fi
      echo "$status$health_suffix$usage_suffix"
      ;;
    antigravity)
      # agy (Gemini): OAuth token maintained by the agy CLI itself; hats reads
      # it read-only for quota (it does not refresh on hats' behalf). Without an
      # arm here the case falls through and the row prints no status (+ no usage
      # suffix), so this MUST exist.
      local status="ok (oauth; agy-managed)"
      [ -n "$exp_date" ] && status="ok (oauth; agy-managed; expires $exp_date)"
      echo "$status$health_suffix$usage_suffix"
      ;;
    kimi|opencode)
      echo "configured ($RUNTIME_ENV_VAR=$(_account_dir "$name"))$health_suffix$usage_suffix"
      ;;
  esac
}

_normalize_codex_auth_mode() {
  local mode="${1:-}"
  case "$mode" in
    chatgpt|browser|oauth) echo "chatgpt" ;;
    api-key|apikey|key) echo "api-key" ;;
    device|device-auth) echo "device-auth" ;;
    "") echo "" ;;
    *) return 1 ;;
  esac
}

_choose_codex_auth_mode() {
  local requested="${1:-}" interactive="${2:-0}"
  local normalized=""

  if [ -n "$requested" ]; then
    normalized=$(_normalize_codex_auth_mode "$requested") || die "Unsupported Codex auth mode '$requested'. Use chatgpt, api-key, or device-auth."
    echo "$normalized"
    return 0
  fi

  if [ "$interactive" != 1 ]; then
    if [ -n "${OPENAI_API_KEY:-}" ]; then
      echo "api-key"
      return 0
    fi
    die "Non-interactive Codex account creation requires --api-key with OPENAI_API_KEY set, or --device-auth."
  fi

  echo "Choose Codex authentication for this account:" >&2
  echo "  1) ChatGPT login (opens browser on this machine)" >&2
  echo "  2) API key (reads OPENAI_API_KEY; suitable for headless/CI)" >&2
  echo "  3) Device auth (headless-friendly ChatGPT/device flow)" >&2

  while true; do
    printf "Selection [1]: " >&2
    IFS= read -r choice
    case "${choice:-1}" in
      1) echo "chatgpt"; return 0 ;;
      2)
        [ -n "${OPENAI_API_KEY:-}" ] || die "OPENAI_API_KEY is required for --api-key."
        echo "api-key"
        return 0
        ;;
      3) echo "device-auth"; return 0 ;;
      *) echo "Invalid selection. Enter 1, 2, or 3." >&2 ;;
    esac
  done
}

_run_provider_login_claude() {
  local acct_dir="$1"
  local acct_name="${3:-$(basename "$acct_dir")}"
  if _claude_uses_oauth_token_file; then
    local token="${CLAUDE_CODE_OAUTH_TOKEN:-}"
    if [ -z "$token" ]; then
      echo "Launching 'claude setup-token' for macOS account '$acct_name'..."
      echo "Copy the printed token, then paste it below."
      echo ""
      claude setup-token || true
      echo ""
      printf "Paste CLAUDE_CODE_OAUTH_TOKEN for '%s' (leave blank to cancel): " "$acct_name" > /dev/tty
      IFS= read -r token < /dev/tty || true
    fi

    [ -n "$token" ] || return 0

    local auth_status
    if ! auth_status=$(CLAUDE_CODE_OAUTH_TOKEN="$token" CLAUDE_CONFIG_DIR="$acct_dir" claude auth status 2>/dev/null); then
      echo "Claude rejected the pasted token for '$acct_name'." >&2
      return 0
    fi

    if ! printf '%s' "$auth_status" | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("loggedIn") else 1)' 2>/dev/null; then
      echo "Claude auth status did not accept the pasted token for '$acct_name'." >&2
      return 0
    fi

    printf '%s\n' "$token" > "$acct_dir/$PRIMARY_AUTH_FILE"
    chmod 600 "$acct_dir/$PRIMARY_AUTH_FILE" 2>/dev/null || true
    _seed_claude_oauth_account_from_status "$acct_dir"
    return 0
  fi

  # auth_mode unused for claude — single-flow /login.
  CLAUDE_CONFIG_DIR="$acct_dir" claude || true
}

_run_provider_login_codex() {
  local acct_dir="$1"
  local auth_mode="${2:-}"
  case "$auth_mode" in
    api-key)
      [ -n "${OPENAI_API_KEY:-}" ] || die "OPENAI_API_KEY is required for Codex API key login."
      printf '%s\n' "$OPENAI_API_KEY" | CODEX_HOME="$acct_dir" codex -c 'cli_auth_credentials_store="file"' login --with-api-key || true
      ;;
    device-auth)
      CODEX_HOME="$acct_dir" codex -c 'cli_auth_credentials_store="file"' login --device-auth || true
      ;;
    chatgpt|"")
      CODEX_HOME="$acct_dir" codex -c 'cli_auth_credentials_store="file"' login || true
      ;;
    *)
      die "Unsupported Codex auth mode '$auth_mode'."
      ;;
  esac
}

_run_provider_login_kimi() {
  _ensure_kimi_account_dir_claude
}

_run_provider_login_kimi-cli() {
  # kimi-cli HARNESS = native kimi-code agent (MSH-1432): OAuth device-code
  # (was API-key/Infisical). `hats kimi-cli add <name>` lands here via cmd_add:
  # provision the isolated account dir at $HATS_DIR/kimi-cli/<name>/, then run
  # the device-code login pointed at that dir (KIMI_CODE_HOME) so the OAuth
  # credentials land in <acct_dir>/credentials/kimi-code.json. Caller already
  # created $acct_dir; we layer config.toml + symlinks + registry row, then auth.
  local acct_dir="$1"
  local acct_name="${3:-$(basename "$acct_dir")}"
  _ensure_kimi_cli_account_dir "$acct_name"
  # Device-code login needs a TTY (prints a URL + code). Skip in
  # non-interactive/CI contexts (and when HATS_KIMI_CODE_SKIP_LOGIN=1, used by
  # smoke); the operator can authenticate later with `hats kimi-cli add $name`.
  # HATS_KIMI_CODE_FORCE_LOGIN=1 forces the attempt without a TTY (test hook).
  if { [ -t 0 ] || [ "${HATS_KIMI_CODE_FORCE_LOGIN:-0}" = "1" ]; } \
     && [ "${HATS_KIMI_CODE_SKIP_LOGIN:-0}" != "1" ]; then
    KIMI_CODE_HOME="$acct_dir" kimi login \
      || echo "kimi-code device-code login did not complete; re-run: $(_hats_cmd_prefix) add $acct_name" >&2
  else
    echo "Account dir provisioned. Run '$(_hats_cmd_prefix) add $acct_name' on a TTY to authenticate (OAuth device-code)."
  fi
}

_run_provider_login_opencode() {
  local acct_dir="$1"
  local acct_name="${3:-$(basename "$acct_dir")}"
  if [ "${HATS_OPENCODE_KIMI:-0}" = "1" ] \
     || [ "$acct_name" = "qinglong" ] \
     || [ "$acct_name" = "opencode-yutu" ] \
     || [ "$acct_name" = "yutu-opencode" ]; then
    _ensure_opencode_kimi_account_dir "$acct_name"
    echo "OpenCode Kimi account '$acct_name' configured with Infisical-backed KIMI_API_KEY."
    return 0
  fi
  if [ "${HATS_OPENCODE_LOGIN:-0}" = "1" ]; then
    OPENCODE_CONFIG_DIR="$acct_dir" opencode auth login || true
  else
    echo "OpenCode account directory created. Run 'hats opencode swap $(basename "$acct_dir")' to configure provider auth interactively."
  fi
}

_run_provider_login() {
  _call_provider_variant run_provider_login "$@"
}

# Idempotently ensure the relay-mesh MCP server is registered in a claude-code
# account's .claude.json (user-scope mcpServers) so a `hats swap <cred>` spawn
# comes up on-mesh. claude-code loads MCP servers from $CLAUDE_CONFIG_DIR/
# .claude.json mcpServers; if the relay-mesh entry is missing, the /mcp command
# reports "No MCP servers configured" and the agent has no register/fetch tools.
# This guard makes swap robust to config-dir drift across creds (MSH-1494) — a
# cred missing the entry can no longer silently produce an off-mesh agent.
# Non-fatal: a failure here must never block the swap launch. No-op when
# HATS_RELAY_MESH_MCP_URL is empty (opt-out).
_ensure_relay_mesh_mcp_claude() {
  local acct_dir="$1"
  [ -n "${HATS_RELAY_MESH_MCP_URL:-}" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "$acct_dir/.claude.json" "$HATS_RELAY_MESH_MCP_URL" <<'PYEOF' 2>/dev/null || true
import json, os, sys, tempfile
path, url = sys.argv[1], sys.argv[2]
try:
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict):
        sys.exit(0)  # malformed (e.g. a list) — leave it alone, don't clobber
except FileNotFoundError:
    data = {}
except (ValueError, OSError):
    # Unparseable/unreadable — don't risk clobbering operator state.
    sys.exit(0)
servers = data.get("mcpServers")
if not isinstance(servers, dict):
    servers = {}
desired = {"type": "http", "url": url}
if servers.get("relay-mesh") == desired:
    sys.exit(0)  # already correct — no write (avoids needless churn)
servers["relay-mesh"] = desired
data["mcpServers"] = servers
# Atomic write to avoid corrupting .claude.json if interrupted.
d = os.path.dirname(path) or "."
os.makedirs(d, exist_ok=True)
fd, tmp = tempfile.mkstemp(dir=d, prefix=".claude.json.", suffix=".tmp")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    os.replace(tmp, path)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    sys.exit(0)
PYEOF
}

# --- MSH-1661: centralized inherited-credential env scrubbing ----------------
# Single source of truth for the env vars stripped before launching each
# provider, so an ambient value (a key exported in the operator's shell or
# leaked from a prior hats invocation) cannot override the account named in
# `hats swap`. Add a var HERE, not per call-site.
#
#   _hats_scrub_vars <provider>      -> "VAR1 VAR2 ..."    (for bash `unset`)
#   _hats_scrub_env_flags <provider> -> "-u VAR1 -u VAR2 " (for `env -u`)
#
# Run paths that exec a REAL binary use the env-flags form. Emitted shell
# functions use the `unset` form because a test-stubbed $RUNTIME_COMMAND is a
# shell function invisible to env(1)'s execvp lookup (tenacity-local-masked-
# regression lesson; see tests/smoke.sh kimi isolation).
_hats_scrub_vars() {
  case "$1" in
    claude|kimi)
      # kimi = claude-api-key backed; both also drop CLAUDE_CODE_OAUTH_TOKEN so
      # an inherited OAuth token can't override the intended account/key.
      echo "ANTHROPIC_BASE_URL ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CODE_USE_FOUNDRY ANTHROPIC_FOUNDRY_RESOURCE ANTHROPIC_FOUNDRY_BASE_URL ANTHROPIC_FOUNDRY_API_KEY ANTHROPIC_FOUNDRY_AUTH_TOKEN" ;;
    codex)
      echo "OPENAI_API_KEY CODEX_API_KEY" ;;
    opencode)
      echo "OPENAI_API_KEY OPENAI_BASE_URL" ;;
    kimi-cli)
      # kimi-code prefers OPENAI_API_KEY over its OAuth creds (#1165 footgun).
      echo "OPENAI_API_KEY OPENAI_BASE_URL" ;;
  esac
}
_hats_scrub_env_flags() {
  local _v
  for _v in $(_hats_scrub_vars "$1"); do printf -- '-u %s ' "$_v"; done
}

_is_foundry_account() {
  case "$CURRENT_PROVIDER" in
    claude|codex|kimi-cli) [ -e "$1/.hats-foundry" ] || [ -L "$1/.hats-foundry" ] ;;
    *) return 1 ;;
  esac
}

_foundry_valid_target() {
  [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]{0,62}$ && "$1" != *- ]] &&
    [[ "$2" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]]
}

_foundry_config() {
  local resource model
  [ -f "$1/.hats-foundry" ] && [ ! -L "$1/.hats-foundry" ] &&
    read -r resource model < "$1/.hats-foundry" && _foundry_valid_target "$resource" "$model" || return 1
  printf '%s %s\n' "$resource" "$model"
}

_foundry_token() {
  local azure_dir="$1" audience="https://ai.azure.com"
  # Match the scope used by Claude Code's native Foundry client.
  [ "$CURRENT_PROVIDER" != claude ] || audience="https://cognitiveservices.azure.com"
  local token
  token=$(AZURE_CONFIG_DIR="$azure_dir" az account get-access-token --resource "$audience" \
    --query accessToken --output tsv --only-show-errors) || return 1
  [ -n "$token" ] || return 1
  printf '%s\n' "$token"
}

_foundry_auth_check() {
  _foundry_config "$1" >/dev/null && [ -d "$1/.azure" ] && [ ! -L "$1/.azure" ] &&
    _foundry_token "$1/.azure" >/dev/null 2>&1
}

_foundry_layout_problem() {
  local acct_dir="$1" name="$2"
  if ! _foundry_config "$acct_dir" >/dev/null; then
    echo "invalid Foundry account configuration"
  elif [ "$CURRENT_PROVIDER" = "kimi-cli" ] && [ ! -s "$acct_dir/config.toml" ]; then
    echo "Kimi Code Foundry config.toml missing"
  elif [ ! -d "$acct_dir/.azure" ] || [ -L "$acct_dir/.azure" ]; then
    echo "account needs Azure sign-in (run '$(_hats_cmd_prefix) add $name')"
  elif ! command -v az >/dev/null 2>&1; then
    echo "Azure CLI (az) is required for Foundry sign-in"
  elif [ "$(_portable_stat_mode "$acct_dir/.azure")" != 700 ]; then
    echo "private Azure CLI directory must have mode 700"
  fi
}

_run_foundry_command() {
  set +x
  local acct_dir="$1" runtime_dir="$2" command="$3"; shift 3
  local config resource model
  config=$(_foundry_config "$acct_dir") || die "Invalid Foundry configuration for '$(basename "$acct_dir")'."
  read -r resource model <<< "$config"
  [[ -d "$acct_dir/.azure" && ! -L "$acct_dir/.azure" ]] || die "Azure sign-in required. Run: $(_hats_cmd_prefix) add $(basename "$acct_dir")"
  command -v az >/dev/null 2>&1 || die "Azure CLI (az) is required for Foundry sign-in."
  export AZURE_CONFIG_DIR="$acct_dir/.azure"
  # shellcheck disable=SC2046
  unset $(_hats_scrub_vars "$CURRENT_PROVIDER")
  local access_token=""
  if [ "$CURRENT_PROVIDER" != "codex" ]; then
    access_token=$(_foundry_token "$AZURE_CONFIG_DIR") || die "Azure sign-in required. Run: $(_hats_cmd_prefix) add $(basename "$acct_dir")"
  fi
  case "$CURRENT_PROVIDER" in
    claude)
      unset CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX
      export CLAUDE_CONFIG_DIR="$runtime_dir" CLAUDE_CODE_USE_FOUNDRY=1
      export ANTHROPIC_FOUNDRY_AUTH_TOKEN="$access_token" ANTHROPIC_FOUNDRY_RESOURCE="$resource"
      export ANTHROPIC_MODEL="$model" ANTHROPIC_DEFAULT_SONNET_MODEL="$model"
      export ANTHROPIC_DEFAULT_HAIKU_MODEL="$model" ANTHROPIC_DEFAULT_OPUS_MODEL="$model"
      exec "$command" "$@"
      ;;
    codex)
      unset OPENAI_BASE_URL
      export CODEX_HOME="$runtime_dir"
      exec "$command" -c 'cli_auth_credentials_store="file"' \
        -c 'model_provider="hats_foundry"' -c "model=\"$model\"" \
        -c 'model_providers.hats_foundry.name="Microsoft Foundry"' \
        -c "model_providers.hats_foundry.base_url=\"https://$resource.services.ai.azure.com/openai/v1\"" \
        -c 'model_providers.hats_foundry.wire_api="responses"' \
        -c 'model_providers.hats_foundry.auth.command="az"' \
        -c 'model_providers.hats_foundry.auth.args=["account","get-access-token","--resource","https://ai.azure.com","--query","accessToken","--output","tsv","--only-show-errors"]' \
        -c 'model_providers.hats_foundry.auth.timeout_ms=30000' \
        -c 'model_providers.hats_foundry.auth.refresh_interval_ms=300000' "$@"
      ;;
    kimi-cli)
      export KIMI_CODE_HOME="$runtime_dir" HATS_FOUNDRY_ACCESS_TOKEN="$access_token"
      exec "$command" "$@"
      ;;
  esac
}

_run_provider_command_claude() {
  local acct_dir="$1"; shift
  local _skip_args=()
  if _should_skip_permissions; then
    _skip_args=(--dangerously-skip-permissions)
  fi
  # Ensure swap-spawned sessions come up on-mesh regardless of per-cred config
  # drift (MSH-1494). Idempotent + non-fatal.
  _ensure_relay_mesh_mcp_claude "$acct_dir"
  if _is_foundry_account "$acct_dir"; then
    ( _run_foundry_command "$acct_dir" "$acct_dir" claude ${_skip_args[@]+"${_skip_args[@]}"} "$@" )
    return
  fi
  if _claude_uses_oauth_token_file; then
    (
      set +x
      local token_file="$acct_dir/$PRIMARY_AUTH_FILE"
      [ -f "$token_file" ] || die "Account '$(basename "$acct_dir")' has no token file. $(_provider_add_failure_hint "$(basename "$acct_dir")")"
      local token
      token=$(cat "$token_file" 2>/dev/null || true)
      [ -n "$token" ] || die "Account '$(basename "$acct_dir")' has an empty token file. Re-run: $(_provider_add_failure_hint "$(basename "$acct_dir")")"
      # shellcheck disable=SC2046
      unset $(_hats_scrub_vars claude)
      CLAUDE_CODE_OAUTH_TOKEN="$token" CLAUDE_CONFIG_DIR="$acct_dir" claude ${_skip_args[@]+"${_skip_args[@]}"} "$@"
    )
    return
  fi
  # MSH-1661: also scrubs CLAUDE_CODE_OAUTH_TOKEN — the .credentials.json branch
  # previously left an inherited OAuth token able to override the intended account.
  # shellcheck disable=SC2046
  env $(_hats_scrub_env_flags claude) \
    CLAUDE_CONFIG_DIR="$acct_dir" claude ${_skip_args[@]+"${_skip_args[@]}"} "$@"
}

# `hats claude ensure-mcp [name]` — single-source callable that wires the
# relay-mesh MCP server into a claude cred's .claude.json (user-scope) so a
# spawned/swapped session comes up on-mesh (MSH-1494). The emitted claude
# shell-fns + provision/lifecycle launchers call this BEFORE exec; `hats swap`
# already calls the same ensure inline. Idempotent, no claude launch.
cmd_ensure_mcp() {
  [ "$CURRENT_PROVIDER" = "claude" ] || die "ensure-mcp is only supported for hats claude"
  local name="${1:-}"
  [ -n "$name" ] || name="$(_default_account)"
  [ -n "$name" ] || die "Usage: $(_hats_cmd_prefix) ensure-mcp <name>"
  _account_exists "$name" || die "Account '$name' not found."
  local acct_dir
  acct_dir=$(_account_dir "$name")
  _ensure_relay_mesh_mcp_claude "$acct_dir"
  if [ "${HATS_JSON:-0}" = "1" ]; then
    printf '{"account":"%s","provider":"claude","ensured":true}\n' "$name"
  fi
  return 0
}

# Per-pane spawn dir for codex isolation. Different tmux panes sharing the
# same codex credential were colliding on state_5.sqlite-derived session_id,
# causing broker register_agent last-write-wins overwrites (D-12 / 2026-05-14
# task #30 axis-1). Each pane gets its own CODEX_HOME spawn dir with the
# SHARED files (auth.json, config.toml, plugins/, prompts/, rules/, skills/,
# memories/, installation_id, version.json, .personality_migration) symlinked
# in from the account dir; the VOLATILE files (state_*.sqlite, sessions/,
# logs/, history.jsonl, cache/, tmp/, shell_snapshots/, models_cache.json)
# get created fresh per pane on first codex run.
#
# Known wrinkle: if codex atomic-renames auth.json on token refresh, the
# spawn_dir/auth.json symlink gets replaced with a real file, and the
# refreshed token doesn't propagate to sibling spawn dirs. `hats codex
# doctor` detects this drift and recommends a re-login to re-sync.
#
# Idempotent. Usage: spawn_dir=$(_codex_spawn_dir "$acct_dir")
_codex_spawn_dir() {
  local acct_dir="$1"
  local key="${TMUX_PANE#%}"
  key="${key:-default}"
  # Sanitize: only alnum, dash, underscore (TMUX_PANE is %\d+ normally, but
  # guard against env contamination).
  key=$(printf '%s' "$key" | tr -c '[:alnum:]_-' '_')
  local spawn_dir="$acct_dir/.spawns/$key"
  mkdir -p "$spawn_dir" || return 1
  # Symlink-farm SHARED files. ln -sfn updates the link idempotently.
  local f
  for f in auth.json config.toml installation_id version.json \
           .personality_migration plugins prompts rules skills memories; do
    if [ -e "$acct_dir/$f" ] || [ -L "$acct_dir/$f" ]; then
      ln -sfn "$acct_dir/$f" "$spawn_dir/$f" 2>/dev/null || true
    fi
  done
  printf '%s\n' "$spawn_dir"
}

_run_provider_command_codex() {
  local acct_dir="$1"; shift
  local _skip_args=()
  if _should_skip_permissions; then
    _skip_args=(--yolo)
  fi
  # Default-on per-pane isolation when running inside tmux; opt-out via
  # HATS_CODEX_ISOLATE_SESSION=0 for back-compat or debug. Outside tmux
  # (TMUX_PANE unset — operator CLI use, smoke tests) fall back to the
  # shared account dir; no collision risk there.
  local codex_home="$acct_dir"
  if [ -n "${TMUX_PANE:-}" ] && [ "${HATS_CODEX_ISOLATE_SESSION:-1}" != "0" ]; then
    local _sd
    if _sd=$(_codex_spawn_dir "$acct_dir") && [ -n "$_sd" ]; then
      codex_home="$_sd"
    fi
  fi
  if _is_foundry_account "$acct_dir"; then
    ( _run_foundry_command "$acct_dir" "$codex_home" codex ${_skip_args[@]+"${_skip_args[@]}"} "$@" )
    return
  fi
  # codex-kimi auto-bootstrap (MSH-647): when swapping into the kimi
  # account, ensure the LiteLLM proxy is running before invoking codex.
  # The proxy bridges codex /responses → Kimi /chat/completions; without
  # it, codex hits 404s. Auto-start makes `hats swap kimi` "just work"
  # without operator-side lifecycle juggling. OPENAI_API_KEY is set to a
  # placeholder because codex requires the env var but the proxy doesn't
  # validate (binds 127.0.0.1 only). Opt-out: HATS_KIMI_CODEX_NO_AUTOSTART=1.
  local _acct_name
  _acct_name=$(basename "$acct_dir")
  if { [ "$_acct_name" = "$HATS_KIMI_CODEX_ACCOUNT_NAME" ] || [ "$_acct_name" = "$HATS_KIMI_ACCOUNT_NAME" ]; } \
       && [ "${HATS_KIMI_CODEX_NO_AUTOSTART:-0}" != "1" ]; then
    if ! _kimi_codex_proxy_alive; then
      echo "hats: starting bundled LiteLLM proxy for codex-kimi (one-time per host boot)..." >&2
      _kimi_codex_proxy_start >&2 || { echo "hats: codex-kimi proxy failed to start — run 'hats codex kimi doctor' for diagnostics" >&2; return 1; }
    fi
    env -u OPENAI_API_KEY -u CODEX_API_KEY \
      OPENAI_API_KEY="hats-kimi-proxy-localhost" \
      CODEX_HOME="$codex_home" codex -c 'cli_auth_credentials_store="file"' ${_skip_args[@]+"${_skip_args[@]}"} "$@"
    return
  fi
  env -u OPENAI_API_KEY -u CODEX_API_KEY \
    CODEX_HOME="$codex_home" codex -c 'cli_auth_credentials_store="file"' ${_skip_args[@]+"${_skip_args[@]}"} "$@"
}

_run_provider_command_kimi() (
  set +x
  local acct_dir="$1"; shift
  local skip_args=()
  if _should_skip_permissions; then skip_args=(--dangerously-skip-permissions); fi
  local _kimi_key
  _kimi_key=$(_kimi_fetch_api_key) || return 1
  [ -n "$_kimi_key" ] || { echo "kimi: fetched an empty API key" >&2; return 1; }
  _seed_kimi_claude_config_from_donor "$acct_dir" "$_kimi_key" >/dev/null 2>&1 || true
  (
    # MSH-1661: scrub inherited ANTHROPIC_*/OAuth before inline-setting the kimi
    # key, so an ambient ANTHROPIC_AUTH_TOKEN can't route this to Anthropic.
    # Mirrors the kimi shell-init emitter (defense-in-depth).
    # shellcheck disable=SC2046
    unset $(_hats_scrub_vars kimi)
    ANTHROPIC_BASE_URL="$HATS_KIMI_BASE_URL" \
    ANTHROPIC_API_KEY="$_kimi_key" \
    CLAUDE_CONFIG_DIR="$acct_dir" \
      claude ${skip_args[@]+"${skip_args[@]}"} "$@"
  )
  local _rc=$?
  unset _kimi_key
  return "$_rc"
)

_run_provider_command_opencode() {
  local acct_dir="$1"; shift
  if [ -f "$acct_dir/.hats-provider-opencode-kimi" ]; then
    # Correct any stale/dead relay-mesh url in this account's hats-managed
    # opencode.json before launch — older accounts baked in the now-drained
    # loopback broker — so swap-spawned sessions come up on-mesh (MSH-1645,
    # mirrors the claude MSH-1494 ensure-on-run path). Idempotent + non-fatal.
    _ensure_relay_mesh_mcp_opencode "$acct_dir"
    local _kimi_key
    _kimi_key=$(_kimi_fetch_api_key) || return 1
    [ -n "$_kimi_key" ] || { echo "opencode-kimi: fetched an empty API key" >&2; return 1; }
    local _key_dir="$acct_dir/.tmp"
    local _key_file="$_key_dir/kimi-api-key"
    mkdir -p "$_key_dir" || return 1
    chmod 0700 "$_key_dir" 2>/dev/null || true
    (
      umask 077
      printf '%s' "$_kimi_key" > "$_key_file"
      trap 'rm -f "$_key_file"' EXIT INT TERM
      unset _kimi_key
      env -u OPENAI_API_KEY -u CODEX_API_KEY \
        OPENCODE_CONFIG_DIR="$acct_dir" opencode "$@"
    )
    local _rc=$?
    rm -f "$_key_file"
    unset _kimi_key
    return "$_rc"
  fi
  # MSH-1661: scrub inherited OPENAI_* so an ambient key can't override the
  # account's file-backed auth (symmetric with the opencode-kimi path above).
  # shellcheck disable=SC2046
  env $(_hats_scrub_env_flags opencode) OPENCODE_CONFIG_DIR="$acct_dir" opencode "$@"
}

_kimi_cli_default_permission_flag() {
  # Kimi 2.x distinguishes --yolo (Ask When Needed) from --auto (Never Ask).
  # MSH-3492 authorizes this default change for exact Yutu only. Compare the
  # selected directory with the provider's canonical account mapping.
  if [ "$1" != "$(_account_dir yutu)" ]; then
    printf '%s\n' --yolo
    return
  fi
  python3 - "$1/config.toml" <<'PY'
import sys
try:
    import tomllib
    with open(sys.argv[1], "rb") as stream:
        mode = tomllib.load(stream).get("default_permission_mode")
except (ImportError, OSError, ValueError):
    mode = None
print("--auto" if mode == "auto" else "--yolo")
PY
}

_run_provider_command_kimi-cli() {
  # `hats swap <kimi-cli account>` and `hats kimi-cli swap <name>` land here.
  # MSH-1432: migrated to the new kimi-code binary (`kimi`, single binary,
  # OAuth). We point KIMI_CODE_HOME at the isolated account dir so the binary
  # reads THAT account's config.toml + OAuth credentials
  # (credentials/kimi-code.json) and manages token refresh itself. This is the
  # real per-account isolation the legacy api-key path could not give us — no
  # per-invocation Infisical fetch, no KIMI_API_KEY / OPENAI_API_KEY env-mangling.
  local acct_dir="$1"; shift
  local runner=(kimi)
  if _is_foundry_account "$acct_dir"; then
    runner=(_run_foundry_command "$acct_dir" "$acct_dir" kimi)
  fi
  local _skip_args=()
  if _should_skip_permissions; then
    _skip_args=("$(_kimi_cli_default_permission_flag "$acct_dir")")
  fi
  local _continue_permission_args=(${_skip_args[@]+"${_skip_args[@]}"})
  # Explicit native flags win over the injected default. These modes cannot
  # be combined in Kimi 2.x. HATS_NO_SKIP_PERMISSIONS still disables injection;
  # Kimi then uses its own config/session policy, as with any native launch.
  local _permission_arg
  for _permission_arg in "$@"; do
    case "$_permission_arg" in
      -y|--yolo|--yes|--auto-approve|--auto)
        _skip_args=(); _continue_permission_args=("$_permission_arg"); break ;;
      --) break ;;
    esac
  done
  # Bare `hats swap <acct>` opens kimi-code's interactive REPL at a TTY.
  # kimi-code's `-p/--prompt` runs one prompt non-interactively and prints the
  # response, then exits (with `--output-format text|stream-json`). To match
  # the operator's boot-prompt-then-stay-interactive model (as with
  # claude/codex), detect a prompt flag and chain into `kimi -C` (continue the
  # previous session in cwd) after a clean one-shot. Same session, now
  # interactive. `--print`/`--afk`/`--output-format` keep the one-shot exit.
  local _has_prompt=0
  local a
  for a in "$@"; do
    case "$a" in
      -p|--prompt|--prompt=*) _has_prompt=1 ;;
      --print|--afk|--output-format) _has_prompt=0; break ;;
    esac
  done
  (
    # MSH-1661: defuse the kimi OPENAI_* precedence footgun (#1165) — symmetric
    # with the Cursus headless launcher, which already scrubs it.
    # shellcheck disable=SC2046
    unset $(_hats_scrub_vars kimi-cli)
    KIMI_CODE_HOME="$acct_dir" \
      "${runner[@]}" ${_skip_args[@]+"${_skip_args[@]}"} "$@"
  )
  local _rc=$?
  if [ "$_rc" -eq 0 ] && [ "$_has_prompt" -eq 1 ]; then
    (
      # shellcheck disable=SC2046
      unset $(_hats_scrub_vars kimi-cli)
      KIMI_CODE_HOME="$acct_dir" \
        "${runner[@]}" ${_continue_permission_args[@]+"${_continue_permission_args[@]}"} -C
    )
    _rc=$?
  fi
  return "$_rc"
}
_run_provider_command() {
  _call_provider_variant run_provider_command "$@"
}

_sync_new_account_defaults() {
  local name="$1"
  if [ "$(_accounts | wc -l)" -eq 1 ]; then
    _set_default "$name"
    echo "Set as default account."
  fi
}

_init_provider_home() {
  mkdir -p "$BASE_DIR"
  if [ -e "$RUNTIME_DIR" ] || [ -L "$RUNTIME_DIR" ]; then
    echo "Existing $PROVIDER_TITLE home preserved at $RUNTIME_DIR."
  fi
}

_init_provider_claude() {
  _init_provider_home
}

_init_provider_codex() {
  _init_provider_home
  _ensure_codex_base_config
}

_init_provider_kimi() {
  [ -d "$HATS_DIR/claude/base" ] || mkdir -p "$HATS_DIR/claude/base"
  _ensure_kimi_account_dir_claude
  _config_set "version" "$VERSION"
  _config_set "default_provider" "kimi"
  _config_set "$DEFAULT_KEY" "$HATS_KIMI_ACCOUNT_NAME"
  echo "  Kimi account ready: $(_account_dir "$HATS_KIMI_ACCOUNT_NAME")"
  echo "  Shell function: eval \"\$(hats kimi shell-init)\""
}

_init_provider_opencode() {
  _init_provider_home
}

# ── Commands ─────────────────────────────────────────────────────

cmd_init() {
  if [ "$CURRENT_PROVIDER" = "kimi" ]; then
    if [ "${HATS_JSON:-0}" = "1" ]; then
      _ensure_shared_dir
      _init_provider_kimi >/dev/null
      python3 - "$CURRENT_PROVIDER" "$PROVIDER_TITLE" "$(_account_dir "$HATS_KIMI_ACCOUNT_NAME")" "$(_default_account)" <<'PYEOF'
import json, sys
print(json.dumps({
    "provider": sys.argv[1],
    "title": sys.argv[2],
    "initialized": True,
    "account_dir": sys.argv[3],
    "default": sys.argv[4],
}, sort_keys=True))
PYEOF
      return
    fi
    echo "Initializing hats v$VERSION for $PROVIDER_TITLE..."
    echo ""
    _ensure_shared_dir
    _init_provider_kimi
    echo ""
    echo "Done. Structure: $(_account_dir "$HATS_KIMI_ACCOUNT_NAME")"
    echo "Run 'hats kimi doctor' to verify Kimi."
    return
  fi

  if [ "$CURRENT_PROVIDER" = "kimi-cli" ]; then
    _ensure_shared_dir
    # Migration (MSH-1102 followup): rename legacy default account
    # ~/.hats/kimi-cli/kimi/ → ~/.hats/kimi-cli/$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME/.
    # Idempotent: only runs when the legacy `kimi` dir exists AND the new
    # default dir does not. Preserves config.toml + .hats-provider-* markers.
    local _kc_legacy="$PROVIDER_DIR/$HATS_KIMI_ACCOUNT_NAME"
    local _kc_new="$PROVIDER_DIR/$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME"
    if [ "$HATS_KIMI_ACCOUNT_NAME" != "$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME" ] \
       && [ -d "$_kc_legacy" ] && [ ! -d "$_kc_new" ]; then
      mv "$_kc_legacy" "$_kc_new"
      _audit_log "kimi-cli-migrate" "account" "$HATS_KIMI_ACCOUNT_NAME -> $HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME"
      echo "Migrated legacy kimi-cli account: $_kc_legacy → $_kc_new" >&2
    fi
    _ensure_kimi_cli_account_dir "$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME"
    _set_default "$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME"
    if [ "${HATS_JSON:-0}" = "1" ]; then
      python3 - "$CURRENT_PROVIDER" "$PROVIDER_TITLE" "$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME" "$(_account_dir "$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME")" "$(_default_account)" <<'PYEOF'
import json, sys
print(json.dumps({
    "provider": sys.argv[1],
    "title": sys.argv[2],
    "account": sys.argv[3],
    "initialized": True,
    "account_dir": sys.argv[4],
    "default": sys.argv[5],
}, sort_keys=True))
PYEOF
      return
    fi
    echo "Initializing hats v$VERSION for $PROVIDER_TITLE..."
    echo ""
    echo "Done. Default account '$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME' provisioned at $(_account_dir "$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME")"
    echo ""
    echo "Shell function is emitted by 'hats kimi-cli shell-init' — run:"
    echo "    eval \"\$(hats kimi-cli shell-init)\""
    echo ""
    echo "Then call \`kimi-cli <prompt>\` from any shell — it runs the kimi"
    echo "binary with KIMI_CODE_HOME pointed at this account's isolated dir"
    echo "(OAuth; credentials/kimi-code.json, refreshed by the binary)."
    echo ""
    echo "Authenticate: hats kimi-cli add $HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME   (OAuth device-code, on a TTY)"
    echo "Verify with:  hats kimi-cli doctor"
    return
  fi

  if [ -d "$PROVIDER_DIR" ] && [ -d "$BASE_DIR" ]; then
    _ensure_provider_defaults
    if [ "${HATS_JSON:-0}" = "1" ]; then
      # shellcheck disable=SC2046  # _accounts emits one-per-line; unquoted is intentional so each account becomes a positional arg to python3
      python3 - "$CURRENT_PROVIDER" "$PROVIDER_TITLE" "$PROVIDER_DIR" "$BASE_DIR" "$(_default_account)" $(_accounts) <<'PYEOF'
import json, sys
provider, title, provider_dir, base_dir, default = sys.argv[1:6]
accounts = sys.argv[6:]
print(json.dumps({
    "provider": provider,
    "title": title,
    "initialized": True,
    "provider_dir": provider_dir,
    "base_dir": base_dir,
    "default": default,
    "accounts": accounts,
}, sort_keys=True))
PYEOF
      return
    fi
    echo "hats is already initialized for $CURRENT_PROVIDER at $PROVIDER_DIR"
    echo ""
    echo "Accounts:"
    for name in $(_accounts); do
      echo "  $name -> $(_account_dir "$name")"
    done
    echo ""
    echo "Default: $(_default_account)"
    return
  fi

  echo "Initializing hats v$VERSION for $PROVIDER_TITLE..."
  echo ""
  _ensure_shared_dir

  mkdir -p "$PROVIDER_DIR"

  if [ "${HATS_JSON:-0}" = "1" ]; then
    _call_provider_variant init_provider >/dev/null
  else
    _call_provider_variant init_provider
  fi
  _ensure_provider_defaults

  _config_set "version" "$VERSION"

  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "$CURRENT_PROVIDER" "$PROVIDER_TITLE" "$PROVIDER_DIR" "$BASE_DIR" <<'PYEOF'
import json, sys
print(json.dumps({
    "provider": sys.argv[1],
    "title": sys.argv[2],
    "initialized": True,
    "provider_dir": sys.argv[3],
    "base_dir": sys.argv[4],
    "accounts": [],
}, sort_keys=True))
PYEOF
    return
  fi

  echo ""
  echo "Done. Structure: $PROVIDER_DIR"
  echo "Run '$(_hats_cmd_prefix) list' to see your accounts."
}

_parse_harness_provider_flags() {
  _PARSED_HARNESS=""
  _PARSED_PROVIDER=""
  _PARSED_REST=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --harness)
        shift || die "Missing --harness <harness>"
        [ $# -gt 0 ] || die "Missing --harness <harness>"
        _PARSED_HARNESS="$1"
        ;;
      --harness=*)
        _PARSED_HARNESS="${1#--harness=}"
        ;;
      --provider)
        shift || die "Missing --provider <provider>"
        [ $# -gt 0 ] || die "Missing --provider <provider>"
        _PARSED_PROVIDER="$1"
        ;;
      --provider=*)
        _PARSED_PROVIDER="${1#--provider=}"
        ;;
      *)
        _PARSED_REST+=("$1")
        ;;
    esac
    shift || true
  done
}

_configure_from_harness_provider() {
  local harness="$1" provider="$2"
  [ -n "$harness" ] || die "--harness required"
  [ -n "$provider" ] || provider=$(_harness_to_provider "$harness")
  local legacy_provider
  legacy_provider=$(_catalog_provider_to_legacy_provider "$harness" "$provider")
  _is_supported_provider "$legacy_provider" || die "Unsupported harness/provider pair: $harness / $provider"
  _configure_provider "$legacy_provider"
}

cmd_universal_init() {
  _parse_harness_provider_flags "$@"
  _configure_from_harness_provider "$_PARSED_HARNESS" "$_PARSED_PROVIDER"
  cmd_init ${_PARSED_REST[@]+"${_PARSED_REST[@]}"}
}

# Return 0 (true) when an EXISTING account's credential is genuinely
# unusable and cannot self-recover — i.e. it needs an interactive re-login.
# This is the signal that `hats <provider> add <name>` should re-authenticate
# in place instead of erroring "already exists" (the re-auth catch-22:
# `swap` on an expired cred points the operator at `add`, but `add` refused
# already-exists accounts, leaving no working reauth path). Returns 1 when the
# account is valid, merely refreshable (swap auto-refreshes), or has no
# credential file (handled by the normal add flow). Conservative by design:
# only CLEAR expired/invalid signals trigger reauth, so the genuine
# "already exists + still valid" guard is preserved.
_account_is_expired() {
  local name="$1"
  local cfile
  cfile=$(_credential_file "$name")
  [ -f "$cfile" ] || return 1   # no creds yet — not an expiry case

  local info expired="" has_refresh="" logged_in=""
  info=$(_token_info "$cfile" 2>/dev/null)
  local _key _val
  while IFS='=' read -r _key _val; do
    case "$_key" in
      expired)   expired="$_val" ;;
      refresh)   has_refresh="$_val" ;;
      logged_in) logged_in="$_val" ;;
    esac
  done <<< "$info"

  # claude oauth-token-file mode reports usability via logged_in (it always
  # prints expired=False); a non-logged-in token is the expired-equivalent.
  if [ "$CURRENT_PROVIDER" = "claude" ] && _claude_uses_oauth_token_file; then
    [ "$logged_in" = "True" ] && return 1
    return 0
  fi

  # Standard OAuth (claude settings / codex / kimi-cli): only a token that is
  # expired AND cannot auto-refresh is a true catch-22 — a refreshable token
  # is recovered transparently by `swap` and never reaches the `add` error.
  [ "$expired" = "True" ] && [ "$has_refresh" != "True" ] && return 0
  return 1
}

# Re-authenticate an EXISTING account in place: re-run the provider login flow
# against the account's existing dir + registry row (never wiping them) so an
# expired credential can be recovered. Mirrors the success branches of the
# fresh-add flow below, minus the already-exists guard and the rollback rm.
_reauth_existing_account() {
  local name="$1" auth_mode="${2:-}"
  local acct_dir
  acct_dir=$(_account_dir "$name")

  echo "Account '$name' exists but its $CURRENT_PROVIDER credential is EXPIRED — re-authenticating in place..."
  _setup_account_dir "$name"   # idempotent: repairs scaffolding, preserves creds dir

  echo "Starting $PROVIDER_TITLE for re-authentication..."
  _provider_login_hint "$auth_mode"
  echo ""
  _run_provider_login "$acct_dir" "$auth_mode" "$name"

  if [ -z "$PRIMARY_AUTH_FILE" ] || [ -f "$(_credential_file "$name")" ]; then
    _account_exists "$name" || _register_account "$name" "$CURRENT_PROVIDER"
    if [ -f "$(_credential_file "$name")" ]; then
      chmod 600 "$(_credential_file "$name")" 2>/dev/null || true
    fi
    echo ""
    echo "Account '$name' re-authenticated."
    _show_account_status "$name" "$(_default_account)"
    _audit_log "reauth" "account" "$name"
  elif [ "$CURRENT_PROVIDER" = "kimi-cli" ]; then
    # Device-code flow may complete on a TTY later (see fresh-add note); keep
    # the account intact and tell the operator how to finish.
    echo ""
    echo "Account '$name' re-auth started. Complete on a TTY: $(_hats_cmd_prefix) add $name"
    _show_account_status "$name" "$(_default_account)"
    _audit_log "reauth" "account" "$name"
  else
    die "Re-authentication for '$name' did not produce credentials. Account left intact; retry on a TTY."
  fi
}

_can_show_add_wizard() {
  [ "${HATS_JSON:-0}" != 1 ] && [ -t 0 ] && [ -t 1 ]
}

_guided_add_supported() {
  case "$1" in
    claude|codex|kimi-cli|opencode) return 0 ;;
    *) return 1 ;;
  esac
}

_check_add_name() (
  local name="$1"
  shopt -s nocasematch
  case "$CURRENT_PROVIDER" in
    claude)
      case "$name" in
        kimi|"$HATS_KIMI_LEGACY_ACCOUNT_NAME"|"$HATS_KIMI_ACCOUNT_NAME") die "Account name '$name' is reserved for the Kimi backend." ;;
      esac ;;
    codex)
      case "$name" in
        kimi|"$HATS_KIMI_CODEX_ACCOUNT_NAME"|"$HATS_KIMI_ACCOUNT_NAME") die "Account name '$name' is reserved for the Codex Kimi backend." ;;
      esac ;;
  esac
)

_add_wizard_ui() {
  python3 - "$@" "$HATS_KIMI_ACCOUNT_NAME" "$HATS_KIMI_LEGACY_ACCOUNT_NAME" "$HATS_KIMI_CODEX_ACCOUNT_NAME" <<'PYEOF'
import getpass
import json
import os
from pathlib import Path
import re
import shutil
import sys
import textwrap
from typing import NamedTuple

try:
    import curses
except ImportError:
    curses = None


class Choice(NamedTuple):
    value: str
    label: str
    description: str
    search_terms: str = ""
    unavailable: str = ""


class Field(NamedTuple):
    key: str
    label: str
    hint: str
    placeholder: str = ""
    options: tuple = ()
    secret: bool = False


class Back(Exception):
    pass


class Text:
    def __init__(self, value=""):
        self.value = value
        self.cursor = len(value)

    def edit(self, key):
        if key == curses.KEY_LEFT:
            self.cursor = max(0, self.cursor - 1)
        elif key == curses.KEY_RIGHT:
            self.cursor = min(len(self.value), self.cursor + 1)
        elif key in (curses.KEY_HOME, "\x01"):
            self.cursor = 0
        elif key in (curses.KEY_END, "\x05"):
            self.cursor = len(self.value)
        elif key in (curses.KEY_BACKSPACE, "\b", "\x7f") and self.cursor:
            self.value = self.value[:self.cursor - 1] + self.value[self.cursor:]
            self.cursor -= 1
        elif key == curses.KEY_DC:
            self.value = self.value[:self.cursor] + self.value[self.cursor + 1:]
        elif key in ("\x15", "\x17"):
            start = 0
            if key == "\x17":
                start = self.value[:self.cursor].rstrip().rfind(" ") + 1
            self.value = self.value[:start] + self.value[self.cursor:]
            self.cursor = start
        elif isinstance(key, str) and key.isprintable() and len(self.value) < 512:
            self.value = self.value[:self.cursor] + key + self.value[self.cursor:]
            self.cursor += 1


def search_choices(choices, query):
    words = query.casefold().split()
    compact_query = re.sub(r"[\s-]+", "", query.casefold())
    if not compact_query:
        return choices
    ranked = []
    for choice in choices:
        label = re.sub(r"[\s-]+", "", choice.label.casefold())
        searchable = " ".join(choice[:4]).casefold()
        if label == compact_query:
            rank = 0
        elif label.startswith(compact_query):
            rank = 1
        elif compact_query in label:
            rank = 2
        elif all(word in searchable for word in words):
            rank = 3
        else:
            continue
        ranked.append((rank, choice))
    ranked.sort(key=lambda match: match[0])
    return [choice for _, choice in ranked]


class Terminal:
    def __init__(self, screen, no_color):
        self.screen = screen
        self.step = None
        self.accent = curses.A_BOLD
        if curses.has_colors():
            try:
                curses.use_default_colors()
                if not no_color:
                    curses.init_pair(1, curses.COLOR_CYAN, -1)
                    self.accent |= curses.color_pair(1)
            except curses.error:
                pass
        if hasattr(curses, "set_escdelay"):
            curses.set_escdelay(50)

    def put(self, y, x, label, style=0):
        if not 0 <= y < self.height or not 0 <= x < self.width - 1:
            return
        try:
            self.screen.addnstr(y, x, label, self.width - x - 1, style)
        except curses.error:
            pass

    def frame(self, step, title, subtitle, keys):
        self.height, self.width = self.screen.getmaxyx()
        if self.step == step:
            self.screen.erase()
        else:
            self.screen.clear()
            self.step = step
        self.x = max(2, (self.width - 80) // 2)
        self.span = min(78, self.width - self.x - 2)
        stages = ("Harness", "Authentication", "Details", "Review")
        separator = "  ›  "
        if self.width < 54:
            stages = ("CLI", "Sign-in", "Details", "Review")
            separator = " › "
        self.put(1, self.x, "hats  /  Add account", self.accent)
        self.put(2, self.x, separator.join(f"[{s}]" if i == step else s for i, s in enumerate(stages)), curses.A_DIM)
        self.put(3, self.x, "─" * max(0, self.span), curses.A_DIM)
        self.put(5, self.x, title, curses.A_BOLD)
        self.put(6, self.x, subtitle[:self.span], curses.A_DIM)
        self.put(self.height - 3, self.x, "─" * max(0, self.span), curses.A_DIM)
        self.put(self.height - 2, self.x, keys[:self.span], curses.A_DIM)

    def room(self):
        while True:
            self.height, self.width = self.screen.getmaxyx()
            if self.height >= 15 and self.width >= 38:
                return
            self.screen.erase()
            self.put(0, 0, "hats / Add account", self.accent)
            self.put(2, 0, "Resize to at least 38 × 15. Esc cancels.")
            if self.screen.get_wch() == "\x1b":
                raise KeyboardInterrupt

    def read(self, y=None, x=None):
        try:
            curses.curs_set(int(y is not None))
        except curses.error:
            pass
        if y is not None:
            self.screen.move(y, min(x, self.width - 2))
        return self.screen.get_wch()

    def input_text(self, y, x, text, width, placeholder="", secret=False):
        visible = ("•" * len(text.value) if secret else text.value)
        start = max(0, text.cursor - width + 1)
        self.put(y, x, visible[start:start + width] if visible else placeholder[:width], 0 if visible else curses.A_DIM)
        return x + text.cursor - start

    def pick(self, step, title, subtitle, options, back="Back", selected=""):
        query = Text()
        cursor = next((i for i, choice in enumerate(options) if choice.value == selected), 0)
        while True:
            self.room()
            results = search_choices(options, query.value)
            self.frame(step, title, subtitle, f"↑↓ Move  Enter Select  Esc {back}")
            self.put(8, self.x, "Search  ", self.accent)
            pos = self.input_text(8, self.x + 8, query, self.span - 12, "Type to filter…")
            self.put(9, self.x, f"{len(results)} of {len(options)} choices", curses.A_DIM)
            row_size = 2 if self.height >= 21 else 1
            visible = max(1, (self.height - 14) // row_size)
            start = max(0, cursor - visible + 1)
            for index, choice in enumerate(results[start:start + visible], start):
                row = 11 + (index - start) * row_size
                current = index == cursor
                style = self.accent if current else 0
                suffix = "  ·  Unavailable" if choice.unavailable else ""
                self.put(row, self.x, ("› " if current else "  ") + choice.label + suffix, style)
                if row_size == 2:
                    note = choice.unavailable or choice.description
                    self.put(row + 1, self.x + 2, note[:self.span - 2], curses.A_DIM)
            if not results:
                self.put(11, self.x, "No matches. Try a shorter search.")
            elif row_size == 1:
                note = results[cursor].unavailable or results[cursor].description
                self.put(10, self.x, note[:self.span], curses.A_DIM)
            key = self.read(8, pos)
            if key == "\x1b":
                raise Back
            if key in ("\n", "\r", curses.KEY_ENTER) and results and not results[cursor].unavailable:
                return results[cursor].value
            if key in (curses.KEY_DOWN, "\t", curses.KEY_UP, curses.KEY_BTAB) and results:
                delta = 1 if key in (curses.KEY_DOWN, "\t") else -1
                cursor = (cursor + delta) % len(results)
            else:
                previous = query.value
                query.edit(key)
                if query.value != previous:
                    cursor = 0

    def form(self, fields, values, validate, context):
        inputs = [Text(values.get(field.key, "")) for field in fields]
        focus, error = 0, ""
        while True:
            self.room()
            keys = "Tab Next  Enter Next  Esc Back"
            if self.width >= 54:
                keys = "Tab Next  ↑↓ Move  Enter Continue  Esc Back"
            self.frame(2, "Account details", context, keys)
            first = max(0, focus - (self.height - 13))
            drawn = list(zip(fields, inputs))[first:]
            y, x = None, None
            for index, (field, entry) in enumerate(drawn, first):
                row = 8 + index - first
                if row >= self.height - 4:
                    break
                current = index == focus
                self.put(row, self.x, ("› " if current else "  ") + field.label, self.accent if current else 0)
                column = self.x + 21
                if field.options:
                    self.put(row, column, "‹ " + entry.value + " ›", self.accent if current else 0)
                else:
                    pos = self.input_text(row, column, entry, self.span - 21, field.placeholder, field.secret)
                    if current:
                        y, x = row, pos
            self.put(self.height - 4, self.x, (error or fields[focus].hint)[:self.span], curses.A_BOLD if error else curses.A_DIM)
            key = self.read(y, x)
            if key == "\x1b":
                for field, entry in zip(fields, inputs):
                    values[field.key] = entry.value
                raise Back
            if key in ("\n", "\r", curses.KEY_ENTER):
                for field, entry in zip(fields, inputs):
                    values[field.key] = entry.value
                error = validate(fields[focus], values)
                if not error:
                    if focus < len(fields) - 1:
                        focus += 1
                    else:
                        for index, field in enumerate(fields):
                            error = validate(field, values)
                            if error:
                                focus = index
                                break
                        if not error:
                            return
            elif key in (curses.KEY_DOWN, "\t", curses.KEY_UP, curses.KEY_BTAB):
                delta = 1 if key in (curses.KEY_DOWN, "\t") else -1
                focus = (focus + delta) % len(fields)
                error = ""
            elif fields[focus].options:
                if key in (curses.KEY_LEFT, curses.KEY_RIGHT, " "):
                    options = fields[focus].options
                    index = options.index(inputs[focus].value)
                    inputs[focus].value = options[(index + 1) % len(options)]
            else:
                previous = inputs[focus].value
                inputs[focus].edit(key)
                if inputs[focus].value != previous:
                    error = ""

    def review(self, rows):
        offset = 0
        while True:
            self.room()
            count = self.height - 11
            self.frame(3, "Review and sign in", "Confirm details before signing in.", "Enter Create account  Esc Back")
            lines = []
            for label, value in rows:
                wrapped = textwrap.wrap(value, width=self.span - 16, break_on_hyphens=False) or [""]
                lines.append((label, wrapped[0]))
                lines.extend(("", rest) for rest in wrapped[1:])
            offset = min(offset, max(0, len(lines) - count))
            if len(lines) > count:
                self.put(self.height - 2, self.x, "↑↓ Scroll  Enter Create  Esc Back"[:self.span], curses.A_DIM)
            for row, (label, value) in enumerate(lines[offset:offset + count], 8):
                self.put(row, self.x, label, curses.A_DIM)
                self.put(row, self.x + 16, value)
            key = self.read()
            if key == "\x1b":
                raise Back
            if key in ("\n", "\r", curses.KEY_ENTER):
                return
            if key == curses.KEY_DOWN:
                offset += 1
            elif key == curses.KEY_UP:
                offset = max(0, offset - 1)


class LineTerminal:
    def pick(self, step, title, subtitle, options, back="Back", selected=""):
        print(f"\n{title}\n{subtitle}")
        query = ""
        while True:
            visible = search_choices(options, query)
            for index, choice in enumerate(visible, 1):
                marker = "*" if choice.value == selected else " "
                print(f" {marker}{index}. {choice.label} — {choice.unavailable or choice.description}")
            if not visible:
                print("  No matches.")
            answer = input(f"Choose a number, type to search, or 0 to {back.lower()}: ").strip()
            if answer == "0":
                raise Back
            if answer.isdecimal() and 0 < int(answer) <= len(visible):
                choice = visible[int(answer) - 1]
                if not choice.unavailable:
                    return choice.value
            else:
                query = answer

    def form(self, fields, values, validate, context):
        print(f"\nAccount details · {context}")
        for field in fields:
            while True:
                print(field.hint)
                if field.options:
                    print(" / ".join(field.options))
                default = values.get(field.key, "")
                shown = "" if field.secret or field.key == "tenant" else default
                prompt = f"{field.label}{f' [{shown}]' if shown else ''}: "
                answer = getpass.getpass(prompt) if field.secret else input(prompt)
                if field.secret or field.key == "tenant":
                    values[field.key] = answer
                else:
                    values[field.key] = answer or default
                error = validate(field, values)
                if not error:
                    break
                print(error)

    def review(self, rows):
        print("\nReview and sign in")
        for label, value in rows:
            print(f"  {label:<15} {value}")
        if input("Enter to create the account, or type 'back': ").strip():
            raise Back


def foundry_resource(value):
    value = value.strip()
    endpoint = re.fullmatch(r"https://([a-zA-Z0-9-]+)\.(?:services\.ai|openai)\.azure\.com(?:/[^\s]*)?", value)
    return (endpoint[1] if endpoint else value).lower()


def wizard(ui, preset_provider, preset_name, root, reserved):
    harnesses = [
        Choice("claude", "Claude Code", "Anthropic account or Microsoft Foundry", "claude-code anthropic azure"),
        Choice("codex", "Codex", "ChatGPT, OpenAI API key, or Microsoft Foundry", "openai azure gpt"),
        Choice("kimi-cli", "Kimi Code CLI", "Moonshot account or Microsoft Foundry", "kimi-cli moonshot azure"),
        Choice("opencode", "OpenCode", "Create a Hats configuration profile for OpenCode", "open code"),
    ]
    binaries = {"claude": "claude", "codex": "codex", "kimi-cli": "kimi", "opencode": "opencode"}
    harnesses = [
        item if shutil.which(binaries[item.value]) else item._replace(unavailable=f"{binaries[item.value]} is missing from PATH.")
        for item in harnesses
    ]
    harness_labels = {choice.value: choice.label for choice in harnesses}
    available = {choice.value: choice.unavailable for choice in harnesses}
    has_api_key = bool(os.environ.get("OPENAI_API_KEY"))
    foundry = Choice("foundry", "Microsoft Foundry", "Sign in with Microsoft Entra ID using Azure CLI.",
                     "azure entra microsoft keyless", "" if shutil.which("az") else "Azure CLI (az) is missing from PATH.")
    auth_by_harness = {
        "claude": [Choice("native", "Claude account", "Continue to Claude Code sign-in.", "anthropic subscription oauth"), foundry],
        "codex": [
            Choice("chatgpt", "ChatGPT in browser", "Open a browser on this machine.", "openai oauth subscription"),
            Choice("device-auth", "ChatGPT with a device code", "Sign in from another browser.", "openai oauth headless"),
            Choice("api-key", "OpenAI API key", "Use an API key from the OpenAI platform.", "openai env billing"),
            foundry,
        ],
        "kimi-cli": [Choice("native", "Kimi account", "Moonshot supplies a device code.", "moonshot subscription oauth"), foundry],
        "opencode": [Choice("native", "Create an OpenCode profile", "Set up provider credentials later in OpenCode.", "oauth api key")],
    }
    used = set()
    try:
        used.update(json.loads((root / "accounts.json").read_text()))
    except (OSError, ValueError, TypeError):
        pass
    for folder in (*binaries, "antigravity", "credentials"):
        used.update(entry.name for entry in (root / folder).glob("*") if entry.is_dir())

    values = {"name": preset_name, "login": "Browser"}
    provider = preset_provider
    auth = ""
    step = 1 if provider else 0
    if provider and available[provider]:
        raise RuntimeError(available[provider])

    def validate(field, data):
        value = data.get(field.key, "").strip()
        if field.options:
            choice = next((option for option in field.options if option.casefold() == value.casefold()), "")
            if not choice:
                return "Choose one of the listed sign-in methods."
            data[field.key] = choice
            return ""
        if field.key == "name":
            if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]*", value) or value == "base":
                return "Use a name such as work-codex (letters, numbers, dots, _ or -)."
            if value in used or (root / "credentials" / value).exists():
                return f"{value} is already in use. Pick another account name."
            if value.casefold() in reserved.get(provider, ()):
                return f"{value} is reserved for the Kimi backend."
        if field.key == "resource":
            value = foundry_resource(value)
            if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9-]{0,62}", value) or value.endswith("-"):
                return "Enter a Foundry resource name or its Azure endpoint URL."
        if field.key == "model" and not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]*", value):
            return "Enter the deployment name shown in the Foundry portal."
        if field.key == "tenant" and value and not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.-]*", value):
            return "Enter a tenant ID or domain, or leave this blank."
        if field.key == "api_key" and not re.fullmatch(r"[!-~]+", value) and (value or not has_api_key):
            return "Enter your API key to continue."
        if "|" in value:
            return "Remove the | character to continue."
        data[field.key] = value
        return ""

    while True:
        try:
            if step == 0:
                picked = ui.pick(0, "Choose a harness", "Search by CLI name or sign-in provider.", harnesses, "Cancel", provider)
                if picked != provider:
                    auth = ""
                provider = picked
            elif step == 1:
                auth = ui.pick(1, "Choose how to sign in", harness_labels[provider], auth_by_harness[provider],
                               "Cancel" if preset_provider else "Back", auth)
            elif step == 2:
                fields = [Field("name", "Account name", "Use this name later with hats swap.", "e.g. work")]
                if auth == "foundry":
                    fields += [
                        Field("resource", "Foundry resource", "Paste the resource name or its Azure endpoint URL.", "e.g. team-foundry"),
                        Field("model", "Model deployment", "Copy the deployment name from the Foundry portal.", "e.g. team-gpt"),
                        Field("tenant", "Tenant (optional)", "Leave blank to use your Azure sign-in default."),
                        Field("login", "Azure sign-in", "←→ Switch between browser and device code.", options=("Browser", "Device code")),
                    ]
                if auth == "api-key":
                    hint = "Leave blank to use OPENAI_API_KEY from this shell." if has_api_key else "Paste your key. The entry is masked."
                    fields.append(Field("api_key", "OpenAI API key", hint, "Use the shell's key" if has_api_key else "", secret=True))
                label = next(choice.label for choice in auth_by_harness[provider] if choice.value == auth)
                ui.form(fields, values, validate, f"{harness_labels[provider]} · {label}")
            else:
                label = next(choice.label for choice in auth_by_harness[provider] if choice.value == auth)
                rows = [("Account", values["name"]), ("Harness", harness_labels[provider]), ("Sign-in", label)]
                if auth == "foundry":
                    rows += [("Resource", values["resource"]), ("Deployment", values["model"]), ("Azure sign-in", values["login"])]
                    if values.get("tenant"):
                        rows.append(("Tenant", values["tenant"]))
                ui.review(rows)
                return (
                    provider, values["name"], auth, values.get("resource", "") if auth == "foundry" else "",
                    values.get("model", "") if auth == "foundry" else "", values.get("tenant", "") if auth == "foundry" else "",
                    "device" if values["login"] == "Device code" else "browser",
                    values.get("api_key", "") if auth == "api-key" else "",
                )
            step += 1
        except Back:
            if step <= int(bool(preset_provider)):
                raise KeyboardInterrupt
            step -= 1


# The caller captures the result on stdout. Keep the screen and input on the
# controlling terminal even though Python reads this program from a heredoc.
provider, name, root, no_color, kimi_name, kimi_legacy, kimi_codex = sys.argv[1:]
reserved = {"claude": {"kimi", kimi_name.casefold(), kimi_legacy.casefold()},
            "codex": {"kimi", kimi_name.casefold(), kimi_codex.casefold()}}
try:
    with open("/dev/tty", "r+b", buffering=0) as terminal, os.fdopen(os.dup(1), "w") as result:
        os.dup2(terminal.fileno(), 0)
        os.dup2(terminal.fileno(), 1)
        args = (provider, name, Path(root), reserved)
        if curses is None or os.environ.get("TERM", "dumb") == "dumb":
            selection = wizard(LineTerminal(), *args)
        else:
            try:
                curses.setupterm()
            except curses.error:
                selection = wizard(LineTerminal(), *args)
            else:
                selection = curses.wrapper(lambda screen: wizard(Terminal(screen, no_color == "1"), *args))
        result.write("|".join(selection) + "\n")
except (KeyboardInterrupt, EOFError):
    sys.exit(130)
except (RuntimeError, OSError) as error:
    print(f"hats: {error}", file=sys.stderr)
    sys.exit(1)
PYEOF
}

_add_account_wizard() (
  set +x
  local selection rc=0
  selection=$(_add_wizard_ui "$1" "$2" "$HATS_DIR" "${HATS_NO_COLOR:-0}") || rc=$?
  if [ "$rc" = 130 ]; then
    echo "Account setup cancelled."
    return 0
  fi
  [ "$rc" = 0 ] || return "$rc"

  local provider name auth resource model tenant login api_key
  IFS='|' read -r provider name auth resource model tenant login api_key <<< "$selection"
  _configure_provider "$provider"
  _validate_name "$name"
  _check_add_name "$name"
  if _account_exists "$name" || [ -n "$(_account_provider_from_registry "$name")" ]; then
    die "Account '$name' already exists. Run 'hats add' to choose another name."
  fi
  local add_args=("$name")
  case "$auth" in
    foundry)
      add_args+=(--foundry "$resource" --model "$model")
      [ -z "$tenant" ] || add_args+=(--tenant "$tenant")
      [ "$login" != device ] || add_args+=(--use-device-code) ;;
    chatgpt|device-auth|api-key) add_args+=(--auth "$auth") ;;
  esac

  mkdir -p "$BASE_DIR"
  if [ "$auth" = api-key ]; then
    OPENAI_API_KEY="${api_key:-${OPENAI_API_KEY:-}}" _add_named_account "${add_args[@]}"
  elif [ "$provider" = opencode ]; then
    HATS_OPENCODE_LOGIN=0 _add_named_account "${add_args[@]}"
  else
    _add_named_account "${add_args[@]}"
  fi
)

cmd_universal_add() {
  _parse_harness_provider_flags "$@"
  local name="${_PARSED_REST[0]:-}"
  if [ "$name" = "--help" ] || [ "$name" = "-h" ]; then
    echo "Usage: hats add [name]    Open guided account setup in your terminal"
    echo "       hats add <name> --harness <harness> [--provider <provider>] [auth flags]"
    return 0
  fi
  if [ -z "$_PARSED_HARNESS" ] && [ -z "$_PARSED_PROVIDER" ] && [ "$#" -le 1 ] && _can_show_add_wizard; then
    _add_account_wizard "" "$name"
    return
  fi
  [ "$#" -gt 0 ] || die "Open 'hats add' in an interactive terminal, or supply a name and --harness."
  [ -n "$name" ] || die "Usage: hats add <name> --harness <harness> [--provider <provider>]"
  _configure_from_harness_provider "$_PARSED_HARNESS" "$_PARSED_PROVIDER"
  cmd_add "${_PARSED_REST[@]}"
}

_foundry_add_usage() {
  echo "Usage: $(_hats_cmd_prefix) add <name> --foundry <resource> --model <deployment> [--tenant <id>] [--use-device-code]"
  echo "       $(_hats_cmd_prefix) add <existing-foundry-name> [--tenant <id>] [--use-device-code]"
}

_promote_foundry_cache() {
  python3 - "$@" <<'PYEOF'
import fcntl
from pathlib import Path
import sys

source, target, backup = map(Path, sys.argv[1:])
with (target.parent / ".hats-foundry.lock").open("a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    if target.is_symlink() or (target.exists() and not target.is_dir()):
        sys.exit("Foundry requires a private Azure CLI directory.")
    if target.is_dir():
        target.rename(backup)
    try:
        source.rename(target)
    except OSError:
        if backup.exists():
            backup.rename(target)
        raise
PYEOF
}

_add_foundry_account() (
  set +x
  local name="$1"; shift
  case "$CURRENT_PROVIDER" in
    claude|codex|kimi-cli) ;;
    *) die "Foundry accounts are supported by hats claude, codex, and kimi-cli." ;;
  esac
  local resource="" model="" config=""
  local login_args=(login --output none)
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --foundry|--model|--tenant)
        [[ -n "${2:-}" && "$2" != -* ]] || die "$(_foundry_add_usage)"
        case "$1" in
          --foundry) resource="$2" ;;
          --model) model="$2" ;;
          --tenant) login_args+=(--tenant "$2") ;;
        esac
        shift ;;
      --use-device-code) login_args+=(--use-device-code) ;;
      *) die "$(_foundry_add_usage)" ;;
    esac
    shift
  done
  [ -d "$PROVIDER_DIR" ] || die "Run '$(_hats_cmd_prefix) init' first."
  local acct_dir azure_dir stage created=0
  acct_dir=$(_account_dir "$name")
  if _account_exists "$name"; then
    _is_foundry_account "$acct_dir" || die "Account '$name' already exists under $CURRENT_PROVIDER. Choose a new name for Foundry."
    config=$(_foundry_config "$acct_dir") || die "Invalid Foundry configuration for '$name'."
    [ -z "$resource" ] || [ "$resource" = "${config%% *}" ] || die "Foundry account '$name' already targets '${config%% *}'."
    [ -z "$model" ] || [ "$model" = "${config#* }" ] || die "Foundry account '$name' already uses '${config#* }'."
  else
    _foundry_valid_target "$resource" "$model" || die "$(_foundry_add_usage)"
    _check_add_name "$name"
    local existing_provider
    existing_provider=$(_account_provider_from_registry "$name")
    [ -z "$existing_provider" ] || die "Account '$name' already exists under $existing_provider."
  fi
  command -v az >/dev/null 2>&1 || die "Install Azure CLI (az) to sign in with Microsoft Entra ID."
  stage=$(mktemp -d "$HATS_DIR/.foundry-login.XXXXXX") || die "Cannot stage Foundry sign-in."
  trap 'rm -rf -- "$stage"; if [ "$created" = 1 ]; then _remove_account_dirs "$name"; _deregister_account "$name"; fi' EXIT
  azure_dir="$stage/.azure"
  mkdir -m 700 "$azure_dir" || die "Cannot create a private Azure CLI directory for '$name'."
  echo "Signing into Microsoft Entra ID for '$name'..."
  if ! (
    umask 077
    export AZURE_CONFIG_DIR="$azure_dir"
    if [ "${_add_json_login_fd:-}" = 3 ]; then
      az "${login_args[@]}" >&3 2>&3 || exit 1
    else
      az "${login_args[@]}" || exit 1
    fi
    _foundry_token "$azure_dir" >/dev/null
  ); then
    die "Azure sign-in failed for '$name'. Retry $(_hats_cmd_prefix) add on a terminal."
  fi
  if [ -z "$config" ]; then
    printf '%s %s\n' "$resource" "$model" > "$stage/.hats-foundry" || die "Cannot write Foundry account configuration."
    if [ "$CURRENT_PROVIDER" = "kimi-cli" ]; then
      cat > "$stage/config.toml" <<EOF || die "Cannot write Kimi Code Foundry configuration."
default_model = "foundry"

[providers.foundry]
type = "openai"
base_url = "https://$resource.services.ai.azure.com/openai/v1"
api_key_env = "HATS_FOUNDRY_ACCESS_TOKEN"

[models.foundry]
provider = "foundry"
model = "$model"
max_context_size = 262144
EOF
    fi
    _create_new_account_dir "$name"
    created=1
    mv "$stage/.hats-foundry" "$stage/.azure" "$acct_dir/" || die "Cannot save Foundry account '$name'."
    if [ -f "$stage/config.toml" ]; then
      mv "$stage/config.toml" "$acct_dir/" || die "Cannot save Kimi Code Foundry configuration."
      chmod 600 "$acct_dir/config.toml"
    fi
    _setup_account_dir "$name"
    _register_account "$name" "$CURRENT_PROVIDER"
    created=0
    if [ "$CURRENT_PROVIDER" = "kimi-cli" ]; then
      _ensure_kimi_plugins_symlink "$acct_dir"
      if [ "${HATS_KIMI_CLI_WAKE_HOOK:-0}" = 1 ]; then
        _ensure_kimi_cli_wake_hook "$acct_dir"
      fi
    fi
    _audit_log "add" "account" "$name"
  else
    _promote_foundry_cache "$azure_dir" "$acct_dir/.azure" "$stage/previous-azure" || die "Cannot update Azure sign-in for '$name'."
    _register_account "$name" "$CURRENT_PROVIDER"
    _audit_log "reauth" "account" "$name"
  fi
  echo "Foundry account '$name' is ready. Run: hats swap $name"
)

cmd_add() {
  if [ "${HATS_JSON:-0}" = "1" ]; then
    local name="${1:-}" out rc=0 acct_dir="" auth_file="" default_name=""
    if [ "$CURRENT_PROVIDER" = "kimi" ] && { [ -z "$name" ] || [ "$name" = "$HATS_KIMI_ACCOUNT_NAME" ]; }; then
      name="$HATS_KIMI_ACCOUNT_NAME"
    fi
    out=$(HATS_JSON=0 _add_json_login_fd=3 cmd_add "$@" 3>&2 2>&1) || rc=$?
    if [ -n "$name" ]; then
      acct_dir=$(_account_dir "$name")
      if [ -n "$PRIMARY_AUTH_FILE" ] && ! _is_foundry_account "$acct_dir"; then
        auth_file="$acct_dir/$PRIMARY_AUTH_FILE"
      fi
    fi
    default_name=$(_default_account)
    python3 - "$CURRENT_PROVIDER" "$name" "$acct_dir" "$auth_file" "$default_name" "$rc" "$out" <<'PYEOF'
import json, sys
provider, account, account_dir, auth_file, default, rc, output = sys.argv[1:]
print(json.dumps({
    "provider": provider,
    "account": account,
    "account_dir": account_dir,
    "auth_file": auth_file or None,
    "default": default,
    "ok": int(rc) == 0,
    "rc": int(rc),
    "lines": output.splitlines(),
}, sort_keys=True))
PYEOF
    return "$rc"
  fi

  if [ "$CURRENT_PROVIDER" = "kimi" ]; then
    local name="${1:-$HATS_KIMI_ACCOUNT_NAME}"
    [ -z "$name" ] && name="$HATS_KIMI_ACCOUNT_NAME"
    _validate_name "$name"
    [ -d "$HATS_DIR/claude/base" ] || mkdir -p "$HATS_DIR/claude/base"
    _ensure_kimi_account_dir "$name"
    _register_account "$name" "$CURRENT_PROVIDER" "claude-code"
    [ -n "$(_default_account)" ] || _set_default "$name"
    echo "Kimi account '$name' ready at $(_account_dir "$name")."
    echo "Run '$(_hats_cmd_prefix) doctor' to verify Kimi."
    return
  fi

  local name="${1:-}"
  if [ "$name" = "--help" ] || [ "$name" = "-h" ]; then
    echo "Usage: $(_hats_cmd_prefix) add [name]"
    echo "In a terminal, run 'hats add' to choose your harness and sign-in method."
    case "$CURRENT_PROVIDER" in
      claude|codex|kimi-cli) _foundry_add_usage ;;
    esac
    return 0
  fi
  if [ "$#" -le 1 ] && _can_show_add_wizard && _guided_add_supported "$CURRENT_PROVIDER"; then
    if [ -n "$name" ]; then
      _validate_name "$name"
    fi
    if [ -z "$name" ] || ! _account_exists "$name"; then
      _add_account_wizard "$CURRENT_PROVIDER" "$name"
      return
    fi
  fi
  _add_named_account "$@"
}

_add_named_account() {
  local name="${1:-}"
  [ -z "$name" ] && die "Usage: $(_hats_cmd_prefix) add <name>"

  local auth_mode=""
  shift || true
  _validate_name "$name"
  if _is_foundry_account "$(_account_dir "$name")"; then
    _add_foundry_account "$name" "$@"
    return
  fi
  local arg
  for arg in "$@"; do
    case "$arg" in
      --foundry|--model|--tenant|--use-device-code)
        _add_foundry_account "$name" "$@"
        return ;;
    esac
  done
  while [ $# -gt 0 ]; do
    case "$1" in
      --chatgpt)
        auth_mode="chatgpt"
        ;;
      --api-key)
        auth_mode="api-key"
        ;;
      --device-auth)
        auth_mode="device-auth"
        ;;
      --auth)
        shift || die "Usage: $(_hats_cmd_prefix) add <name> [--chatgpt|--api-key|--device-auth|--auth <mode>]"
        [ $# -gt 0 ] || die "Usage: $(_hats_cmd_prefix) add <name> [--chatgpt|--api-key|--device-auth|--auth <mode>]"
        auth_mode="$1"
        ;;
      --auth=*)
        auth_mode="${1#--auth=}"
        ;;
      *)
        die "Usage: $(_hats_cmd_prefix) add <name> [--chatgpt|--api-key|--device-auth|--auth <mode>]"
        ;;
    esac
    shift || true
  done

  if [ "$CURRENT_PROVIDER" = "codex" ]; then
    local interactive=0
    if _can_show_add_wizard; then interactive=1; fi
    auth_mode=$(_choose_codex_auth_mode "$auth_mode" "$interactive")
  elif [ -n "$auth_mode" ]; then
    die "Auth mode flags are only supported for hats codex add."
  fi

  [ -d "$PROVIDER_DIR" ] || die "hats not initialized for $CURRENT_PROVIDER. Run '$(_hats_cmd_prefix) init'."
  if _account_exists "$name"; then
    # Re-auth catch-22 fix: an EXPIRED, non-refreshable credential cannot be
    # recovered any other way — `swap` tells the operator to run `add`, so make
    # `add` re-authenticate in place instead of refusing. A still-valid account
    # keeps the original guard (use `remove` first to replace it).
    if _account_is_expired "$name"; then
      _reauth_existing_account "$name" "$auth_mode"
      return
    fi
    die "Account '$name' already exists under $CURRENT_PROVIDER (and is still valid). Remove it first with '$(_hats_cmd_prefix) remove $name' to replace it."
  fi
  _check_add_name "$name"
  _create_native_account "$name" "$auth_mode"
}

_create_native_account() (
  local name="$1" auth_mode="$2" keep=0
  local acct_dir
  acct_dir=$(_account_dir "$name")

  echo "Creating $CURRENT_PROVIDER account '$name'..."

  _create_new_account_dir "$name"
  trap 'if [ "$keep" = 0 ]; then _remove_account_dirs "$name"; _deregister_account "$name"; fi' EXIT
  _setup_account_dir "$name"

  echo "Starting $PROVIDER_TITLE for authentication..."
  _provider_login_hint "$auth_mode"
  echo ""
  _run_provider_login "$acct_dir" "$auth_mode" "$name"

  if [ -z "$PRIMARY_AUTH_FILE" ]; then
    _register_account "$name" "$CURRENT_PROVIDER"
    keep=1
    echo ""
    echo "Account '$name' added."
    _sync_new_account_defaults "$name"
    _show_account_status "$name" "$(_default_account)"
    _audit_log "add" "account" "$name"
  elif [ -f "$(_credential_file "$name")" ]; then
    _register_account "$name" "$CURRENT_PROVIDER"
    keep=1
    chmod 600 "$(_credential_file "$name")" 2>/dev/null || true
    echo ""
    echo "Account '$name' added."
    _sync_new_account_defaults "$name"
    _show_account_status "$name" "$(_default_account)"
    _audit_log "add" "account" "$name"
  elif [ "$CURRENT_PROVIDER" = "kimi-cli" ]; then
    # kimi-cli HARNESS (kimi-code, MSH-1432): OAuth is DEVICE-CODE (async) —
    # unlike claude/codex which mint a token synchronously during `add`, the
    # kimi device-code flow may be deferred (no TTY / CI / operator finishes
    # the URL+code later). So a missing credential file right after login is
    # NORMAL, not a failure: KEEP the provisioned account (dir + registry row)
    # so downstream tooling (cursus manifest/launchers) works, and tell the
    # operator to authenticate on a TTY. The account shows "EXPIRED (run add)"
    # until authenticated. Never roll back kimi-cli on missing creds.
    _register_account "$name" "$CURRENT_PROVIDER"
    keep=1
    echo ""
    echo "Account '$name' provisioned. Authenticate on a TTY: $(_hats_cmd_prefix) add $name"
    _sync_new_account_defaults "$name"
    _show_account_status "$name" "$(_default_account)"
    _audit_log "add" "account" "$name"
  else
    if [ "$CURRENT_PROVIDER" = "claude" ] && _claude_uses_oauth_token_file; then
      die "No OAuth token captured for '$name'. Account removed."
    else
      die "No credentials found after session. Account removed."
    fi
  fi
)

cmd_remove() {
  local name="${1:-}"
  [ -z "$name" ] && die "Usage: $(_hats_cmd_prefix) remove <name>"
  _validate_name "$name"

  # MSH-1534: `remove` means "make this name gone from BOTH the account dir
  # and the registry", tolerant of either already being absent. A registry-only
  # orphan (row in accounts.json but no dir — e.g. an `add` that registered
  # before auth completed, then had its dir removed) used to be unreachable:
  # `_account_exists` (dir-only) gated the die-not-found check, so the row
  # could never be cleared via `remove`, and `add` refused to reuse the name
  # (cross-provider uniqueness sees the registry row) — a half-registered
  # deadlock requiring manual accounts.json surgery.
  local orphan_registry_only=0 registered_provider
  if ! _account_exists "$name"; then
    registered_provider=$(_account_provider_from_registry "$name")
    if [ "$registered_provider" = "$CURRENT_PROVIDER" ]; then
      orphan_registry_only=1
    else
      die "Account '$name' not found."
    fi
  fi

  local default
  default=$(_default_account)

  if [ "$name" = "$default" ]; then
    echo "Warning: '$name' is the default account." >&2
    echo "Set a new default with '$(_hats_cmd_prefix) default <name>' after removal." >&2
  fi

  _remove_account_dirs "$name"
  _deregister_account "$name"
  _audit_log "remove" "account" "$name"

  local new_default=""
  if [ "$name" = "$default" ]; then
    if _runtime_links_to_account "$name"; then rm -f -- "$RUNTIME_DIR"; fi
    new_default=$(_accounts | head -1)
    if [ -n "$new_default" ]; then
      _set_default "$new_default"
      _audit_log "default" "account" "$new_default" "reason" "previous_default_removed"
    elif [ "$(_config_get "$DEFAULT_KEY")" = "$name" ]; then
      _config_set "$DEFAULT_KEY" ""
    fi
  fi

  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "$CURRENT_PROVIDER" "$name" "$default" "$new_default" "$orphan_registry_only" <<'PYEOF'
import json, sys
provider, removed, previous_default, new_default, orphan = sys.argv[1:6]
print(json.dumps({
    "provider": provider,
    "removed": removed,
    "was_default": removed == previous_default,
    "new_default": new_default or None,
    "orphan_registry_only": orphan == "1",
}, sort_keys=True))
PYEOF
    return
  fi

  if [ "$orphan_registry_only" -eq 1 ]; then
    echo "Account '$name' had no account dir (registry-only orphan) — cleared the stale registry row."
  else
    echo "Account '$name' removed."
  fi
  if [ -n "$new_default" ]; then
    echo "New default: $new_default"
  fi
}

cmd_rename() {
  local old_name="${1:-}" new_name="${2:-}"
  [ -z "$old_name" ] || [ -z "$new_name" ] && die "Usage: $(_hats_cmd_prefix) rename <old-name> <new-name>"

  _account_exists "$old_name" || die "Account '$old_name' not found."
  _validate_name "$old_name"
  _validate_name "$new_name"
  if _is_foundry_account "$(_account_dir "$old_name")"; then
    _check_add_name "$new_name"
  fi
  _account_exists "$new_name" && die "Account '$new_name' already exists under $CURRENT_PROVIDER."
  local existing_provider
  existing_provider=$(_account_provider_from_registry "$new_name")
  if [ -n "$existing_provider" ]; then
    die "Account '$new_name' already exists under $existing_provider. Account names must be unique across all providers."
  fi
  [ "$old_name" = "$new_name" ] && die "Old and new account names must differ."

  local default old_dir new_dir source_dir target_dir
  default=$(_default_account)
  old_dir=$(_account_dir "$old_name")
  new_dir=$(_account_dir "$new_name")
  if _account_uses_canonical_dir "$old_name"; then
    source_dir="$HATS_DIR/credentials/$old_name"
    target_dir="$HATS_DIR/credentials/$new_name"
    [[ ! -e "$target_dir" && ! -L "$target_dir" ]] || die "Account name '$new_name' is already in use."
    ln -s "../credentials/$new_name" "$new_dir" || die "Cannot create account alias '$new_name'."
    if ! mv "$source_dir" "$target_dir"; then
      rm -f -- "$new_dir"
      die "Cannot rename account '$old_name'."
    fi
    rm -f -- "$old_dir"
  else
    mv "$old_dir" "$new_dir"
  fi
  _deregister_account "$old_name"
  _register_account "$new_name" "$CURRENT_PROVIDER"
  _audit_log "rename" "from" "$old_name" "to" "$new_name"

  local default_updated=0
  if [ "$old_name" = "$default" ]; then
    _set_default "$new_name"
    default_updated=1
    _audit_log "default" "account" "$new_name" "reason" "renamed_from_default"
  fi

  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "$CURRENT_PROVIDER" "$old_name" "$new_name" "$default_updated" "$RUNTIME_DIR" "$PROVIDER_DIR/$new_name" <<'PYEOF'
import json, sys
provider, old_name, new_name, default_updated, runtime_dir, account_dir = sys.argv[1:7]
print(json.dumps({
    "provider": provider,
    "from": old_name,
    "to": new_name,
    "default_updated": default_updated == "1",
    "runtime_dir": runtime_dir if default_updated == "1" else None,
    "account_dir": account_dir,
}, sort_keys=True))
PYEOF
    return
  fi

  echo "Account '$old_name' renamed to '$new_name'."
  if [ "$default_updated" -eq 1 ]; then
    echo "Default account set to '$new_name'."
    if _runtime_links_to_account "$new_name"; then echo "$RUNTIME_DIR -> $PROVIDER_DIR/$new_name/"; fi
  fi
}

_list_usage() {
  cat <<EOF
Usage: $(_hats_cmd_prefix) list [--rc-only] [--expired] [--usage] [--provider <provider>]

  --rc-only            Show only accounts whose token carries the Claude Code
                       remote-control scope. Codex accounts have no RC concept
                       so they never match.
  --expired            Show only accounts whose token is past expiry. Works for
                       both Claude and Codex; Codex decodes auth.json id_token
                       expiry and includes refreshable expired sessions.
  --usage              Opt-in live usage refresh with shared on-disk TTL cache.
                       Plain list stays offline and only reads cached values.
  --provider <name>    Override the provider for this invocation (equivalent to
                       '$(_hats_cmd_prefix_of "\$name") list').
EOF
}

_hats_cmd_prefix_of() {
  # Like _hats_cmd_prefix but for an explicitly-named provider, used in help
  # strings where CURRENT_PROVIDER may not be the relevant one yet.
  echo "hats ${1:-claude}"
}

_account_passes_list_filters() {
  # Returns 0 (pass) if the named account satisfies every active filter,
  # 1 otherwise. Accounts with no credential file or parse errors fail any
  # token-predicate filter (they cannot be proved to match), but pass if no
  # predicate filter is active.
  local name="$1" want_rc="$2" want_expired="$3"
  [ "$want_rc" = "0" ] && [ "$want_expired" = "0" ] && return 0
  _is_foundry_account "$(_account_dir "$name")" && return 1

  local cfile
  cfile=$(_credential_file "$name")
  [ -f "$cfile" ] || return 1

  local info has_rc="" is_expired=""
  info=$(_token_info "$cfile" 2>/dev/null)
  local _key _val
  while IFS='=' read -r _key _val; do
    case "$_key" in
      remote_control) has_rc="$_val" ;;
      expired)        is_expired="$_val" ;;
    esac
  done <<< "$info"

  [ "$want_rc" = "1" ]      && [ "$has_rc" != "True" ]      && return 1
  [ "$want_expired" = "1" ] && [ "$is_expired" != "True" ]  && return 1
  return 0
}

_list_row_json() {
  local name="$1" harness="$2" provider="$3" status="$4" default_flag="$5" score="$6" health_status="$7" usage_json="${8:-}"
  python3 - "$name" "$harness" "$provider" "$status" "$default_flag" "$score" "$health_status" "$usage_json" <<'PYEOF'
import json, sys

name, harness, provider, status, default_flag, score, health_status, usage_s = sys.argv[1:9]
row = {
    "name": name,
    "harness": harness,
    "provider": provider,
    "status": status.strip(),
    "default": default_flag == "*",
}
row["health_score"] = int(float(score)) if score else None
row["health_status"] = health_status or None
if usage_s:
    try:
        usage = json.loads(usage_s)
        if isinstance(usage, dict):
            row["usage"] = usage
    except Exception:
        pass
print(json.dumps(row))
PYEOF
}

cmd_list() {
  local want_rc=0 want_expired=0 want_usage=0 override_provider="" json_mode=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --rc-only)  want_rc=1 ;;
      --expired)  want_expired=1 ;;
      --usage|--quota) want_usage=1 ;;
      --json)     json_mode=1 ;;
      --provider)
        shift || die "$(_list_usage)"
        [ $# -gt 0 ] || die "$(_list_usage)"
        override_provider="$1"
        ;;
      --provider=*)
        override_provider="${1#--provider=}"
        ;;
      -h|--help)  _list_usage; return 0 ;;
      *) die "Unknown list flag '$1'"$'\n'"$(_list_usage)" ;;
    esac
    shift || true
  done

  # --provider rewires the dispatch. Validate first, then call _configure_provider
  # so downstream helpers resolve against the correct tree.
  if [ -n "$override_provider" ]; then
    _is_supported_provider "$override_provider" \
      || die "Unsupported provider '$override_provider'. Supported: $(_supported_providers_words)"
    _configure_provider "$override_provider"
  fi

  # JSON mode overrides human output.
  [ "$HATS_JSON" = "1" ] && json_mode=1

  local default
  default=$(_default_account)
  local count=0 matched=0
  local json_lines=()

  # Parallel usage warm-up (MSH-1540): the render loop below fetches each
  # account's live usage SERIALLY, so each account's network timeout stacks
  # into a multi-account wall (>80s observed with ~6 accounts) — which makes
  # callers timeout-KILL the whole call (the trigger behind the MSH-1539
  # stale-lock freeze). Warm every matched account's usage cache CONCURRENTLY
  # first: each _usage_for_account_json self-locks per account + atomically
  # writes its own cache entry, so cross-account parallelism is safe. The
  # render loop's serial calls then hit fresh cache instantly. Purely additive
  # — if the warm-up no-ops, the render loop still re-fetches (correctness
  # holds, just slower). Bounded by account count; opt out with
  # HATS_USAGE_PARALLEL=0.
  if [ "$want_usage" -eq 1 ] && [ "${HATS_USAGE_PARALLEL:-1}" != "0" ]; then
    local _warm_pids=() _warm_name
    for _warm_name in $(_accounts); do
      if [ "$CURRENT_PROVIDER" != "kimi" ] && [ "$_warm_name" = "$HATS_KIMI_ACCOUNT_NAME" ]; then
        continue
      fi
      _account_passes_list_filters "$_warm_name" "$want_rc" "$want_expired" || continue
      _usage_for_account_json "$_warm_name" 1 >/dev/null 2>&1 &
      _warm_pids+=("$!")
    done
    [ "${#_warm_pids[@]}" -eq 0 ] || wait "${_warm_pids[@]}" 2>/dev/null || true
  fi

  for name in $(_accounts); do
    # kimi is a backend-alias slot physically nested under claude/ and codex/
    # but owned by `hats kimi`; surface it only via `hats kimi list`. The
    # native `hats kimi-cli` flow uses its own pool of account names
    # (yutu, change, xihe, ...) so the "kimi" name filter does not apply
    # to it — kimi-cli accounts surface via the standard registry path.
    if [ "$CURRENT_PROVIDER" != "kimi" ] && [ "$name" = "$HATS_KIMI_ACCOUNT_NAME" ]; then
      continue
    fi
    count=$((count + 1))
    if _account_passes_list_filters "$name" "$want_rc" "$want_expired"; then
      matched=$((matched + 1))
      local usage_json=""
      if [ "$want_usage" -eq 1 ]; then
        usage_json=$(_usage_for_account_json "$name" 1)
      elif [ "$json_mode" -eq 0 ]; then
        usage_json=$(_usage_for_account_json "$name" 0)
      fi
      if [ "$json_mode" -eq 1 ]; then
        local meta
        meta=$(_credential_metadata "$name")
        local harness="${meta%% *}" provider="${meta#* }"
        local status_line
        status_line=$(_show_account_status "$name" "$default" "$usage_json" 2>/dev/null)
        local health_score health_status
        health_score=$(_credential_health_field "$name" score)
        health_status=$(_credential_health_field "$name" status)
        json_lines+=("$(_list_row_json "$name" "$harness" "$provider" "$status_line" "$( [ "$name" = "$default" ] && echo '*' || echo ' ')" "$health_score" "$health_status" "$usage_json")")
      else
        _show_account_status "$name" "$default" "$usage_json"
      fi
    fi
  done

  if [ "$json_mode" -eq 1 ]; then
    # Bash 3.2 + set -u: empty-array expansion errors. Guard with
    # ${arr[*]+...} so an empty account list yields a valid empty
    # JSON array `[]` instead of erroring out.
    printf '[%s]\n' "$(IFS=,; echo "${json_lines[*]+${json_lines[*]}}")"
    return 0
  fi

  echo "hats v$VERSION — $PROVIDER_TITLE Accounts"
  echo "======================================="

  # Describe the active filter set so a zero-result output isn't mysterious.
  local filter_desc=""
  [ "$want_rc" = "1" ]      && filter_desc="$filter_desc --rc-only"
  [ "$want_expired" = "1" ] && filter_desc="$filter_desc --expired"
  [ -n "$filter_desc" ] && echo "Filters:$filter_desc"

  echo ""

  if [ "$count" -eq 0 ]; then
    echo "  No accounts found."
    echo "  Run '$(_hats_cmd_prefix) add <name>' to create one."
  elif [ "$matched" -eq 0 ]; then
    echo "  No accounts matched the filters ($count total)."
  fi

  echo ""
  if [ -n "$filter_desc" ]; then
    echo "  $matched of $count account(s) matched"
  else
    echo "  $count account(s)"
  fi
}

cmd_universal_list() {
  local providers=(claude codex kimi kimi-cli opencode antigravity)
  local outputs=()
  local provider any=0

  for provider in "${providers[@]}"; do
    _configure_provider "$provider"
    if [ "$CURRENT_PROVIDER" = "kimi" ]; then
      [ -n "$(_accounts)" ] || continue
    else
      [ -d "$PROVIDER_DIR" ] || continue
    fi
    any=1
    if [ "${HATS_JSON:-0}" = "1" ]; then
      outputs+=("$(cmd_list "$@")")
    else
      cmd_list "$@"
      echo ""
    fi
  done

  if [ "$any" -eq 0 ]; then
    if [ "${HATS_JSON:-0}" = "1" ]; then
      echo "[]"
    else
      echo "No hats providers initialized. Run 'hats <provider> init'."
    fi
    return 0
  fi

  if [ "${HATS_JSON:-0}" = "1" ]; then
    printf '%s\n' "${outputs[@]}" | python3 -c 'import json,sys; out=[]; [out.extend(json.loads(line)) for line in sys.stdin if line.strip()]; print(json.dumps(out))'
  fi
}

cmd_default() {
  local name="${1:-}"

  if [ -z "$name" ]; then
    if [ "${HATS_JSON:-0}" = "1" ]; then
      python3 - "$CURRENT_PROVIDER" "$(_default_account)" <<'PYEOF'
import json, sys
print(json.dumps({"provider": sys.argv[1], "default": sys.argv[2]}, sort_keys=True))
PYEOF
      return
    fi
    echo "Default account: $(_default_account)"
    return
  fi

  _account_exists "$name" || die "Account '$name' not found."
  _set_default "$name"
  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "$CURRENT_PROVIDER" "$name" "$RUNTIME_DIR" "$PROVIDER_DIR/$name" <<'PYEOF'
import json, sys
print(json.dumps({
    "provider": sys.argv[1],
    "default": sys.argv[2],
    "runtime_dir": sys.argv[3],
    "account_dir": sys.argv[4],
}, sort_keys=True))
PYEOF
    _audit_log "default" "account" "$name"
    return
  fi
  echo "Default account set to '$name'."
  if _runtime_links_to_account "$name"; then echo "$RUNTIME_DIR -> $PROVIDER_DIR/$name/"; fi
  _audit_log "default" "account" "$name"
}

cmd_universal_default() {
  local name="${1:-}"
  if [ -z "$name" ]; then
    local providers=(claude codex kimi opencode)
    local provider any=0
    local json_lines=()
    for provider in "${providers[@]}"; do
      _configure_provider "$provider"
      [ -d "$PROVIDER_DIR" ] || continue
      any=1
      if [ "${HATS_JSON:-0}" = "1" ]; then
        json_lines+=("$(python3 - "$provider" "$(_default_account)" <<'PYEOF'
import json, sys
print(json.dumps({"provider": sys.argv[1], "default": sys.argv[2]}, sort_keys=True))
PYEOF
)")
      else
      echo "$provider: $(_default_account)"
      fi
    done
    if [ "${HATS_JSON:-0}" = "1" ]; then
      if [ "$any" -eq 0 ]; then
        echo "[]"
      else
        printf '[%s]\n' "$(IFS=,; echo "${json_lines[*]+${json_lines[*]}}")"
      fi
    elif [ "$any" -eq 0 ]; then
      echo "No hats providers initialized."
    fi
    return 0
  fi

  local provider
  provider=$(_resolve_account_provider "$name")
  _configure_provider "$provider"
  cmd_default "$name"
}

_shared_mirror_context_file() {
  local bn="$1"
  _is_shared_managed_resource "$bn" || return 0
  _sync_shared_resource_mirrors
}

_validate_shared_context() {
  _ensure_shared_dir
  local issues=0
  local shared
  shared="$(_shared_dir)"

  if [ -f "$shared/.mcp.json" ]; then
    if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$shared/.mcp.json" 2>/dev/null; then
      :
    else
      echo "FAIL shared/.mcp.json is not valid JSON"
      issues=$((issues + 1))
    fi
  fi

  if [ -f "$shared/mcp_config.json" ]; then
    if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$shared/mcp_config.json" 2>/dev/null; then
      :
    else
      echo "FAIL shared/mcp_config.json is not valid JSON"
      issues=$((issues + 1))
    fi
  fi

  for md in "$shared/AGENTS.md" "$shared/CLAUDE.md"; do
    [ -f "$md" ] || continue
    if [ ! -s "$md" ]; then
      echo "WARN shared/$(basename "$md") is empty"
    fi
  done

  if [ "$issues" -eq 0 ]; then
    echo "OK shared context valid"
    return 0
  fi
  return 1
}

cmd_shared() {
  local sub="${1:-list}"
  shift || true
  case "$sub" in
    list)
      _ensure_shared_dir
      if [ "${HATS_JSON:-0}" = "1" ]; then
        python3 - "$(_shared_dir)" <<'PYEOF'
import json, os, sys
shared_dir = sys.argv[1]
entries = []
try:
    names = sorted(os.listdir(shared_dir))
except FileNotFoundError:
    names = []
for name in names:
    path = os.path.join(shared_dir, name)
    entries.append({
        "name": name,
        "path": path,
        "kind": "symlink" if os.path.islink(path) else ("directory" if os.path.isdir(path) else "file"),
    })
print(json.dumps({"shared_dir": shared_dir, "entries": entries}, sort_keys=True))
PYEOF
        return
      fi
      echo "Shared context: $(_shared_dir)"
      find "$(_shared_dir)" -maxdepth 1 -mindepth 1 -print 2>/dev/null | sort | while IFS= read -r item; do
        echo "  $(basename "$item")"
      done
      ;;
    validate)
      if [ "${HATS_JSON:-0}" = "1" ]; then
        local tmp rc=0
        tmp=$(mktemp "${TMPDIR:-/tmp}/hats-shared-validate.XXXXXX")
        _validate_shared_context >"$tmp" 2>&1 || rc=$?
        python3 - "$(_shared_dir)" "$rc" "$tmp" <<'PYEOF'
import json, sys
shared_dir, rc, path = sys.argv[1], int(sys.argv[2]), sys.argv[3]
with open(path, "r", encoding="utf-8", errors="replace") as f:
    lines = [line.rstrip("\n") for line in f]
print(json.dumps({"shared_dir": shared_dir, "ok": rc == 0, "rc": rc, "output": lines}, sort_keys=True))
PYEOF
        rm -f "$tmp"
        return "$rc"
      fi
      _validate_shared_context
      ;;
    link)
      local src="${1:-}"
      [ -n "$src" ] || die "Usage: hats shared link <file>"
      [ -e "$src" ] || die "Shared source not found: $src"
      local bn
      bn=$(basename "$src")
      _validate_resource "$bn"
      _ensure_shared_dir
      if [ -e "$(_shared_dir)/$bn" ] || [ -L "$(_shared_dir)/$bn" ]; then
        die "Shared resource already exists: $bn"
      fi
      ln -s "$src" "$(_shared_dir)/$bn"
      _shared_mirror_context_file "$bn"
      if [ "${HATS_JSON:-0}" = "1" ]; then
        _validate_shared_context >/dev/null
        python3 - "$bn" "$src" "$(_shared_dir)/$bn" <<'PYEOF'
import json, sys
print(json.dumps({"linked": sys.argv[1], "source": sys.argv[2], "target": sys.argv[3], "valid": True}, sort_keys=True))
PYEOF
      else
        _validate_shared_context
      fi
      ;;
    unlink)
      local bn="${1:-}"
      [ -n "$bn" ] || die "Usage: hats shared unlink <file>"
      _validate_resource "$bn"
      rm -f "$(_shared_dir)/$bn"
      local provider harness
      for provider in claude codex opencode; do
        local base="$HATS_DIR/$provider/base"
        [ -L "$base/$bn" ] || continue
        rm -f "$base/$bn"
      done
      for harness in claude-code codex opencode kimi-cli; do
        local base="$HATS_DIR/harnesses/$harness/base"
        [ -L "$base/$bn" ] || continue
        rm -f "$base/$bn"
      done
      if [ "${HATS_JSON:-0}" = "1" ]; then
        python3 - "$bn" <<'PYEOF'
import json, sys
print(json.dumps({"unlinked": sys.argv[1]}, sort_keys=True))
PYEOF
        return
      fi
      echo "Unlinked shared resource: $bn"
      ;;
    -h|--help|help)
      if [ "${HATS_JSON:-0}" = "1" ]; then
        python3 - "$(_shared_dir)" <<'PYEOF'
import json, sys
print(json.dumps({
    "shared_dir": sys.argv[1],
    "subcommands": ["list", "link", "unlink", "validate"],
    "usage": "hats shared <list|link|unlink|validate> [file]",
}, sort_keys=True))
PYEOF
        return
      fi
      cat <<'EOF'
Usage: hats shared <list|link|unlink|validate> [file]

Manage cross-provider shared agent context in $HATS_DIR/shared.
EOF
      ;;
    *)
      die "Unknown shared command '$sub'. Try 'hats shared --help'."
      ;;
  esac
}

cmd_usage() {
  if [ "${HATS_JSON:-0}" = "1" ]; then
    if [ -f "$HATS_USAGE" ]; then
      cat "$HATS_USAGE"
    else
      echo "{}"
    fi
    return 0
  fi

  echo "hats usage"
  echo "=========="
  if [ ! -f "$HATS_USAGE" ]; then
    echo "  No usage recorded."
    return 0
  fi
  python3 - "$HATS_USAGE" <<'PYEOF' 2>/dev/null || { cat "$HATS_USAGE"; return 0; }
import json, sys
data = json.load(open(sys.argv[1]))
if not data:
    print("  No usage recorded.")
for name in sorted(data):
    entry = data[name] or {}
    print(f"  {name:<20} swaps={int(entry.get('swaps') or 0):<5} last_swap={entry.get('last_swap') or '-'} errors={int(entry.get('errors') or 0)}")
PYEOF
}

cmd_universal_swap() {
  local name="${1:-}"
  [ -z "$name" ] && die "Usage: hats swap <name> [-- args...]"
  local provider provider_out provider_rc=0
  provider_out=$(_resolve_account_provider "$name") || provider_rc=$?
  if [ "$provider_rc" -ne 0 ]; then
    [ "${HATS_JSON:-0}" = "1" ] && printf '%s\n' "$provider_out"
    exit "$provider_rc"
  fi
  provider="$provider_out"
  _configure_provider "$provider"
  _verbose "debug" "resolved account=$name provider=$provider harness=$(_provider_to_harness "$provider")"
  shift
  [ "${1:-}" = "--" ] && shift
  cmd_swap "$name" "$@"
}

_parse_swap_account_args() {
  _SWAP_NAME="${1:-}"
  _SWAP_ARGS=()

  if [ "$CURRENT_PROVIDER" = "kimi" ]; then
    _SWAP_NAME="$(_default_account)"
    [ -n "$_SWAP_NAME" ] || _SWAP_NAME="$HATS_KIMI_ACCOUNT_NAME"
    if [ -n "${1:-}" ] && [ "${1:-}" != "--" ] && _account_exists "${1:-}"; then
      _SWAP_NAME="${1:-}"
      shift || true
    elif [ "${1:-}" = "$HATS_KIMI_ACCOUNT_NAME" ]; then
      _SWAP_NAME="$HATS_KIMI_ACCOUNT_NAME"
      shift || true
    fi
    _SWAP_ARGS=("$@")
  else
    [ $# -gt 0 ] && shift
    _SWAP_ARGS=("$@")
  fi

  if [ "${_SWAP_ARGS[0]:-}" = "--" ]; then
    _SWAP_ARGS=("${_SWAP_ARGS[@]:1}")
  fi
}

cmd_swap() {
  local name="" skip_explicit=0 _hats_force_skip_permissions=0
  # Parse leading flags.
  while [ $# -gt 0 ]; do
    case "$1" in
      --no-skip-permissions) skip_explicit=1; shift ;;
      --skip-permissions)    skip_explicit=2; shift ;;
      --) shift; break ;;
      *) break ;;
    esac
  done

  _parse_swap_account_args "$@"
  name="$_SWAP_NAME"
  # Bash 3.2 + set -u: empty-array expansion is an error. Guard with
  # ${arr[@]+...} so `set --` clears positional args when _SWAP_ARGS=().
  set -- ${_SWAP_ARGS[@]+"${_SWAP_ARGS[@]}"}
  [ -z "$name" ] && die "Usage: $(_hats_cmd_prefix) swap <name> [-- args...]"

  # Apply skip-permissions override for this invocation.
  if [ "$skip_explicit" -eq 1 ]; then
    export HATS_NO_SKIP_PERMISSIONS=1
  elif [ "$skip_explicit" -eq 2 ]; then
    unset HATS_NO_SKIP_PERMISSIONS
    _hats_force_skip_permissions=1
  fi

  _account_exists "$name" || die "Account '$name' not found."

  local acct_dir
  acct_dir=$(_account_dir "$name")

  if [ -n "$PRIMARY_AUTH_FILE" ] && ! _is_foundry_account "$acct_dir"; then
    # codex-kimi exemption: the kimi account on codex is API-key-backed
    # via the bundled LiteLLM proxy (MSH-647) — no auth.json file. The
    # KIMI_API_KEY lives in the proxy's env, not on disk in the acct dir.
    if [ "$CURRENT_PROVIDER" = "codex" ] && \
       { [ "$name" = "$HATS_KIMI_CODEX_ACCOUNT_NAME" ] || [ "$name" = "$HATS_KIMI_ACCOUNT_NAME" ]; }; then
      :  # codex-kimi (nurgle) is API-key-backed via the LiteLLM proxy; no OAuth file
    else
      [ -f "$(_credential_file "$name")" ] || die "Account '$name' has no credentials. $(_provider_add_failure_hint "$name")"
    fi
  fi
  # Log the swap BEFORE launching, because the provider CLI is long-running and
  # we want the event recorded even if the session is killed.
  #
  # ⚠ This comment previously claimed `_run_provider_command` "exec-chains into
  # the provider CLI, so anything after this line doesn't execute in the parent
  # shell." THAT WAS FALSE and it is worth stating plainly, because two seats
  # read this file on 2026-08-06 and reached opposite conclusions about whether
  # `hats swap` replaces the caller or forks. It FORKS:
  #
  #   - There is NO `exec` anywhere in swap's execution path. Every
  #     `_run_provider_command_<provider>` variant invokes the CLI as an ordinary
  #     child (`env ... claude "$@"`, `( ... kimi "$@" )`) and returns.
  #   - The JSON branch below is the proof: it captures the provider command's
  #     stdout, stderr AND exit code, which is only possible if the parent
  #     survives the call.
  #
  # This matters operationally, not just cosmetically. A caller that is already
  # a running agent cannot swap ITSELF by invoking this: the parent process
  # persists with its original CLAUDE_CONFIG_DIR baked in, so the result is a
  # SECOND live session rather than a replacement. Moving a live seat between
  # credentials is a rotation, not a swap.
  local meta harness provider_name
  meta=$(_credential_metadata "$name")
  harness="${meta%% *}"
  provider_name="${meta#* }"
  _verbose "info" "swap account=$name harness=$harness provider=$provider_name command=$RUNTIME_COMMAND env=$RUNTIME_ENV_VAR"
  [ "${HATS_VERBOSE:-0}" -gt 1 ] 2>/dev/null && _verbose "debug" "swap acct_dir=$acct_dir skip_flag=$(_skip_permissions_flag) args=$*"
  _log "INFO" "swap" "cmd" "swap" "account" "$name" "harness" "$harness" "provider_name" "$provider_name" "command" "$RUNTIME_COMMAND"
  _usage_record_swap "$name"
  _audit_log "swap" "account" "$name"
  if ! _refresh_if_needed "$name"; then
    local cfile info has_refresh=""
    cfile=$(_credential_file "$name")
    info=$(_token_info "$cfile" 2>/dev/null)
    local _key _val
    while IFS='=' read -r _key _val; do
      case "$_key" in
        refresh) has_refresh="$_val" ;;
      esac
    done <<< "$info"
    if [ "$has_refresh" = "True" ]; then
      log_warn "Token expired for '$name'; refresh failed. Re-authenticate with: $(_hats_cmd_prefix) add $name"
    else
      die "Token expired for '$name'. Re-authenticate with: $(_hats_cmd_prefix) add $name"
    fi
  fi
  if [ "${HATS_JSON:-0}" = "1" ]; then
    local stdout_file stderr_file rc start_ms end_ms duration_ms
    local json_skip_flag=""
    if _should_skip_permissions; then
      json_skip_flag=$(_skip_permissions_flag)
    fi
    stdout_file=$(mktemp "${TMPDIR:-/tmp}/hats-swap-stdout.XXXXXX")
    stderr_file=$(mktemp "${TMPDIR:-/tmp}/hats-swap-stderr.XXXXXX")
    rc=0
    start_ms=$(python3 -c 'import time; print(int(time.time()*1000))' 2>/dev/null || echo 0)
    _run_provider_command "$acct_dir" "$@" >"$stdout_file" 2>"$stderr_file" || rc=$?
    end_ms=$(python3 -c 'import time; print(int(time.time()*1000))' 2>/dev/null || echo "$start_ms")
    duration_ms=$((end_ms - start_ms))
    [ "$duration_ms" -lt 0 ] 2>/dev/null && duration_ms=0
    _usage_record_duration "$name" "$duration_ms"
    [ "$rc" -ne 0 ] && _usage_record_error "$name"
    python3 - "$name" "$harness" "$provider_name" "$RUNTIME_COMMAND" "$RUNTIME_ENV_VAR" "$acct_dir" "$rc" "$duration_ms" "$stdout_file" "$stderr_file" "$json_skip_flag" "$@" <<'PYEOF'
import json, sys
name, harness, provider, command, env_var, acct_dir, rc, duration_ms, stdout_path, stderr_path, skip_flag = sys.argv[1:12]
args = sys.argv[12:]
def read(path):
    try:
        return open(path, encoding="utf-8", errors="replace").read()
    except Exception:
        return ""
payload = {
    "account": name,
    "harness": harness,
    "provider": provider,
    "env_vars_set": [env_var] if env_var else [],
    "command": command,
    "args": ([skip_flag] if skip_flag else []) + args,
    "rc": int(rc),
    "duration_ms": int(duration_ms),
    "stdout": read(stdout_path),
    "stderr": read(stderr_path),
    "config_dir": acct_dir,
}
print(json.dumps(payload, indent=2, sort_keys=True))
PYEOF
    rm -f "$stdout_file" "$stderr_file"
    return "$rc"
  fi
  local start_ms end_ms duration_ms rc=0
  start_ms=$(python3 -c 'import time; print(int(time.time()*1000))' 2>/dev/null || echo 0)
  _run_provider_command "$acct_dir" "$@" || rc=$?
  end_ms=$(python3 -c 'import time; print(int(time.time()*1000))' 2>/dev/null || echo "$start_ms")
  duration_ms=$((end_ms - start_ms))
  [ "$duration_ms" -lt 0 ] 2>/dev/null && duration_ms=0
  _usage_record_duration "$name" "$duration_ms"
  [ "$rc" -ne 0 ] && _usage_record_error "$name"
  return "$rc"
}

cmd_flip() {
  # hats flip <agent> --to <harness> [--reason <r>] [--dry-run]
  # Cross-harness credential rotation per rotation-framework.md PR-1.
  local agent_name="" target_harness="" reason="" dry_run=0 json_mode=0
  local flip_start_ms flip_end_ms duration_ms
  # Portable millis: python3 works on both GNU/Linux and BSD/macOS.
  # `date +%s%3N` is GNU-only; `%N` is absent on BSD date.
  flip_start_ms=$(python3 -c 'import time; print(int(time.time()*1000))' 2>/dev/null || echo "0")

  # Parse positional + flags
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --to)      target_harness="$2"; shift 2 ;;
      --reason)  reason="$2"; shift 2 ;;
      --dry-run) dry_run=1; shift ;;
      --json)    json_mode=1; shift ;;
      --help|-h) _flip_usage; return 0 ;;
      --*)       die "Unknown flip flag: $1"; ;;
      *)
        if [ -z "$agent_name" ]; then
          agent_name="$1"
        else
          die "Usage: hats flip <agent> --to <harness> [--reason <r>] [--dry-run] [--json]"
        fi
        shift ;;
    esac
  done

  [ -z "$agent_name" ] && die "Usage: hats flip <agent> --to <harness> [--reason <r>] [--dry-run] [--json]"
  [ -z "$target_harness" ] && die "Missing --to <harness>. See 'hats flip --help'."
  [ "${HATS_JSON:-0}" = "1" ] && json_mode=1

  # Derive current harness/account from agent name via config.yaml
  local config_file="${HATS_DIR}/rotation/config.yaml"
  if [ ! -f "$config_file" ]; then
    die "Rotation config not found: $config_file (run 'hats rotation init' first)"
  fi

  # Resolve current harness/account from agent name pattern matching
  local current_harness="" current_account=""
  _flip_resolve_agent "$agent_name"
  current_harness="${_FLIP_RESOLVED_HARNESS:-}"
  current_account="${_FLIP_RESOLVED_ACCOUNT:-}"
  [ -z "$current_harness" ] && die "Could not resolve harness for agent '$agent_name'"
  [ -z "$current_account" ] && die "Could not resolve account for agent '$agent_name'"

  # Build fleet state from config.yaml + live status
  local fleet_state_json
  fleet_state_json=$(_flip_build_fleet_state "$config_file")
  # Prefer the legacy mapping when the account is in the catalog. For a
  # customized catalog, use its first account for the current harness.
  current_account=$(printf '%s' "$fleet_state_json" | python3 -c '
import json, sys
harness, preferred = sys.argv[1:]
accounts = [row["label"] for row in json.load(sys.stdin) if row["harness"] == harness]
print(preferred if preferred in accounts or not accounts else accounts[0])
' "$current_harness" "$current_account")

  # Call decision engine
  local decision_json decision_action decision_refused decision_reason decision_cited
  decision_json=$(
    python3 "${HATS_DIR}/rotation/decision.py" \
      --config "$config_file" \
      --agent-name "$agent_name" \
      --current-harness "$current_harness" \
      --current-account "$current_account" \
      --trigger manual \
      --target-harness "$target_harness" \
      --fleet-state "$fleet_state_json" \
      --json 2>/dev/null
  ) || true

  # Parse decision
  decision_refused=$(printf '%s' "$decision_json" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("refused",False))' 2>/dev/null || echo "false")
  if [ "$decision_refused" = "True" ] || [ "$decision_refused" = "true" ]; then
    decision_reason=$(printf '%s' "$decision_json" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("reason","unknown"))' 2>/dev/null || echo "unknown")
    decision_cited=$(printf '%s' "$decision_json" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("cited_rule","unknown"))' 2>/dev/null || echo "unknown")
    die "flip refused: $decision_reason (cited_rule=$decision_cited)"
  fi

  decision_action=$(printf '%s' "$decision_json" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("action","unknown"))' 2>/dev/null || echo "unknown")
  if [ "$decision_action" != "flip_cross_harness" ]; then
    decision_cited=$(printf '%s' "$decision_json" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("cited_rule","unknown"))' 2>/dev/null || echo "unknown")
    die "flip refused: action='$decision_action' (expected flip_cross_harness) cited_rule='$decision_cited'"
  fi

  local target_account
  target_account=$(printf '%s' "$decision_json" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("target_account",""))' 2>/dev/null || echo "")
  [ -z "$target_account" ] && die "flip refused: no healthy target account available in harness '$target_harness'"

  # Resolve harness -> provider dir mapping
  local from_dir to_dir
  from_dir=$(_flip_harness_dir "$current_harness")
  to_dir=$(_flip_harness_dir "$target_harness")
  [ -z "$from_dir" ] && die "Unknown harness: $current_harness"
  [ -z "$to_dir" ] && die "Unknown harness: $target_harness"

  # Memory rsync: projects/*/memory from source harness to target harness
  local event_id
  event_id="rot-$(_portable_date_iso)-$(openssl rand -hex 4 2>/dev/null || printf '%04x%04x' $RANDOM $RANDOM)"

  local rollback_dir="${HATS_DIR}/rotation/rollback"
  mkdir -p "$rollback_dir"

  local rollback_file="${rollback_dir}/${event_id}.yaml"

  # Build rollback plan BEFORE mutation
  cat > "$rollback_file" <<ROLLBACK
event_id: ${event_id}
reverse_action: flip_cross_harness
agent_name: ${agent_name}
from_harness: ${current_harness}
from_account: ${current_account}
to_harness: ${target_harness}
to_account: ${target_account}
reason: ${reason:-manual}
ROLLBACK

  if [ "$dry_run" -eq 1 ]; then
    if [ "$json_mode" -eq 1 ]; then
      python3 - "$agent_name" "$current_harness" "$current_account" "$target_harness" "$target_account" "$event_id" "$rollback_file" <<'PYJSON' 2>/dev/null || true
import sys, json
[agent, from_h, from_a, to_h, to_a, ev_id, rb_file] = sys.argv[1:]
print(json.dumps({"dry_run": True, "agent": agent, "from_harness": from_h, "from_account": from_a, "to_harness": to_h, "to_account": to_a, "event_id": ev_id, "rollback_plan": rb_file}))
PYJSON
    else
      echo "DRY RUN: would flip $agent_name"
      echo "  from: $current_harness / $current_account"
      echo "  to:   $target_harness / $target_account"
      echo "  rollback plan: $rollback_file"
      echo "  memory rsync: ${from_dir}/projects/* → ${to_dir}/projects/*"
    fi
    return 0
  fi

  # Perform memory rsync for all project workspaces
  if [ -d "${from_dir}/projects" ]; then
    for proj_mem in "${from_dir}/projects"/*/memory/; do
      [ -d "$proj_mem" ] || continue
      local proj_name proj_target_mem
      proj_name=$(basename "$(dirname "$proj_mem")")
      proj_target_mem="${to_dir}/projects/${proj_name}/memory"
      if [ -d "$proj_target_mem" ]; then
        rsync -a --delete "${proj_mem}" "${proj_target_mem}/" 2>/dev/null || \
          cp -r "${proj_mem}"* "${proj_target_mem}/" 2>/dev/null || \
          log_warn "memory rsync failed for ${proj_name}"
      fi
    done
  fi

  # Record the rotation event
  _audit_log "flip" "agent" "$agent_name" "from_harness" "$current_harness" "to_harness" "$target_harness" "to_account" "$target_account" "event_id" "$event_id"

  # Emit a structured rotation event for external consumers.
  flip_end_ms=$(python3 -c 'import time; print(int(time.time()*1000))' 2>/dev/null || echo "0")
  if [ "$flip_start_ms" -gt 0 ] && [ "$flip_end_ms" -gt 0 ]; then
    duration_ms=$((flip_end_ms - flip_start_ms))
  else
    duration_ms=0
  fi

  local event_dir="${HATS_DIR}/rotation/events"
  mkdir -p "$event_dir"
  local event_file="${event_dir}/${event_id}.json"

  python3 - "$event_file" "$event_id" "$agent_name" "$current_harness" "$current_account" "$target_harness" "$target_account" "${reason:-manual}" "$duration_ms" "$rollback_file" <<'PYEVENT' 2>/dev/null || true
import sys, json, datetime

event_file = sys.argv[1]
[event_id, agent_name, from_harness, from_account,
 to_harness, to_account, reason, duration_ms, rollback_file] = sys.argv[2:]

event = {
    "ts": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "event_id": event_id,
    "agent_name": agent_name,
    "agent_id_before": None,
    "agent_id_after": None,
    "from_harness": from_harness,
    "from_account": from_account,
    "to_harness": to_harness,
    "to_account": to_account,
    "trigger": "manual",
    "decision_rule": "manual-operator-flip",
    "outcome": "success",
    "duration_ms": int(duration_ms),
    "rollback_plan_id": event_id,
    "reason": reason,
}

with open(event_file, "w") as f:
    json.dump(event, f, indent=2)
    f.write("\n")
PYEVENT

  if [ "$json_mode" -eq 1 ]; then
    python3 - "$agent_name" "$current_harness" "$current_account" "$target_harness" "$target_account" "$event_id" "$rollback_file" "$event_file" "$duration_ms" <<'PYJSON' 2>/dev/null || true
import sys, json
[agent, from_h, from_a, to_h, to_a, ev_id, rb_file, ev_file, dur_ms] = sys.argv[1:]
print(json.dumps({"flipped": True, "agent": agent, "from_harness": from_h, "from_account": from_a, "to_harness": to_h, "to_account": to_a, "event_id": ev_id, "rollback_plan": rb_file, "event_file": ev_file, "duration_ms": int(dur_ms)}))
PYJSON
  else
    echo "Flipped $agent_name: $current_harness/$current_account → $target_harness/$target_account"
    echo "Rollback plan: $rollback_file"
    echo "Event ID: $event_id"
    echo "Event: $event_file"
  fi
}

_flip_usage() {
  cat <<'EOF'
Usage: hats flip <agent> --to <harness> [--reason <reason>] [--dry-run]

Cross-harness credential rotation for mesh agents.

Flags:
  --to <harness>       Target harness: claude-code | codex | claude-via-kimi-anthropic
  --reason <text>      Human-readable reason for the rotation
  --dry-run            Show what would happen without executing
  --json               Machine-readable JSON output
  --help               Show this help

Examples:
  hats flip ops-coordinator --to codex --reason "weekly quota hit"
  hats flip content-team-author --to claude-via-kimi-anthropic --dry-run
  hats flip ops-coordinator --to codex --json | jq '.'

Trust-tier enforcement (B-20):
  rotation/config.yaml defines which accounts each trust tier can access.
  The example policy grants access to Kimi only to content-tier agents.
EOF
}

# Resolve legacy agent name mappings for existing rotation installations.
_flip_resolve_agent() {
  local agent_name="$1"
  _FLIP_RESOLVED_HARNESS=""
  _FLIP_RESOLVED_ACCOUNT=""

  case "$agent_name" in
    praetor|praetor-*)
      _FLIP_RESOLVED_HARNESS="claude-code"
      _FLIP_RESOLVED_ACCOUNT="shannon"
      ;;
    hats-lead|hats-eng*)
      _FLIP_RESOLVED_HARNESS="claude-code"
      _FLIP_RESOLVED_ACCOUNT="debussy"
      ;;
    lumilingua-*|*-content*|*-canary*|*-research*)
      _FLIP_RESOLVED_HARNESS="claude-code"
      _FLIP_RESOLVED_ACCOUNT="monet"
      ;;
    dominion-*)
      _FLIP_RESOLVED_HARNESS="claude-code"
      _FLIP_RESOLVED_ACCOUNT="shannon"
      ;;
    agent-ops|*-infra)
      _FLIP_RESOLVED_HARNESS="claude-code"
      _FLIP_RESOLVED_ACCOUNT="shannon"
      ;;
    *)
      _FLIP_RESOLVED_HARNESS="claude-code"
      _FLIP_RESOLVED_ACCOUNT="monet"
      ;;
  esac
}

# Build fleet state JSON from config.yaml account catalog
_flip_build_fleet_state() {
  local config_file="$1"
  # Extract account labels + harnesses, mark all as active for the decision engine
  python3 -c '
import sys, re
config = open(sys.argv[1]).read()
in_acct = False
current = {}
accounts = []
for line in config.splitlines():
    s = line.strip()
    if s == "accounts:":
        in_acct = True
        continue
    if not in_acct:
        continue
    if s.startswith("-"):
        if current:
            accounts.append(current)
        current = {}
        m = re.match(r"-\s+(\w+):\s*(.+)", s)
        if m:
            current[m.group(1)] = m.group(2).strip()
    elif s and not s.startswith("#"):
        m = re.match(r"(\w+):\s*(.+)", s)
        if m:
            current[m.group(1)] = m.group(2).strip()
if current:
    accounts.append(current)

import json
result = []
for a in accounts:
    result.append({
        "label": a.get("label", "?"),
        "harness": a.get("harness", "?"),
        "current_state": a.get("current_state", "active")
    })
print(json.dumps(result))
' "$config_file"
}

# Map harness name to ~/.hats provider directory
_flip_harness_dir() {
  case "$1" in
    claude-code)               echo "${HATS_DIR}/claude" ;;
    claude-via-kimi-anthropic) echo "${HATS_DIR}/claude" ;;
    codex)                     echo "${HATS_DIR}/codex" ;;
    codex-via-kimi-openai)     echo "${HATS_DIR}/codex" ;;
    *)                         echo "" ;;
  esac
}

cmd_link() {
  local name="${1:-}" resource="${2:-}"
  [ -z "$name" ] || [ -z "$resource" ] && die "Usage: $(_hats_cmd_prefix) link <account> <resource>"

  _account_exists "$name" || die "Account '$name' not found."
  if [ "${HATS_JSON:-0}" = "1" ]; then
    _link_resource "$name" "$resource" >/dev/null
    python3 - "$CURRENT_PROVIDER" "$name" "$resource" "$(_account_dir "$name")/$resource" "$BASE_DIR/$resource" <<'PYEOF'
import json, sys
provider, account, resource, account_path, base_path = sys.argv[1:6]
print(json.dumps({
    "provider": provider,
    "account": account,
    "resource": resource,
    "linked": True,
    "account_path": account_path,
    "base_path": base_path,
}, sort_keys=True))
PYEOF
  else
    _link_resource "$name" "$resource"
  fi
  _audit_log "link" "account" "$name" "resource" "$resource"
}

cmd_unlink() {
  local name="${1:-}" resource="${2:-}"
  [ -z "$name" ] || [ -z "$resource" ] && die "Usage: $(_hats_cmd_prefix) unlink <account> <resource>"

  _account_exists "$name" || die "Account '$name' not found."
  if [ "${HATS_JSON:-0}" = "1" ]; then
    _unlink_resource "$name" "$resource" >/dev/null
    python3 - "$CURRENT_PROVIDER" "$name" "$resource" "$(_account_dir "$name")/$resource" <<'PYEOF'
import json, sys
provider, account, resource, account_path = sys.argv[1:5]
print(json.dumps({
    "provider": provider,
    "account": account,
    "resource": resource,
    "linked": False,
    "account_path": account_path,
}, sort_keys=True))
PYEOF
  else
    _unlink_resource "$name" "$resource"
  fi
  _audit_log "unlink" "account" "$name" "resource" "$resource"
}

cmd_status() {
  local name="${1:-}"

  if [ "${HATS_JSON:-0}" = "1" ]; then
    if [ -z "$name" ]; then
      local rows=()
      local acct
      for acct in $(_accounts); do
        rows+=("$(_status_json_one "$acct")")
      done
      printf '[%s]\n' "$(IFS=,; echo "${rows[*]+${rows[*]}}")"
      return 0
    fi
    _status_json_one "$name"
    return 0
  fi

  if [ -z "$name" ]; then
    for acct in $(_accounts); do
      cmd_status "$acct"
      echo ""
    done
    return
  fi

  _account_exists "$name" || die "Account '$name' not found."

  local acct_dir default
  acct_dir=$(_account_dir "$name")
  default=$(_default_account)

  local label="$name"
  [ "$name" = "$default" ] && label="$name (default)"

  echo "Provider: $CURRENT_PROVIDER"
  echo "Account: $label"
  echo "Directory: $acct_dir/"
  echo ""

  echo "  ISOLATED (account-specific):"
  local shown=false
  local item
  for item in "$acct_dir"/* "$acct_dir"/.*; do
    [ -e "$item" ] || [ -L "$item" ] || continue
    local bn
    bn=$(basename "$item")
    [[ "$bn" == "." || "$bn" == ".." ]] && continue
    if _is_isolated "$bn"; then
      echo "    $bn"
      shown=true
    fi
  done
  [ "$shown" = false ] && echo "    (none)"

  local has_diverged=false
  for item in "$acct_dir"/* "$acct_dir"/.*; do
    [ -e "$item" ] || [ -L "$item" ] || continue
    local bn
    bn=$(basename "$item")
    [[ "$bn" == "." || "$bn" == ".." ]] && continue
    _is_isolated "$bn" && continue

    if [ ! -L "$item" ]; then
      if [ "$has_diverged" = false ]; then
        echo ""
        echo "  DIVERGED (account-specific, was unlinked):"
        has_diverged=true
      fi
      echo "    $bn"
    fi
  done

  echo ""
  echo "  LINKED (shared with base):"
  local linked_any=false
  for item in "$acct_dir"/* "$acct_dir"/.*; do
    [ -e "$item" ] || [ -L "$item" ] || continue
    local bn
    bn=$(basename "$item")
    [[ "$bn" == "." || "$bn" == ".." ]] && continue
    _is_isolated "$bn" && continue

    if [ -L "$item" ]; then
      linked_any=true
      local base_item="$BASE_DIR/$bn"
      if [ -L "$base_item" ]; then
        local final_target
        final_target=$(readlink "$base_item")
        echo "    $bn  ->  base/$bn  ->  $final_target"
      else
        echo "    $bn  ->  base/$bn"
      fi
    fi
  done
  [ "$linked_any" = false ] && echo "    (none)"
  # Explicit rc=0: when linked_any=true the previous `[ false ] && echo` short-
  # circuits to rc=1, which would leak out as the function's return code under
  # `set -e` callers. Normal `hats status` on a typical account always has
  # linked resources, so without this the happy path returned rc=1.
  return 0
}

_status_json_one() {
  local name="$1"
  _account_exists "$name" || die "Account '$name' not found."
  local acct_dir default meta harness provider_name
  acct_dir=$(_account_dir "$name")
  default=$(_default_account)
  meta=$(_credential_metadata "$name")
  harness="${meta%% *}"
  provider_name="${meta#* }"

  local isolated=() diverged=() linked=()
  local item bn target
  for item in "$acct_dir"/* "$acct_dir"/.*; do
    [ -e "$item" ] || [ -L "$item" ] || continue
    bn=$(basename "$item")
    [[ "$bn" == "." || "$bn" == ".." ]] && continue
    if _is_isolated "$bn"; then
      isolated+=("$bn")
    elif [ -L "$item" ]; then
      target=$(readlink "$item" 2>/dev/null || true)
      linked+=("$bn=$target")
    elif [ "$bn" = "harness" ] || [ "$bn" = "provider" ]; then
      linked+=("$bn=")
    else
      diverged+=("$bn")
    fi
  done

  # Bash 3.2 + set -u: empty-array expansion errors. Guard with
  # ${arr[*]+...} — empty array → empty string, non-empty → joined.
  python3 - "$name" "$CURRENT_PROVIDER" "$harness" "$provider_name" "$acct_dir" "$( [ "$name" = "$default" ] && echo true || echo false )" "${isolated[*]+${isolated[*]}}" "${diverged[*]+${diverged[*]}}" "${linked[*]+${linked[*]}}" <<'PYEOF'
import json, sys
name, provider_key, harness, provider, directory, is_default, isolated_s, diverged_s, linked_s = sys.argv[1:10]
linked = []
for item in linked_s.split():
    if "=" in item:
        n, t = item.split("=", 1)
    else:
        n, t = item, ""
    linked.append({"name": n, "target": t})
print(json.dumps({
    "name": name,
    "provider_key": provider_key,
    "harness": harness,
    "provider": provider,
    "directory": directory,
    "default": is_default == "true",
    "isolated": isolated_s.split() if isolated_s else [],
    "diverged": diverged_s.split() if diverged_s else [],
    "linked": linked,
}, sort_keys=True))
PYEOF
}

_rotation_find_script() {
  # Locate rotation/*.py relative to this script (repo) or HATS_DIR (installed).
  local script_dir
  script_dir="$(cd "$(dirname "$0")" && pwd)"
  if [ -f "$script_dir/rotation/$1" ]; then
    echo "$script_dir/rotation/$1"
  elif [ -f "${HATS_DIR}/rotation/$1" ]; then
    echo "${HATS_DIR}/rotation/$1"
  else
    echo "Error: rotation/$1 not found (looked in $script_dir/rotation and ${HATS_DIR}/rotation)" >&2
    exit 1
  fi
}

cmd_rotation() {
  local subcmd="${1:-}"
  case "$subcmd" in
    init)
      _rotation_init
      ;;
    status)
      shift
      python3 "$(_rotation_find_script pool_status.py)" "$@"
      ;;
    log)
      _rotation_log "${2:-}"
      ;;
    rollback)
      _rotation_rollback "${2:-}"
      ;;
    emit)
      shift
      python3 "$(_rotation_find_script emit_event.py)" "$@"
      ;;
    help|--help|-h|"")
      _rotation_usage
      ;;
    *)
      die "Unknown rotation subcommand: $subcmd. See 'hats rotation help'."
      ;;
  esac
}

_rotation_init() {
  local rot_dir="${HATS_DIR}/rotation"
  mkdir -p "$rot_dir"
  local installed=()
  local existing=()
  # Renamed from `warnings` to avoid shellcheck SC2178/SC2128 cross-function
  # confusion with cmd_doctor's scalar `warnings` counter (same script,
  # different scope, but shellcheck's scope tracking can't distinguish).
  local warning_lines=()

  local script_dir
  script_dir="$(cd "$(dirname "$0")" && pwd)"

  # Copy config.yaml if not present
  if [ ! -f "$rot_dir/config.yaml" ]; then
    if [ -f "$script_dir/rotation/config.yaml" ]; then
      cp "$script_dir/rotation/config.yaml" "$rot_dir/config.yaml"
      installed+=("config.yaml")
      [ "${HATS_JSON:-0}" = "1" ] || echo "Installed rotation/config.yaml"
    else
      warning_lines+=("source rotation/config.yaml not found at $script_dir/rotation/config.yaml")
      [ "${HATS_JSON:-0}" = "1" ] || echo "Warning: source rotation/config.yaml not found at $script_dir/rotation/config.yaml" >&2
    fi
  else
    existing+=("config.yaml")
    [ "${HATS_JSON:-0}" = "1" ] || echo "rotation/config.yaml already exists at $rot_dir/config.yaml"
  fi

  # Copy decision.py if not present
  if [ ! -f "$rot_dir/decision.py" ]; then
    if [ -f "$script_dir/rotation/decision.py" ]; then
      cp "$script_dir/rotation/decision.py" "$rot_dir/decision.py"
      installed+=("decision.py")
      [ "${HATS_JSON:-0}" = "1" ] || echo "Installed rotation/decision.py"
    else
      warning_lines+=("source rotation/decision.py not found at $script_dir/rotation/decision.py")
      [ "${HATS_JSON:-0}" = "1" ] || echo "Warning: source rotation/decision.py not found at $script_dir/rotation/decision.py" >&2
    fi
  else
    existing+=("decision.py")
    [ "${HATS_JSON:-0}" = "1" ] || echo "rotation/decision.py already exists at $rot_dir/decision.py"
  fi

  # Copy events.schema.json if not present
  if [ ! -f "$rot_dir/events.schema.json" ]; then
    if [ -f "$script_dir/rotation/events.schema.json" ]; then
      cp "$script_dir/rotation/events.schema.json" "$rot_dir/events.schema.json"
      installed+=("events.schema.json")
      [ "${HATS_JSON:-0}" = "1" ] || echo "Installed rotation/events.schema.json"
    else
      warning_lines+=("source rotation/events.schema.json not found at $script_dir/rotation/events.schema.json")
      [ "${HATS_JSON:-0}" = "1" ] || echo "Warning: source rotation/events.schema.json not found at $script_dir/rotation/events.schema.json" >&2
    fi
  else
    existing+=("events.schema.json")
    [ "${HATS_JSON:-0}" = "1" ] || echo "rotation/events.schema.json already exists at $rot_dir/events.schema.json"
  fi

  # Create events directory
  mkdir -p "$rot_dir/events" "$rot_dir/rollback"
  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "$rot_dir" "$(IFS=,; echo "${installed[*]+${installed[*]}}")" "$(IFS=,; echo "${existing[*]+${existing[*]}}")" "$(IFS=$'\n'; echo "${warning_lines[*]+${warning_lines[*]}}")" <<'PYEOF'
import json, sys
rot_dir, installed_s, existing_s, warnings_s = sys.argv[1:]
split_comma = lambda s: [x for x in s.split(",") if x]
warnings = [x for x in warnings_s.splitlines() if x]
print(json.dumps({
    "rotation_dir": rot_dir,
    "initialized": True,
    "installed": split_comma(installed_s),
    "existing": split_comma(existing_s),
    "warnings": warnings,
}, sort_keys=True))
PYEOF
    return
  fi
  echo ""
  echo "Done. Rotation framework initialized at $rot_dir"
  echo "Edit $rot_dir/config.yaml to customize accounts, trust tiers, and decision rules."
}

_rotation_usage() {
  cat <<'EOF'
Usage: hats rotation <subcommand> [args]

Credential rotation governance for the mesh republic.

Subcommands:
  init                 Initialize rotation framework (copy config + decision engine)
  status               Pool health report (accounts, quotas, readiness)
                       --json for machine-readable output
  log [event_id]       Show rotation event history, or details for one event
  rollback <event_id>  Execute rollback plan for a rotation event
  emit [--dry-run] [--latest]  Emit queued rotation events to mesh
  help                 Show this help

Examples:
  hats rotation init
  hats rotation status
  hats rotation status --json
  hats rotation log
  hats rotation rollback rot-20260422-120000-a1b2c3d4
  hats rotation emit --latest         # emit most recent event
  hats rotation emit --dry-run        # validate without moving files
EOF
}

_rotation_log() {
  local event_id="${1:-}"
  local rollback_dir="${HATS_DIR}/rotation/rollback"

  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "$rollback_dir" "$event_id" <<'PYEOF'
import json, os, sys
rollback_dir, event_id = sys.argv[1:]

def parse_yaml(path):
    data = {"path": path}
    try:
        with open(path, encoding="utf-8") as f:
            for raw in f:
                line = raw.strip()
                if not line or line.startswith("#") or ":" not in line:
                    continue
                key, value = line.split(":", 1)
                data[key.strip()] = value.strip().strip('"').strip("'")
    except FileNotFoundError:
        return None
    if "event_id" not in data:
        data["event_id"] = os.path.splitext(os.path.basename(path))[0]
    return data

if not os.path.isdir(rollback_dir):
    print(json.dumps({"events": []}, sort_keys=True))
    raise SystemExit(0)

if event_id:
    path = os.path.join(rollback_dir, f"{event_id}.yaml")
    data = parse_yaml(path)
    if data is None:
        print(json.dumps({"error": f"Event not found: {event_id}", "rc": 1}, sort_keys=True))
        raise SystemExit(1)
    print(json.dumps(data, sort_keys=True))
    raise SystemExit(0)

events = []
for name in sorted(os.listdir(rollback_dir)):
    if name.startswith("rot-") and name.endswith(".yaml"):
        data = parse_yaml(os.path.join(rollback_dir, name))
        if data:
            events.append(data)
print(json.dumps({"events": events}, sort_keys=True))
PYEOF
    return
  fi

  if [ ! -d "$rollback_dir" ]; then
    echo "No rotation events recorded yet."
    return 0
  fi

  if [ -n "$event_id" ]; then
    local file="${rollback_dir}/${event_id}.yaml"
    if [ -f "$file" ]; then
      cat "$file"
    else
      die "Event not found: $event_id"
    fi
    return 0
  fi

  # List all events (shellcheck SC2045: glob instead of ls)
  local event
  for event in "${rollback_dir}"/rot-*.yaml; do
    [ -e "$event" ] || continue
    [ -f "$event" ] || continue
    local basename ev_id agent from_harness to_harness
    basename=$(basename "$event" .yaml)
    ev_id="$basename"
    agent=$(grep '^agent_name:' "$event" 2>/dev/null | sed 's/.*: *//' || echo "?")
    from_harness=$(grep '^from_harness:' "$event" 2>/dev/null | sed 's/.*: *//' || echo "?")
    to_harness=$(grep '^to_harness:' "$event" 2>/dev/null | sed 's/.*: *//' || echo "?")
    printf '%s  %s  %s → %s  (%s)\n' "$ev_id" "$agent" "$from_harness" "$to_harness" "$event"
  done
}

_rotation_rollback() {
  local event_id="${1:-}"
  [ -z "$event_id" ] && die "Usage: hats rotation rollback <event_id>"

  local rollback_dir="${HATS_DIR}/rotation/rollback"
  local file="${rollback_dir}/${event_id}.yaml"
  [ -f "$file" ] || die "Rollback plan not found: $event_id"

  local agent_name from_harness from_account to_harness to_account
  agent_name=$(grep '^agent_name:' "$file" 2>/dev/null | sed 's/.*: *//' || echo "")
  from_harness=$(grep '^from_harness:' "$file" 2>/dev/null | sed 's/.*: *//' || echo "")
  from_account=$(grep '^from_account:' "$file" 2>/dev/null | sed 's/.*: *//' || echo "")
  to_harness=$(grep '^to_harness:' "$file" 2>/dev/null | sed 's/.*: *//' || echo "")
  to_account=$(grep '^to_account:' "$file" 2>/dev/null | sed 's/.*: *//' || echo "")

  [ -z "$agent_name" ] && die "Rollback plan missing agent_name"
  [ -z "$from_harness" ] && die "Rollback plan missing from_harness"

  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "$event_id" "$agent_name" "$from_harness" "$from_account" "$to_harness" "$to_account" "hats flip $agent_name --to $from_harness --reason \"rollback:$event_id\"" <<'PYEOF'
import json, sys
event_id, agent, from_harness, from_account, to_harness, to_account, command = sys.argv[1:]
print(json.dumps({
    "event_id": event_id,
    "agent": agent,
    "from_harness": from_harness,
    "from_account": from_account,
    "to_harness": to_harness,
    "to_account": to_account,
    "command": command,
}, sort_keys=True))
PYEOF
    return
  fi

  echo "Rollback plan for $event_id:"
  echo "  Reverse flip $agent_name"
  echo "  from: $to_harness / $to_account"
  echo "  to:   $from_harness / $from_account"
  echo ""
  echo "To execute, run:"
  echo "  hats flip $agent_name --to $from_harness --reason \"rollback:$event_id\""
}

cmd_universal_shell_init() {
  if [ "${HATS_JSON:-0}" = "1" ]; then
    local outputs=()
    for provider in claude codex opencode kimi kimi-cli; do
      local accounts
      accounts=$(_accounts_for_provider "$provider")
      [ -n "$accounts" ] || continue
      _configure_provider "$provider"
      outputs+=("$(cmd_shell_init "$@")")
    done
    printf '%s\n' "${outputs[@]}" | python3 -c 'import json,sys; print(json.dumps({"providers":[json.loads(line) for line in sys.stdin if line.strip()]}, sort_keys=True))'
    return
  fi

  for provider in claude codex opencode kimi kimi-cli; do
    local accounts
    accounts=$(_accounts_for_provider "$provider")
    [ -n "$accounts" ] || continue
    _configure_provider "$provider"
    cmd_shell_init "$@"
  done
}

_shell_init_function_name() {
  local provider="$1" name="$2"
  case "$provider" in
    codex)    echo "codex_$name" ;;
    opencode) echo "opencode_$name" ;;
    kimi)
      [ "$name" = "$HATS_KIMI_ACCOUNT_NAME" ] && echo "kimi" || echo "kimi_$name"
      ;;
    kimi-cli)
      [ "$name" = "$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME" ] && echo "kimi-cli" || echo "kimi-cli_$name"
      ;;
    *)        echo "$name" ;;
  esac
}

_shell_init_function_kind() {
  local provider="$1" name="$2"
  if [ "$provider" = "codex" ] && \
     { [ "$name" = "$HATS_KIMI_CODEX_ACCOUNT_NAME" ] || [ "$name" = "$HATS_KIMI_ACCOUNT_NAME" ]; }; then
    echo "codex_kimi_backend_alias"
  elif [ "$provider" = "kimi" ]; then
    echo "kimi_backend_alias"
  elif [ "$provider" = "kimi-cli" ]; then
    echo "kimi_cli_native"
  elif [ "$provider" = "claude" ] && [ "$name" = "$HATS_KIMI_ACCOUNT_NAME" ]; then
    echo "kimi_backend_alias"
  elif [ "$provider" = "claude" ] && _claude_uses_oauth_token_file; then
    echo "claude_oauth_token"
  elif [ "$provider" = "codex" ]; then
    echo "codex_file_auth"
  else
    echo "generic"
  fi
}

cmd_shell_init() {
  local extra_args=""
  local skip_explicit=0
  local arg
  for arg in "$@"; do
    case "$arg" in
      --skip-permissions)
        extra_args=" $(_skip_permissions_flag)"
        skip_explicit=1
        ;;
      --no-skip-permissions)
        extra_args=""
        skip_explicit=1
        ;;
    esac
  done

  # Default yolo: inject skip flag unless explicitly opted out.
  if [ "$skip_explicit" -eq 0 ] && _should_skip_permissions; then
    extra_args=" $(_skip_permissions_flag)"
  fi

  if [ "${HATS_JSON:-0}" = "1" ]; then
    local rows=()
    for name in $(_accounts); do
      local acct_dir fn_name kind
      acct_dir=$(_account_dir "$name")
      fn_name=$(_shell_init_function_name "$CURRENT_PROVIDER" "$name")
      kind=$(_shell_init_function_kind "$CURRENT_PROVIDER" "$name")
      local account_extra_args="$extra_args"
      if [ "$CURRENT_PROVIDER" = "kimi-cli" ] && [ -n "$account_extra_args" ]; then
        account_extra_args=" $(_kimi_cli_default_permission_flag "$acct_dir")"
      fi
      rows+=("$(python3 - "$name" "$acct_dir" "$fn_name" "$kind" "$RUNTIME_COMMAND" "$RUNTIME_ENV_VAR" "$account_extra_args" <<'PYEOF'
import json, sys
account, account_dir, function_name, kind, command, env_var, extra_args = sys.argv[1:]
print(json.dumps({
    "account": account,
    "account_dir": account_dir,
    "function": function_name,
    "kind": kind,
    "runtime_command": command,
    "runtime_env_var": env_var,
    "extra_args": extra_args.strip(),
}))
PYEOF
)")
    done
    local rows_blob
    rows_blob=$(printf '%s\n' ${rows[@]+"${rows[@]}"})
    python3 - "$CURRENT_PROVIDER" "$PROVIDER_TITLE" "$RUNTIME_COMMAND" "$RUNTIME_ENV_VAR" "$extra_args" "$rows_blob" <<'PYEOF'
import json, sys
provider, title, command, env_var, extra_args, rows_blob = sys.argv[1:]
functions = [json.loads(line) for line in rows_blob.splitlines() if line.strip()]
print(json.dumps({
    "provider": provider,
    "title": title,
    "runtime_command": command,
    "runtime_env_var": env_var,
    "skip_permissions": bool(extra_args.strip()),
    "extra_args": extra_args.strip(),
    "functions": functions,
}, sort_keys=True))
PYEOF
    return
  fi

  cat <<HEADER
# Generated by hats shell-init for $CURRENT_PROVIDER
# Native permissions apply by default. Use --skip-permissions to override.
# Add to your shell config:
#   eval "\$($(_hats_cmd_prefix) shell-init)"
HEADER

  if [ "$CURRENT_PROVIDER" = "claude" ]; then
    echo "#   eval \"\$(hats claude shell-init --skip-permissions)\"  # to auto-skip permission prompts"
  fi
  echo ""

  for name in $(_accounts); do
    local acct_dir
    acct_dir=$(_account_dir "$name")
    local fn_name
    fn_name=$(_shell_init_function_name "$CURRENT_PROVIDER" "$name")
    # MSH-1494: claude OAuth shell-fns self-ensure the relay-mesh MCP entry
    # before launching, so SPAWNED agents (provision/lifecycle launch via these
    # fns, NOT `hats swap`) come up on-mesh too — not just `hats swap`. Defensive:
    # no-op if hats is off PATH. Empty for non-claude / the kimi-on-claude
    # account (api-key path seeds mcpServers via `hats kimi _approve_key`).
    local _mcp_ensure=""
    if [ "$CURRENT_PROVIDER" = "claude" ] && [ "$name" != "$HATS_KIMI_ACCOUNT_NAME" ]; then
      _mcp_ensure="command -v hats >/dev/null 2>&1 && hats claude ensure-mcp $name >/dev/null 2>&1 || true"
    fi
    if _is_foundry_account "$acct_dir"; then
      local permissions_flag="--no-skip-permissions"
      [ -z "$extra_args" ] || permissions_flag="--skip-permissions"
      cat <<FOUNDRYFN
unalias -- ${fn_name} 2>/dev/null || true
function ${fn_name} { ( command hats ${CURRENT_PROVIDER} swap ${permissions_flag} "$name" -- "\$@" ); }
FOUNDRYFN
    elif [ "$CURRENT_PROVIDER" = "codex" ] && \
       { [ "$name" = "$HATS_KIMI_CODEX_ACCOUNT_NAME" ] || [ "$name" = "$HATS_KIMI_ACCOUNT_NAME" ]; }; then
      # Kimi codex backend-alias — OpenAI-compatible endpoint. Unlike
      # claude-kimi, codex does NOT honor OPENAI_BASE_URL env var
      # (verified by strings-grep of the codex binary — 0 hits); the
      # base URL lives in $acct_dir/config.toml under
      # [model_providers.kimi]. Only the API key is inline-prefixed on
      # the codex invocation. Do NOT "fix" this by adding a spurious
      # OPENAI_BASE_URL export — codex will ignore it.
      cat <<KIMICODEXFN

# Kimi codex backend-alias function — see 'hats codex kimi --help'.
# Post-MSH-647: codex talks to the bundled LiteLLM proxy on
# 127.0.0.1, NOT directly to Kimi. The PROXY holds the KIMI_API_KEY
# (fetched from Infisical at 'hats codex kimi proxy start'); the shell
# function only ensures the proxy is alive before invoking codex.
# OPENAI_API_KEY is a placeholder — proxy binds 127.0.0.1 and does
# not validate auth.
unalias -- ${fn_name} 2>/dev/null || true
function ${fn_name} {
  # Auto-restore the codex-kimi config.toml + litellm.yaml if either is
  # absent. Covers operator cleanup / reinstall / manual edits.
  if ! grep -q '^model_provider[[:space:]]*=[[:space:]]*"kimi"' "$acct_dir/config.toml" 2>/dev/null \\
     || ! grep -q '^\\[model_providers\\.kimi\\]' "$acct_dir/config.toml" 2>/dev/null \\
     || [ ! -f "$acct_dir/litellm.yaml" ]; then
    $(_hats_cmd_prefix_of "codex") kimi init >/dev/null 2>&1 || {
      echo "kimi: hats codex kimi init failed — codex may not pick up the kimi provider" >&2
    }
  fi
  # Auto-start the LiteLLM proxy if not already running. Idempotent —
  # no-op when alive. Opt-out: HATS_KIMI_CODEX_NO_AUTOSTART=1.
  if [ "\${HATS_KIMI_CODEX_NO_AUTOSTART:-0}" != "1" ]; then
    if ! $(_hats_cmd_prefix_of "codex") kimi proxy status >/dev/null 2>&1; then
      echo "hats: starting bundled LiteLLM proxy for codex-kimi..." >&2
      $(_hats_cmd_prefix_of "codex") kimi proxy start >&2 || {
        echo "kimi: codex-kimi proxy failed to start — run 'hats codex kimi doctor'" >&2
        return 1
      }
    fi
  fi
  (
    unset OPENAI_API_KEY CODEX_API_KEY
    CODEX_HOME="$acct_dir" \\
    OPENAI_API_KEY="hats-kimi-proxy-localhost" \\
      $RUNTIME_COMMAND -c 'cli_auth_credentials_store="file"' "\$@"
  )
}
KIMICODEXFN
    elif [ "$CURRENT_PROVIDER" = "codex" ]; then
      # Per-pane CODEX_HOME isolation (D-12 / codex session-collision fix).
      # When the operator is in tmux, derive a per-pane spawn dir under
      # \$acct_dir/.spawns/<pane> with shared files (auth.json, config.toml,
      # plugins/, prompts/, rules/, skills/, memories/) symlinked in.
      # Volatile state (state.sqlite, sessions/, logs/) is per-pane.
      # Opt-out: HATS_CODEX_ISOLATE_SESSION=0.
      cat <<CODEXFN
unalias -- ${fn_name} 2>/dev/null || true
function ${fn_name} {
  local _codex_home="$acct_dir"
  if [ -n "\${TMUX_PANE:-}" ] && [ "\${HATS_CODEX_ISOLATE_SESSION:-1}" != "0" ]; then
    local _key="\${TMUX_PANE#%}"
    _key=\${_key:-default}
    _key=\$(printf '%s' "\$_key" | tr -c '[:alnum:]_-' '_')
    local _sd="$acct_dir/.spawns/\$_key"
    if mkdir -p "\$_sd" 2>/dev/null; then
      local _f
      for _f in auth.json config.toml installation_id version.json \\
                .personality_migration plugins prompts rules skills memories; do
        if [ -e "$acct_dir/\$_f" ] || [ -L "$acct_dir/\$_f" ]; then
          ln -sfn "$acct_dir/\$_f" "\$_sd/\$_f" 2>/dev/null || true
        fi
      done
      _codex_home="\$_sd"
    fi
  fi
  ( env $(_hats_scrub_env_flags codex) $RUNTIME_ENV_VAR="\$_codex_home" $RUNTIME_COMMAND -c 'cli_auth_credentials_store="file"'${extra_args} "\$@" )
}
CODEXFN
    elif [ "$CURRENT_PROVIDER" = "kimi-cli" ]; then
      # Native kimi-code agent (MSH-1432) — OAuth. The emitted function points
      # KIMI_CODE_HOME at this account's isolated dir so the kimi binary reads
      # that account's config.toml + OAuth credentials (credentials/kimi-code.json)
      # and refreshes the token itself. No Infisical, no api-key env-injection.
      local _kimi_extra_args="$extra_args"
      if [ -n "$_kimi_extra_args" ]; then
        _kimi_extra_args=" $(_kimi_cli_default_permission_flag "$acct_dir")"
      fi
      cat <<KIMICLIFN

# Kimi-Code native function — see 'hats kimi-cli --help'. OAuth; credentials in
# <acct>/credentials/kimi-code.json. Authenticate via 'hats kimi-cli add ${name}'.
unalias -- ${fn_name} 2>/dev/null || true
function ${fn_name} {
  local _permission_args=(${_kimi_extra_args})
  local _continue_permission_args=(\${_permission_args[@]+"\${_permission_args[@]}"})
  local _permission_arg
  for _permission_arg in "\$@"; do
    case "\$_permission_arg" in
      -y|--yolo|--yes|--auto-approve|--auto)
        _permission_args=(); _continue_permission_args=("\$_permission_arg"); break ;;
      --) break ;;
    esac
  done
  # Bare \`${fn_name}\` opens kimi-code's interactive REPL at a TTY. \`-p/--prompt\`
  # runs one prompt non-interactively and exits; to match claude-code's
  # boot-prompt-then-stay-interactive model, chain into \`kimi -C\` (continue
  # last session in cwd) after a clean one-shot. Same session, now interactive.
  local _has_prompt=0
  local _a
  for _a in "\$@"; do
    case "\$_a" in
      -p|--prompt|--prompt=*) _has_prompt=1 ;;
      --print|--afk|--output-format) _has_prompt=0; break ;;
    esac
  done
  (
    unset $(_hats_scrub_vars kimi-cli)
    KIMI_CODE_HOME="$acct_dir" \\
      $RUNTIME_COMMAND \${_permission_args[@]+"\${_permission_args[@]}"} "\$@"
  )
  local _rc=\$?
  if [ "\$_rc" -eq 0 ] && [ "\$_has_prompt" -eq 1 ]; then
    (
      unset $(_hats_scrub_vars kimi-cli)
      KIMI_CODE_HOME="$acct_dir" \\
        $RUNTIME_COMMAND \${_continue_permission_args[@]+"\${_continue_permission_args[@]}"} -C
    )
    _rc=\$?
  fi
  return \$_rc
}
KIMICLIFN
    elif [ "$CURRENT_PROVIDER" = "kimi" ] || { [ "$CURRENT_PROVIDER" = "claude" ] && [ "$name" = "$HATS_KIMI_ACCOUNT_NAME" ]; }; then
      # Kimi is API-key-backed, not OAuth — emit the specialized env-isolated
      # function instead of the generic CLAUDE_CONFIG_DIR-swap one-liner. The
      # env vars are inline-prefixed on the claude command (never exported)
      # so the parent shell and subsequent sessions stay clean. Key is
      # fetched from Infisical per-invocation via _kimi_fetch_api_key.
      cat <<KIMIFN

# Kimi backend-alias function — see 'hats kimi --help'.
# Critical safety: ANTHROPIC_BASE_URL + ANTHROPIC_API_KEY are inlined on the
# claude invocation, NEVER exported. ANTHROPIC_AUTH_TOKEN is env-u stripped
# defense-in-depth so a parent-shell leak can't override the inlined key.
# Fleet-symmetric with the claude/OAuth shell function above. Verified by
# 'hats kimi doctor'.
unalias -- ${fn_name} 2>/dev/null || true
function ${fn_name} { (
  set +x
  local _kimi_key
  _kimi_key="\${KIMI_API_KEY:-}"
  if [ -z "\$_kimi_key" ]; then
    if [ -z "$HATS_KIMI_INFISICAL_PATH" ] || [ -z "${HATS_INFISICAL_PROJECT_ID:-$HATS_KIMI_INFISICAL_PROJECT_ID}" ]; then
      echo "kimi: set KIMI_API_KEY or configure the Infisical path and project." >&2
      return 1
    fi
    _kimi_key=\$(
    # C-6(b)/Amendment 236 (MSH-1802): NEVER pass --client-id/--client-secret
    # or --token on argv — audit-log EXECVE/PROCTITLE + live /proc/PID/cmdline
    # exposure. \`set -a\` so the env-file's vars are actually inherited by
    # the infisical child (plain \`.\` leaves them shell-local -> interactive
    # fallback -> failure).
    set +u
    set -a
    . "$HATS_KIMI_ENV_FILE" 2>/dev/null
    set +a
    _tok=\$(INFISICAL_DISABLE_UPDATE_CHECK=true INFISICAL_SHIM_TRUST_CALLER_CAPTURE=1 \\
      infisical login --method=universal-auth \\
      --silent --plain 2>/dev/null) || exit 1
    _tok="\${_tok##*\$'\\n'}"
    [ -n "\$_tok" ] || exit 1
    INFISICAL_TOKEN="\$_tok" INFISICAL_DISABLE_UPDATE_CHECK=true \\
      infisical secrets get "$HATS_KIMI_INFISICAL_SECRET_NAME" \\
      --path "$HATS_KIMI_INFISICAL_PATH" \\
      --projectId="${HATS_INFISICAL_PROJECT_ID:-$HATS_KIMI_INFISICAL_PROJECT_ID}" \\
      --plain --silent 2>/dev/null
    )
  fi
  if [ -z "\$_kimi_key" ] || ! printf '%s' "\$_kimi_key" | head -c 3 | grep -q '^sk-'; then
    echo "kimi: failed to fetch KIMI_API_KEY from Infisical — run 'hats kimi doctor'" >&2
    unset _kimi_key
    return 1
  fi
  # Ensure ALL interactive-mode bypass gates are open for this key BEFORE
  # launching claude: hasCompletedOnboarding + oauthAccount stanza +
  # mcpServers + customApiKeyResponses.approved[key-suffix]. Consolidated
  # into one call. Non-fatal on failure — claude will fall back to prompting
  # interactively (annoying but not a hard block); doctor surfaces the gap.
  printf '%s\n' "\$_kimi_key" | command hats kimi _approve_key --stdin "$name" >/dev/null 2>&1 || true
  (
    # Defense-in-depth: scrub inherited ANTHROPIC_* before inline-setting
    # the kimi ones. Use bash builtin \`unset\` (NOT \`env -u\`) so the
    # following \`$RUNTIME_COMMAND\` remains a bash-resolvable name —
    # exported shell functions are visible to bash but invisible to
    # /usr/bin/env's execvp() lookup, which broke
    # tests/smoke.sh:test_kimi_env_isolation on CI ubuntu (where the
    # operator-host's real claude binary isn't present to mask the
    # function-lookup gap).
    unset $(_hats_scrub_vars kimi)
    ANTHROPIC_BASE_URL="$HATS_KIMI_BASE_URL" \\
    ANTHROPIC_API_KEY="\$_kimi_key" \\
    CLAUDE_CONFIG_DIR="$acct_dir" \\
      $RUNTIME_COMMAND${extra_args} "\$@"
  )
  local _rc=\$?
  unset _kimi_key
  return \$_rc
)
}
KIMIFN
    elif [ "$CURRENT_PROVIDER" = "claude" ] && _claude_uses_oauth_token_file; then
      cat <<CLAUDEOAUTHFN
unalias -- ${fn_name} 2>/dev/null || true
function ${fn_name} { (
  set +x
  local _hats_token_file="$acct_dir/$PRIMARY_AUTH_FILE"
  [ -f "\$_hats_token_file" ] || { echo "hats: missing token file for '$name' (\$_hats_token_file)" >&2; return 1; }
  local _hats_token
  _hats_token=\$(cat "\$_hats_token_file" 2>/dev/null)
  [ -n "\$_hats_token" ] || { echo "hats: empty token file for '$name' (\$_hats_token_file)" >&2; unset _hats_token _hats_token_file; return 1; }
  ${_mcp_ensure}
  (
    unset $(_hats_scrub_vars claude)
    CLAUDE_CODE_OAUTH_TOKEN="\$_hats_token" \\
    CLAUDE_CONFIG_DIR="$acct_dir" \\
      $RUNTIME_COMMAND${extra_args} "\$@"
  )
  local _rc=\$?
  unset _hats_token _hats_token_file
  return \$_rc
)
}
CLAUDEOAUTHFN
    elif [ "$CURRENT_PROVIDER" = "opencode" ] && [ -f "$acct_dir/.hats-provider-opencode-kimi" ]; then
      cat <<OPENCODEKIMIFN
unalias -- ${fn_name} 2>/dev/null || true
function ${fn_name} { ( hats opencode swap "$name" "\$@" ); }
OPENCODEKIMIFN
    elif [ "$CURRENT_PROVIDER" = "opencode" ]; then
      echo "unalias -- ${fn_name} 2>/dev/null || true"
      echo "function ${fn_name} { ( unset $(_hats_scrub_vars opencode); $RUNTIME_ENV_VAR=\"$acct_dir\" $RUNTIME_COMMAND \"\$@\" ); }"
    else
      echo "unalias -- ${fn_name} 2>/dev/null || true"
      echo "function ${fn_name} { ( ${_mcp_ensure:+$_mcp_ensure; }env $(_hats_scrub_env_flags claude) $RUNTIME_ENV_VAR=\"$acct_dir\" $RUNTIME_COMMAND${extra_args} \"\$@\" ); }"
    fi
  done
}

cmd_fix() {
  if [ "${HATS_JSON:-0}" = "1" ]; then
    local out rc=0 issues repairs
    out=$(HATS_JSON=0 cmd_fix "$@" 2>&1) || rc=$?
    issues=$(printf '%s\n' "$out" | grep -c 'issue(s) found' || true)
    repairs=$(printf '%s\n' "$out" | grep -Ec '^  .*(: added|: repaired|: refreshed|Fixed |Created |deduped )' || true)
    python3 - "$CURRENT_PROVIDER" "$rc" "${issues:-0}" "${repairs:-0}" "$out" <<'PYEOF'
import json, sys
provider, rc, issues, repairs, output = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
print(json.dumps({
    "provider": provider,
    "ok": rc == 0,
    "rc": rc,
    "issues": issues,
    "repairs": repairs,
    "lines": output.splitlines(),
}, sort_keys=True))
PYEOF
    return "$rc"
  fi

  echo "Repairing hats state for $CURRENT_PROVIDER..."

  [ -d "$PROVIDER_DIR" ] || die "hats not initialized for $CURRENT_PROVIDER. Run '$(_hats_cmd_prefix) init'."
  [ -d "$BASE_DIR" ] || die "Base directory missing at $BASE_DIR"
  local _base_real
  _base_real=$(_realpath "$BASE_DIR")

  local issues=0
  _ensure_provider_defaults

  if [ "$CURRENT_PROVIDER" = "claude" ]; then
    local dedupe_report
    dedupe_report=$(_dedupe_claude_hook_registrations)
    if [ -n "$dedupe_report" ]; then
      while IFS=$'\t' read -r _ev _m _n; do
        [ -n "$_ev" ] || continue
        echo "  deduped base/settings.json hooks: event=$_ev matcher=$_m removed=$_n"
      done <<< "$dedupe_report"
    fi
  fi

  for name in $(_accounts); do
    local acct_dir
    acct_dir=$(_account_dir "$name")

    if [ ! -L "$acct_dir/harness" ] || [ ! -L "$acct_dir/provider" ] || [ ! -L "$HATS_DIR/credentials/$name" ]; then
      _ensure_account_metadata_links "$name" "$acct_dir"
      echo "  $name: refreshed harness/provider metadata links"
    fi

    if ! _is_foundry_account "$acct_dir" && [ ! -f "$acct_dir/$PRIMARY_AUTH_FILE" ]; then
      # macOS fallback: .oauth-token may be absent while .credentials.json exists
      if _claude_uses_oauth_token_file && [ -f "$acct_dir/.credentials.json" ]; then
        :  # account has JSON credentials, not OAuth token — valid
      else
        echo "  $name: MISSING credentials"
        issues=$((issues + 1))
      fi
    fi

    for item in "$acct_dir"/* "$acct_dir"/.*; do
      [ -L "$item" ] || continue
      local bn
      bn=$(basename "$item")
      if [[ "$bn" == "." || "$bn" == ".." ]]; then continue; fi

      if [ ! -e "$item" ]; then
        local expected_target="../base/$bn"
        if [ -e "$BASE_DIR/$bn" ] || [ -L "$BASE_DIR/$bn" ]; then
          rm "$item"
          ln -s "$expected_target" "$item"
          echo "  $name: repaired broken symlink $bn"
        else
          rm "$item"
          echo "  $name: removed broken symlink $bn (not in base)"
          issues=$((issues + 1))
        fi
      fi
    done

    # MSH-1662: migrate now-isolated state off the shared base. If an account
    # item is a symlink resolving INTO base but its name is now isolated (a
    # per-instance state file/dir that used to be fail-open-shared), break the
    # symlink so the account gets its OWN per-account copy on next run — stops
    # cross-account state bleed. Non-destructive: only the stale symlink is
    # removed; the base copy is left in place (doctor 2c flags it as an orphan).
    for item in "$acct_dir"/* "$acct_dir"/.*; do
      [ -L "$item" ] || continue
      local _mbn
      _mbn=$(basename "$item")
      if [[ "$_mbn" == "." || "$_mbn" == ".." ]]; then continue; fi
      _is_isolated "$_mbn" || continue
      local _mrt
      _mrt=$(_realpath "$item" 2>/dev/null || true)
      case "$_mrt" in
        "$_base_real"/*)
          rm -f "$item"
          echo "  $name: isolated $_mbn (removed stale shared symlink — now per-account, MSH-1662)"
          ;;
      esac
    done

    for base_item in "$BASE_DIR"/* "$BASE_DIR"/.*; do
      if [ ! -e "$base_item" ] && [ ! -L "$base_item" ]; then continue; fi
      local bn
      bn=$(basename "$base_item")
      if [[ "$bn" == "." || "$bn" == ".." ]]; then continue; fi
      if _is_isolated "$bn"; then continue; fi
      if ! _is_shared_by_default "$bn"; then continue; fi

      if [ ! -e "$acct_dir/$bn" ] && [ ! -L "$acct_dir/$bn" ]; then
        ln -s "$(_account_base_link_target "$name" "$bn")" "$acct_dir/$bn"
        echo "  $name: added missing symlink $bn"
      fi
    done

    if [ ! -e "$acct_dir/shared" ] && [ ! -L "$acct_dir/shared" ]; then
      if _ensure_account_shared_link "$acct_dir"; then
        echo "  $name: added shared context symlink"
      else
        echo "  $name: shared exists but is not a symlink"
        issues=$((issues + 1))
      fi
    fi

    _ensure_account_defaults "$acct_dir"
  done

  local default
  default=$(_default_account)
  if [ -n "$default" ] && ! _is_foundry_account "$(_account_dir "$default")"; then
    local expected_target="$PROVIDER_DIR/$default"
    if [ -L "$RUNTIME_DIR" ]; then
      local current_target
      current_target=$(_realpath "$RUNTIME_DIR")
      local expected_resolved
      expected_resolved=$(_realpath "$expected_target")
      if [ "$current_target" != "$expected_resolved" ]; then
        _sync_runtime_symlink "$default"
        if _runtime_links_to_account "$default"; then
          echo "  Fixed $RUNTIME_DIR symlink -> $expected_target"
        else
          echo "  WARNING: $RUNTIME_DIR points to a separate installation"
        fi
      fi
    elif [ ! -e "$RUNTIME_DIR" ]; then
      ln -sfn "$expected_target" "$RUNTIME_DIR"
      echo "  Created $RUNTIME_DIR symlink -> $expected_target"
    else
      echo "  WARNING: $RUNTIME_DIR exists but is not a symlink"
      issues=$((issues + 1))
    fi
  fi

  if [ "$issues" -eq 0 ]; then
    echo "  All good."
  else
    echo "  $issues issue(s) found."
  fi

  echo "Done."
}

_account_token_mtime_age_days() {
  # Emit the credential file's mtime in ISO-8601 and its age in whole days.
  # Format: `mtime=<YYYY-MM-DD>\nage_days=<int>`. Empty output if the file is
  # missing — callers treat that as "no data" and skip the metrics line.
  # Portable across GNU + BSD stat (falls back to python3 for age arithmetic).
  local cfile="$1"
  [ -f "$cfile" ] || return 0
  python3 - "$cfile" <<'PYEOF' 2>/dev/null
import os, sys, time
try:
    st = os.stat(sys.argv[1])
    age = int((time.time() - st.st_mtime) // 86400)
    iso = time.strftime('%Y-%m-%d', time.localtime(st.st_mtime))
    print(f'mtime={iso}')
    print(f'age_days={age}')
except Exception:
    pass
PYEOF
}

_doctor_metrics_section() {
  # Invoked when `hats doctor --metrics` is used. Prints a per-account
  # freshness line using the credential file's mtime (a strong proxy for
  # "last time this account was actually used", since hats saves back the
  # refreshed token at end-of-session). Flags dormant accounts so the
  # operator can clean up before a long session hits a surprise re-auth.
  echo ""
  echo "Metrics — token freshness:"

  local default
  default=$(_default_account)
  local any=0

  for name in $(_accounts); do
    any=1
    local cfile
    cfile=$(_credential_file "$name")

    local marker=" "
    [ "$name" = "$default" ] && marker="*"

    if _is_foundry_account "$(_account_dir "$name")"; then
      printf "  %s %-12s Microsoft Foundry (Azure CLI token cache)\n" "$marker" "$name"
      continue
    fi
    if [ ! -f "$cfile" ]; then
      printf "  %s %-12s NO CREDENTIALS\n" "$marker" "$name"
      continue
    fi

    local info mtime="" age_days=""
    info=$(_account_token_mtime_age_days "$cfile")
    local _key _val
    while IFS='=' read -r _key _val; do
      case "$_key" in
        mtime)    mtime="$_val" ;;
        age_days) age_days="$_val" ;;
      esac
    done <<< "$info"

    if [ -z "$age_days" ]; then
      printf "  %s %-12s mtime unreadable\n" "$marker" "$name"
      continue
    fi

    # Dormancy thresholds: >30d WARN, >90d stronger (shows in tag). Thresholds
    # picked to match how Claude Code tokens drift in practice — active daily
    # use keeps mtime within a day, weekly use within 7d, and anything over
    # 30d is usually an account that's been abandoned without `hats remove`.
    local tag=""
    if [ "$age_days" -gt 90 ]; then
      tag=" WARN very dormant"
    elif [ "$age_days" -gt 30 ]; then
      tag=" WARN dormant"
    fi

    printf "  %s %-12s last refresh %3sd ago (%s)%s\n" \
      "$marker" "$name" "$age_days" "$mtime" "$tag"
  done

  if [ "$any" -eq 0 ]; then
    echo "  (no accounts)"
  fi
}

_cmd_doctor_json() {
  local show_metrics="$1"
  python3 - "$CURRENT_PROVIDER" "$PROVIDER_TITLE" "$PROVIDER_DIR" "$BASE_DIR" "$RUNTIME_DIR" "$RUNTIME_COMMAND" "$PRIMARY_AUTH_FILE" "$(_shared_dir)" "$show_metrics" <<'PYEOF'
import base64, json, os, shutil, sys, time

provider, title, provider_dir, base_dir, runtime_dir, runtime_command, primary_auth, shared_dir, show_metrics = sys.argv[1:10]
issues = []
warnings = []
checks = []

def check(name, ok, level="FAIL", detail=""):
    row = {"name": name, "ok": bool(ok)}
    if detail:
        row["detail"] = detail
    checks.append(row)
    if not ok:
        (warnings if level == "WARN" else issues).append({"check": name, "detail": detail})

check("python3", shutil.which("python3") is not None)
check("runtime_command", shutil.which(runtime_command) is not None, detail=runtime_command)
check("provider_dir", os.path.isdir(provider_dir), detail=provider_dir)
check("base_dir", os.path.isdir(base_dir), detail=base_dir)
check("shared_dir", os.path.isdir(shared_dir), detail=shared_dir)

accounts = []
def token_health(auth_path):
    result = {"checked": False}
    if not auth_path or not os.path.isfile(auth_path):
        return result
    try:
        with open(auth_path, encoding="utf-8") as f:
            data = json.load(f)
    except Exception as e:
        return {"checked": True, "ok": False, "status": "invalid_json", "detail": str(e)}

    exp = None
    refreshable = False
    if provider == "claude":
        auth = data.get("claudeAiOauth") or {}
        exp_ms = auth.get("expiresAt")
        if isinstance(exp_ms, (int, float)):
            exp = float(exp_ms) / 1000.0
        refreshable = bool(auth.get("refreshToken"))
    elif provider == "codex":
        tokens = data.get("tokens") or {}
        refreshable = bool(tokens.get("refresh_token"))
        idt = tokens.get("id_token") or ""
        parts = idt.split(".")
        if len(parts) == 3:
            try:
                payload = json.loads(base64.urlsafe_b64decode(parts[1] + "=" * (-len(parts[1]) % 4)))
                raw_exp = payload.get("exp")
                if isinstance(raw_exp, (int, float)):
                    exp = float(raw_exp)
            except Exception:
                exp = None
    else:
        return result

    if exp is None:
        return {"checked": True, "ok": True, "status": "unknown", "refreshable": refreshable}
    horizon = (exp - time.time()) / 3600.0
    expired = horizon < 0
    try:
        warn_hours = float(os.environ.get("HATS_RENEWAL_WARN_HOURS", "2"))
    except ValueError:
        warn_hours = 2.0
    # Proactive prevent-expiry signals (MSH-1522):
    #   valid_unrenewable — currently valid but NO refresh token, so it WILL
    #     expire and cannot auto-renew (shannon-class). Flag for reauth BEFORE
    #     expiry rather than discovering it after (the MSH-1518 catch-22).
    #   near_expiry — valid + refreshable but inside the renewal window; a
    #     drift signal (an actively-used cred refreshes well before this).
    if expired:
        status = "expired_refreshable" if refreshable else "expired_unrefreshable"
    elif not refreshable:
        status = "valid_unrenewable"
    elif horizon <= warn_hours:
        status = "near_expiry"
    else:
        status = "healthy"
    return {
        "checked": True,
        "ok": (not expired) or refreshable,
        "status": status,
        "expired": expired,
        "refreshable": refreshable,
        "near_expiry": (not expired) and horizon <= warn_hours,
        "horizon_hours": round(horizon, 1),
    }

if os.path.isdir(provider_dir):
    for name in sorted(os.listdir(provider_dir)):
        if name == "base" or name.startswith("."):
            continue
        acct_dir = os.path.join(provider_dir, name)
        if not os.path.isdir(acct_dir):
            continue
        auth_file = os.path.join(acct_dir, primary_auth) if primary_auth else ""
        auth_exists = True if not primary_auth else os.path.isfile(auth_file)
        shared_path = os.path.join(acct_dir, "shared")
        shared_ok = os.path.islink(shared_path) and os.path.realpath(shared_path) == os.path.realpath(shared_dir)
        if primary_auth and not auth_exists and not (provider == "claude" and name == "kimi"):
            issues.append({"check": "account_auth", "account": name, "detail": auth_file})
        if not shared_ok:
            warnings.append({"check": "account_shared", "account": name, "detail": shared_path})
        token = token_health(auth_file)
        if token.get("checked"):
            tstatus = token.get("status")
            if tstatus == "expired_unrefreshable":
                issues.append({"check": "account_token", "account": name, "detail": "token expired and no refresh token"})
            elif tstatus == "expired_refreshable":
                warnings.append({"check": "account_token", "account": name, "detail": "token expired but refreshable"})
            elif tstatus == "valid_unrenewable":
                warnings.append({"check": "account_token", "account": name, "detail": "no refresh token — will expire unrenewable; re-authenticate proactively before expiry"})
            elif tstatus == "near_expiry":
                warnings.append({"check": "account_token", "account": name, "detail": f"expires in {token.get('horizon_hours')}h and not yet refreshed — renewal overdue"})
        accounts.append({
            "name": name,
            "auth_file": primary_auth,
            "auth_exists": auth_exists,
            "shared_link": shared_ok,
            "token": token,
        })

report = {
    "provider": provider,
    "title": title,
    "checks": checks,
    "accounts": accounts,
    "issues": issues,
    "warnings": warnings,
    "metrics": bool(int(show_metrics)),
    "ok": not issues,
}
print(json.dumps(report, indent=2, sort_keys=True))
raise SystemExit(0 if not issues else 1)
PYEOF
}

# Resolve a harness binary the way the HARNESS is actually launched, not the way
# the invoking shell happens to be configured. A bare `command -v` answers "is it
# on MY PATH", which is a different question from "can an account launch it":
# agents on this fleet spawn codex out of ~/.npm-global/bin and kimi out of
# ~/.kimi-code/bin, and neither directory is on a login shell's PATH here.
#
# Reporting those as FAIL manufactures PERMANENT false failures, and false
# failures are not merely noise — they camouflage true ones. Measured 2026-08-06:
# doctor emitted three "not on PATH" failures, two of them false (codex and kimi
# were both present, executable, and had live processes running at that moment),
# and the third was REAL (opencode's binary is genuinely gone, last run
# 2026-07-24) and had gone unnoticed for ~13 days because it looked like the
# other two.
#
# Echoes the resolved path. rc 0 = on PATH, 1 = present but off-PATH, 2 = absent.
_resolve_harness_bin() {
  local cmd="$1" resolved dir
  resolved=$(command -v "$cmd" 2>/dev/null) && { printf '%s\n' "$resolved"; return 0; }
  # NOTE: this list is itself the same CLASS of defect it fixes — a fixed set of
  # locations can always be incomplete, and it was: `~/.opencode/bin` was missing
  # from the first version of this helper, which made opencode look absent when
  # opencode 1.17.9 was installed and working. It degrades to FAIL (loud) rather
  # than to a silent wrong answer, but when adding a harness, add its dir here.
  for dir in "$HOME/.npm-global/bin" "$HOME/.kimi-code/bin" "$HOME/.local/bin" \
             "$HOME/.opencode/bin" "$HOME/.antigravity/bin" "$HOME/.codex/bin" \
             "$HOME/.bun/bin" "$HOME/.deno/bin" "$HOME/go/bin" /usr/local/bin; do
    [ -x "$dir/$cmd" ] || continue
    printf '%s\n' "$dir/$cmd"
    return 1
  done
  return 2
}

cmd_doctor() {
  local show_metrics=0 json_mode=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --metrics) show_metrics=1 ;;
      --json) json_mode=1 ;;
      -h|--help)
        cat <<EOF
Usage: $(_hats_cmd_prefix) doctor [--metrics] [--json]

Read-only health check for the hats layout. With --metrics, also prints
per-account token-freshness (credential-file mtime + dormancy WARN for
accounts untouched in >30d / >90d).
EOF
        return 0
        ;;
      *) die "Unknown doctor flag '$1'. Try '$(_hats_cmd_prefix) doctor --help'." ;;
    esac
    shift || true
  done

  [ "${HATS_JSON:-0}" = "1" ] && json_mode=1
  if [ "$json_mode" -eq 1 ]; then
    _cmd_doctor_json "$show_metrics"
    return $?
  fi

  echo "Running hats doctor for $CURRENT_PROVIDER..."

  local issues=0
  local warnings=0

  # Check the shared Cursus manifest once for each doctor invocation.
  local _skew_out
  _skew_out=$(_cursus_manifest_check_skew 2>/dev/null)
  if [ -n "$_skew_out" ]; then
    echo "[ Cursus manifest skew (live vs canonical heredoc) ]"
    echo "$_skew_out"
    local _skew_lines
    _skew_lines=$(printf '%s\n' "$_skew_out" | grep -c '    WARN' || true)
    warnings=$((warnings + _skew_lines))
    echo "    Refresh via: hats alt-transport regenerate"
    echo ""
  fi

  # 1. Tooling — python3 used by list for token inspection; provider CLI must exist.
  if command -v python3 >/dev/null 2>&1; then
    echo "  OK   python3 found ($(python3 --version 2>&1))"
  else
    echo "  FAIL python3 not on PATH"
    issues=$((issues + 1))
  fi

  local _bin_path _bin_rc=0
  _bin_path=$(_resolve_harness_bin "$RUNTIME_COMMAND") || _bin_rc=$?
  case "$_bin_rc" in
    0) echo "  OK   $RUNTIME_COMMAND found ($_bin_path)" ;;
    1) echo "  WARN $RUNTIME_COMMAND present at $_bin_path but its directory is not on this shell's PATH"
       echo "       (accounts spawned with that directory on PATH launch fine; this shell cannot invoke it)"
       warnings=$((warnings + 1)) ;;
    *) echo "  FAIL $RUNTIME_COMMAND not found on PATH or in any known install directory"
       issues=$((issues + 1)) ;;
  esac

  # 2. Layout — provider + base dirs.
  if [ -d "$PROVIDER_DIR" ]; then
    echo "  OK   provider dir $PROVIDER_DIR"
  else
    echo "  FAIL provider dir missing: $PROVIDER_DIR (run '$(_hats_cmd_prefix) init')"
    issues=$((issues + 1))
    echo "Done. $issues issue(s), $warnings warning(s)."
    return 1
  fi

  if [ -d "$BASE_DIR" ]; then
    echo "  OK   base dir $BASE_DIR"
  else
    echo "  FAIL base dir missing: $BASE_DIR"
    issues=$((issues + 1))
  fi

  # 2b. Base config JSON validity — claude-code silently fails to load an invalid
  # settings.json / hooks.json / .mcp.json; surface parse errors loudly.
  if [ "$CURRENT_PROVIDER" = "claude" ] && command -v python3 >/dev/null 2>&1; then
    local cfg_bn
    for cfg_bn in settings.json hooks.json .mcp.json; do
      local cfg_path="$BASE_DIR/$cfg_bn"
      [ -f "$cfg_path" ] || continue
      if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$cfg_path" 2>/dev/null; then
        echo "  OK   base/$cfg_bn parses as JSON"
      else
        echo "  FAIL base/$cfg_bn is not valid JSON (claude-code will reject it)"
        issues=$((issues + 1))
      fi
    done
  fi

  # Check a locally configured policy file when shared guidance references it.
  local _case_law_path="${HATS_CASE_LAW_PATH:-}"
  local _refs_case_law=0
  for _md in "$BASE_DIR/CLAUDE.md" "$BASE_DIR/AGENTS.md"; do
    [ -f "$_md" ] || continue
    if grep -q 'case-law\.md' "$_md" 2>/dev/null; then
      _refs_case_law=1
      break
    fi
  done
  if [ "$_refs_case_law" = "1" ] && [ -n "$_case_law_path" ]; then
    if [ -f "$_case_law_path" ]; then
      echo "  OK   case-law.md present at $_case_law_path"
    else
      echo "  WARN case-law.md missing at $_case_law_path — CLAUDE.md/AGENTS.md ¶0a references it; agents will hit dead reference mid-decision"
      warnings=$((warnings + 1))
    fi
  fi

  # 2c.5. Hats-managed skills + codex prompts (MSH-977 C-7 / hats §C-7.x).
  # install.sh symlinks share/skills/* into shared/skills/* and share/prompts/*
  # into codex/base/prompts/*; the existing per-cred chains propagate. Walk
  # the RUNTIME locations (regardless of source path, so the check works the
  # same whether hats runs from source or installed binary — installed-vs-
  # source drift is a known footgun, see project memory). The artifact for
  # claude is SKILL.md inside each skill dir; for codex it's the prompt .md
  # file directly.
  if [ "$CURRENT_PROVIDER" = "claude" ] && [ -d "$HATS_DIR/shared/skills" ]; then
    local _skill_link _skill_name _checked=0
    for _skill_link in "$HATS_DIR/shared/skills"/*; do
      [ -e "$_skill_link" ] || [ -L "$_skill_link" ] || continue
      [ -L "$_skill_link" ] || continue   # only audit symlinks; real-dir skills are unmanaged
      _skill_name=$(basename "$_skill_link")
      _checked=$((_checked + 1))
      if [ -f "$_skill_link/SKILL.md" ]; then
        echo "  OK   hats-managed skill '$_skill_name' symlink resolves + SKILL.md present"
      else
        echo "  FAIL hats-managed skill '$_skill_name' symlink broken (target missing SKILL.md) — re-run install.sh"
        issues=$((issues + 1))
      fi
    done
    # Fleet-symmetry sanity: if any symlink-managed skill exists, every per-cred
    # claude account dir should reach it via skills→base/skills chain. Surface
    # gaps (e.g. kimi/skills missing entirely — pre-existing fleet asymmetry).
    if [ "$_checked" -gt 0 ]; then
      local _acct _acct_skills_path
      while IFS= read -r _acct; do
        [ -n "$_acct" ] || continue
        _acct_skills_path=$(_account_dir "$_acct")/skills
        if [ ! -e "$_acct_skills_path" ] && [ ! -L "$_acct_skills_path" ]; then
          echo "  WARN account '$_acct' has no skills/ dir — hats-managed skills won't reach it (fleet-symmetry gap; expected: skills -> ../base/skills; run 'install.sh' to repair)"
          warnings=$((warnings + 1))
        fi
      done < <(_accounts)
    fi
  fi

  # 2c.6. Hats-managed codex prompts (parallel to 2c.5 for claude skills).
  # Walk runtime codex/base/prompts/ for symlinks; verify each resolves to a
  # real .md file. Per-cred propagation rides the existing cred/prompts →
  # ../../codex/base/prompts symlinks set up at cred init.
  if [ "$CURRENT_PROVIDER" = "codex" ] && [ -d "$HATS_DIR/codex/base/prompts" ]; then
    local _prompt_link _prompt_name _prompt_checked=0
    for _prompt_link in "$HATS_DIR/codex/base/prompts"/*.md; do
      [ -L "$_prompt_link" ] || continue   # only audit symlinks; real-file prompts are unmanaged (codex defaults)
      _prompt_name=$(basename "$_prompt_link")
      _prompt_checked=$((_prompt_checked + 1))
      if [ -f "$_prompt_link" ]; then
        echo "  OK   hats-managed codex prompt '$_prompt_name' symlink resolves"
      else
        echo "  FAIL hats-managed codex prompt '$_prompt_name' symlink broken (target missing) — re-run install.sh"
        issues=$((issues + 1))
      fi
    done
    # Per-cred propagation surface: each codex account dir should have prompts
    # symlink (slaanesh/astartes/kimi inherit mesh-goal.md through this chain).
    if [ "$_prompt_checked" -gt 0 ]; then
      local _acct _acct_prompts_path
      while IFS= read -r _acct; do
        [ -n "$_acct" ] || continue
        _acct_prompts_path=$(_account_dir "$_acct")/prompts
        if [ ! -e "$_acct_prompts_path" ] && [ ! -L "$_acct_prompts_path" ]; then
          echo "  WARN codex account '$_acct' has no prompts/ dir — hats-managed prompts won't reach it (fleet-symmetry gap; expected: prompts -> ../../codex/base/prompts)"
          warnings=$((warnings + 1))
        fi
      done < <(_accounts)
    fi
  fi

  # 2c-bis. Codex per-pane spawn dirs (D-12 / codex-pane-isolation). If a
  # codex token refresh atomic-renamed `auth.json` in a spawn dir, the
  # symlink to the shared account auth.json gets replaced with a real file,
  # and sibling spawn dirs (still symlinked) keep the OLD token. Detect
  # divergence and recommend repair.
  if [ "$CURRENT_PROVIDER" = "codex" ]; then
    local _acct _spawn_root _spawn _broken=0 _drifted=0
    while IFS= read -r _acct; do
      [ -n "$_acct" ] || continue
      _spawn_root=$(_account_dir "$_acct")/.spawns
      [ -d "$_spawn_root" ] || continue
      for _spawn in "$_spawn_root"/*; do
        [ -d "$_spawn" ] || continue
        # Dangling symlink: target gone.
        if [ -L "$_spawn/auth.json" ] && [ ! -e "$_spawn/auth.json" ]; then
          echo "  FAIL codex spawn dir '$(basename "$_spawn")' (acct '$_acct') has dangling auth.json symlink — token refresh likely broke it; re-run 'hats codex login $_acct' to re-sync"
          _broken=$((_broken + 1))
          issues=$((issues + 1))
          continue
        fi
        # Drift: spawn auth.json is a real file (not a symlink) — refresh
        # landed here and didn't propagate back to the shared acct.
        if [ -e "$_spawn/auth.json" ] && [ ! -L "$_spawn/auth.json" ]; then
          echo "  WARN codex spawn dir '$(basename "$_spawn")' (acct '$_acct') has real auth.json (expected symlink) — refreshed token didn't propagate to siblings; copy back: cp '$_spawn/auth.json' '$(_account_dir "$_acct")/auth.json' then re-link"
          _drifted=$((_drifted + 1))
          warnings=$((warnings + 1))
        fi
      done
    done < <(_accounts)
    if [ "$_broken" -eq 0 ] && [ "$_drifted" -eq 0 ]; then
      echo "  OK   codex per-pane spawn dirs (no auth.json drift)"
    fi
  fi

  # 2d. Hook command paths in base/settings.json — claude-code silently fails
  # at tool-call time if a referenced hook command path doesn't exist or
  # isn't executable. Walk the hooks.* tree and check each unique command.
  if [ "$CURRENT_PROVIDER" = "claude" ] \
      && [ -f "$BASE_DIR/settings.json" ] \
      && command -v python3 >/dev/null 2>&1; then
    local missing_hooks=0 hook_path expanded
    while IFS= read -r hook_path; do
      [ -n "$hook_path" ] || continue
      # Expand a leading ~ so we can stat the path. Other shell-level
      # expansions (env vars, etc.) are left to claude-code at runtime.
      expanded="${hook_path/#\~/$HOME}"
      if [ ! -e "$expanded" ]; then
        echo "  FAIL hook command missing: $hook_path (referenced in base/settings.json)"
        missing_hooks=$((missing_hooks + 1))
        issues=$((issues + 1))
      elif [ ! -x "$expanded" ]; then
        echo "  FAIL hook command not executable: $hook_path (chmod +x it)"
        missing_hooks=$((missing_hooks + 1))
        issues=$((issues + 1))
      fi
    done < <(python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
seen = set()
for event_items in (d.get("hooks") or {}).values():
    if not isinstance(event_items, list):
        continue
    for item in event_items:
        for hook in (item.get("hooks") or []):
            cmd = hook.get("command")
            if cmd:
                seen.add(cmd)
for c in sorted(seen):
    print(c)
' "$BASE_DIR/settings.json" 2>/dev/null)
    if [ "$missing_hooks" -eq 0 ]; then
      echo "  OK   hook commands in base/settings.json all resolve + executable"
    fi
  fi

  # 2e. Duplicate hook entries in base/settings.json — claude-code will run
  # an identical (matcher, command-set) hook multiple times if registered
  # multiple times under the same event. Usually benign but wastes cycles and
  # is almost always a misconfiguration from repeated appends.
  if [ "$CURRENT_PROVIDER" = "claude" ] \
      && [ -f "$BASE_DIR/settings.json" ] \
      && command -v python3 >/dev/null 2>&1; then
    local dup_out
    dup_out=$(python3 -c '
import json, sys
from collections import Counter
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
for event_name, event_items in (d.get("hooks") or {}).items():
    if not isinstance(event_items, list):
        continue
    fingerprints = []
    for item in event_items:
        matcher = item.get("matcher", "") or ""
        cmds = tuple(sorted(
            (h.get("command") or "") for h in (item.get("hooks") or [])
        ))
        fingerprints.append((matcher, cmds))
    for (matcher, cmds), n in Counter(fingerprints).items():
        if n > 1:
            m = matcher if matcher else "(no-matcher)"
            print(f"{event_name}\t{m}\t{n}")
' "$BASE_DIR/settings.json" 2>/dev/null)
    if [ -n "$dup_out" ]; then
      while IFS=$'\t' read -r event_name matcher count; do
        [ -n "$event_name" ] || continue
        echo "  WARN duplicate hook registration: event=$event_name matcher=$matcher count=$count (run '$(_hats_cmd_prefix) fix' to dedupe)"
        warnings=$((warnings + 1))
      done <<< "$dup_out"
    else
      echo "  OK   no duplicate hook registrations in base/settings.json"
    fi
  fi

  # 2f. Symlink-target validation — any symlink in base/ that resolves
  # outside $HOME is flagged. Threat model: a malicious or mistaken symlink
  # at base/settings.json pointing to /etc/shadow (or similar) would be
  # propagated into every account via `hats fix` and inadvertently read by
  # claude-code. This surfaces such cases for human audit. Targets already
  # inside $HOME pass silently — many legitimate setups symlink base/agents
  # / base/skills to a user-owned scripts directory outside $HATS_DIR.
  local suspicious_links=0
  for item in "$BASE_DIR"/* "$BASE_DIR"/.*; do
    [ -L "$item" ] || continue
    local bn resolved
    bn=$(basename "$item")
    if [[ "$bn" == "." || "$bn" == ".." ]]; then continue; fi
    resolved=$(_realpath "$item" || true)
    [ -n "$resolved" ] || continue
    case "$resolved" in
      "$HOME"|"$HOME"/*)
        ;;  # inside $HOME — assumed user-owned, pass
      *)
        echo "  WARN base/$bn symlink resolves outside \$HOME: $resolved"
        suspicious_links=$((suspicious_links + 1))
        warnings=$((warnings + 1))
        ;;
    esac
  done
  [ "$suspicious_links" -eq 0 ] && echo "  OK   all base symlinks resolve inside \$HOME"

  # 2c. Orphan isolated resources in base — anything matching ISOLATED_PATTERNS
  # should only exist per-account, never in base. A stray `.credentials.json`
  # or `auth.json` in base/ is a migration artifact and a potential credential-leak
  # risk (every account would silently inherit these tokens on next `hats fix`).
  local orphans=0
  for item in "$BASE_DIR"/* "$BASE_DIR"/.*; do
    [ -e "$item" ] || [ -L "$item" ] || continue
    local bn
    bn=$(basename "$item")
    [[ "$bn" == "." || "$bn" == ".." ]] && continue
    if _is_isolated "$bn"; then
      echo "  WARN orphan isolated resource in base: $bn (should only exist per-account)"
      orphans=$((orphans + 1))
      warnings=$((warnings + 1))
    fi
  done
  [ "$orphans" -eq 0 ] && echo "  OK   no orphan isolated resources in base"

  # 2d. Unclassified base entries — MSH-1662 safety net. claude (+ kimi-via-
  # claude) share by DEFAULT (fail-open deny-list), unlike codex/opencode/
  # kimi-cli which use fail-closed allow-lists. So for claude, any base entry
  # that is neither isolated (per-account) nor a KNOWN shared-config item is
  # currently bleeding across accounts UNCLASSIFIED. WARN so it gets triaged
  # (isolate-if-per-instance-state vs keep-shared-if-config) — this stages the
  # eventual fail-closed allow-list migration (the (A) target).
  if [ "$CURRENT_PROVIDER" = "claude" ] || [ "$CURRENT_PROVIDER" = "kimi" ]; then
    local unclassified=0
    # Known shared-config items (verified/proposed as genuinely shared). Kept as
    # a doctor-only reference; the sharing logic itself stays fail-open for now.
    local _known_shared=" agents AGENTS.md CLAUDE.md CONSTITUTION.md hooks hooks.json commands plugins skills settings.json .mcp.json teams plans "
    for item in "$BASE_DIR"/* "$BASE_DIR"/.*; do
      [ -e "$item" ] || [ -L "$item" ] || continue
      local ubn
      ubn=$(basename "$item")
      [[ "$ubn" == "." || "$ubn" == ".." ]] && continue
      _is_isolated "$ubn" && continue
      _is_doctor_noise "$ubn" && continue
      case "$ubn" in *.lock) continue ;; esac
      case "$_known_shared" in *" $ubn "*) continue ;; esac
      echo "  WARN unclassified base entry: $ubn (shared-by-default — classify as per-account state or shared config, MSH-1662)"
      unclassified=$((unclassified + 1))
      warnings=$((warnings + 1))
    done
    [ "$unclassified" -eq 0 ] && echo "  OK   no unclassified base entries"
  fi

  # 3. Default-account runtime symlink (~/.claude or ~/.codex).
  local default
  default=$(_default_account)
  if [ -z "$default" ]; then
    echo "  WARN no default account configured (bare '$RUNTIME_COMMAND' won't resolve)"
    warnings=$((warnings + 1))
  elif _is_foundry_account "$(_account_dir "$default")"; then
    echo "  OK   Foundry default '$default' uses the Hats launcher"
  elif [ -L "$RUNTIME_DIR" ]; then
    local current_target expected_resolved
    current_target=$(_realpath "$RUNTIME_DIR" || true)
    expected_resolved=$(_realpath "$PROVIDER_DIR/$default" || true)
    if [ -n "$current_target" ] && [ "$current_target" = "$expected_resolved" ]; then
      echo "  OK   $RUNTIME_DIR -> default account '$default'"
    elif [[ "$(readlink "$RUNTIME_DIR")" != "$PROVIDER_DIR/"* ]]; then
      echo "  WARN $RUNTIME_DIR points to a separate installation. Use 'hats swap $default' for this account."
      warnings=$((warnings + 1))
    else
      echo "  FAIL $RUNTIME_DIR -> $current_target (expected $expected_resolved). Run '$(_hats_cmd_prefix) fix'."
      issues=$((issues + 1))
    fi
  elif [ -e "$RUNTIME_DIR" ]; then
    echo "  WARN $RUNTIME_DIR is a separate installation. Use 'hats swap $default' for this account."
    warnings=$((warnings + 1))
  else
    echo "  WARN $RUNTIME_DIR missing (bare '$RUNTIME_COMMAND' won't resolve)"
    warnings=$((warnings + 1))
  fi

  # 4. Per-account checks.
  for name in $(_accounts); do
    local acct_dir
    acct_dir=$(_account_dir "$name")
    echo "  [$name]"

    # 4a. Primary auth file presence + permissions.
    local auth_file="$acct_dir/$PRIMARY_AUTH_FILE"
    if _is_foundry_account "$acct_dir"; then
      local foundry_problem
      foundry_problem=$(_foundry_layout_problem "$acct_dir" "$name")
      if [ -n "$foundry_problem" ]; then
        echo "    FAIL $foundry_problem"
        issues=$((issues + 1))
      else
        echo "    OK   Microsoft Foundry (Entra ID; run verify to check Azure sign-in)"
      fi
    elif [ -z "$PRIMARY_AUTH_FILE" ]; then
      echo "    OK   no provider-owned auth file expected"
    elif [ "$CURRENT_PROVIDER" = "claude" ] && [ "$name" = "$HATS_KIMI_ACCOUNT_NAME" ]; then
      # Kimi-on-Claude is API-key-backed and intentionally has no
      # .credentials.json. The real auth path is verified by `hats kimi doctor`.
      echo "    OK   Kimi API-key account — no $PRIMARY_AUTH_FILE expected"
    elif [ "$CURRENT_PROVIDER" = "codex" ] && [ "$name" = "$HATS_KIMI_CODEX_ACCOUNT_NAME" ]; then
      # Codex-side Kimi (nurgle) is API-key-backed via the bundled LiteLLM
      # proxy (MSH-647); auth.json is never minted. Fleet-symmetric with
      # the claude/lorrain exemption above. Proxy health is verified by
      # `hats codex doctor` proxy-status check (separate channel).
      echo "    OK   Kimi-via-codex API-key account — no $PRIMARY_AUTH_FILE expected"
    elif [ ! -f "$auth_file" ]; then
      if _claude_uses_oauth_token_file; then
        echo "    FAIL $PRIMARY_AUTH_FILE missing (run '$(_hats_cmd_prefix) add $name' to mint a token)"
      else
        echo "    FAIL $PRIMARY_AUTH_FILE missing (run '$(_hats_cmd_prefix) add $name' or '/login')"
      fi
      issues=$((issues + 1))
    else
      local mode
      mode=$(_portable_stat_mode "$auth_file")
      case "$mode" in
        600|400)
          echo "    OK   $PRIMARY_AUTH_FILE mode=$mode"
          ;;
        ?)
          echo "    WARN $PRIMARY_AUTH_FILE mode unknown (stat failed)"
          warnings=$((warnings + 1))
          ;;
        *)
          echo "    WARN $PRIMARY_AUTH_FILE mode=$mode (expected 600 or 400 — credentials should not be group/other readable)"
          warnings=$((warnings + 1))
          ;;
      esac

      local token_info token_expired="" token_refresh="" token_horizon=""
      token_info=$(_token_info "$auth_file" 2>/dev/null)
      local _tk _tv
      while IFS='=' read -r _tk _tv; do
        case "$_tk" in
          expired)       token_expired="$_tv" ;;
          refresh)       token_refresh="$_tv" ;;
          horizon_hours) token_horizon="$_tv" ;;
        esac
      done <<< "$token_info"
      if [ "$token_expired" = "True" ]; then
        if [ "$token_refresh" = "True" ]; then
          # Claude and Codex can refresh an expired access token on launch.
          echo "    OK   token expired (${token_horizon:-?}h) but refreshable — provider CLI refreshes on launch"
        else
          echo "    FAIL token expired (${token_horizon:-?}h) and no refresh token — re-authenticate with '$(_hats_cmd_prefix) add $name'"
          issues=$((issues + 1))
        fi
      elif [ -n "$token_expired" ]; then
        # Not expired — but surface proactive prevent-expiry signals (MSH-1522)
        # so a cred is flagged for reauth/renewal BEFORE it drifts to the
        # MSH-1518 catch-22.
        local _warn_hours="${HATS_RENEWAL_WARN_HOURS:-2}"
        if [ "$token_refresh" != "True" ]; then
          echo "    WARN no refresh token — will expire unrenewable; re-authenticate proactively with '$(_hats_cmd_prefix) add $name'"
          warnings=$((warnings + 1))
        elif [ -n "$token_horizon" ] && awk -v h="$token_horizon" -v t="$_warn_hours" 'BEGIN { exit !(h <= t) }' 2>/dev/null; then
          echo "    WARN token expires in ${token_horizon}h and not yet refreshed — renewal overdue (run '$(_hats_cmd_prefix) cron')"
          warnings=$((warnings + 1))
        else
          echo "    OK   token not expired (${token_horizon:-?}h)"
        fi
      fi
    fi

    # 4b. Broken symlinks.
    local broken=0
    for item in "$acct_dir"/* "$acct_dir"/.*; do
      [ -L "$item" ] || continue
      local bn
      bn=$(basename "$item")
      [[ "$bn" == "." || "$bn" == ".." ]] && continue
      if [ ! -e "$item" ]; then
        echo "    FAIL broken symlink: $bn"
        broken=$((broken + 1))
        issues=$((issues + 1))
      fi
    done
    [ "$broken" -eq 0 ] && echo "    OK   no broken symlinks"

    # 4c. Missing expected shared resources.
    #
    # Noise allowlist: skip patterns that operators legitimately leave in
    # base/ but never expect to mirror to accounts:
    #   - *.backup-*   one-off timestamped backups (e.g. CLAUDE.md.backup-2026-05-15-msh1152)
    #   - *.bak        standard backup convention
    #   - security_warnings_state_*.json   Claude Code per-instance UUID
    #                  state — should be per-account, but old migrations
    #                  leaked them into base/; they're not real shared state.
    # Treating these as missing-shared was pure noise: 15+ warnings on a
    # clean tree, drowning out real signal.
    local missing=0
    for base_item in "$BASE_DIR"/* "$BASE_DIR"/.*; do
      [ -e "$base_item" ] || [ -L "$base_item" ] || continue
      local bn
      bn=$(basename "$base_item")
      [[ "$bn" == "." || "$bn" == ".." ]] && continue
      _is_isolated "$bn" && continue
      _is_shared_by_default "$bn" || continue
      _is_doctor_noise "$bn" && continue
      if [ ! -e "$acct_dir/$bn" ] && [ ! -L "$acct_dir/$bn" ]; then
        echo "    WARN missing shared resource: $bn (run '$(_hats_cmd_prefix) fix')"
        missing=$((missing + 1))
        warnings=$((warnings + 1))
      fi
    done
    [ "$missing" -eq 0 ] && echo "    OK   all shared resources present"

    # 4d. Locally-modified shared resources — present but NOT a symlink, when
    # a shared-by-default file of the same name exists in base. This catches the
    # shannon/settings.json class of drift. Same doctor-noise allowlist applies.
    local unlinked=0
    for item in "$acct_dir"/* "$acct_dir"/.*; do
      [ -e "$item" ] || continue
      [ -L "$item" ] && continue
      local bn
      bn=$(basename "$item")
      [[ "$bn" == "." || "$bn" == ".." ]] && continue
      _is_isolated "$bn" && continue
      _is_shared_by_default "$bn" || continue
      _is_doctor_noise "$bn" && continue
      [ -e "$BASE_DIR/$bn" ] || [ -L "$BASE_DIR/$bn" ] || continue
      echo "    WARN locally-overridden shared resource: $bn (diverges from base)"
      unlinked=$((unlinked + 1))
      warnings=$((warnings + 1))
    done
    [ "$unlinked" -eq 0 ] && echo "    OK   no unintended shared-resource overrides"

    # 4e. Cursus headless daemon + adapter health (info-grade — daemon is
    # opt-in via `hats <p> headless start <cred>`; not a fail when absent).
    # Per docs/cursus-design.md §8 doctor fence; flag-default-OFF until
    # operator I-flip on RELAY_TASKS_ENABLED + per-cred headless start.
    if [ -f "$acct_dir/.cursus.daemon.pid" ]; then
      if _cursus_daemon_alive "$name"; then
        local _cursus_pid _cursus_tid _cursus_apid
        _cursus_pid=$(cat "$acct_dir/.cursus.daemon.pid" 2>/dev/null)
        _cursus_tid=$(cat "$acct_dir/.cursus.daemon.transport_id" 2>/dev/null)
        echo "    OK   cursus.headless.alive pid=$_cursus_pid transport_id=$_cursus_tid"
        if _cursus_adapter_alive "$name"; then
          _cursus_apid=$(cat "$acct_dir/.cursus.daemon.adapter_pid" 2>/dev/null)
          echo "    OK   cursus.transport.registered (adapter alive pid=$_cursus_apid)"
        else
          echo "    WARN cursus.adapter not running — broker wake events will not be processed"
          warnings=$((warnings + 1))
        fi
      else
        echo "    FAIL cursus.headless.dead — pid recorded but process gone (run '$(_hats_cmd_prefix) headless restart $name')"
        issues=$((issues + 1))
      fi
    fi

    if [ -L "$acct_dir/shared" ]; then
      local shared_target shared_dir_real
      shared_target=$(_realpath "$acct_dir/shared" || true)
      shared_dir_real=$(_realpath "$(_shared_dir)" 2>/dev/null || _shared_dir)
      if [ "$shared_target" = "$shared_dir_real" ]; then
        echo "    OK   shared context linked"
      else
        echo "    FAIL shared context points to $shared_target (expected $(_shared_dir))"
        issues=$((issues + 1))
      fi
    elif [ -e "$acct_dir/shared" ]; then
      echo "    FAIL shared context exists but is not a symlink"
      issues=$((issues + 1))
    else
      echo "    WARN shared context symlink missing (run '$(_hats_cmd_prefix) fix')"
      warnings=$((warnings + 1))
    fi
  done

  # Cursus codex-wide schema-drift + pinned-version fence (codex provider only;
  # MSH-647 F-3b). Skipped on non-codex providers — the schema is codex-specific
  # (codex app-server's JSON-RPC 2.0 protocol). Checks run once per `hats codex
  # doctor` invocation, not per-account (the pin is repo-wide, not per-cred).
  if [ "$CURRENT_PROVIDER" = "codex" ]; then
    echo ""
    echo "[ Cursus codex schema-drift + pinned-version fence ]"
    local _codex_bin _codex_rc=0
    _codex_bin=$(_resolve_harness_bin codex) || _codex_rc=$?
    if [ "$_codex_rc" -gt 1 ]; then
      echo "  WARN codex not found on PATH or in any known install directory — schema-drift + pin-version checks skipped"
      warnings=$((warnings + 1))
    else
      # Pinned-version check — manifest's codex.pinned_version vs runtime codex --version.
      # WARN on drift (not FAIL — operator can run mismatched versions for valid
      # reasons like staged upgrades; the WARN surfaces the divergence for
      # acknowledgement without blocking other work).
      local _manifest _pinned_ver _runtime_ver
      _manifest=$(_cursus_manifest_path)
      [ -f "$_manifest" ] || _cursus_ensure_manifest
      _pinned_ver=$(python3 - "$_manifest" <<'PY' 2>/dev/null || true
import sys, yaml
try:
    m = yaml.safe_load(open(sys.argv[1])) or {}
    print((m.get("harnesses") or {}).get("codex", {}).get("pinned_version", ""))
except Exception:
    pass
PY
)
      _runtime_ver=$("$_codex_bin" --version 2>/dev/null | awk '{print $NF}' | tr -d '\n')
      if [ -z "$_pinned_ver" ]; then
        echo "  WARN cursus.codex.pinned_version unset in alt-transport.yml (codex.pinned_version)"
        warnings=$((warnings + 1))
      elif [ -z "$_runtime_ver" ]; then
        echo "  WARN cursus.codex.pinned_version: cannot determine runtime codex --version"
        warnings=$((warnings + 1))
      elif [ "$_pinned_ver" = "$_runtime_ver" ]; then
        echo "    OK   cursus.codex.pinned_version match (pinned=$_pinned_ver runtime=$_runtime_ver)"
      else
        echo "    WARN cursus.codex.pinned_version drift: pinned=$_pinned_ver runtime=$_runtime_ver"
        echo "         If intentional, re-pin via: hats codex pin-schema && bump alt-transport.yml codex.pinned_version"
        warnings=$((warnings + 1))
      fi

      # Schema-drift check — pinned bundle vs runtime-generated schema.
      # FAIL (not WARN) because schema drift means the codex app-server wire
      # contract has shifted under us; daemon wake-format may break. Rollback
      # path: revert HEAD to the last commit that matched runtime, or re-pin
      # via `hats codex pin-schema` if the new schema is operator-intended.
      local _pinned_schema _hats_repo_for_schema
      if [ -n "${HATS_REPO:-}" ] && [ -d "${HATS_REPO}/share/codex" ]; then
        _hats_repo_for_schema="$HATS_REPO"
      else
        _hats_repo_for_schema=$(dirname "$(_realpath "${BASH_SOURCE[0]}")")
      fi
      _pinned_schema="$_hats_repo_for_schema/share/codex/cursus-codex-app-server-schema.json"
      if [ ! -f "$_pinned_schema" ]; then
        echo "  WARN cursus.codex.schema_drift: pinned schema missing at $_pinned_schema"
        echo "       Run: hats codex pin-schema  # captures current runtime schema as the pin"
        warnings=$((warnings + 1))
      else
        local _tmp_schema_dir _runtime_bundle
        _tmp_schema_dir=$(mktemp -d 2>/dev/null) || _tmp_schema_dir="/tmp/hats-codex-schema-probe-$$"
        mkdir -p "$_tmp_schema_dir"
        if "$_codex_bin" app-server generate-json-schema --out "$_tmp_schema_dir" >/dev/null 2>&1; then
          _runtime_bundle="$_tmp_schema_dir/codex_app_server_protocol.v2.schemas.json"
          if [ ! -f "$_runtime_bundle" ]; then
            echo "  WARN cursus.codex.schema_drift: codex generate-json-schema did not emit v2 bundle"
            warnings=$((warnings + 1))
          else
            local _pinned_sha _runtime_sha
            _pinned_sha=$(sha256sum "$_pinned_schema" 2>/dev/null | awk '{print $1}')
            _runtime_sha=$(sha256sum "$_runtime_bundle" 2>/dev/null | awk '{print $1}')
            if [ "$_pinned_sha" = "$_runtime_sha" ]; then
              echo "    OK   cursus.codex.schema_drift no drift (sha256=${_pinned_sha:0:12}...)"
            else
              echo "    FAIL cursus.codex.schema_drift: pinned $_pinned_sha != runtime $_runtime_sha"
              echo "         Rollback: revert HEAD to last commit matching runtime, OR re-pin if intentional:"
              echo "           hats codex pin-schema  # captures runtime as new pin"
              issues=$((issues + 1))
            fi
          fi
        else
          echo "  WARN cursus.codex.schema_drift: codex generate-json-schema invocation failed"
          warnings=$((warnings + 1))
        fi
        rm -rf "$_tmp_schema_dir"
      fi
    fi
  fi

  if [ "$show_metrics" -eq 1 ]; then
    _doctor_metrics_section
  fi

  echo "Done. $issues issue(s), $warnings warning(s)."
  [ "$issues" -eq 0 ]
}

cmd_universal_doctor() {
  local providers=(claude codex kimi opencode)
  local provider any=0 rc=0 outputs=()
  for provider in "${providers[@]}"; do
    _configure_provider "$provider"
    if [ "$CURRENT_PROVIDER" = "kimi" ]; then
      [ -n "$(_accounts)" ] || continue
    else
      [ -d "$PROVIDER_DIR" ] || continue
    fi
    any=1
    if [ "${HATS_JSON:-0}" = "1" ]; then
      local out subrc=0
      if [ "$CURRENT_PROVIDER" = "kimi" ]; then
        out=$(cmd_kimi_doctor "$@" 2>/dev/null) || subrc=$?
      else
        out=$(cmd_doctor "$@" 2>/dev/null) || subrc=$?
      fi
      outputs+=("$out")
      [ "$subrc" -ne 0 ] && rc=1
    else
      if [ "$CURRENT_PROVIDER" = "kimi" ]; then
        cmd_kimi_doctor "$@" || rc=1
      else
        cmd_doctor "$@" || rc=1
      fi
      echo ""
    fi
  done

  if [ "$any" -eq 0 ]; then
    if [ "${HATS_JSON:-0}" = "1" ]; then
      echo '{"providers":[],"ok":true}'
    else
      echo "No hats providers initialized. Run 'hats <provider> init'."
    fi
    return 0
  fi

  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "${outputs[@]}" <<'PYEOF'
import json, sys
reports = [json.loads(arg) for arg in sys.argv[1:] if arg.strip()]
print(json.dumps({"providers": reports, "ok": all(r.get("ok", False) for r in reports)}, sort_keys=True))
PYEOF
  fi
  return "$rc"
}

cmd_completion() {
  local shell="${1:-}"
  if [ "${HATS_JSON:-0}" = "1" ]; then
    case "$shell" in
      bash|zsh)
        python3 - "$shell" "$(_hats_cmd_prefix)" <<'PYEOF'
import json, sys
shell, command = sys.argv[1:]
print(json.dumps({
    "command": command,
    "shell": shell,
    "supported_shells": ["bash", "zsh"],
    "source": f'eval "$({command} completion {shell})"',
}, sort_keys=True))
PYEOF
        ;;
      ''|-h|--help)
        python3 - "$(_hats_cmd_prefix)" <<'PYEOF'
import json, sys
command = sys.argv[1]
print(json.dumps({
    "command": command,
    "supported_shells": ["bash", "zsh"],
    "usage": f"{command} completion <bash|zsh>",
}, sort_keys=True))
PYEOF
        ;;
      *) die "Usage: $(_hats_cmd_prefix) completion <bash|zsh>" ;;
    esac
    return
  fi

  case "$shell" in
    bash) _print_bash_completion ;;
    zsh)  _print_zsh_completion ;;
    ''|-h|--help)
      cat <<EOF
Usage: $(_hats_cmd_prefix) completion <bash|zsh>

Emits a shell-completion script to stdout. Source or eval the output to
enable tab completion for the 'hats' command.

  # bash (add to ~/.bashrc):
  eval "\$(hats completion bash)"

  # zsh (add to ~/.zshrc):
  eval "\$(hats completion zsh)"
EOF
      [ -z "$shell" ] && exit 0 || return 0
      ;;
    *) die "Usage: $(_hats_cmd_prefix) completion <bash|zsh>" ;;
  esac
}

_print_bash_completion() {
  cat <<'BASH_COMPLETION'
# hats — bash tab completion
# Emitted by `hats completion bash`. Source via `eval "$(hats completion bash)"`.
_hats_completion() {
  local cur prev words cword
  _init_completion 2>/dev/null || {
    cur="${COMP_WORDS[COMP_CWORD]}"
    prev="${COMP_WORDS[COMP_CWORD-1]}"
    words=("${COMP_WORDS[@]}")
    cword=$COMP_CWORD
  }

  local providers="claude codex kimi opencode"
  local cmds="init add remove rm rename mv list ls swap flip default link unlink status shell-init fix doctor headless sessions completion providers audit export import rotation version help"
  local global_cmds="flip completion providers audit rotation version help"
  local first="${words[1]:-}"
  local second="${words[2]:-}"

  local provider="claude"
  local cmd_idx=1
  if [[ " $providers " == *" $first "* ]]; then
    provider="$first"
    cmd_idx=2
  fi
  local cmd="${words[$cmd_idx]:-}"

  # Position 1: providers + global commands. Provider-scoped account/session
  # commands are offered only after an explicit provider.
  if [ "$cword" -eq 1 ]; then
    COMPREPLY=( $(compgen -W "$providers $global_cmds" -- "$cur") )
    return
  fi

  # Position 2: if position 1 was a provider, offer commands; else offer
  # arguments for the command at position 1.
  if [ "$cword" -eq 2 ] && [[ " $providers " == *" $first "* ]]; then
    COMPREPLY=( $(compgen -W "$cmds" -- "$cur") )
    return
  fi

  # Commands that take an account name as their first arg.
  case "$cmd" in
    add|remove|rm|rename|mv|swap|default|link|unlink|status)
      local root="${HATS_DIR:-$HOME/.hats}/$provider"
      local accts=""
      if [ -d "$root" ]; then
        for d in "$root"/*/; do
          [ -d "$d" ] || continue
          local n; n=$(basename "$d")
          [ "$n" = "base" ] && continue
          accts="$accts $n"
        done
      fi
      COMPREPLY=( $(compgen -W "$accts" -- "$cur") )
      ;;
    flip)
      if [ "$prev" = "--to" ]; then
        COMPREPLY=( $(compgen -W "claude-code codex claude-via-kimi-anthropic opencode" -- "$cur") )
      else
        COMPREPLY=( $(compgen -W "--to --reason --dry-run --help" -- "$cur") )
      fi
      ;;
    list|ls)
      # `--provider <name>` takes an arg — offer the provider list when that
      # was the previous word. Otherwise offer the flag set itself.
      if [ "$prev" = "--provider" ]; then
        COMPREPLY=( $(compgen -W "$providers" -- "$cur") )
      else
        COMPREPLY=( $(compgen -W "--rc-only --expired --provider --help" -- "$cur") )
      fi
      ;;
    doctor)
      COMPREPLY=( $(compgen -W "--metrics --help" -- "$cur") )
      ;;
    completion)
      COMPREPLY=( $(compgen -W "bash zsh" -- "$cur") )
      ;;
    *) COMPREPLY=() ;;
  esac
}
complete -F _hats_completion hats
BASH_COMPLETION
}

_print_zsh_completion() {
  cat <<'ZSH_COMPLETION'
# hats — zsh tab completion
# Emitted by `hats completion zsh`. Source via `eval "$(hats completion zsh)"`.
_hats() {
  local -a cmds providers global_cmds
  providers=(claude codex kimi opencode)
  global_cmds=(
    'flip:Cross-harness credential rotation for mesh agents'
    'completion:Emit shell-completion script (bash|zsh)'
    'providers:Show supported providers'
    'audit:Read the hats audit log (opt-in via HATS_AUDIT=1)'
    'rotation:Credential rotation governance (status|log|rollback)'
    'version:Show version'
    'help:Show help'
  )
  cmds=(
    'init:Initialize hats for the active provider'
    'add:Create a new account'
    'remove:Remove an account'
    'rm:Alias for remove'
    'rename:Rename an account'
    'mv:Alias for rename'
    'list:Show all accounts'
    'ls:Alias for list'
    'swap:Run provider CLI with account home'
    'flip:Cross-harness credential rotation for mesh agents'
    'default:Get or set the default account'
    'link:Share a resource with base'
    'unlink:Isolate a resource'
    'status:Show linked vs isolated resources'
    'shell-init:Emit shell functions for your config'
    'fix:Repair symlinks + verify auth'
    'doctor:Read-only health check'
    'sessions:Count live kimi-code sessions per account (kimi-cli)'
    'completion:Emit shell-completion script (bash|zsh)'
    'providers:Show supported providers'
    'audit:Read the hats audit log (opt-in via HATS_AUDIT=1)'
    'rotation:Credential rotation governance (status|log|rollback)'
    'version:Show version'
    'help:Show help'
  )

  _arguments -C \
    '1: :->first' \
    '2: :->second' \
    '*: :->rest'

  local provider=claude
  local cmd_idx=1
  if (( ${providers[(Ie)$words[2]]} )); then
    provider=$words[2]
    cmd_idx=2
  fi
  local cmd=$words[cmd_idx+1]

  case $state in
    first)
      _describe 'global commands' global_cmds
      _values 'provider' ${providers[@]}
      ;;
    second)
      if (( ${providers[(Ie)$words[2]]} )); then
        _describe 'hats commands' cmds
      else
        _hats_complete_arg $words[2] $provider
      fi
      ;;
    rest)
      _hats_complete_arg $cmd $provider
      ;;
  esac
}

_hats_complete_arg() {
  local cmd="$1" provider="$2"
  local root="${HATS_DIR:-$HOME/.hats}/$provider"
  case "$cmd" in
    add|remove|rm|rename|mv|swap|default|link|unlink|status)
      local -a accts
      [[ -d "$root" ]] || return
      for d in "$root"/*/; do
        [[ -d "$d" ]] || continue
        local n="${d:h:t}"
        [[ "$n" == "base" ]] && continue
        accts+=("$n")
      done
      _describe 'account' accts
      ;;
    list|ls)
      # `--provider <name>` takes an arg; offer provider names when that flag
      # was the previous word, otherwise offer the flag set itself.
      if [[ "$words[CURRENT-1]" == "--provider" ]]; then
        local -a provs; provs=(claude codex kimi opencode)
        _describe 'provider' provs
      else
        local -a list_flags
        list_flags=(
          '--rc-only:Filter to remote-control-scoped tokens'
          '--expired:Filter to past-expiry tokens'
          '--provider:Override the provider (claude|codex|kimi|opencode)'
          '--help:Show list-flag reference'
        )
        _describe 'list flag' list_flags
      fi
      ;;
    doctor)
      local -a doctor_flags
      doctor_flags=(
        '--metrics:Add per-account token-freshness section'
        '--help:Show doctor-flag reference'
      )
      _describe 'doctor flag' doctor_flags
      ;;
    flip)
      if [[ "$words[CURRENT-1]" == "--to" ]]; then
        local -a harnesses; harnesses=(claude-code codex claude-via-kimi-anthropic opencode)
        _describe 'harness' harnesses
      else
        local -a flip_flags
        flip_flags=(
          '--to:Target harness (claude-code|codex|claude-via-kimi-anthropic|opencode)'
          '--reason:Human-readable rotation reason'
          '--dry-run:Preview without executing'
          '--help:Show flip help'
        )
        _describe 'flip flag' flip_flags
      fi
      ;;
    rotation)
      local -a rot_subcmds
      rot_subcmds=(
        'status:Pool health report'
        'log:Show rotation event history'
        'rollback:Execute rollback plan for an event'
        'help:Show rotation help'
      )
      _describe 'rotation subcommand' rot_subcmds
      ;;
    completion)
      local -a shells; shells=(bash zsh)
      _describe 'shell' shells
      ;;
  esac
}

compdef _hats hats
ZSH_COMPLETION
}

_export_import_usage() {
  cat <<EOF
Usage:
  $(_hats_cmd_prefix) export <name> [--out <file>|-] [--backend <auto|age|openssl|none>]
                        [--no-encrypt] [--include-sessions]
  $(_hats_cmd_prefix) import <file> [--as <newname>] [--force]

export
  --out <file>          Write to file instead of stdout. Default: stdout when
                        stdout is a pipe/file, else rejects for safety.
  --backend <name>      Encryption backend (default: auto).
                          auto      — pick best available (age > openssl > none-with-error).
                          age       — interactive 'age -p' (passphrase prompt).
                          openssl   — non-interactive AES-256-CBC + PBKDF2,
                                      passphrase from HATS_EXPORT_PASSWORD env.
                          none      — raw tarball (alias for --no-encrypt).
  --no-encrypt          Shorthand for --backend none. Emits raw tarball with
                        a stderr warning.
  --include-sessions    Include sessions/ dir. Default: excluded (per-machine).

import
  --as <newname>        Rename during import (default: MANIFEST.name).
  --force               Overwrite an existing account of the same name. Default:
                        refuse with a clear error.

Environment:
  HATS_EXPORT_PASSWORD  Required for the openssl backend (passphrase). Used by
                        both export-encrypt and import-decrypt. age-backed
                        bundles ignore this — age always prompts.
EOF
}

_hats_supported_export_backends() {
  # Echo the set of encryption backends this host can perform. Order is
  # priority-descending; the first available is preferred when the operator
  # doesn't pick explicitly. 'none' is always listed (raw-tar fallback).
  command -v age     >/dev/null 2>&1 && echo "age"
  command -v openssl >/dev/null 2>&1 && echo "openssl"
  echo "none"
}

_build_export_manifest() {
  # Emit a MANIFEST.json document to stdout for the named account. Fields
  # follow PRD §Archive format. isolated_files is the intersection of the
  # declared ISOLATED_PATTERNS and what actually lives in the account dir,
  # so partially-initialized accounts still round-trip.
  local name="$1" acct_dir="$2" include_sessions="$3"
  local -a isolated=()
  local f
  for f in .credentials.json .oauth-token .claude.json auth.json config.toml opencode.json opencode.jsonc .hats-foundry; do
    [ -e "$acct_dir/$f" ] && [ ! -L "$acct_dir/$f" ] && isolated+=("$f")
  done
  [ "$include_sessions" = "1" ] && [ -d "$acct_dir/sessions" ] && isolated+=("sessions")

  python3 - "$name" "$CURRENT_PROVIDER" "$VERSION" ${isolated[@]+"${isolated[@]}"} <<'PYEOF'
import json, sys, datetime
name, provider, version, *isolated = sys.argv[1:]
print(json.dumps({
    "name": name,
    "provider": provider,
    "hats_version": version,
    "exported_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "isolated_files": isolated,
}, indent=2))
PYEOF
}

cmd_export() (
  umask 077
  local name="" out="" no_encrypt=0 include_sessions=0 requested_backend=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --out)            shift; [ $# -gt 0 ] || die "$(_export_import_usage)"; out="$1" ;;
      --out=*)          out="${1#--out=}" ;;
      --backend)        shift; [ $# -gt 0 ] || die "$(_export_import_usage)"; requested_backend="$1" ;;
      --backend=*)      requested_backend="${1#--backend=}" ;;
      --no-encrypt)     no_encrypt=1 ;;
      --include-sessions) include_sessions=1 ;;
      -h|--help)        _export_import_usage; return 0 ;;
      --*)              die "Unknown export flag '$1'. See '$(_hats_cmd_prefix) export --help'." ;;
      *)
        if [ -z "$name" ]; then
          name="$1"
        else
          die "export takes exactly one account name"
        fi
        ;;
    esac
    shift || true
  done
  [ -z "$name" ] && die "$(_export_import_usage)"

  local acct_dir
  acct_dir=$(_account_dir "$name")
  _account_exists "$name" || die "Account '$name' not found."

  # Default output: stdout when redirected; else refuse (tarballs are not
  # meant for a terminal).
  if [ -z "$out" ]; then
    if [ -t 1 ]; then
      die "export to a terminal is unsafe — redirect with '--out <file>' or '>'"
    fi
    out="-"
  fi

  # Stage the isolated file set into a clean temp dir, add the MANIFEST,
  # then tar. Using a staging dir instead of 'tar -C' on the account dir
  # avoids accidentally bundling symlinks (which we explicitly never want
  # in an export — the target machine populates its own base links).
  local stage out_tmp=""
  stage=$(mktemp -d -t hats-export-XXXXXX) || die "mktemp failed"
  trap 'rm -rf -- "$stage"; if [ -n "$out_tmp" ]; then rm -f -- "$out_tmp"; fi' EXIT
  _build_export_manifest "$name" "$acct_dir" "$include_sessions" > "$stage/MANIFEST.json"

  local f
  for f in .credentials.json .oauth-token .claude.json auth.json config.toml opencode.json opencode.jsonc .hats-foundry; do
    [ -f "$acct_dir/$f" ] && [ ! -L "$acct_dir/$f" ] && cp "$acct_dir/$f" "$stage/$f"
  done
  if [ "$include_sessions" = "1" ] && [ -d "$acct_dir/sessions" ]; then
    python3 - "$acct_dir/sessions" "$stage/sessions" <<'PYEOF' || die "Cannot export session files."
import os, shutil, stat, sys

source, destination = sys.argv[1:]
if os.path.islink(source):
    sys.exit("Session directory is a symbolic link.")
for directory, folders, files in os.walk(source):
    for name in folders + files:
        mode = os.lstat(os.path.join(directory, name)).st_mode
        if not (stat.S_ISDIR(mode) or stat.S_ISREG(mode)):
            sys.exit("Session exports require regular files and directories.")
shutil.copytree(source, destination)
PYEOF
  fi

  # Pick backend. Resolution order:
  #   1. Explicit --backend wins (validated against the supported set + a
  #      tooling availability check so operator gets a clear error rather
  #      than a confusing downstream failure).
  #   2. --no-encrypt is shorthand for --backend none.
  #   3. Otherwise: auto — prefer age (if installed) for interactive use,
  #      then openssl (if installed AND HATS_EXPORT_PASSWORD is set, since
  #      openssl-without-pass would prompt anyway and we'd lose the
  #      automation-friendly path), then refuse with guidance.
  local backend=""
  if [ -n "$requested_backend" ] && [ "$no_encrypt" = "1" ]; then
    die "--backend and --no-encrypt are mutually exclusive."
  fi
  if [ "$no_encrypt" = "1" ]; then
    backend="none"
  elif [ -n "$requested_backend" ]; then
    backend="$requested_backend"
    case "$backend" in
      age)     command -v age     >/dev/null 2>&1 || die "--backend age requested but 'age' not on PATH." ;;
      openssl) command -v openssl >/dev/null 2>&1 || die "--backend openssl requested but 'openssl' not on PATH." ;;
      none)    : ;;
      *)       die "Unknown --backend '$backend'. Supported: auto, age, openssl, none." ;;
    esac
  else
    if command -v age >/dev/null 2>&1; then
      backend="age"
    elif command -v openssl >/dev/null 2>&1 && [ -n "${HATS_EXPORT_PASSWORD:-}" ]; then
      backend="openssl"
    else
      die "no encryption backend available — install 'age' (interactive) or set HATS_EXPORT_PASSWORD + ensure 'openssl' is on PATH (non-interactive). Or pass --no-encrypt explicitly."
    fi
  fi
  if [ "$backend" = "none" ]; then
    echo "WARN: exporting credentials unencrypted. Anyone with this file can impersonate the account." >&2
  fi

  local out_target=/dev/stdout
  if [ "$out" != "-" ]; then
    out_tmp=$(mktemp "$(dirname -- "$out")/.hats-export.XXXXXX") || die "Cannot create a private export file."
    out_target="$out_tmp"
  fi

  # Build the tarball entry list from the actual stage/ contents (dotfiles
  # included). Avoids ls-pipe-grep + word-splitting issues that the linter
  # flags as SC2010/SC2046; the explicit-glob loop captures names exactly
  # without re-parsing ls output.
  local -a entries=(MANIFEST.json)
  local bn
  for bn in "$stage"/.* "$stage"/*; do
    [ -e "$bn" ] || continue
    bn=$(basename "$bn")
    case "$bn" in
      '.'|'..'|MANIFEST.json) continue ;;
    esac
    entries+=("$bn")
  done

  case "$backend" in
    none)
      COPYFILE_DISABLE=1 tar -cf - -C "$stage" "${entries[@]}" > "$out_target" || die "Account export failed."
      ;;
    age)
      # age -p reads passphrase interactively from /dev/tty. Piping tar's
      # bytes into age occupies stdin so there's no env-var override path
      # for stock age — for automation the operator should pick the openssl
      # backend (HATS_EXPORT_PASSWORD honored).
      if [ -n "${HATS_EXPORT_PASSWORD:-}" ]; then
        echo "WARN: HATS_EXPORT_PASSWORD is set but age -p always prompts interactively; use '--backend openssl' for non-interactive." >&2
      fi
      COPYFILE_DISABLE=1 tar -cf - -C "$stage" "${entries[@]}" \
        | age -p > "$out_target" \
        || die "age encryption failed"
      ;;
    openssl)
      # AES-256-CBC + PBKDF2 (100k iterations, modern default in openssl 3+).
      # Passphrase from HATS_EXPORT_PASSWORD env var via openssl's
      # `-pass env:` so it never appears on the command line (C-6 compliance —
      # bearer-token-in-argv antipattern).
      [ -n "${HATS_EXPORT_PASSWORD:-}" ] \
        || die "openssl backend requires HATS_EXPORT_PASSWORD env var for the passphrase."
      COPYFILE_DISABLE=1 tar -cf - -C "$stage" "${entries[@]}" \
        | openssl enc -aes-256-cbc -pbkdf2 -iter 100000 -salt \
            -pass env:HATS_EXPORT_PASSWORD -out "$out_target" \
        || die "openssl encryption failed (check HATS_EXPORT_PASSWORD)."
      ;;
  esac
  if [ -n "$out_tmp" ]; then
    python3 -c 'import os,sys; os.replace(sys.argv[1], sys.argv[2])' "$out_tmp" "$out" ||
      die "Cannot replace the export destination."
    out_tmp=""
  fi

  _audit_log "export" "account" "$name" "backend" "$backend" "out" "$out"
  if [ "${HATS_JSON:-0}" = "1" ] && [ "$out" != "-" ]; then
    python3 - "$CURRENT_PROVIDER" "$name" "$backend" "$out" "$include_sessions" <<'PYEOF'
import json, os, sys
provider, account, backend, out, include_sessions = sys.argv[1:6]
try:
    size = os.path.getsize(out)
except OSError:
    size = None
print(json.dumps({
    "provider": provider,
    "account": account,
    "backend": backend,
    "out": out,
    "include_sessions": include_sessions == "1",
    "bytes": size,
    "ok": True,
}, sort_keys=True))
PYEOF
  elif [ "$out" != "-" ]; then
    echo "Exported '$name' to $out ($backend-encrypted)." >&2
  fi
)

_extract_account_archive() {
  python3 - "$@" <<'PYEOF'
from pathlib import Path
import shutil
import sys
import tarfile

archive_path, staging_dir = sys.argv[1:]
root = Path(staging_dir)
allowed_files = {
    "MANIFEST.json", ".credentials.json", ".oauth-token", ".claude.json",
    "auth.json", "config.toml", "opencode.json", "opencode.jsonc", ".hats-foundry",
}
members = {}
seen = set()
metadata = set()
try:
    with tarfile.open(archive_path, "r:*") as archive:
        for member in archive:
            parts = member.name.split("/")
            if any(part in ("", ".", "..") for part in parts) or any(
                ord(char) < 32 or ord(char) == 127 for char in member.name
            ):
                sys.exit("Archive contains an invalid path.")
            if member.name in seen:
                sys.exit("Archive contains duplicate entries.")
            seen.add(member.name)
            # Older macOS exports contain AppleDouble sidecars. Their bytes
            # are never written to disk during import.
            if parts[-1].startswith("._") and member.isfile():
                with archive.extractfile(member) as source:
                    if source.read(4) == b"\x00\x05\x16\x07":
                        metadata.add("/".join(parts[:-1] + [parts[-1][2:]]))
                        continue
            standalone = member.name in allowed_files and member.isfile()
            session = parts[0] == "sessions" and (
                member.isdir() or (len(parts) > 1 and member.isfile())
            )
            if not (standalone or session):
                sys.exit("Archive contains an unsupported entry.")
            members[member.name] = member
        if "MANIFEST.json" not in members or not metadata.issubset(members):
            sys.exit("Archive lacks MANIFEST.json.")
        for name, member in members.items():
            destination = root.joinpath(*name.split("/"))
            if member.isdir():
                destination.mkdir(parents=True, exist_ok=True)
            else:
                destination.parent.mkdir(parents=True, exist_ok=True)
                with archive.extractfile(member) as source, destination.open("xb") as output:
                    shutil.copyfileobj(source, output)
except (OSError, tarfile.TarError, ValueError):
    sys.exit("Account archive could not be extracted safely.")
PYEOF
}

cmd_import() (
  umask 077
  local in_file="" as_name="" force=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --as)    shift; [ $# -gt 0 ] || die "$(_export_import_usage)"; as_name="$1" ;;
      --as=*)  as_name="${1#--as=}" ;;
      --force) force=1 ;;
      -h|--help) _export_import_usage; return 0 ;;
      --*)     die "Unknown import flag '$1'. See '$(_hats_cmd_prefix) import --help'." ;;
      *)
        if [ -z "$in_file" ]; then
          in_file="$1"
        else
          die "import takes exactly one file path"
        fi
        ;;
    esac
    shift || true
  done
  [ -z "$in_file" ] && die "$(_export_import_usage)"
  [ -f "$in_file" ] || die "input file not found: $in_file"
  [ -d "$PROVIDER_DIR" ] || die "hats not initialized for $CURRENT_PROVIDER. Run '$(_hats_cmd_prefix) init'."

  local stage
  stage=$(mktemp -d -t hats-import-XXXXXX) || die "mktemp failed"
  trap 'rm -rf -- "$stage"' EXIT

  # Sniff the file header to pick a decryption path:
  #   - age      → first bytes are "age-encryption.org/v1"
  #   - openssl  → first bytes are "Salted__" (openssl enc -salt magic)
  #   - raw tar  → fallthrough; cp + extract.
  local decrypted="$stage/bundle.tar"
  if head -c 64 "$in_file" | _portable_grep_binary -q '^age-encryption.org'; then
    command -v age >/dev/null 2>&1 || die "archive is age-encrypted but 'age' is not on PATH."
    # age herestring + pipe collision is the same as in cmd_export — leave
    # age in interactive mode; no env-var path.
    if [ -n "${HATS_EXPORT_PASSWORD:-}" ]; then
      echo "WARN: HATS_EXPORT_PASSWORD is set but age -d prompts interactively; env var ignored." >&2
    fi
    age -d -o "$decrypted" "$in_file" \
      || die "age decryption failed"
  elif head -c 64 "$in_file" | _portable_grep_binary -q '^Salted__'; then
    command -v openssl >/dev/null 2>&1 || die "archive is openssl-encrypted but 'openssl' is not on PATH."
    [ -n "${HATS_EXPORT_PASSWORD:-}" ] \
      || die "openssl-encrypted archive requires HATS_EXPORT_PASSWORD env var for decryption."
    openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 \
        -pass env:HATS_EXPORT_PASSWORD -in "$in_file" -out "$decrypted" \
      || die "openssl decryption failed (check HATS_EXPORT_PASSWORD or wrong-cipher archive)."
  else
    cp "$in_file" "$decrypted"
  fi

  mkdir -p "$stage/extracted"
  _extract_account_archive "$decrypted" "$stage/extracted" ||
    die "archive contains rejected entries or could not be read."

  [ -f "$stage/extracted/MANIFEST.json" ] || die "MANIFEST.json missing from archive."

  # Parse + validate manifest.
  local manifest_info
  manifest_info=$(python3 - "$stage/extracted/MANIFEST.json" "$VERSION" <<'PYEOF'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception as e:
    print(f'error=manifest parse failed: {e}'); sys.exit(0)
name = d.get('name', '')
provider = d.get('provider', '')
exp_ver = d.get('hats_version', '')
cur_ver = sys.argv[2]
# Major-version compatibility: same leading integer.
exp_major = exp_ver.split('.', 1)[0] if exp_ver else ''
cur_major = cur_ver.split('.', 1)[0]
compat = (exp_major == cur_major)
print(f'name={name}')
print(f'provider={provider}')
print(f'hats_version={exp_ver}')
print(f'compat={compat}')
PYEOF
)
  local m_name="" m_provider="" m_ver="" m_compat="" m_err=""
  local _k _v
  while IFS='=' read -r _k _v; do
    case "$_k" in
      name)         m_name="$_v" ;;
      provider)     m_provider="$_v" ;;
      hats_version) m_ver="$_v" ;;
      compat)       m_compat="$_v" ;;
      error)        m_err="$_v" ;;
    esac
  done <<< "$manifest_info"

  [ -n "$m_err" ] && die "$m_err"
  [ "$m_compat" = "True" ] || die "archive hats_version '$m_ver' is not compatible with local '$VERSION' (major differs)."
  [ "$m_provider" = "$CURRENT_PROVIDER" ] \
    || die "archive provider '$m_provider' does not match active provider '$CURRENT_PROVIDER'. Use 'hats $m_provider import'."

  local target="${as_name:-$m_name}"
  _validate_name "$target"
  if [ -e "$stage/extracted/.hats-foundry" ] || [ -L "$stage/extracted/.hats-foundry" ]; then
    if ! _is_foundry_account "$stage/extracted" || ! _foundry_config "$stage/extracted" >/dev/null; then
      die "Invalid Foundry account configuration in archive."
    fi
    _check_add_name "$target"
  fi
  local target_dir registered_provider
  target_dir=$(_account_dir "$target")
  registered_provider=$(_account_provider_from_registry "$target")
  if [ -n "$registered_provider" ] && [ "$registered_provider" != "$CURRENT_PROVIDER" ]; then
    die "Account '$target' already exists under $registered_provider."
  fi

  if _account_exists "$target"; then
    [ "$force" = "1" ] || die "Account '$target' already exists. Use --force to overwrite."
    _remove_account_dirs "$target"
    _deregister_account "$target"
  fi

  _create_new_account_dir "$target"
  # Copy staged files into the account directory with private permissions.
  local f
  for f in .credentials.json .oauth-token .claude.json auth.json config.toml opencode.json opencode.jsonc .hats-foundry; do
    if [ -e "$stage/extracted/$f" ]; then
      cp -p "$stage/extracted/$f" "$target_dir/$f"
      case "$f" in
        .credentials.json|.oauth-token|auth.json) chmod 600 "$target_dir/$f" 2>/dev/null || true ;;
      esac
    fi
  done
  if [ -d "$stage/extracted/sessions" ]; then
    cp -a "$stage/extracted/sessions" "$target_dir/sessions"
  fi

  # Wire up shared base symlinks so the imported account has the same
  # shared-resource view as a fresh `hats add <target>` on this machine.
  _register_account "$target" "$CURRENT_PROVIDER"
  _setup_account_dir "$target"

  _audit_log "import" "account" "$target" "source_name" "$m_name" "source_version" "$m_ver"
  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "$CURRENT_PROVIDER" "$target" "$target_dir" "$m_name" "$m_ver" "$in_file" "$force" <<'PYEOF'
import json, sys
provider, account, account_dir, source_name, source_version, in_file, force = sys.argv[1:8]
print(json.dumps({
    "provider": provider,
    "account": account,
    "account_dir": account_dir,
    "source_name": source_name,
    "source_version": source_version,
    "in": in_file,
    "force": force == "1",
    "ok": True,
}, sort_keys=True))
PYEOF
  else
    echo "Imported '$target' (from '$m_name', hats_version=$m_ver) into $target_dir." >&2
  fi
)

_verify_one_account() {
  # Deep-verify one account's credentials and runtime surface. Distinct from
  # `doctor`, which checks the layout (dirs, symlinks, permissions) — this
  # walks the token semantics: is the JSON well-formed, is expiry still in
  # the future or at least backed by a refresh token, are the required
  # scopes present, does the provider CLI version read cleanly.
  #
  # Emits one line per check, prefixed with '    PASS'/'    WARN'/'    FAIL'.
  # The caller (cmd_verify) tallies issues + warnings by counting the FAIL/
  # WARN prefixes in the captured output — this avoids `local -n` namerefs
  # which were a bash 4.3+ feature (macOS ships bash 3.2 by default).
  local name="$1"
  local default="$2"

  local acct_dir cfile
  acct_dir=$(_account_dir "$name")
  cfile=$(_credential_file "$name")

  local marker=" "
  [ "$name" = "$default" ] && marker="*"
  echo "  $marker $name"

  if _is_foundry_account "$acct_dir"; then
    if _foundry_auth_check "$acct_dir"; then
      echo "    PASS Microsoft Foundry Entra ID token acquired via Azure CLI"
    else
      echo "    FAIL Cannot acquire a Foundry token. Check Azure CLI and run '$(_hats_cmd_prefix) add $name'."
    fi
    return
  fi

  if [ -z "$PRIMARY_AUTH_FILE" ]; then
    echo "    PASS no provider-owned credential file expected"
    echo "    PASS $RUNTIME_ENV_VAR=$acct_dir"
    return
  fi

  if [ ! -f "$cfile" ]; then
    echo "    FAIL credentials file missing: $(basename "$cfile")"
    return
  fi

  if [ "$CURRENT_PROVIDER" = "claude" ] && _claude_uses_oauth_token_file; then
    local mode
    mode=$(_portable_stat_mode "$cfile")
    case "$mode" in
      600|400) echo "    PASS oauth token mode=$mode" ;;
      *)       echo "    WARN oauth token mode=$mode (expected 600 or 400)" ;;
    esac

    if [ ! -s "$cfile" ]; then
      echo "    FAIL oauth token file is empty"
      return
    fi
    echo "    PASS oauth token file is non-empty"

    local probe
    probe=$(python3 - "$cfile" "$acct_dir" <<'PYEOF' 2>/dev/null
import json, os, subprocess, sys
token_path, acct_dir = sys.argv[1], sys.argv[2]
try:
    token = open(token_path).read().strip()
except Exception as e:
    print(f'error=cannot read oauth token file: {e}')
    sys.exit(0)
if not token:
    print('error=empty oauth token')
    sys.exit(0)
env = os.environ.copy()
env['CLAUDE_CODE_OAUTH_TOKEN'] = token
env['CLAUDE_CONFIG_DIR'] = acct_dir
try:
    proc = subprocess.run(
        ['claude', 'auth', 'status'],
        capture_output=True,
        text=True,
        env=env,
    )
except Exception as e:
    print(f"error=cannot run 'claude auth status': {e}")
    sys.exit(0)
raw = (proc.stdout or '').strip()
if not raw:
    err = (proc.stderr or '').strip().replace('\n', ' ')[:160]
    print(f'error={err or ("claude auth status rc=%d with empty output" % proc.returncode)}')
    sys.exit(0)
try:
    data = json.loads(raw)
except Exception as e:
    print(f'error=invalid auth status JSON: {e}')
    sys.exit(0)
print(f'logged_in={bool(data.get("loggedIn"))}')
print(f'auth_method={data.get("authMethod", "unknown")}')
print(f'api_provider={data.get("apiProvider", "unknown")}')
print(f'email={data.get("email", "")}')
PYEOF
)
    local err="" logged_in="" auth_method="" api_provider="" email=""
    local _k _v
    while IFS='=' read -r _k _v; do
      case "$_k" in
        error)        err="$_v" ;;
        logged_in)    logged_in="$_v" ;;
        auth_method)  auth_method="$_v" ;;
        api_provider) api_provider="$_v" ;;
        email)        email="$_v" ;;
      esac
    done <<< "$probe"

    if [ -n "$err" ]; then
      echo "    FAIL oauth token status: $err"
      return
    fi
    if [ "$logged_in" = "True" ]; then
      echo "    PASS token accepted by claude auth status (${auth_method}; ${api_provider}${email:+; $email})"
    else
      echo "    FAIL token not accepted by claude auth status"
    fi
    echo "    WARN remote-control unavailable with setup-token / CLAUDE_CODE_OAUTH_TOKEN on macOS"
    return
  fi

  # 1. JSON parse — reject anything that would silently null out in _token_info.
  if ! python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$cfile" 2>/dev/null; then
    echo "    FAIL credentials file is not valid JSON"
    return
  fi
  echo "    PASS credentials parse as JSON"

  # 2. File mode — credentials should be 600 / 400.
  local mode
  mode=$(_portable_stat_mode "$cfile")
  case "$mode" in
    600|400) echo "    PASS credentials mode=$mode" ;;
    *)       echo "    WARN credentials mode=$mode (expected 600 or 400)" ;;
  esac

  # 3. Provider-specific token semantics. Genuine data asymmetry — claude
  # parses claudeAiOauth (expiresAt/refreshToken/scopes); codex parses
  # tokens.account_id + reads config.toml. Each provider has its own
  # inline python probe + its own checks derived from it. Shared dispatch
  # doesn't fit; the provider-specific bodies are where the interesting
  # differences live. Symmetry-check still enforces both-arms-present.
  case "$CURRENT_PROVIDER" in
    claude)
      local probe
      probe=$(python3 - "$cfile" <<'PYEOF' 2>/dev/null
import json, sys, time
try:
    d = json.load(open(sys.argv[1]))
    auth = d.get('claudeAiOauth') or {}
    if not auth:
        print('error=no claudeAiOauth key')
        sys.exit(0)
    exp_ms = auth.get('expiresAt')
    if not isinstance(exp_ms, (int, float)):
        print('error=expiresAt missing or non-numeric')
        sys.exit(0)
    now_s = time.time()
    horizon_h = (exp_ms / 1000 - now_s) / 3600
    print(f'horizon_h={horizon_h:.2f}')
    print(f'has_refresh={bool(auth.get("refreshToken"))}')
    scopes = auth.get('scopes') or []
    print(f'has_rc={"user:sessions:claude_code" in scopes}')
    print(f'scopes={",".join(scopes) if scopes else "(none)"}')
except Exception as e:
    print(f'error=cannot parse credentials file: {e}')
PYEOF
)
      local err="" horizon="" has_refresh="" has_rc="" scopes=""
      local _k _v
      while IFS='=' read -r _k _v; do
        case "$_k" in
          error)       err="$_v" ;;
          horizon_h)   horizon="$_v" ;;
          has_refresh) has_refresh="$_v" ;;
          has_rc)      has_rc="$_v" ;;
          scopes)      scopes="$_v" ;;
        esac
      done <<< "$probe"

      if [ -n "$err" ]; then
        echo "    FAIL claude token: $err"
        return
      fi

      # Expiry horizon. Claude access tokens are ~8h; positive horizon is ok;
      # negative with refresh token is auto-recoverable; negative without
      # refresh token is a hard fail (the operator must /login again).
      local neg=0
      case "$horizon" in
        -*) neg=1 ;;
      esac
      if [ "$neg" = "0" ]; then
        echo "    PASS token expiry in ${horizon}h"
      elif [ "$has_refresh" = "True" ]; then
        # claude CLI 1.0+ refreshes claudeAiOauth on launch; expired
        # token + present refreshToken is normal-operation state.
        echo "    PASS access token expired (${horizon}h) but refreshToken present — claude CLI refreshes on launch"
      else
        echo "    FAIL token expired (${horizon}h) and no refreshToken — /login required"
      fi

      # RC-scope presence is warn-only: some operators deliberately use non-RC
      # accounts for automation that doesn't need remote-control.
      if [ "$has_rc" = "True" ]; then
        echo "    PASS remote-control scope present"
      else
        echo "    WARN no remote-control scope (scopes: $scopes)"
      fi
      ;;
    codex)
      # Codex auth.json carries more than account_id — id_token (JWT with an
      # `exp` claim), access_token, refresh_token, plus auth_mode and
      # last_refresh. OAuth-mode verify mirrors claude's expiry/refresh
      # semantics; api_key mode asserts OPENAI_API_KEY non-null. A stale
      # id_token with no refresh_token (or a wildly stale last_refresh) can
      # no longer auto-recover — surface those instead of green-flagging on
      # tokens.account_id presence alone.
      local probe
      probe=$(python3 - "$cfile" <<'PYEOF' 2>/dev/null
import base64, datetime, json, sys, time
try:
    d = json.load(open(sys.argv[1]))
    tokens = d.get('tokens') or {}
    print(f'auth_mode={d.get("auth_mode", "") or ""}')
    api_key = d.get('OPENAI_API_KEY')
    print(f'api_key_set={bool(api_key)}')
    if not tokens:
        print('tokens_present=False')
    else:
        print('tokens_present=True')
        print(f'account_id={tokens.get("account_id", "")}')
        print(f'has_refresh={bool(tokens.get("refresh_token"))}')
        # JWT id_token: decode middle (payload) segment only — no signature
        # verification needed, just read `exp`. base64url without padding.
        idt = tokens.get('id_token') or ''
        parts = idt.split('.')
        if len(parts) == 3:
            b64 = parts[1] + '=' * (-len(parts[1]) % 4)
            try:
                payload = json.loads(base64.urlsafe_b64decode(b64))
                exp = payload.get('exp')
                if isinstance(exp, (int, float)):
                    horizon_h = (exp - time.time()) / 3600
                    print(f'horizon_h={horizon_h:.2f}')
            except Exception:
                pass
    lr = d.get('last_refresh')
    # last_refresh is codex-written ISO-8601 with nanosecond precision
    # ("...Z"). strptime on the first 19 chars is portable across pythons.
    if isinstance(lr, str) and len(lr) >= 19:
        try:
            dt = datetime.datetime.strptime(lr[:19], '%Y-%m-%dT%H:%M:%S').replace(tzinfo=datetime.timezone.utc)
            age_d = (datetime.datetime.now(datetime.timezone.utc) - dt).total_seconds() / 86400
            print(f'last_refresh_age_d={age_d:.1f}')
        except Exception:
            pass
except Exception as e:
    print(f'error=cannot parse credentials file: {e}')
PYEOF
)
      local err="" auth_mode="" api_key_set="" tokens_present="" acct_id=""
      local has_refresh="" horizon="" refresh_age=""
      local _k _v
      while IFS='=' read -r _k _v; do
        case "$_k" in
          error)              err="$_v" ;;
          auth_mode)          auth_mode="$_v" ;;
          api_key_set)        api_key_set="$_v" ;;
          tokens_present)     tokens_present="$_v" ;;
          account_id)         acct_id="$_v" ;;
          has_refresh)        has_refresh="$_v" ;;
          horizon_h)          horizon="$_v" ;;
          last_refresh_age_d) refresh_age="$_v" ;;
        esac
      done <<< "$probe"

      if [ -n "$err" ]; then
        echo "    FAIL codex token: $err"
        return
      fi

      # auth_mode sanity. Observed values on real codex auth.json files:
      # 'chatgpt' / 'device_auth' (OAuth), 'api_key' (OPENAI_API_KEY path).
      # Cross-check declared mode against the fields that mode requires.
      # Legacy files without auth_mode infer from contents.
      case "$auth_mode" in
        chatgpt|device_auth)
          if [ "$tokens_present" = "True" ]; then
            echo "    PASS auth_mode=$auth_mode with tokens present (account_id=${acct_id:-unknown})"
          else
            echo "    FAIL auth_mode=$auth_mode but tokens missing — re-run 'codex login'"
            return
          fi
          ;;
        api_key)
          if [ "$api_key_set" = "True" ]; then
            echo "    PASS auth_mode=api_key with OPENAI_API_KEY set"
          else
            echo "    FAIL auth_mode=api_key but OPENAI_API_KEY null/empty — re-run 'codex login --with-api-key'"
            return
          fi
          ;;
        '')
          if [ "$tokens_present" = "True" ]; then
            echo "    WARN auth_mode missing (legacy); tokens present (account_id=${acct_id:-unknown})"
          elif [ "$api_key_set" = "True" ]; then
            echo "    WARN auth_mode missing (legacy); OPENAI_API_KEY set"
          else
            echo "    FAIL auth_mode missing AND no tokens AND no OPENAI_API_KEY — re-run 'codex login'"
            return
          fi
          ;;
        *)
          echo "    WARN unrecognized auth_mode=$auth_mode (verify assumes chatgpt|device_auth|api_key)"
          ;;
      esac

      # OAuth-mode expiry horizon. api_key mode has no id_token to check.
      if [ "$auth_mode" = "chatgpt" ] || [ "$auth_mode" = "device_auth" ] \
         || { [ -z "$auth_mode" ] && [ "$tokens_present" = "True" ]; }; then
        if [ -z "$horizon" ]; then
          echo "    WARN id_token has no decodable exp claim (skipping expiry check)"
        else
          local neg=0
          case "$horizon" in -*) neg=1 ;; esac
          if [ "$neg" = "0" ]; then
            echo "    PASS id_token expiry in ${horizon}h"
          elif [ "$has_refresh" = "True" ]; then
            # Expired but refreshable. Cross-check last_refresh age — a
            # refresh_token that hasn't successfully rotated in >90d is
            # usually already invalidated server-side.
            local stale_refresh=0
            if [ -n "$refresh_age" ]; then
              case "$refresh_age" in
                -*) ;;
                *)  stale_refresh=$(awk -v a="$refresh_age" 'BEGIN { print (a > 90) ? 1 : 0 }') ;;
              esac
            fi
            if [ "$stale_refresh" = "1" ]; then
              echo "    FAIL id_token expired (${horizon}h) and last_refresh ${refresh_age}d old — refresh_token likely invalidated; re-run 'hats codex add <name>'"
            else
              # Codex can refresh an expired token on launch.
              echo "    PASS id_token expired (${horizon}h) but refresh_token present (last_refresh ${refresh_age:-?}d ago) — codex CLI refreshes on launch"
            fi
          else
            echo "    FAIL id_token expired (${horizon}h) and no refresh_token — re-run 'codex login'"
          fi
        fi
      fi

      # config.toml credential-store mode — 'file' is the only hats-supported
      # value; 'keyring'/'auto' breaks the per-account isolation promise.
      if [ -f "$acct_dir/config.toml" ]; then
        local store
        store=$(grep '^cli_auth_credentials_store' "$acct_dir/config.toml" 2>/dev/null \
                | head -1 | sed -E 's/^[^=]*=[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/' | tr -d '[:space:]')
        case "$store" in
          file)  echo "    PASS config.toml cli_auth_credentials_store=file" ;;
          '')    echo "    WARN config.toml has no cli_auth_credentials_store line" ;;
          *)     echo "    FAIL config.toml cli_auth_credentials_store=$store (hats requires 'file')" ;;
        esac
      fi

      # Server-side liveness probe — `codex login status` hits OpenAI's auth
      # endpoint with the stored tokens and is the only non-billing E2E
      # signal that the full auth chain works. Respects CODEX_HOME, so per-
      # account. Separate line from the auth-semantics checks above so
      # operators can distinguish "my creds are fine, network blipped" from
      # "my creds are broken." Missing CLI or network failure is WARN, never
      # FAIL — doctor-exit semantics must not flip on a transient offline.
      if command -v "$RUNTIME_COMMAND" >/dev/null 2>&1; then
        local _probe_out _probe_rc=0
        _probe_out=$(CODEX_HOME="$acct_dir" _hats_timeout 5 "$RUNTIME_COMMAND" login status 2>&1) || _probe_rc=$?
        if [ "$_probe_rc" -eq 0 ]; then
          echo "    PASS codex login status: $(printf '%s' "$_probe_out" | head -1)"
        elif [ "$_probe_rc" -eq 124 ]; then
          echo "    WARN codex login status timed out (>5s) — network or daemon offline"
        else
          # codex login exits nonzero when the server rejects the stored
          # tokens (true creds-broken signal) OR when the binary can't reach
          # the network (transient). We can't cleanly distinguish, so WARN
          # rather than FAIL per the doctor-exit-stability policy — the
          # auth-semantics checks above already catch expired/missing tokens
          # as FAIL where appropriate.
          echo "    WARN codex login status failed (rc=$_probe_rc) — check network or re-run 'codex login': $(printf '%s' "$_probe_out" | head -1)"
        fi
      else
        echo "    WARN codex not on PATH — skipping liveness probe"
      fi
      ;;
  esac
}

cmd_verify() {
  local only="" all=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --all)     all=1 ;;
      -h|--help)
        cat <<EOF
Usage: $(_hats_cmd_prefix) verify [<account>|--all]

Deep per-account semantic check that complements 'hats doctor' (layout
checks). Walks token internals: JSON parse, file permissions, expiry
horizon, scope presence, and provider-specific sanity. Read-only; never
mutates state.

  <account>   Verify only the named account (default).
  --all       Verify every account in the active provider's tree.

Exit 0 if no failures, 1 otherwise.
EOF
        return 0
        ;;
      --*)       die "Unknown verify flag '$1'. Try '$(_hats_cmd_prefix) verify --help'." ;;
      *)
        if [ -z "$only" ]; then
          only="$1"
        else
          die "verify takes at most one account name"
        fi
        ;;
    esac
    shift || true
  done

  [ -d "$PROVIDER_DIR" ] || die "hats not initialized for $CURRENT_PROVIDER. Run '$(_hats_cmd_prefix) init'."

  local json_mode=0
  [ "${HATS_JSON:-0}" = "1" ] && json_mode=1

  [ "$json_mode" -eq 0 ] && echo "Running hats verify for $CURRENT_PROVIDER..."

  # Tooling preflight — matches doctor's first section, but terser since verify
  # focuses on the accounts themselves.
  local issues=0 warnings=0
  local tool_lines=()
  if command -v python3 >/dev/null 2>&1; then
    tool_lines+=("OK   python3 found")
    [ "$json_mode" -eq 0 ] && echo "  OK   python3 found"
  else
    tool_lines+=("FAIL python3 not on PATH (cannot parse credential JSON)")
    [ "$json_mode" -eq 0 ] && echo "  FAIL python3 not on PATH (cannot parse credential JSON)"
    issues=$((issues + 1))
  fi
  local _vbin _vrc=0 _vline
  _vbin=$(_resolve_harness_bin "$RUNTIME_COMMAND") || _vrc=$?
  if [ "$_vrc" -le 1 ]; then
    local ver
    ver=$("$_vbin" --version 2>/dev/null | head -1) || true
    if [ "$_vrc" -eq 0 ]; then
      _vline="OK   $RUNTIME_COMMAND found${ver:+ ($ver)}"
    else
      # Off this shell's PATH is NOT "accounts can't launch sessions" — that
      # claim was false whenever the harness spawns with its own PATH.
      _vline="WARN $RUNTIME_COMMAND off this shell's PATH, present at $_vbin${ver:+ ($ver)}"
      warnings=$((warnings + 1))
    fi
  else
    _vline="WARN $RUNTIME_COMMAND not found on PATH or in any known install directory — accounts can't launch sessions"
    warnings=$((warnings + 1))
  fi
  tool_lines+=("$_vline")
  if [ "$json_mode" -eq 0 ]; then echo "  $_vline"; fi

  local default
  default=$(_default_account)

  # Pick the account set to verify.
  local names
  if [ "$all" = "1" ]; then
    names=$(_accounts)
  elif [ -n "$only" ]; then
    _account_exists "$only" || die "Account '$only' not found."
    names="$only"
  else
    if [ -n "$default" ]; then
      names="$default"
    else
      die "no default account set; use '$(_hats_cmd_prefix) verify <account>' or '--all'."
    fi
  fi

  # Capture per-account output so we can tally issues + warnings by prefix
  # after the fact. This sidesteps bash 4.3+ `local -n` nameref passing,
  # which macOS's default bash 3.2 doesn't support. `grep -c` exits 1 when
  # there are no matches — under `set -e` that would short-circuit the loop
  # and skip the summary, so each grep is wrapped with `|| true`.
  local per_acct _fc _wc
  local account_json_lines=()
  for name in $names; do
    per_acct=$(_verify_one_account "$name" "$default")
    [ "$json_mode" -eq 0 ] && printf '%s\n' "$per_acct"
    _fc=$(printf '%s\n' "$per_acct" | grep -c '^    FAIL ' || true)
    _wc=$(printf '%s\n' "$per_acct" | grep -c '^    WARN ' || true)
    issues=$((issues + ${_fc:-0}))
    warnings=$((warnings + ${_wc:-0}))
    if [ "$json_mode" -eq 1 ]; then
      account_json_lines+=("$(python3 - "$name" "${_fc:-0}" "${_wc:-0}" "$per_acct" <<'PYEOF'
import json, sys
name, failures, warnings, output = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
print(json.dumps({
    "account": name,
    "ok": failures == 0,
    "failures": failures,
    "warnings": warnings,
    "lines": output.splitlines(),
}, sort_keys=True))
PYEOF
)")
    fi
  done

  if [ "$json_mode" -eq 1 ]; then
    local tools_json accounts_json
    tools_json=$(printf '%s\n' "${tool_lines[@]}" | python3 -c 'import json,sys; print(json.dumps([line.rstrip("\n") for line in sys.stdin if line.rstrip("\n")]))')
    if [ "${#account_json_lines[@]}" -eq 0 ]; then
      accounts_json="[]"
    else
      accounts_json=$(printf '[%s]' "$(IFS=,; echo "${account_json_lines[*]+${account_json_lines[*]}}")")
    fi
    python3 - "$CURRENT_PROVIDER" "$issues" "$warnings" "$tools_json" "$accounts_json" <<'PYEOF'
import json, sys
provider, issues, warnings, tools_json, accounts_json = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], sys.argv[5]
print(json.dumps({
    "provider": provider,
    "ok": issues == 0,
    "issues": issues,
    "warnings": warnings,
    "tools": json.loads(tools_json),
    "accounts": json.loads(accounts_json),
}, sort_keys=True))
PYEOF
  else
    echo ""
    echo "Done. $issues issue(s), $warnings warning(s)."
  fi
  [ "$issues" -eq 0 ]
}

_infisical_fetch() {
  # Fetch an Infisical secret for use by the caller.
  #
  # Usage: _infisical_fetch <secret-path-with-name> [<env-file>] [<project-id>]
  #
  #   secret-path-with-name: full secret address, e.g.
  #     "/apps/hats/KIMI_API_KEY" — split on last "/" into
  #     path + name; "/" prefix preserved (Infisical convention).
  #   env-file: optional override; defaults to HATS_INFISICAL_ENV_FILE
  #     env var → HATS_KIMI_ENV_FILE → $HOME/.infisical.env.
  #   project-id: optional override; defaults to HATS_INFISICAL_PROJECT_ID
  #     env var → HATS_KIMI_INFISICAL_PROJECT_ID.
  #
  # Stdout: the secret value (and ONLY the secret value) on success.
  # Stderr: diagnostic on failure.
  # Exit: 0 on success with stdout populated, non-zero on any failure
  # path; stdout stays empty rather than leaking partial output.
  #
  # NEVER persists the secret. Subshell-isolated env-file sourcing so
  # token + creds never leak to caller's shell.
  local _full_path="${1:?_infisical_fetch: secret-path required (e.g. /apps/hats/KIMI_API_KEY)}"
  local _env_file="${2:-${HATS_INFISICAL_ENV_FILE:-${HATS_KIMI_ENV_FILE:-$HOME/.infisical.env}}}"
  local _project_id="${3:-${HATS_INFISICAL_PROJECT_ID:-$HATS_KIMI_INFISICAL_PROJECT_ID}}"

  command -v infisical >/dev/null 2>&1 \
    || { echo "infisical: CLI not on PATH; install + configure machine-identity auth." >&2; return 1; }
  [ -f "$_env_file" ] \
    || { echo "infisical: env-file $_env_file missing — need INFISICAL_UNIVERSAL_AUTH_CLIENT_ID + _SECRET." >&2; return 1; }
  [ -n "$_project_id" ] \
    || { echo "infisical: project-id unset — set HATS_INFISICAL_PROJECT_ID or HATS_KIMI_INFISICAL_PROJECT_ID." >&2; return 1; }

  # Split on last "/" → path = everything before, name = last segment.
  local _secret_name="${_full_path##*/}"
  local _secret_path="${_full_path%/*}"
  if [ -z "$_secret_name" ] || [ "$_secret_name" = "$_full_path" ]; then
    echo "infisical: malformed secret-path '$_full_path' (expected /path/NAME)" >&2
    return 1
  fi
  [ -n "$_secret_path" ] || _secret_path="/"

  (
    # C-6(b)/Amendment 236 (MSH-1802): NEVER pass --client-id/--client-secret
    # or --token on argv — that lands the value verbatim in the audit-log
    # EXECVE/PROCTITLE record and makes it /proc/PID/cmdline-scrapable live
    # by any uid-1000 process while the call runs. `set -a` before sourcing
    # so the env-file's bare (non-export) vars are actually inherited by the
    # infisical child process — a plain `.` leaves them shell-local, which
    # silently falls through to an interactive-login prompt and fails.
    set +u
    set -a
    # shellcheck disable=SC1090  # env-file path is runtime-overridable
    . "$_env_file" 2>/dev/null
    set +a
    : "${INFISICAL_UNIVERSAL_AUTH_CLIENT_ID:?}" "${INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET:?}"
    _tok=$(INFISICAL_DISABLE_UPDATE_CHECK=true INFISICAL_SHIM_TRUST_CALLER_CAPTURE=1 \
      infisical login --method=universal-auth \
      --silent --plain 2>/dev/null) || exit 1
    # MSH-1740: --plain --silent can still print an update-nag banner ahead
    # of the token; keep only the last line.
    _tok="${_tok##*$'\n'}"
    [ -n "$_tok" ] || exit 1
    INFISICAL_TOKEN="$_tok" INFISICAL_DISABLE_UPDATE_CHECK=true \
      infisical secrets get "$_secret_name" \
      --path "$_secret_path" \
      --projectId="$_project_id" \
      --plain --silent 2>/dev/null
  ) 2>/dev/null
}

_kimi_fetch_api_key() {
  # Fetch the Kimi API key from Infisical. Never prints the key; stdout is
  # the key itself so callers can capture via `$(_kimi_fetch_api_key)`.
  # On any failure path (auth, missing secret, CLI error) returns non-zero
  # with a diagnostic on stderr; stdout stays empty rather than leaking
  # partial output.
  #
  # Thin wrapper around _infisical_fetch for the kimi-specific path/name
  # convention. New code should call _infisical_fetch directly with an
  # explicit secret-path; this stays for backward-compat with all the
  # Kimi-flow callers (claude-kimi, codex-kimi, kimi-cli, opencode-qinglong).
  if [ -n "${KIMI_API_KEY:-}" ]; then
    printf '%s\n' "$KIMI_API_KEY"
    return
  fi
  [ -n "$HATS_KIMI_INFISICAL_PATH" ] ||
    { echo "kimi: set KIMI_API_KEY or configure HATS_KIMI_INFISICAL_PATH and the Infisical project." >&2; return 1; }
  _infisical_fetch "$HATS_KIMI_INFISICAL_PATH/$HATS_KIMI_INFISICAL_SECRET_NAME"
}

_seed_kimi_claude_config_from_donor() {
  # Seed $acct_dir/.claude.json with the fields required for interactive-mode
  # Claude Code to treat a Kimi (API-key-backed) session as fully logged in.
  # Five field-classes copied idempotently from a donor credential dir
  # (first available of shannon/monet/debussy/any-other non-kimi claude):
  #
  #   1. hasCompletedOnboarding:true — platform.claude.com OAuth first-run wall
  #   2. oauthAccount (11 fields) — interactive "logged in" rendering gate;
  #      without this, `kimi "..."` hits "Not logged in · Please run /login"
  #      even with ANTHROPIC_API_KEY set.
  #   3. mcpServers + enabledMcpjsonServers + disabledMcpjsonServers
  #      + mcpContextUris — tool-discovery gate; without mcpServers.relay-mesh
  #      the /mcp slash-command returns "No MCP servers configured" and agents
  #      can't call mesh tools.
  #   4. userID + migrationVersion + opusProMigrationComplete
  #      + sonnet1m45MigrationComplete — version-drift gates so first launch
  #      skips one-time migration UI.
  #   5. customApiKeyResponses.approved[last-20-chars] — optional 2nd arg;
  #      if supplied, ensures this key's suffix is approved (and removed
  #      from rejected[] if previously recorded). The shell function passes
  #      the runtime-fetched key so KIMI_API_KEY rotations auto-heal.
  #
  # All hats credentials share the same Anthropic identity (same operator,
  # same account), so copying these user-global fields is legitimate reuse,
  # not identity forgery.
  #
  # Idempotent: each field copied ONLY when target is missing or empty.
  # Existing operator-customized values preserved. Errs if NO donor has an
  # oauthAccount and target also lacks one (operator has never logged into
  # any Anthropic account via hats — they must `hats claude add <name>` first).
  local acct_dir="$1"
  local key="${2:-}"
  local target="$acct_dir/.claude.json"
  [ -d "$acct_dir" ] || return 0

  command -v python3 >/dev/null 2>&1 \
    || { echo "kimi: python3 missing — cannot seed $target from donor. Install python3." >&2; return 1; }

  local suffix=""
  if [ -n "$key" ] && [ "${#key}" -ge 20 ]; then
    suffix="${key: -20}"
  fi

  local _donors=()
  local preferred d name
  for preferred in shannon monet debussy; do
    [ -f "$PROVIDER_DIR/$preferred/.claude.json" ] && _donors+=("$PROVIDER_DIR/$preferred/.claude.json")
  done
  if [ -d "$PROVIDER_DIR" ]; then
    for d in "$PROVIDER_DIR"/*; do
      [ -d "$d" ] || continue
      name=$(basename "$d")
      [ "$name" = "$HATS_KIMI_ACCOUNT_NAME" ] && continue
      [ "$name" = "base" ] && continue
      case "$name" in shannon|monet|debussy) continue ;; esac
      [ -f "$d/.claude.json" ] && _donors+=("$d/.claude.json")
    done
  fi
  # Global Claude Code config (relay-mesh install-all writes here).
  [ -f "$HOME/.claude.json" ] && _donors+=("$HOME/.claude.json")

  HATS_KIMI_KEY_SUFFIX="$suffix" python3 - "$target" "${_donors[@]}" <<'PY' || return 1
import json, os, sys, tempfile

target = sys.argv[1]
suffix = os.environ.get("HATS_KIMI_KEY_SUFFIX", "")
donors = sys.argv[2:]

DONOR_FIELDS = [
    "oauthAccount",
    "mcpServers",
    "enabledMcpjsonServers",
    "disabledMcpjsonServers",
    "mcpContextUris",
    "userID",
    "migrationVersion",
    "opusProMigrationComplete",
    "sonnet1m45MigrationComplete",
]

def load(p):
    try:
        with open(p) as f:
            v = json.load(f)
        return v if isinstance(v, dict) else None
    except Exception:
        return None

def is_populated(v):
    if v is None:
        return False
    if isinstance(v, (dict, list, str)):
        return len(v) > 0
    return True

d = load(target) or {}
changed = False

if d.get("hasCompletedOnboarding") is not True:
    d["hasCompletedOnboarding"] = True
    changed = True

donor_d = None
for dp in donors:
    sd = load(dp)
    if sd is None:
        continue
    if is_populated(sd.get("oauthAccount")):
        donor_d = sd
        break

if donor_d is None and not is_populated(d.get("oauthAccount")):
    sys.stderr.write(
        "kimi: no OAuth'd claude cred available to seed donor fields for "
        + target + ". Log into any Anthropic account first via 'hats claude add <name>'.\n"
    )
    sys.exit(1)

if donor_d is not None:
    for field in DONOR_FIELDS:
        if is_populated(d.get(field)):
            continue
        src = donor_d.get(field)
        if src is None:
            continue
        d[field] = src
        changed = True

if suffix:
    car = d.get("customApiKeyResponses") or {}
    if not isinstance(car, dict):
        car = {}
    approved = car.get("approved") or []
    rejected = car.get("rejected") or []
    if not isinstance(approved, list):
        approved = []
    if not isinstance(rejected, list):
        rejected = []
    if suffix not in approved:
        approved.append(suffix)
        changed = True
    new_rejected = [s for s in rejected if s != suffix]
    if len(new_rejected) != len(rejected):
        changed = True
    car["approved"] = approved
    car["rejected"] = new_rejected
    d["customApiKeyResponses"] = car

if not changed:
    sys.exit(0)

tmp = tempfile.NamedTemporaryFile("w", dir=os.path.dirname(target) or ".", delete=False)
json.dump(d, tmp, indent=2, sort_keys=True)
tmp.flush(); os.fsync(tmp.fileno()); tmp.close()
os.replace(tmp.name, target)
PY
}

_ensure_kimi_onboarding_flag_claude() {
  # Backwards-compat shim: delegate to _seed_kimi_claude_config_from_donor.
  # The consolidated helper supersedes the old single-purpose shape.
  _seed_kimi_claude_config_from_donor "$@"
}

_ensure_kimi_onboarding_flag_kimi() {
  _ensure_kimi_onboarding_flag_claude "$@"
}

_ensure_kimi_onboarding_flag_codex() {
  # Genuine variance (B-11/A-28): codex has NO analog to claude-code's
  # platform.claude.com OAuth wall for api-key auth. A valid config.toml
  # with model_provider="kimi" + a [model_providers.kimi] block satisfies
  # auth directly — no bypass flag needed. The config.toml itself IS the
  # onboarding bypass; it's written by _ensure_kimi_account_dir_codex.
  # Kept as an explicit no-op so _call_provider_variant's missing-variant
  # guard stays meaningful and the mirror symmetry is visible in the grep.
  :
}

_ensure_kimi_onboarding_flag() {
  _call_provider_variant ensure_kimi_onboarding_flag "$@"
}

_ensure_kimi_codex_config_toml() {
  local acct_dir="$1"
  local target="$acct_dir/config.toml"
  [ -d "$acct_dir" ] || return 0

  command -v python3 >/dev/null 2>&1 \
    || { echo "kimi: python3 missing — cannot write $target. Install python3." >&2; return 1; }

  local proxy_base_url="http://${HATS_KIMI_CODEX_PROXY_HOST}:${HATS_KIMI_CODEX_PROXY_PORT}/v1"
  python3 - "$target" "$proxy_base_url" "$HATS_KIMI_CODEX_MODEL" <<'PY' || return 1
import os, sys, tempfile
path, base_url, model = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(path) as f:
        existing = f.read()
except (FileNotFoundError, OSError):
    existing = ""

# tomllib is stdlib since 3.11; fall back to a text-level merge if
# unavailable. Both paths converge on the same invariants:
#   cli_auth_credentials_store = "file"
#   model_provider = "kimi"
#   model = "$HATS_KIMI_CODEX_MODEL"  (ONLY when operator set it non-empty;
#                                     empty → omit entirely so codex routes
#                                     to the endpoint's provider default)
#   [model_providers.kimi] block with name/base_url/env_key/wire_api
model_stripped = (model or "").strip()

# Sanitize codex's runtime-state blocks (notice.model_migrations,
# plugins.X@Y, projects."/path") BEFORE either parser path runs.
# These have caused cascading parse errors across codex version bumps
# regardless of whether we go down the structured-merge or fallback
# path. _sanitize_codex_state_blocks is defined below.
def _sanitize_codex_state_blocks(text):
    """Strip codex-written state blocks that drift in schema across
    codex versions. Splits at line-start `[` table headers (safer than
    regex with greedy bracket matching, which breaks on values like
    `key = "['a', 'b']"`).
    """
    import re
    # Pre-pass: quote unquoted path-like keys in [projects.NAME] blocks.
    text = re.sub(r'\[projects\.(/[^\]]*)\]',
                  lambda m: f'[projects."{m.group(1)}"]', text)
    # Drop entire blocks whose header matches the drift-prone tables.
    # Split at line-start brackets so we get one chunk per table.
    DROP_PREFIXES = (
        '[plugins.',     # bare-keyed plugin names with @ (pre-0.130)
        '[notice]',      # notice flags
        '[notice.',      # notice.model_migrations etc.
        '[tui]',         # tui prefs
        '[tui.',         # tui.status_line schema churn
    )
    # Split keeping the delimiter; first chunk is the pre-table preamble.
    parts = re.split(r'(?m)(^\[[^\]]+\])', text)
    out_parts = [parts[0]]
    i = 1
    while i < len(parts):
        header = parts[i]
        body = parts[i + 1] if i + 1 < len(parts) else ""
        if any(header.startswith(p) for p in DROP_PREFIXES):
            pass  # drop the whole table
        else:
            out_parts.append(header)
            out_parts.append(body)
        i += 2
    text = "".join(out_parts)
    # Collapse runs of blank lines.
    text = re.sub(r'\n{3,}', '\n\n', text)
    return text

_pre_sanitize_existing = existing
existing = _sanitize_codex_state_blocks(existing)
# Mark "changed" if sanitize stripped anything, so the write fires even
# when no model_providers fields changed.
_sanitize_changed = (existing != _pre_sanitize_existing)

try:
    import tomllib
    data = tomllib.loads(existing) if existing.strip() else {}
except (ImportError, Exception):
    data = None

def write_text(text):
    tmp = tempfile.NamedTemporaryFile("w", dir=os.path.dirname(path) or ".", delete=False)
    tmp.write(text)
    tmp.flush(); os.fsync(tmp.fileno()); tmp.close()
    os.replace(tmp.name, path)

if data is None:
    # Fallback path: tomllib couldn't parse (codex writes plugin table
    # names like `[plugins.foo@bar]` that aren't strict TOML). Sanitize
    # first, then do text-surgery for the keys we own:
    #   1. Top-level scalars: append if missing
    #   2. [model_providers.kimi] block: replace the WHOLE block atomically
    #      so we can update base_url/wire_api/etc. on re-init, not just
    #      append when missing
    import re
    new_kimi_block = (
        '# Routes codex /responses traffic through the hats-bundled LiteLLM\n'
        '# proxy (see `hats codex kimi proxy status`). The proxy bridges\n'
        '# /responses → Kimi /chat/completions upstream. wire_api stays\n'
        '# "responses" because codex v0.118.0+ rejects "chat".\n'
        '[model_providers.kimi]\n'
        'name = "Kimi"\n'
        f'base_url = "{base_url}"\n'
        'env_key = "OPENAI_API_KEY"\n'
        'wire_api = "responses"\n'
        'requires_openai_auth = false\n'
    )
    # Strip pre-existing [model_providers.kimi] block + any standing
    # comments immediately above it. Pattern: optional `# ...` comment
    # lines, then `[model_providers.kimi]`, then everything up to the
    # next `[section]` or EOF.
    pat = re.compile(
        r'(?:^# [^\n]*\n)*\[model_providers\.kimi\]\n(?:[^\[]*?)(?=^\[|\Z)',
        re.MULTILINE,
    )
    new_existing = pat.sub('', existing)
    # Append the fresh block at the end so it's after any other stanzas.
    needed = []
    if 'cli_auth_credentials_store' not in new_existing:
        needed.append('cli_auth_credentials_store = "file"')
    if not re.search(r'^model_provider[ \t]*=', new_existing, re.MULTILINE):
        needed.append('model_provider = "kimi"')
    if model_stripped and not re.search(r'^model[ \t]*=', new_existing, re.MULTILINE):
        needed.append(f'model = "{model_stripped}"')
    output = new_existing.rstrip() + "\n"
    if needed:
        output += "\n".join(needed) + "\n"
    output += "\n" + new_kimi_block
    # Compare against the PRE-sanitize file content on disk, not the
    # mutated `existing`. Otherwise we'd skip writing the sanitize fix.
    if output != _pre_sanitize_existing:
        write_text(output)
    sys.exit(0)

# Structured merge path.
changed = _sanitize_changed
if data.get("cli_auth_credentials_store") != "file":
    data["cli_auth_credentials_store"] = "file"
    changed = True
if data.get("model_provider") != "kimi":
    data["model_provider"] = "kimi"
    changed = True
# Model handling: only write `model = "..."` when HATS_KIMI_CODEX_MODEL is
# non-empty AND the file doesn't already pin one. Empty default → drop any
# stale hats-written model line so codex falls back to the endpoint's
# provider-default routing. Preserve an operator-set model across re-init:
# if data["model"] is already set and HATS_KIMI_CODEX_MODEL is empty, leave
# the existing value alone (operator intent wins over hats' empty default).
existing_model = data.get("model")
if model_stripped:
    if existing_model != model_stripped:
        data["model"] = model_stripped
        changed = True
elif existing_model is not None and existing_model == "":
    # Drop a stale empty-string model line written by an older hats version.
    del data["model"]
    changed = True
# (operator-set non-empty model preserved: no action)
mp = data.setdefault("model_providers", {})
kimi_block = mp.get("kimi") if isinstance(mp, dict) else None
desired_block = {
    "name": "Kimi",
    "base_url": base_url,
    "env_key": "OPENAI_API_KEY",
    "wire_api": "responses",
    "requires_openai_auth": False,
}
if not isinstance(kimi_block, dict) or any(kimi_block.get(k) != v for k, v in desired_block.items()):
    mp["kimi"] = {**(kimi_block if isinstance(kimi_block, dict) else {}), **desired_block}
    changed = True
if not changed:
    sys.exit(0)

# Re-serialize as TOML. tomllib is read-only; use a small hand-rolled
# emitter that handles scalars + nested dicts (enough for codex config).
def _toml_key(k):
    """Quote a TOML key if it contains characters outside bare-key
    grammar (alphanumeric, dash, underscore). Catches path-shaped keys
    like '/home/user' that Codex writes for [projects.NAME] blocks."""
    import re
    return k if re.match(r'^[A-Za-z0-9_-]+$', k) else f'"{k}"'

def emit(d, prefix=""):
    lines = []
    scalars = {k: v for k, v in d.items() if not isinstance(v, dict)}
    tables = {k: v for k, v in d.items() if isinstance(v, dict)}
    for k, v in scalars.items():
        kk = _toml_key(k)
        if isinstance(v, bool):
            lines.append(f'{kk} = {"true" if v else "false"}')
        elif isinstance(v, (int, float)):
            lines.append(f'{kk} = {v}')
        else:
            s = str(v).replace('\\', '\\\\').replace('"', '\\"')
            lines.append(f'{kk} = "{s}"')
    if lines:
        lines.append("")
    for k, v in tables.items():
        header = f"{prefix}{_toml_key(k)}" if prefix else _toml_key(k)
        if header == "model_providers.kimi":
            # Standing comment block above the kimi provider stanza. Round-trips
            # through tomllib (which discards comments on read) because we
            # always re-emit from scratch — the hand-rolled writer is the
            # single source for config.toml content.
            lines.append('# Routes codex /responses traffic through the hats-bundled LiteLLM')
            lines.append('# proxy (see `hats codex kimi proxy status`). The proxy bridges')
            lines.append('# /responses → Kimi /chat/completions upstream. wire_api stays')
            lines.append('# "responses" because codex v0.118.0+ rejects "chat".')
        lines.append(f"[{header}]")
        sub = emit(v, header + ".")
        lines.extend(sub if sub else [""])
    return lines

write_text("\n".join(emit(data)).rstrip() + "\n")
PY
}

# codex-kimi LiteLLM proxy lifecycle. The proxy exposes /v1/responses on
# 127.0.0.1:$HATS_KIMI_CODEX_PROXY_PORT and bridges to Kimi's
# /v1/chat/completions upstream via the `use_chat_completions_api: true`
# LiteLLM flag. Single-instance per host; PID file at
# $HATS_KIMI_CODEX_PROXY_RUNTIME/proxy.pid. Logs at $RUNTIME/proxy.log.
_ensure_kimi_codex_tools_translator() {
  # Copy the codex_tools_translator.py LiteLLM hook from the hats repo
  # into the acct dir so the proxy can import it. The hook rewrites
  # codex's `type: custom` apply_patch tool to `type: function` shape
  # so Kimi's /chat/completions accepts the request — unlocks agentic
  # use of codex_kimi.
  local acct_dir="$1"
  [ -d "$acct_dir" ] || return 0
  # Source order:
  # 1. $HATS_REPO/share/codex/ (dev mode, running from repo)
  # 2. $HATS_DIR/share/codex/ (installed; install.sh copies here)
  # 3. dirname-relative (defensive)
  local source=""
  for candidate in \
    "${HATS_REPO:-}/share/codex/codex_tools_translator.py" \
    "$HATS_DIR/share/codex/codex_tools_translator.py" \
    "$(dirname "$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || echo "$0")")/share/codex/codex_tools_translator.py"; do
    if [ -n "$candidate" ] && [ -f "$candidate" ]; then
      source="$candidate"
      break
    fi
  done
  if [ -n "$source" ]; then
    cp "$source" "$acct_dir/codex_tools_translator.py"
  else
    echo "kimi: codex_tools_translator.py not found in any expected location — codex agentic tools will 400 on Kimi. Re-run install.sh." >&2
  fi
}

_ensure_kimi_codex_litellm_yaml() {
  local acct_dir="$1"
  local target="$acct_dir/litellm.yaml"
  [ -d "$acct_dir" ] || return 0
  _ensure_kimi_codex_tools_translator "$acct_dir"
  # The model identifier exposed downstream to codex is "kimi-for-coding",
  # matching Kimi's coding-endpoint model name. The upstream model passed
  # to LiteLLM is prefixed `openai/` so LiteLLM uses the OpenAI-compat
  # client; `use_chat_completions_api: true` forces the /responses →
  # /chat/completions bridge regardless of provider auto-detection.
  cat > "$target" <<EOF
# Managed by \`hats codex kimi init\` — regenerated idempotently. Do not
# put a real api_key here. KIMI_API_KEY is fetched from Infisical per
# \`hats codex kimi proxy start\` and injected via env to LiteLLM.
#
# Kimi /coding/v1 enforces a User-Agent allowlist ("Kimi CLI, Claude
# Code, Roo Code, Kilo Code, etc."). Codex is NOT on that list →
# upstream 403. We spoof User-Agent: claude-code so Kimi accepts the
# request. This is a documented hats-side mitigation; if Moonshot
# tightens the allowlist further (e.g. fingerprinting beyond UA),
# operator falls back to api.moonshot.ai/v1 (general-purpose endpoint,
# no coding-agent gating).

model_list:
  # Wildcard: catch any model name codex sends (gpt-5.5, gpt-5.4-codex,
  # whatever the base config.toml inherits) and route to Kimi's
  # kimi-for-coding upstream. Operators don't need to override codex's
  # model setting per-invocation; the proxy unifies model name on the
  # Kimi side. To pin a specific Kimi model, set HATS_KIMI_CODEX_MODEL
  # in the env or pass codex -m <name>.
  - model_name: "*"
    litellm_params:
      model: openai/kimi-for-coding
      api_base: ${HATS_KIMI_CODEX_BASE_URL}
      api_key: os.environ/KIMI_API_KEY
      use_chat_completions_api: true
      extra_headers:
        User-Agent: claude-code/1.0
  # Explicit alias for operators who set model="kimi-for-coding".
  - model_name: kimi-for-coding
    litellm_params:
      model: openai/kimi-for-coding
      api_base: ${HATS_KIMI_CODEX_BASE_URL}
      api_key: os.environ/KIMI_API_KEY
      use_chat_completions_api: true
      extra_headers:
        User-Agent: claude-code/1.0

# Drop OpenAI-specific params (reasoning_effort, etc.) that Kimi doesn't
# support. Codex sends these from its base config; Kimi's chat-completions
# endpoint returns 400 on unknown params. drop_params=true is the
# documented LiteLLM-side fix — silently strips on bridge.
#
# codex_tools_translator: pre-call hook that rewrites codex's
# \`type: custom\` apply_patch tool to \`type: function\` so Kimi
# accepts it. Without this, codex agentic loops 400 at the model layer.
# The translator .py lives next to this yaml; PYTHONPATH set by
# \`hats codex kimi proxy start\`.
litellm_settings:
  drop_params: true
  callbacks: codex_tools_translator.proxy_handler_instance

# No master_key — proxy binds to ${HATS_KIMI_CODEX_PROXY_HOST} only.
# If you bind to 0.0.0.0, set general_settings.master_key and pass that
# as the codex OPENAI_API_KEY.
general_settings:
  disable_spend_logs: true
  store_model_in_db: false
EOF
}

_kimi_codex_proxy_pid_file() { echo "$HATS_KIMI_CODEX_PROXY_RUNTIME/proxy.pid"; }
_kimi_codex_proxy_log_file() { echo "$HATS_KIMI_CODEX_PROXY_RUNTIME/proxy.log"; }

_kimi_codex_proxy_alive() {
  # Returns 0 if the PID-file points at a live litellm process, 1 otherwise.
  local pidf
  pidf=$(_kimi_codex_proxy_pid_file)
  [ -f "$pidf" ] || return 1
  local pid
  pid=$(cat "$pidf" 2>/dev/null)
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  # Defensive: confirm it's actually our litellm, not a PID reuse.
  ps -p "$pid" -o comm= 2>/dev/null | grep -qE 'litellm|python' || return 1
  return 0
}

_kimi_codex_proxy_health_url() {
  echo "http://${HATS_KIMI_CODEX_PROXY_HOST}:${HATS_KIMI_CODEX_PROXY_PORT}/health/liveliness"
}

_kimi_codex_proxy_start() (
  set +x
  [ "$HATS_KIMI_CODEX_PROXY_HOST" = 127.0.0.1 ] ||
    { echo "kimi-codex-proxy: the bundled proxy requires the loopback address 127.0.0.1." >&2; return 1; }
  local litellm_bin="$HATS_KIMI_CODEX_PROXY_VENV/bin/litellm"
  [ -x "$litellm_bin" ] \
    || { echo "kimi-codex-proxy: $litellm_bin not found — install with: uv pip install --python $HATS_KIMI_CODEX_PROXY_VENV/bin/python 'litellm[proxy]'" >&2; return 1; }
  local acct_dir
  acct_dir=$(_account_dir "$HATS_KIMI_CODEX_ACCOUNT_NAME")
  local yaml="$acct_dir/litellm.yaml"
  [ -f "$yaml" ] \
    || { echo "kimi-codex-proxy: $yaml missing — run 'hats codex kimi init' first" >&2; return 1; }
  if _kimi_codex_proxy_alive; then
    echo "kimi-codex-proxy: already running (PID $(cat "$(_kimi_codex_proxy_pid_file)"))"
    return 0
  fi
  local _kimi_key
  _kimi_key=$(_kimi_fetch_api_key) || { echo "kimi-codex-proxy: KIMI_API_KEY fetch failed" >&2; return 1; }
  [ -n "$_kimi_key" ] || { echo "kimi-codex-proxy: empty KIMI_API_KEY" >&2; return 1; }
  mkdir -p "$HATS_KIMI_CODEX_PROXY_RUNTIME"
  local pidf logf
  pidf=$(_kimi_codex_proxy_pid_file)
  logf=$(_kimi_codex_proxy_log_file)
  # Background-spawn litellm in a clean subshell. Stdout+stderr go to logf;
  # PID captured in pidf. Detached so the parent shell can exit.
  # PYTHONPATH includes the acct dir so the proxy can import
  # codex_tools_translator (the type:custom → type:function tool hook).
  (
    unset OPENAI_API_KEY
    export KIMI_API_KEY="$_kimi_key" PYTHONPATH="$acct_dir${PYTHONPATH:+:$PYTHONPATH}"
    _cursus_detach "$litellm_bin" --config "$yaml" \
      --host "$HATS_KIMI_CODEX_PROXY_HOST" --port "$HATS_KIMI_CODEX_PROXY_PORT" \
      </dev/null >"$logf" 2>&1 &
    echo $! > "$pidf"
  )
  unset _kimi_key
  # Wait up to ~60s for the proxy to bind. LiteLLM cold-start on
  # cold-cache hosts can take 30s+ (heavy imports). Probe by curl-success
  # rather than http_code-grep — curl's exit status is more reliable than
  # parsing %{http_code} which doubles up on connection-refused fallback.
  local _i
  for _i in $(seq 1 120); do
    sleep 0.5
    if curl -sS -o /dev/null --connect-timeout 1 -m 2 "$(_kimi_codex_proxy_health_url)" >/dev/null 2>&1; then
      echo "kimi-codex-proxy: started (PID $(cat "$pidf")), listening on ${HATS_KIMI_CODEX_PROXY_HOST}:${HATS_KIMI_CODEX_PROXY_PORT}"
      _audit_log "kimi-codex-proxy-start" "pid" "$(cat "$pidf")"
      return 0
    fi
    _kimi_codex_proxy_alive || { echo "kimi-codex-proxy: died during startup. Last log lines:" >&2; tail -20 "$logf" >&2; rm -f "$pidf"; return 1; }
  done
  echo "kimi-codex-proxy: failed to bind within 60s. Last log lines:" >&2
  tail -20 "$logf" >&2
  return 1
)

_kimi_codex_proxy_stop() {
  local pidf
  pidf=$(_kimi_codex_proxy_pid_file)
  if [ ! -f "$pidf" ]; then
    echo "kimi-codex-proxy: not running (no pid file)"
    return 0
  fi
  local pid
  pid=$(cat "$pidf" 2>/dev/null)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null
    # Wait up to 5s for graceful shutdown.
    local _i
    for _i in $(seq 1 10); do
      sleep 0.5
      kill -0 "$pid" 2>/dev/null || break
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -9 "$pid" 2>/dev/null || true
    fi
    echo "kimi-codex-proxy: stopped (PID $pid)"
    _audit_log "kimi-codex-proxy-stop" "pid" "$pid"
  else
    echo "kimi-codex-proxy: stale pid file (PID $pid not alive)"
  fi
  rm -f "$pidf"
  return 0
}

_kimi_codex_proxy_status() {
  local pidf health
  pidf=$(_kimi_codex_proxy_pid_file)
  health=$(_kimi_codex_proxy_health_url)
  if _kimi_codex_proxy_alive; then
    local pid http_code
    pid=$(cat "$pidf")
    # Use a temp file so the curl fallback echo doesn't concatenate with
    # curl's own %{http_code} output on connection-refused (which yields
    # the misleading "000000" we used to see).
    if http_code=$(curl -sS -o /dev/null -m 2 --connect-timeout 2 -w '%{http_code}' "$health" 2>/dev/null) && [ -n "$http_code" ]; then
      :
    else
      http_code="000"
    fi
    if [ "${HATS_JSON:-0}" = "1" ]; then
      printf '{"running":true,"pid":%s,"host":"%s","port":%s,"health":"%s","health_http":%s}\n' \
        "$pid" "$HATS_KIMI_CODEX_PROXY_HOST" "$HATS_KIMI_CODEX_PROXY_PORT" "$health" "$http_code"
    else
      echo "kimi-codex-proxy: RUNNING"
      echo "  pid:    $pid"
      echo "  host:   $HATS_KIMI_CODEX_PROXY_HOST"
      echo "  port:   $HATS_KIMI_CODEX_PROXY_PORT"
      echo "  health: $health (HTTP $http_code)"
      echo "  log:    $(_kimi_codex_proxy_log_file)"
    fi
    return 0
  else
    if [ "${HATS_JSON:-0}" = "1" ]; then
      printf '{"running":false,"host":"%s","port":%s}\n' \
        "$HATS_KIMI_CODEX_PROXY_HOST" "$HATS_KIMI_CODEX_PROXY_PORT"
    else
      echo "kimi-codex-proxy: NOT RUNNING"
      echo "  start with: hats codex kimi proxy start"
    fi
    return 1
  fi
}

_ensure_kimi_account_dir_claude() {
  local name="${1:-$HATS_KIMI_ACCOUNT_NAME}"
  # Create ~/.hats/claude/$HATS_KIMI_ACCOUNT_NAME/ with the standard
  # claude-config skeleton.
  # Unlike the OAuth-backed accounts, kimi has NO .credentials.json — the
  # backend API key is fetched fresh from Infisical on every invocation.
  # Shared base symlinks are wired via _setup_account_dir so the kimi
  # session sees the same hooks/settings/agents tree as the other creds.
  local legacy_dir="$PROVIDER_DIR/$HATS_KIMI_LEGACY_ACCOUNT_NAME"
  local target_dir="$PROVIDER_DIR/$name"
  [[ ! -e "$target_dir/.hats-foundry" && ! -L "$target_dir/.hats-foundry" ]] ||
    die "Account '$name' already uses Microsoft Foundry. Choose a different Kimi account name."
  if [ "$name" = "$HATS_KIMI_ACCOUNT_NAME" ] \
     && [ "$HATS_KIMI_LEGACY_ACCOUNT_NAME" != "$HATS_KIMI_ACCOUNT_NAME" ] \
     && [ -d "$legacy_dir" ] \
     && [[ ! -e "$legacy_dir/.hats-foundry" && ! -L "$legacy_dir/.hats-foundry" ]] \
     && [ ! -d "$target_dir" ]; then
    mv "$legacy_dir" "$target_dir"
    _audit_log "kimi-claude-migrate" "account" "$HATS_KIMI_LEGACY_ACCOUNT_NAME -> $HATS_KIMI_ACCOUNT_NAME"
    python3 - "$(_account_registry_path)" "$HATS_KIMI_LEGACY_ACCOUNT_NAME" <<'PYEOF' 2>/dev/null || true
import json, sys
path, old = sys.argv[1], sys.argv[2]
try:
    data = json.load(open(path))
except Exception:
    sys.exit(0)
row = data.get(old)
if isinstance(row, dict) and row.get("harness") == "claude-code" and row.get("provider") == "kimi":
    del data[old]
    json.dump(data, open(path, "w"), indent=2, sort_keys=True)
PYEOF
  fi
  local donor_name
  for donor_name in $(_accounts); do
    [ "$donor_name" = "$name" ] && continue
    _seed_claude_oauth_account_from_status "$(_account_dir "$donor_name")"
  done
  local acct_dir
  acct_dir=$(_account_dir "$name")
  if [ ! -d "$acct_dir" ]; then
    [ -d "$PROVIDER_DIR" ] || die "hats not initialized. Run 'hats claude init' first."
    mkdir -p "$acct_dir"
    : > "$acct_dir/.hats-provider-kimi"
    echo '{}' > "$acct_dir/.claude.json"
    _setup_account_dir "$name"
    _audit_log "kimi-init" "account" "$name"
  fi
  _register_account "$name" "kimi" "claude-code"
  # Always (re-)ensure the OAuth-bypass flag is set, even when the acct_dir
  # pre-existed — upgrades from pre-fix hats need the flag too.
  _ensure_kimi_onboarding_flag_claude "$acct_dir" || true
  # Rewire plugins/ to claude/base/plugins so kimi-backed sessions see the
  # full plugin-skill catalog (frontend-design, feature-dev, document-skills,
  # security-guidance, etc). Pre-fix kimi acct dirs had a real plugins/ folder
  # which silently shadowed the shared catalog; back it up + replace with a
  # symlink. Idempotent: skips when already a symlink to the right target.
  _ensure_kimi_plugins_symlink "$acct_dir"
}

_ensure_kimi_plugins_symlink() {
  local acct_dir="$1"
  local plugins_path="$acct_dir/plugins"
  local base_plugins="$PROVIDER_DIR/base/plugins"
  [ -d "$base_plugins" ] || return 0
  if [ -L "$plugins_path" ]; then
    local target
    target=$(readlink "$plugins_path")
    case "$target" in
      ../base/plugins|"$base_plugins") return 0 ;;
    esac
    rm -f "$plugins_path"
  elif [ -d "$plugins_path" ]; then
    local ts
    ts=$(date +%Y%m%d-%H%M%S 2>/dev/null || echo "backup")
    mv "$plugins_path" "$plugins_path.bak.$ts" 2>/dev/null || return 0
  fi
  ln -s "../base/plugins" "$plugins_path"
}

_ensure_kimi_account_dir_kimi() {
  _ensure_kimi_account_dir_claude "$@"
}

_ensure_kimi_cli_config_toml() {
  # kimi-cli HARNESS = native kimi-code agent (MSH-1432). Write a minimal
  # kimi-code config.toml using the OAuth-backed managed:kimi-code provider
  # (no api_key — OAuth credentials live in credentials/kimi-code.json, written
  # by `kimi login` with KIMI_CODE_HOME pointed at this account dir). Mirrors
  # the binary's own default config so per-account isolation is deterministic.
  local acct_dir="$1"
  local cfg="$acct_dir/config.toml"
  mkdir -p "$acct_dir/credentials" 2>/dev/null || true
  chmod 0700 "$acct_dir/credentials" 2>/dev/null || true
  cat > "$cfg" <<'TOML'
# Managed by `hats kimi-cli` (native kimi-code agent, OAuth) — do NOT put a
# real key here. Authenticate with `hats kimi-cli add <name>` (OAuth
# device-code); the token is stored in credentials/kimi-code.json under this
# account's KIMI_CODE_HOME and refreshed by the kimi binary itself.
default_thinking = true
default_model = "kimi-code/kimi-for-coding"

[providers."managed:kimi-code"]
type = "kimi"
api_key = ""
base_url = "https://api.kimi.com/coding/v1"

[providers."managed:kimi-code".oauth]
storage = "file"
key = "oauth/kimi-code"

[models."kimi-code/kimi-for-coding"]
provider = "managed:kimi-code"
model = "kimi-for-coding"
max_context_size = 262144
TOML
  chmod 0600 "$cfg" 2>/dev/null || true
}

_ensure_opencode_kimi_config_json() {
  local acct_dir="$1"
  local cfg="$acct_dir/opencode.json"
  [ -L "$cfg" ] && rm -f "$cfg"
  command -v python3 >/dev/null 2>&1 || return 0
  local _skip=0
  if _should_skip_permissions; then _skip=1; fi
  # MSH-1663: surgically merge ONLY the hats-owned keys ($schema/model/
  # provider.kimi, + "permission":"allow" when yolo is on) into opencode.json,
  # preserving any operator additions (extra providers, mcp servers, model
  # tuning). Replaces the old whole-file `cat >` clobber + the fragile awk
  # permission-injection (which anchored on the $schema line and silently
  # mis-fired on any non-template file). Idempotent (skip-if-equal) + atomic
  # (tmp + os.replace). opencode has no CLI yolo flag; "permission":"allow"
  # (PermissionActionConfig enum ask|allow|deny) is the equivalent, gated by
  # HATS_NO_SKIP_PERMISSIONS=1 like the other harnesses (MSH-1264). The
  # relay-mesh mcp block is handled separately below by
  # _ensure_relay_mesh_mcp_opencode (also surgical).
  python3 - "$cfg" "$_skip" <<'PYEOF' 2>/dev/null || true
import json, os, sys, tempfile
path, skip = sys.argv[1], sys.argv[2] == "1"
try:
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict):
        data = {}   # corrupt/non-dict — regenerate the hats-owned keys
except FileNotFoundError:
    data = {}
except (ValueError, OSError):
    data = {}
before = json.dumps(data, sort_keys=True)
data["$schema"] = "https://opencode.ai/config.json"
data["model"] = "kimi/kimi-for-coding"
prov = data.get("provider")
if not isinstance(prov, dict):
    prov = {}
# kimi provider block as a single-line JSON literal (keeps every `}` off
# column 0 so the smoke test can sed-extract this function cleanly).
prov["kimi"] = json.loads('{"npm":"@ai-sdk/openai-compatible","name":"Kimi","options":{"baseURL":"https://api.kimi.com/coding/v1","apiKey":"{file:.tmp/kimi-api-key}","headers":{"User-Agent":"Kimi CLI/1.0"}},"models":{"kimi-for-coding":{"name":"Kimi for Coding","tool_call":true,"reasoning":true,"limit":{"context":262144,"output":16384}}}}')
data["provider"] = prov
if skip:
    data["permission"] = "allow"
if json.dumps(data, sort_keys=True) == before:
    sys.exit(0)  # already correct — no write (idempotent)
d = os.path.dirname(path) or "."
os.makedirs(d, exist_ok=True)
fd, tmp = tempfile.mkstemp(dir=d, prefix=".opencode.json.", suffix=".tmp")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    os.replace(tmp, path)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    sys.exit(0)
PYEOF
  # relay-mesh MCP url resolves from HATS_RELAY_MESH_MCP_URL (the live broker),
  # never a hardcoded loopback default (was 127.0.0.1:18808, drained post-
  # tenacity-cutover). Opt-out (empty var) => no relay-mesh entry. MSH-1645.
  _ensure_relay_mesh_mcp_opencode "$acct_dir"
  chmod 0600 "$cfg" 2>/dev/null || true
}

# opencode analog of _ensure_relay_mesh_mcp_claude (MSH-1494/1562): keep this
# account's opencode.json relay-mesh MCP entry pointed at the live broker
# (HATS_RELAY_MESH_MCP_URL) rather than a stale/dead hardcode. Surgical (only
# mcp["relay-mesh"]), idempotent, non-fatal, atomic write. No-op when the var is
# empty (opt-out). opencode's schema uses type "remote" + enabled/timeout,
# unlike claude's "http". MSH-1645.
_ensure_relay_mesh_mcp_opencode() {
  local acct_dir="$1"
  [ -n "${HATS_RELAY_MESH_MCP_URL:-}" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "$acct_dir/opencode.json" "$HATS_RELAY_MESH_MCP_URL" <<'PYEOF' 2>/dev/null || true
import json, os, sys, tempfile
path, url = sys.argv[1], sys.argv[2]
try:
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict):
        sys.exit(0)  # malformed — leave it alone, don't clobber
except FileNotFoundError:
    data = {}
except (ValueError, OSError):
    # Unparseable/unreadable — don't risk clobbering operator state.
    sys.exit(0)
mcp = data.get("mcp")
if not isinstance(mcp, dict):
    mcp = {}
desired = {"type": "remote", "url": url, "enabled": True, "timeout": 15000}
if mcp.get("relay-mesh") == desired:
    sys.exit(0)  # already correct — no write (avoids needless churn)
mcp["relay-mesh"] = desired
data["mcp"] = mcp
# Atomic write to avoid corrupting opencode.json if interrupted.
d = os.path.dirname(path) or "."
os.makedirs(d, exist_ok=True)
fd, tmp = tempfile.mkstemp(dir=d, prefix=".opencode.json.", suffix=".tmp")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    os.replace(tmp, path)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    sys.exit(0)
PYEOF
}

_ensure_opencode_relay_mesh_plugin() {
  local acct_dir="$1"
  local plugin_dir="$acct_dir/plugins"
  [ -L "$plugin_dir" ] && rm -f "$plugin_dir"
  mkdir -p "$plugin_dir" || return 0
  local source=""
  for candidate in \
    "$HATS_RELAY_MESH_DIR/.opencode/plugins/relay-mesh-auto-bind.js" \
    "$HATS_DIR/share/opencode/plugins/relay-mesh-auto-bind.js" \
    "${HATS_REPO:-}/share/opencode/plugins/relay-mesh-auto-bind.js"; do
    if [ -f "$candidate" ]; then
      source="$candidate"
      break
    fi
  done
  [ -n "$source" ] || return 0
  cp "$source" "$plugin_dir/relay-mesh-auto-bind.js"
}

_ensure_opencode_kimi_account_dir() {
  # OpenCode qinglong uses the same Infisical KIMI_API_KEY source as kimi-cli/yutu,
  # but exposes it through OpenCode's {file:...} config substitution. The key
  # file is written only for the lifetime of `hats opencode swap <account>`.
  local name="${1:-qinglong}"
  local acct_dir
  acct_dir=$(_account_dir "$name")
  [ -d "$PROVIDER_DIR" ] || mkdir -p "$PROVIDER_DIR" "$BASE_DIR"
  if [ ! -d "$acct_dir" ]; then
    mkdir -p "$acct_dir"
    _setup_account_dir "$name"
    _audit_log "opencode-kimi-init" "account" "$name"
  fi
  : > "$acct_dir/.hats-provider-opencode-kimi"
  mkdir -p "$acct_dir/.tmp"
  chmod 0700 "$acct_dir/.tmp" 2>/dev/null || true
  _ensure_opencode_kimi_config_json "$acct_dir"
  _ensure_opencode_relay_mesh_plugin "$acct_dir"
  _register_account "$name" "opencode" "opencode"
}

_ensure_kimi_cli_account_dir() {
  # Provisions $HATS_DIR/kimi-cli/yutu/ for the native kimi-code binary
  # (MSH-1432). Unlike the kimi-via-claude backend (which lives at
  # $HATS_DIR/claude/$HATS_KIMI_ACCOUNT_NAME/ and is API-key/Infisical-backed),
  # the kimi-cli harness is now OAuth: KIMI_CODE_HOME points the binary at this
  # account dir; `kimi login` writes credentials/kimi-code.json here and the
  # binary refreshes the token itself. No API key is persisted or fetched.
  #
  # Registry hygiene: kimi-cli does NOT call _register_account because the
  # global account-name registry is keyed by name alone — two harnesses
  # wanting the same default account name ("kimi") would clobber each
  # other's harness field. kimi-cli is self-contained: its dir layout +
  # config.toml are enough; `_accounts` special-cases kimi-cli to scan
  # the directory directly.
  local name="${1:-$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME}"
  local acct_dir
  acct_dir=$(_account_dir "$name")
  _is_foundry_account "$acct_dir" && return 0
  if [ ! -d "$acct_dir" ]; then
    [ -d "$PROVIDER_DIR" ] || mkdir -p "$PROVIDER_DIR" "$BASE_DIR"
    mkdir -p "$acct_dir"
    : > "$acct_dir/.hats-provider-kimi-cli"
    _setup_account_dir "$name"
    _audit_log "kimi-cli-init" "account" "$name"
  fi
  # Registry: kimi-cli accounts register with provider=kimi-cli, harness=
  # kimi-cli. The _register_account guard (MSH-1102 followup) rejects a
  # same-name-different-harness write, so this is safe even when the
  # operator has a separate kimi-via-claude account at
  # $HATS_DIR/claude/$HATS_KIMI_ACCOUNT_NAME/ — as long as the kimi-cli accounts use names
  # from the lunar/mission pool (yutu / change / xihe / ...) and never
  # collide with kimi-via-claude account names.
  _register_account "$name" "kimi-cli" "kimi-cli"
  _ensure_kimi_cli_config_toml "$acct_dir"
  # Fleet-symmetry: plugins/ → ../base/plugins for shared skill catalog
  # (mirrors kimi-via-claude treatment per feedback_kimi_plugins_symlink.md).
  _ensure_kimi_plugins_symlink "$acct_dir"
  # Wake-parity Stop hook (MVP — docs/kimi-cli-wake-parity.md). Operator
  # Enable with HATS_KIMI_CLI_WAKE_HOOK=1.
  if [ "${HATS_KIMI_CLI_WAKE_HOOK:-0}" = 1 ]; then
    _ensure_kimi_cli_wake_hook "$acct_dir"
  fi
}

_ensure_kimi_cli_wake_hook() {
  # Install the wake_drain.sh hook into the kimi-cli account dir AND
  # register it as a [[hooks]] entry in config.toml so kimi-cli fires it
  # on every Stop event (agent turn-end).
  #
  # Source layout: share/kimi-cli/wake_drain.sh in repo →
  # ~/.hats/share/kimi-cli/ (install.sh) → <acct>/hooks/wake_drain.sh.
  local acct_dir="$1"
  [ -d "$acct_dir" ] || return 0
  local target_dir="$acct_dir/hooks"
  local target="$target_dir/wake_drain.sh"
  mkdir -p "$target_dir"
  # Find source — tried in order: HATS_REPO (dev), HATS_DIR/share (installed),
  # dirname-relative (defensive).
  local source=""
  for candidate in \
    "${HATS_REPO:-}/share/kimi-cli/wake_drain.sh" \
    "$HATS_DIR/share/kimi-cli/wake_drain.sh" \
    "$(dirname "$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || echo "$0")")/share/kimi-cli/wake_drain.sh"; do
    if [ -n "$candidate" ] && [ -f "$candidate" ]; then
      source="$candidate"
      break
    fi
  done
  if [ -z "$source" ]; then
    return 0  # silent — hooks are best-effort
  fi
  cp "$source" "$target"
  chmod +x "$target"

  # Register the [[hooks]] entry in config.toml if not already present.
  local cfg="$acct_dir/config.toml"
  [ -f "$cfg" ] || return 0
  if ! grep -q 'command[[:space:]]*=[[:space:]]*"hooks/wake_drain.sh"' "$cfg" 2>/dev/null; then
    cat >> "$cfg" <<'EOF'

# Wake-parity Stop hook (managed by `hats kimi-cli init`). Fires after
# every agent turn-end to remind the agent to drain mesh inbox via
# mcp__relay-mesh__fetch_messages. See docs/kimi-cli-wake-parity.md.
# Remove this block + the script at hooks/wake_drain.sh to opt out.
[[hooks]]
event = "Stop"
command = "hooks/wake_drain.sh"
EOF
  fi
}

_ensure_kimi_account_dir_codex() {
  # Create ~/.hats/codex/$HATS_KIMI_CODEX_ACCOUNT_NAME/ (default "nurgle")
  # with a codex-specific skeleton. The base-URL cannot be env-injected
  # (codex ignores OPENAI_BASE_URL); it lives in config.toml as a
  # [model_providers.kimi] block.
  #
  # One-time migration (2026-05-17): if a legacy ~/.hats/codex/kimi/ dir
  # exists from before the nurgle rename, move it to the new location.
  # Stop the proxy first to avoid PID file drift.
  local acct_dir
  acct_dir=$(_account_dir "$HATS_KIMI_CODEX_ACCOUNT_NAME")
  if _is_foundry_account "$acct_dir"; then
    die "Account '$HATS_KIMI_CODEX_ACCOUNT_NAME' already uses Microsoft Foundry. Choose a different Codex Kimi account name."
  fi
  local legacy_dir="$PROVIDER_DIR/$HATS_KIMI_LEGACY_ACCOUNT_NAME"
  if [ -d "$legacy_dir" ] && ! _is_foundry_account "$legacy_dir" \
     && [ ! -d "$acct_dir" ] && [ "$HATS_KIMI_CODEX_ACCOUNT_NAME" != "$HATS_KIMI_LEGACY_ACCOUNT_NAME" ]; then
    # Migrate. Proxy (if running) gets stopped via its own pid path,
    # which is bound to the legacy dir; restart will pick up the new dir.
    _kimi_codex_proxy_stop >/dev/null 2>&1 || true
    mv "$legacy_dir" "$acct_dir"
    _audit_log "kimi-codex-migrate" "account" "$HATS_KIMI_LEGACY_ACCOUNT_NAME -> $HATS_KIMI_CODEX_ACCOUNT_NAME"
    # Also drop any stale registry row for the old name (it was a
    # backend-alias not a real registered account, but defensive cleanup).
    if python3 - "$(_account_registry_path)" "$HATS_KIMI_LEGACY_ACCOUNT_NAME" 2>/dev/null <<'PYEOF'; then
import json, sys
path, old = sys.argv[1], sys.argv[2]
try:
    data = json.load(open(path))
except Exception:
    sys.exit(0)
# Only drop if it was registered as codex-kimi (not the claude-kimi entry).
row = data.get(old)
if isinstance(row, dict) and row.get("harness") == "codex" and row.get("provider") == "kimi":
    del data[old]
    json.dump(data, open(path, "w"), indent=2, sort_keys=True)
PYEOF
      :
    fi
  fi
  if [ ! -d "$acct_dir" ]; then
    [ -d "$PROVIDER_DIR" ] || die "hats not initialized for codex. Run 'hats codex init' first."
    mkdir -p "$acct_dir"
    _setup_account_dir "$HATS_KIMI_CODEX_ACCOUNT_NAME"
    _audit_log "kimi-init" "account" "$HATS_KIMI_CODEX_ACCOUNT_NAME"
  fi
  # Register nurgle as a first-class codex credential so `hats list`
  # surfaces it alongside astartes/slaanesh and `hats swap nurgle`
  # routes through the codex run-path without operator gymnastics. The
  # registry says provider=codex (matches the acct dir location); the
  # kimi-backed-via-proxy detection happens by dir-basename match inside
  # `_run_provider_command_codex`, not via the registry provider tag.
  _register_account "$HATS_KIMI_CODEX_ACCOUNT_NAME" "codex" "codex" >/dev/null 2>&1 || true
  # Always (re-)write the provider block. Idempotent merge preserves any
  # operator-added keys (mcp servers, trusted projects) in the account's
  # config.toml.
  _ensure_kimi_codex_config_toml "$acct_dir"
  # LiteLLM proxy config — bridges codex /responses → Kimi /chat/completions.
  _ensure_kimi_codex_litellm_yaml "$acct_dir"
}

# shellcheck disable=SC2120  # dispatch helper; args forwarded via _call_provider_variant
_ensure_kimi_account_dir() {
  _call_provider_variant ensure_kimi_account_dir "$@"
}

_refresh_oauth_json_file() {
  local provider="$1" creds="$2" token_url="$3"
  [ -n "$token_url" ] || return 1
  python3 - "$provider" "$creds" "$token_url" <<'PYEOF'
import datetime
import json
import os
import sys
import urllib.error
import urllib.request

provider, creds_path, token_url = sys.argv[1:4]

with open(creds_path, encoding="utf-8") as f:
    data = json.load(f)

if provider == "claude":
    token_owner = data.get("claudeAiOauth") or {}
    refresh_token = token_owner.get("refreshToken")
    client_id = (
        token_owner.get("clientId")
        or data.get("clientId")
        or os.environ.get("HATS_CLAUDE_OAUTH_CLIENT_ID")
    )
elif provider == "codex":
    token_owner = data.setdefault("tokens", {})
    refresh_token = token_owner.get("refresh_token")
    client_id = (
        data.get("client_id")
        or token_owner.get("client_id")
        or os.environ.get("HATS_CODEX_OAUTH_CLIENT_ID")
    )
else:
    raise SystemExit(f"unsupported refresh provider: {provider}")

if not refresh_token:
    raise SystemExit("no refresh token")

body = {
    "grant_type": "refresh_token",
    "refresh_token": refresh_token,
}
if client_id:
    body["client_id"] = client_id

req = urllib.request.Request(
    token_url,
    data=json.dumps(body).encode("utf-8"),
    headers={
        "Content-Type": "application/json",
        "Accept": "application/json",
        "User-Agent": "hats-oauth-refresh/1",
    },
    method="POST",
)

try:
    with urllib.request.urlopen(req, timeout=float(os.environ.get("HATS_REFRESH_HTTP_TIMEOUT", "15"))) as resp:
        raw = resp.read().decode("utf-8")
except urllib.error.HTTPError as e:
    detail = e.read().decode("utf-8", "replace")[:240]
    raise SystemExit(f"refresh HTTP {e.code}: {detail}")

payload = json.loads(raw)
access_token = payload.get("access_token") or payload.get("accessToken")
new_refresh = payload.get("refresh_token") or payload.get("refreshToken") or refresh_token
expires_in = payload.get("expires_in") or payload.get("expiresIn")
expires_at = payload.get("expires_at") or payload.get("expiresAt")
id_token = payload.get("id_token") or payload.get("idToken")

if not access_token and not id_token:
    raise SystemExit("refresh response missing access_token/id_token")

now = datetime.datetime.now(datetime.timezone.utc)
if isinstance(expires_at, str):
    try:
        if expires_at.endswith("Z"):
            expires_at_dt = datetime.datetime.fromisoformat(expires_at[:-1] + "+00:00")
        else:
            expires_at_dt = datetime.datetime.fromisoformat(expires_at)
        expires_ms = int(expires_at_dt.timestamp() * 1000)
    except ValueError:
        expires_ms = None
elif isinstance(expires_at, (int, float)):
    expires_ms = int(expires_at if expires_at > 10_000_000_000 else expires_at * 1000)
else:
    expires_ms = None
if expires_ms is None and isinstance(expires_in, (int, float)):
    expires_ms = int((now.timestamp() + float(expires_in)) * 1000)

if provider == "claude":
    if access_token:
        token_owner["accessToken"] = access_token
    token_owner["refreshToken"] = new_refresh
    if expires_ms is not None:
        token_owner["expiresAt"] = expires_ms
    if payload.get("scope"):
        token_owner["scopes"] = str(payload["scope"]).split()
    data["claudeAiOauth"] = token_owner
else:
    if access_token:
        token_owner["access_token"] = access_token
    if id_token:
        token_owner["id_token"] = id_token
    token_owner["refresh_token"] = new_refresh
    if payload.get("account_id"):
        token_owner["account_id"] = payload["account_id"]
    data["tokens"] = token_owner
    data["last_refresh"] = now.strftime("%Y-%m-%dT%H:%M:%SZ")

tmp = f"{creds_path}.tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
os.replace(tmp, creds_path)
PYEOF
}

# Read claudeAiOauth.expiresAt (ms) from a creds file; empty if unreadable.
_claude_expires_at_ms() {
  python3 - "$1" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    v = (d.get("claudeAiOauth") or {}).get("expiresAt")
    print(int(v) if isinstance(v, (int, float)) else "")
except Exception:
    print("")
PY
}

# GATED (HATS_PROACTIVE_REFRESH=1) + SELF-VALIDATING — MSH-1522 Part 2.
# Renew an IDLE credential out-of-band by triggering the claude CLI's OWN
# on-launch token refresh: run a minimal non-interactive invocation under the
# cred's CONFIG_DIR so the token renews WITHOUT the cred being actively used by
# an agent (the idle-drift root cause of MSH-1518). Using the CLI as the single
# authoritative refresher avoids the refresh-token rotation RACE that an
# out-of-band HTTP grant would create against an agent's own on-launch refresh.
# Returns 0 only when expiresAt advances. Disabled by default.
_proactive_refresh_claude() {
  local acct_dir="$1"
  local creds="$acct_dir/.credentials.json"
  [ -f "$creds" ] || return 1
  command -v claude >/dev/null 2>&1 || return 1
  local before after
  before=$(_claude_expires_at_ms "$creds")
  (
    # shellcheck disable=SC2046
    unset $(_hats_scrub_vars claude)
    CLAUDE_CONFIG_DIR="$acct_dir" _hats_timeout 30 claude auth status
  ) >/dev/null 2>&1 || true
  after=$(_claude_expires_at_ms "$creds")
  [ -n "$after" ] && [ -n "$before" ] && [ "$after" -gt "$before" ] 2>/dev/null
}

_refresh_token_claude() {
  # Claude 2.1+ owns its OAuth lifecycle internally — refresh happens
  # on-launch when claude sees a valid refreshToken. The pre-flight
  # paths hats used to attempt are both dead in current claude:
  #   - HTTP refresh requires HATS_CLAUDE_OAUTH_TOKEN_URL (no embedded
  #     fallback; defaults to unset)
  #   - `claude auth refresh --non-interactive` was removed (claude
  #     auth subcommand surface is now `login` + `help` only).
  # See _refresh_token_codex for the corresponding Codex behavior.
  local acct_dir="$1"
  local creds="$acct_dir/.credentials.json"
  [ -f "$creds" ] || { echo "no credentials file"; return 1; }
  if [ -n "${HATS_CLAUDE_OAUTH_TOKEN_URL:-}" ]; then
    if _refresh_oauth_json_file claude "$creds" "$HATS_CLAUDE_OAUTH_TOKEN_URL"; then
      echo "refreshed via HTTP refresh_token"
      return 0
    fi
    # Fall through to presence-check on HTTP failure rather than dying
    # — claude CLI's own refresh path may still recover at launch.
  fi
  # Proactive idle-cred renewal (MSH-1522 Part 2) — gated + self-validating.
  if [ "${HATS_PROACTIVE_REFRESH:-0}" = "1" ] && _proactive_refresh_claude "$acct_dir"; then
    echo "proactively refreshed via headless claude (expiresAt advanced)"
    return 0
  fi
  local has_refresh
  has_refresh=$(python3 - "$creds" <<'PY' 2>/dev/null || echo "False"
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    print("True" if (d.get("claudeAiOauth") or {}).get("refreshToken") else "False")
except Exception:
    print("False")
PY
)
  if [ "$has_refresh" = "True" ]; then
    echo "refreshToken present — claude CLI will refresh on launch"
    return 0
  fi
  echo "no refreshToken — re-authenticate with: hats claude add <name>"
  return 1
}

_refresh_token_codex() {
  # Codex 0.128+ owns its OAuth lifecycle internally — refresh happens
  # on-launch when codex sees a valid refresh_token. The pre-flight
  # paths hats used to attempt are both dead in current codex:
  #   - HTTP refresh requires HATS_CODEX_OAUTH_TOKEN_URL (no embedded
  #     fallback; defaults to unset)
  #   - `codex login refresh --non-interactive` was removed (codex
  #     login subcommand surface is now `status` + `help` only).
  # So hats's job here reduces to a presence-check: if the auth.json
  # carries a refresh_token, codex will do the right thing on launch;
  # if not, the operator needs `hats codex add <name>` to browser-OAuth
  # a fresh token. Pre-flight HTTP/CLI refresh attempts only produced
  # a misleading "refresh failed" warning while the actual swap
  # proceeded (log_warn not die at the swap call site) — by-design
  # behavior masked by a false-positive surface.
  #
  # Fix: trust codex 0.128+. Honor HATS_CODEX_OAUTH_TOKEN_URL when set
  # (operators who deploy a custom token endpoint can still use it).
  # Fall back to presence-check otherwise.
  local acct_dir="$1"
  local creds="$acct_dir/auth.json"
  [ -f "$creds" ] || { echo "no credentials file"; return 1; }
  if [ -n "${HATS_CODEX_OAUTH_TOKEN_URL:-}" ]; then
    if _refresh_oauth_json_file codex "$creds" "$HATS_CODEX_OAUTH_TOKEN_URL"; then
      echo "refreshed via HTTP refresh_token"
      return 0
    fi
    # Fall through to presence-check on HTTP failure rather than dying
    # — codex CLI's own refresh path may still recover at launch.
  fi
  local has_refresh
  has_refresh=$(python3 - "$creds" <<'PY' 2>/dev/null || echo "False"
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    print("True" if (d.get("tokens") or {}).get("refresh_token") else "False")
except Exception:
    print("False")
PY
)
  if [ "$has_refresh" = "True" ]; then
    echo "refresh_token present — codex CLI will refresh on launch"
    return 0
  fi
  echo "no refresh_token — re-authenticate with: hats codex add <name>"
  return 1
}

_refresh_token_kimi() {
  local acct_dir="$1"
  [ -d "$acct_dir" ] || { echo "kimi account dir missing"; return 1; }
  local key
  key=$(_kimi_fetch_api_key) || { echo "kimi key fetch failed"; return 1; }
  [ -n "$key" ] || { echo "kimi key empty"; return 1; }
  local health_url="${HATS_KIMI_HEALTH_URL:-}"
  if [ -z "$health_url" ]; then
    if [ "$CURRENT_PROVIDER" = "codex" ]; then
      health_url="${HATS_KIMI_CODEX_BASE_URL%/}/models"
    else
      health_url="${HATS_KIMI_BASE_URL%/}/v1/models"
    fi
  fi
  # The key goes to the probe in the environment, never in argv.
  # argv is recorded by auditd (EXECVE) and /proc/PID/cmdline is readable by
  # every local user while the probe runs; /proc/PID/environ is owner-only.
  # This probe runs on every 3-hourly `hats cron`. A prefix assignment on an
  # external command sets that command's environment only, never argv.
  HATS_KIMI_PROBE_KEY="$key" python3 - "$health_url" <<'PYEOF'
import json
import os
import sys
import urllib.error
import urllib.request

url = sys.argv[1]
key = os.environ.pop("HATS_KIMI_PROBE_KEY", "")
if not key:
    raise SystemExit("kimi health: no key in HATS_KIMI_PROBE_KEY")
req = urllib.request.Request(
    url,
    headers={
        "Accept": "application/json",
        "Authorization": f"Bearer {key}",
        "x-api-key": key,
        "User-Agent": "hats-kimi-health/1",
    },
    method="GET",
)
try:
    with urllib.request.urlopen(req, timeout=15) as resp:
        if 200 <= resp.status < 300:
            raise SystemExit(0)
        raise SystemExit(f"kimi health HTTP {resp.status}")
except urllib.error.HTTPError as e:
    detail = e.read().decode("utf-8", "replace")[:160]
    raise SystemExit(f"kimi health HTTP {e.code}: {detail}")
except Exception as e:
    raise SystemExit(f"kimi health failed: {e}")
PYEOF
}

_credential_health_path() { echo "$HATS_DIR/credential-health.json"; }

_credential_health_field() {
  local name="$1" field="$2"
  [ -f "$(_credential_health_path)" ] || return 0
  python3 - "$(_credential_health_path)" "$name" "$field" <<'PYEOF' 2>/dev/null || true
import json, sys
path, name, field = sys.argv[1:4]
try:
    data = json.load(open(path, encoding="utf-8"))
    value = (data.get(name) or {}).get(field)
except Exception:
    value = None
if value is not None:
    print(value)
PYEOF
}

_credential_health_suffix() {
  local name="$1" score status
  score=$(_credential_health_field "$name" score)
  [ -n "$score" ] || return 0
  status=$(_credential_health_field "$name" status)
  if [ -n "$status" ]; then
    printf ' [health %s %s]' "$score" "$status"
  else
    printf ' [health %s]' "$score"
  fi
}

_update_credential_health() {
  local name="$1" score="$2" expires_at="$3" refreshable="$4" status="$5"
  mkdir -p "$HATS_DIR" 2>/dev/null || return 0
  python3 - "$(_credential_health_path)" "$name" "$score" "$expires_at" "$refreshable" "$status" <<'PYEOF' 2>/dev/null || true
import datetime, json, os, sys
path, name, score, expires_at, refreshable, status = sys.argv[1:7]
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
        if not isinstance(data, dict):
            data = {}
except Exception:
    data = {}
entry = data.setdefault(name, {})
entry.update({
    "score": int(float(score or 0)),
    "expires_at": expires_at,
    "refreshable": refreshable == "True",
    "status": status,
    "updated_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
})
if status == "refreshed":
    entry["last_refresh"] = entry["updated_at"]
success = int(entry.get("refresh_successes") or 0)
fail = int(entry.get("refresh_failures") or 0)
if status == "refreshed":
    success += 1
elif status in {"refresh_failed", "reauth_required"}:
    fail += 1
entry["refresh_successes"] = success
entry["refresh_failures"] = fail
total = success + fail
entry["refresh_success_rate"] = (success / total) if total else None
tmp = f"{path}.tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
os.replace(tmp, path)
PYEOF
}

_health_score_from_token() {
  local expired="$1" refreshable="$2" horizon="$3"
  if [ "$expired" = "True" ]; then
    [ "$refreshable" = "True" ] && echo 25 || echo 0
    return
  fi
  if [ -n "$horizon" ]; then
    awk -v h="$horizon" 'BEGIN {
      if (h < 0) print 25;
      else if (h < 6) print 55;
      else if (h < 24) print 75;
      else print 100;
    }'
    return
  fi
  echo 100
}

_refresh_if_needed() {
  local name="$1"
  local threshold_hours="${2:-0}"
  _is_foundry_account "$(_account_dir "$name")" && return 0
  local cfile
  cfile=$(_credential_file "$name")
  [ -f "$cfile" ] || return 0
  local info is_expired="" has_refresh="" horizon="" expires_at=""
  info=$(_token_info "$cfile" 2>/dev/null)
  local _key _val
  while IFS='=' read -r _key _val; do
    case "$_key" in
      expired)  is_expired="$_val" ;;
      refresh)  has_refresh="$_val" ;;
      horizon_hours) horizon="$_val" ;;
      expires) expires_at="$_val" ;;
    esac
  done <<< "$info"
  local needs_refresh=0
  [ "$is_expired" = "True" ] && needs_refresh=1
  if [ "$needs_refresh" -eq 0 ] && [ -n "$horizon" ] && [ "$threshold_hours" != "0" ]; then
    local within
    within=$(awk -v h="$horizon" -v t="$threshold_hours" 'BEGIN { print (h <= t) ? 1 : 0 }' 2>/dev/null || echo 0)
    [ "$within" = "1" ] && needs_refresh=1
  fi
  if [ "$needs_refresh" -eq 0 ]; then
    _update_credential_health "$name" "$(_health_score_from_token "$is_expired" "$has_refresh" "$horizon")" "$expires_at" "$has_refresh" "healthy"
    return 0
  fi
  if [ "$has_refresh" = "True" ]; then
    local acct_dir
    acct_dir=$(_account_dir "$name")
    local rc=0
    case "$CURRENT_PROVIDER" in
      claude) _refresh_token_claude "$acct_dir" >/dev/null 2>&1 || rc=1 ;;
      codex)  _refresh_token_codex  "$acct_dir" >/dev/null 2>&1 || rc=1 ;;
      kimi|opencode) rc=1 ;;
    esac
    if [ "$rc" -eq 0 ]; then
      _update_credential_health "$name" 100 "$expires_at" "$has_refresh" "refreshed"
      return 0
    fi
    _update_credential_health "$name" "$(_health_score_from_token "$is_expired" "$has_refresh" "$horizon")" "$expires_at" "$has_refresh" "refresh_failed"
  else
    _update_credential_health "$name" "$(_health_score_from_token "$is_expired" "$has_refresh" "$horizon")" "$expires_at" "$has_refresh" "reauth_required"
  fi
  return 1
}

cmd_refresh() {
  local target="" all=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --all) all=1 ;;
      -h|--help)
        cat <<EOF
Usage: $(_hats_cmd_prefix) refresh [<account>|--all]

Refresh tokens for the named account or all accounts.
EOF
        return 0
        ;;
      *) target="$1" ;;
    esac
    shift || true
  done

  [ -d "$PROVIDER_DIR" ] || die "hats not initialized for $CURRENT_PROVIDER. Run '$(_hats_cmd_prefix) init'."

  local refreshed=0 failed=0
  local json_lines=()
  local accounts=()
  if [ "$all" -eq 1 ]; then
    for name in $(_accounts); do
      accounts+=("$name")
    done
  elif [ -n "$target" ]; then
    accounts=("$target")
  else
    die "Usage: $(_hats_cmd_prefix) refresh <account>|--all"
  fi

  for name in "${accounts[@]}"; do
    if ! _account_exists "$name"; then
      if [ "${HATS_JSON:-0}" = "1" ]; then
        json_lines+=("$(python3 - "$CURRENT_PROVIDER" "$name" "not_found" "Account not found" <<'PYEOF'
import json, sys
provider, account, status, message = sys.argv[1:5]
print(json.dumps({"provider": provider, "account": account, "status": status, "ok": False, "message": message}, sort_keys=True))
PYEOF
)")
      else
        echo "Account '$name' not found."
      fi
      failed=$((failed + 1))
      continue
    fi
    if { [ "$CURRENT_PROVIDER" = "kimi" ] || { [ "$CURRENT_PROVIDER" = "codex" ] && [ "$name" = "$HATS_KIMI_ACCOUNT_NAME" ]; }; }; then
      if _refresh_token_kimi "$(_account_dir "$name")" >/dev/null 2>&1; then
        _update_credential_health "$name" 100 "" "False" "refreshed"
        if [ "${HATS_JSON:-0}" = "1" ]; then
          json_lines+=("$(python3 - "$CURRENT_PROVIDER" "$name" "validated" "Kimi API key validated" <<'PYEOF'
import json, sys
provider, account, status, message = sys.argv[1:5]
print(json.dumps({"provider": provider, "account": account, "status": status, "ok": True, "message": message}, sort_keys=True))
PYEOF
)")
        else
          echo "  OK   $name validated"
        fi
        refreshed=$((refreshed + 1))
      else
        _update_credential_health "$name" 0 "" "False" "refresh_failed"
        if [ "${HATS_JSON:-0}" = "1" ]; then
          json_lines+=("$(python3 - "$CURRENT_PROVIDER" "$name" "refresh_failed" "$(_hats_cmd_prefix) kimi doctor" <<'PYEOF'
import json, sys
provider, account, status, action = sys.argv[1:5]
print(json.dumps({"provider": provider, "account": account, "status": status, "ok": False, "action": action, "message": "Kimi API key validation failed"}, sort_keys=True))
PYEOF
)")
        else
          echo "  FAIL $name — Kimi API key validation failed; run: $(_hats_cmd_prefix) kimi doctor"
        fi
        failed=$((failed + 1))
      fi
    elif { _is_foundry_account "$(_account_dir "$name")" && _foundry_auth_check "$(_account_dir "$name")"; } ||
         { ! _is_foundry_account "$(_account_dir "$name")" && _refresh_if_needed "$name"; }; then
      if [ "${HATS_JSON:-0}" = "1" ]; then
        json_lines+=("$(python3 - "$CURRENT_PROVIDER" "$name" "refreshed" "Token refreshed or already healthy" <<'PYEOF'
import json, sys
provider, account, status, message = sys.argv[1:5]
print(json.dumps({"provider": provider, "account": account, "status": status, "ok": True, "message": message}, sort_keys=True))
PYEOF
)")
      else
        echo "  OK   $name refreshed"
      fi
      refreshed=$((refreshed + 1))
    else
      if [ "${HATS_JSON:-0}" = "1" ]; then
        json_lines+=("$(python3 - "$CURRENT_PROVIDER" "$name" "refresh_failed" "$(_hats_cmd_prefix) add $name" <<'PYEOF'
import json, sys
provider, account, status, action = sys.argv[1:5]
print(json.dumps({"provider": provider, "account": account, "status": status, "ok": False, "action": action, "message": "Refresh failed; re-authentication required"}, sort_keys=True))
PYEOF
)")
      else
        echo "  FAIL $name — re-authenticate with: $(_hats_cmd_prefix) add $name"
      fi
      failed=$((failed + 1))
    fi
  done

  if [ "${HATS_JSON:-0}" = "1" ]; then
    local results_json
    if [ "${#json_lines[@]}" -eq 0 ]; then
      results_json="[]"
    else
      results_json=$(printf '[%s]' "$(IFS=,; echo "${json_lines[*]+${json_lines[*]}}")")
    fi
    python3 - "$CURRENT_PROVIDER" "$refreshed" "$failed" "$results_json" <<'PYEOF'
import json, sys
provider, refreshed, failed, results_json = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
results = json.loads(results_json)
print(json.dumps({
    "provider": provider,
    "ok": failed == 0,
    "refreshed": refreshed,
    "failed": failed,
    "results": results,
}, sort_keys=True))
PYEOF
  fi

  [ "$failed" -gt 0 ] && return 1
  return 0
}

cmd_cron() {
  # Background refresh — suitable for a scheduled timer (see `hats cron install`).
  # Refreshes any credential expiring within HATS_REFRESH_WINDOW_HOURS (default
  # 4h — well inside the ~8h claude/codex access-token life so a cred is renewed
  # before it expires between scheduled runs). MSH-1522.
  local window="${HATS_REFRESH_WINDOW_HOURS:-4}"
  if [ ! -d "$PROVIDER_DIR" ]; then
    if [ "${HATS_JSON:-0}" = "1" ]; then
      python3 - "$CURRENT_PROVIDER" <<'PYEOF'
import json, sys
print(json.dumps({"provider": sys.argv[1], "ok": True, "needed": 0, "refreshed": 0, "failed": 0, "results": []}, sort_keys=True))
PYEOF
    fi
    return 0
  fi
  local refreshed=0 needed=0
  local json_lines=()
  if [ "$CURRENT_PROVIDER" = "kimi" ]; then
    local name
    for name in $(_accounts); do
      needed=$((needed + 1))
      if _refresh_token_kimi "$(_account_dir "$name")" >/dev/null 2>&1; then
        _update_credential_health "$name" 100 "" "False" "refreshed"
        refreshed=$((refreshed + 1))
        json_lines+=("$(python3 - "$CURRENT_PROVIDER" "$name" "refreshed" <<'PYEOF'
import json, sys
print(json.dumps({"provider": sys.argv[1], "account": sys.argv[2], "status": sys.argv[3], "ok": True}, sort_keys=True))
PYEOF
)")
      else
        _update_credential_health "$name" 0 "" "False" "refresh_failed"
        json_lines+=("$(python3 - "$CURRENT_PROVIDER" "$name" "refresh_failed" <<'PYEOF'
import json, sys
print(json.dumps({"provider": sys.argv[1], "account": sys.argv[2], "status": sys.argv[3], "ok": False}, sort_keys=True))
PYEOF
)")
      fi
    done
    if [ "${HATS_JSON:-0}" = "1" ]; then
      local failed=$((needed - refreshed))
      local results_json
      if [ "${#json_lines[@]}" -eq 0 ]; then
        results_json="[]"
      else
        results_json=$(printf '[%s]' "$(IFS=,; echo "${json_lines[*]+${json_lines[*]}}")")
      fi
      python3 - "$CURRENT_PROVIDER" "$needed" "$refreshed" "$failed" "$results_json" <<'PYEOF'
import json, sys
provider, needed, refreshed, failed, results_json = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
print(json.dumps({"provider": provider, "ok": failed == 0, "needed": needed, "refreshed": refreshed, "failed": failed, "results": json.loads(results_json)}, sort_keys=True))
PYEOF
    fi
    [ "$refreshed" -eq "$needed" ] && return 0
    return 1
  fi
  for name in $(_accounts); do
    local cfile info is_expired="" horizon="" should_refresh=0
    _is_foundry_account "$(_account_dir "$name")" && continue
    cfile=$(_credential_file "$name")
    [ -f "$cfile" ] || continue
    info=$(_token_info "$cfile" 2>/dev/null)
    local _key _val
    while IFS='=' read -r _key _val; do
      case "$_key" in
        expired) is_expired="$_val" ;;
        horizon_hours) horizon="$_val" ;;
      esac
    done <<< "$info"
    [ "$is_expired" = "True" ] && should_refresh=1
    if [ "$should_refresh" -eq 0 ] && [ -n "$horizon" ]; then
      should_refresh=$(awk -v h="$horizon" -v w="$window" 'BEGIN { print (h <= w) ? 1 : 0 }' 2>/dev/null || echo 0)
    fi
    [ "$should_refresh" = "1" ] || { _refresh_if_needed "$name" "$window" >/dev/null 2>&1 || true; continue; }
    needed=$((needed + 1))
    if _refresh_if_needed "$name" "$window"; then
      refreshed=$((refreshed + 1))
      json_lines+=("$(python3 - "$CURRENT_PROVIDER" "$name" "refreshed" <<'PYEOF'
import json, sys
print(json.dumps({"provider": sys.argv[1], "account": sys.argv[2], "status": sys.argv[3], "ok": True}, sort_keys=True))
PYEOF
)")
    else
      json_lines+=("$(python3 - "$CURRENT_PROVIDER" "$name" "refresh_failed" <<'PYEOF'
import json, sys
print(json.dumps({"provider": sys.argv[1], "account": sys.argv[2], "status": sys.argv[3], "ok": False}, sort_keys=True))
PYEOF
)")
    fi
  done
  if [ "${HATS_JSON:-0}" = "1" ]; then
    local failed=$((needed - refreshed))
    local results_json
    if [ "${#json_lines[@]}" -eq 0 ]; then
      results_json="[]"
    else
      results_json=$(printf '[%s]' "$(IFS=,; echo "${json_lines[*]+${json_lines[*]}}")")
    fi
    python3 - "$CURRENT_PROVIDER" "$needed" "$refreshed" "$failed" "$results_json" <<'PYEOF'
import json, sys
provider, needed, refreshed, failed, results_json = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
print(json.dumps({"provider": provider, "ok": failed == 0, "needed": needed, "refreshed": refreshed, "failed": failed, "results": json.loads(results_json)}, sort_keys=True))
PYEOF
  fi
  [ "$needed" -eq 0 ] && return 0
  [ "$refreshed" -eq "$needed" ] && return 0
  return 1
}

# Resolve an absolute hats binary for a scheduler (timers/cron have no PATH or
# cwd). Prefer the installed binary on PATH; fall back to this script's own
# absolute path.
_hats_self_path() {
  local p
  p=$(command -v hats 2>/dev/null) || true
  if [ -n "$p" ]; then
    printf '%s\n' "$p"
    return 0
  fi
  # $0 may be relative; resolve it portably.
  if command -v readlink >/dev/null 2>&1 && readlink -f "$0" >/dev/null 2>&1; then
    readlink -f "$0"
  else
    case "$0" in
      /*) printf '%s\n' "$0" ;;
      *)  printf '%s/%s\n' "$(pwd)" "$0" ;;
    esac
  fi
}

# `hats cron install [--interval <dur>] [--print] [--crontab]` — install a
# scheduled proactive-renewal timer (MSH-1522). Default: a systemd --user timer
# running `hats cron` every <dur> (default 3h, well inside the ~8h token life).
# --print = dry-run (emit units + commands, write nothing). --crontab = print a
# crontab line instead of systemd units. `hats cron uninstall` / `hats cron
# status` manage the installed timer.
cmd_cron_install() {
  local sub="${1:-install}"; shift || true
  local interval="3h" print=0 use_crontab=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --interval) shift; [ $# -gt 0 ] || die "--interval needs a value (e.g. 3h)"; interval="$1" ;;
      --interval=*) interval="${1#--interval=}" ;;
      --print|--dry-run) print=1 ;;
      --crontab) use_crontab=1 ;;
      -h|--help)
        cat <<EOF
Usage: $(_hats_cmd_prefix) cron install [--interval <dur>] [--print] [--crontab]
       $(_hats_cmd_prefix) cron uninstall
       $(_hats_cmd_prefix) cron status

Install a scheduled proactive credential-renewal timer (MSH-1522) so idle
credentials are refreshed BEFORE they expire instead of drifting to a manual
re-auth. Default: a systemd --user timer running 'hats cron' every <dur>.

  --interval <dur>  Renewal cadence (default 3h; keep well inside the ~8h
                    access-token life). Accepts systemd durations (e.g. 2h, 90m).
  --print           Dry-run: print the units + commands, write nothing.
  --crontab         Print an equivalent crontab line instead of systemd units.
EOF
        return 0
        ;;
      *) die "Unknown cron install flag '$1'. Try '$(_hats_cmd_prefix) cron install --help'." ;;
    esac
    shift || true
  done

  local hats_bin
  hats_bin=$(_hats_self_path)

  # The service must first find bash to start this #!/usr/bin/env bash script.
  # Resolve bash on the installing host, then retain portable fallbacks. Once
  # started, hats sources agent-runtime-path.sh for the harness-specific paths.
  local bash_dir
  bash_dir=$(dirname "$(command -v bash 2>/dev/null)" 2>/dev/null) || bash_dir=/bin
  [ -n "$bash_dir" ] || bash_dir=/bin
  local svc_path="${bash_dir}:/usr/local/bin:/usr/bin:/bin:$HOME/.local/bin"

  if [ "$sub" = "uninstall" ]; then
    if command -v systemctl >/dev/null 2>&1; then
      systemctl --user disable --now hats-cron.timer >/dev/null 2>&1 || true
      rm -f "$HOME/.config/systemd/user/hats-cron.timer" "$HOME/.config/systemd/user/hats-cron.service"
      systemctl --user daemon-reload >/dev/null 2>&1 || true
      echo "Removed hats-cron systemd --user timer + units."
    else
      echo "systemctl --user not available — if you installed a crontab line, remove it with 'crontab -e'."
    fi
    return 0
  fi

  if [ "$sub" = "status" ]; then
    if command -v systemctl >/dev/null 2>&1; then
      systemctl --user list-timers hats-cron.timer --all 2>/dev/null || true
      systemctl --user is-enabled hats-cron.timer 2>/dev/null && echo "hats-cron.timer: enabled" || echo "hats-cron.timer: not enabled"
    else
      echo "systemctl --user not available; check your crontab with 'crontab -l | grep hats'."
    fi
    return 0
  fi

  # crontab mode: parse <N>h / <N>m and print a crontab line (never auto-edit
  # the user's crontab — that is destructive; we print it for them to add).
  if [ "$use_crontab" -eq 1 ]; then
    local line
    case "$interval" in
      *h) line="7 */${interval%h} * * * $hats_bin cron >/dev/null 2>&1" ;;
      *m) line="*/${interval%m} * * * * $hats_bin cron >/dev/null 2>&1" ;;
      *)  die "crontab mode needs --interval as <N>h or <N>m (got '$interval')." ;;
    esac
    echo "# Add this line to your crontab ('crontab -e') for proactive cred renewal (MSH-1522):"
    echo "$line"
    return 0
  fi

  # systemd --user timer mode (default).
  local unit_dir="$HOME/.config/systemd/user"
  local svc="$unit_dir/hats-cron.service"
  local tmr="$unit_dir/hats-cron.timer"
  local svc_body tmr_body
  svc_body="[Unit]
Description=hats proactive credential renewal (MSH-1522)

[Service]
Type=oneshot
Environment=PATH=$svc_path
ExecStart=$hats_bin cron
# 'hats cron' exits 1 when a cred needs manual re-auth (e.g. no refresh token).
# That is an operator-action signal surfaced via the cred-health mesh path, NOT
# a timer failure — treat it as success so the unit doesn't sit perpetually
# 'failed' while a shannon-class cred awaits reauth (MSH-1522).
SuccessExitStatus=1
"
  tmr_body="[Unit]
Description=hats proactive credential renewal timer (every $interval)

[Timer]
OnBootSec=5min
OnUnitActiveSec=$interval
Persistent=true

[Install]
WantedBy=timers.target
"

  if [ "$print" -eq 1 ]; then
    echo "# $svc"
    printf '%s' "$svc_body"
    echo "# $tmr"
    printf '%s' "$tmr_body"
    echo "# commands:"
    echo "mkdir -p $unit_dir"
    echo "systemctl --user daemon-reload"
    echo "systemctl --user enable --now hats-cron.timer"
    echo "# (run 'loginctl enable-linger $USER' so the timer fires while you are logged out)"
    return 0
  fi

  if ! command -v systemctl >/dev/null 2>&1; then
    echo "systemctl --user not available on this host." >&2
    echo "Use '$(_hats_cmd_prefix) cron install --crontab --interval $interval' to get a crontab line instead." >&2
    return 1
  fi

  mkdir -p "$unit_dir"
  printf '%s' "$svc_body" > "$svc"
  printf '%s' "$tmr_body" > "$tmr"
  systemctl --user daemon-reload
  systemctl --user enable --now hats-cron.timer
  echo "Installed hats-cron systemd --user timer (every $interval) → $tmr"
  echo "Renewal runs: $hats_bin cron"
  echo "Tip: run 'loginctl enable-linger $USER' so it fires while you are logged out."
}

cmd_universal_cron() {
  local providers=(claude codex kimi opencode)
  local provider rc=0 any=0 outputs=()
  for provider in "${providers[@]}"; do
    _configure_provider "$provider"
    if [ "$CURRENT_PROVIDER" = "kimi" ]; then
      [ -n "$(_accounts)" ] || continue
    else
      [ -d "$PROVIDER_DIR" ] || continue
    fi
    any=1
    local out subrc=0
    if [ "${HATS_JSON:-0}" = "1" ]; then
      out=$(cmd_cron 2>/dev/null) || subrc=$?
      outputs+=("$out")
    else
      cmd_cron || subrc=$?
      echo ""
    fi
    [ "$subrc" -ne 0 ] && rc=1
  done

  if [ "$any" -eq 0 ]; then
    if [ "${HATS_JSON:-0}" = "1" ]; then
      echo '{"providers":[],"ok":true,"needed":0,"refreshed":0,"failed":0}'
    else
      echo "No hats providers initialized. Run 'hats <provider> init'."
    fi
    return 0
  fi

  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "${outputs[@]}" <<'PYEOF'
import json, sys
reports = [json.loads(arg) for arg in sys.argv[1:] if arg.strip()]
print(json.dumps({
    "providers": reports,
    "ok": all(r.get("ok", False) for r in reports),
    "needed": sum(int(r.get("needed") or 0) for r in reports),
    "refreshed": sum(int(r.get("refreshed") or 0) for r in reports),
    "failed": sum(int(r.get("failed") or 0) for r in reports),
}, sort_keys=True))
PYEOF
  fi
  return "$rc"
}

_cursus_manifest_path() { echo "$HATS_DIR/alt-transport.yml"; }

_cursus_manifest_canonical_yaml() {
  # Echoes the canonical Cursus manifest YAML to stdout. Single source-of-truth
  # for the manifest schema; consumed by both _cursus_ensure_manifest (writes
  # to disk if missing) and _cursus_manifest_check_skew (compares the live file).
  # OAuth-backed Claude accounts omit --bare so Claude can load its login.
  cat <<'YAML_EOF'
# alt-transport.yml — Cursus manifest (universal task-tracking + wake-on-inbound circuit-breaker)
# Tier reference: L0=headless-stdio, L1=headless-retry, L2=tmux-paste-buffer (TUI fallback),
#                 L3=Slack-DM (comms-engineer), L4=ntfy, L5=abandon.
# Maintained by `hats <provider> headless start/stop`; operator may hand-edit.
# Cred-class-aware: --bare flag is dropped for OAuth-backed creds (would skip
# OAuth/keychain reads and lock out with "Not logged in"), kept for API-key-
# backed creds (kimi). See docs/cursus-design.md §3 for empirical findings.
version: 2
defaults:
  mode: headless
harnesses:
  claude-code:
    headless_command_oauth: ["claude", "-p", "--verbose",
                             "--input-format", "stream-json", "--output-format", "stream-json"]
    headless_command_api_key: ["claude", "-p", "--bare", "--verbose",
                               "--input-format", "stream-json", "--output-format", "stream-json"]
    transport: stdio_jsonl
    wake_format:
      kind: stdin_jsonl
      template: '{"type":"user","message":{"role":"user","content":"{wake_payload}"}}'
    # L2 TUI fallback must use set-buffer + paste-buffer + Enter. Raw
    # `tmux send-keys "text with spaces" Enter` is claude-code-only in
    # practice and silently fails on codex/kimi-cli.
    tui_fallback: tmux_paste_buffer
    skip_to_on_no_response: L3
  codex:
    headless_command: ["codex", "app-server"]
    pinned_version: "0.133.0"
    transport: stdio_jsonrpc
    # Codex 0.133.0 accepts tmux paste-buffer followed by Enter.
    tui_fallback: tmux_paste_buffer
    skip_to_on_no_response: L3
  opencode:
    headless_command: ["opencode", "acp"]
    transport: stdio_jsonl
    # OpenCode 1.4.3 accepts tmux paste-buffer followed by Enter.
    tui_fallback: tmux_paste_buffer
    skip_to_on_no_response: L4
  kimi-cli:
    headless_command: ["kimi-cli", "acp"]
    transport: stdio_jsonl
    # Kimi Code CLI accepts tmux paste-buffer followed by Enter.
    tui_fallback: tmux_paste_buffer
    skip_to_on_no_response: L3
credentials: {}
YAML_EOF
}

_cursus_ensure_manifest() {
  # Write the default Cursus manifest if missing. File-existence-gate: returns
  # without overwriting if live manifest already exists. To force-regenerate
  # an existing manifest, use `hats alt-transport regenerate` (operator-explicit,
  # diff-before-rewrite). Drift between live + canonical surfaces as WARN via
  # `hats <p> doctor` cursus.manifest.skew check (MSH-647 F-3e).
  local path
  path=$(_cursus_manifest_path)
  [ -f "$path" ] && return 0
  mkdir -p "$(dirname "$path")" || return 1
  local tmp="$path.tmp.$$"
  _cursus_manifest_canonical_yaml > "$tmp" || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$path"
}

_cursus_manifest_check_skew() {
  # Emit per-field WARN lines to stdout for each live-vs-canonical divergence.
  # Returns 0 (drift is informational; caller counts WARNs). YAML-semantic diff
  # via python; structural walk emits flat-path identifiers (e.g.,
  # `harnesses.codex.pinned_version`) so drift surfaces precisely.
  local live_path
  live_path=$(_cursus_manifest_path)
  [ -f "$live_path" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  python3 -c 'import yaml' >/dev/null 2>&1 || return 0
  local tmp_canonical
  tmp_canonical=$(mktemp 2>/dev/null) || return 0
  if ! _cursus_manifest_canonical_yaml > "$tmp_canonical" 2>/dev/null; then
    rm -f "$tmp_canonical"
    return 0
  fi
  python3 - "$live_path" "$tmp_canonical" <<'PY'
import sys, yaml
try:
    live = yaml.safe_load(open(sys.argv[1])) or {}
    canonical = yaml.safe_load(open(sys.argv[2])) or {}
except Exception as e:
    print(f"    WARN cursus.manifest.skew: parse error ({e})")
    sys.exit(0)
def fmt(v):
    s = repr(v)
    return s if len(s) <= 80 else s[:77] + "..."
def walk(node_live, node_canonical, path=""):
    if type(node_live) != type(node_canonical):
        if node_canonical is None and node_live is not None:
            print(f"    WARN cursus.manifest.skew: {path}: live-only (not in canonical heredoc)")
        elif node_live is None and node_canonical is not None:
            print(f"    WARN cursus.manifest.skew: {path}: missing in live (canonical={fmt(node_canonical)})")
        else:
            print(f"    WARN cursus.manifest.skew: {path}: type mismatch live={type(node_live).__name__} canonical={type(node_canonical).__name__}")
        return
    if isinstance(node_live, dict):
        for k in sorted(set(node_live) | set(node_canonical)):
            walk(node_live.get(k), node_canonical.get(k), f"{path}.{k}" if path else k)
    elif isinstance(node_live, list):
        if node_live != node_canonical:
            print(f"    WARN cursus.manifest.skew: {path}: live={fmt(node_live)} canonical={fmt(node_canonical)}")
    else:
        if node_live != node_canonical:
            print(f"    WARN cursus.manifest.skew: {path}: live={fmt(node_live)} canonical={fmt(node_canonical)}")
walk(live, canonical)
PY
  rm -f "$tmp_canonical"
  return 0
}

_cursus_cred_class() {
  # Returns "oauth" or "api_key" for a given cred. API-key-backed creds
  # have provider=kimi (via claude-code harness, set by `hats kimi init`) or
  # provider=kimi-cli (via kimi-cli harness, set by `hats kimi-cli init/add`)
  # in the registry; OAuth-backed creds have provider=claude/codex/opencode.
  # Registry is the authoritative source — the .hats-provider-kimi marker
  # file is not universally present on pre-fix kimi acct dirs.
  local name="${1:-}"
  [ -n "$name" ] || { echo "unknown"; return 1; }
  local reg_provider
  reg_provider=$(_account_provider_from_registry "$name" 2>/dev/null)
  case "$reg_provider" in
    kimi)     echo "api_key" ;;
    kimi-cli) echo "api_key" ;;
    claude|codex|opencode) echo "oauth" ;;
    *) echo "unknown" ;;
  esac
}

_cursus_daemon_pid_file() { echo "$(_account_dir "$1")/.cursus.daemon.pid"; }
_cursus_daemon_meta_file() { echo "$(_account_dir "$1")/.cursus.daemon.meta"; }
_cursus_daemon_dir() { echo "$(_account_dir "$1")/.cursus.daemon"; }
_cursus_daemon_endpoint_file() { echo "$(_account_dir "$1")/.cursus.daemon.endpoint"; }
_cursus_daemon_transport_id_file() { echo "$(_account_dir "$1")/.cursus.daemon.transport_id"; }
_cursus_daemon_adapter_pid_file() { echo "$(_account_dir "$1")/.cursus.daemon.adapter_pid"; }
_cursus_daemon_agent_id_file() { echo "$(_account_dir "$1")/.cursus.daemon.agent_id"; }

_cursus_adapter_alive() {
  # Returns 0 if the NATS+MCP adapter for the named cred is alive, 1 otherwise.
  local name="$1"
  local pidfile
  pidfile=$(_cursus_daemon_adapter_pid_file "$name")
  [ -f "$pidfile" ] || return 1
  local pid
  pid=$(cat "$pidfile" 2>/dev/null) || return 1
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null
}

_cursus_daemon_alive() {
  # Returns 0 if the daemon for the named cred is alive, 1 otherwise.
  local name="$1"
  local pidfile
  pidfile=$(_cursus_daemon_pid_file "$name")
  [ -f "$pidfile" ] || return 1
  local pid
  pid=$(cat "$pidfile" 2>/dev/null) || return 1
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null
}

_cursus_resolve_headless_command() {
  # Resolve the per-cred-class L0 invocation from the manifest. Args: cred_name.
  # Echoes a NUL-separated argv (caller pipes to xargs -0 or read -d ''). Per
  # GAP-1 finding (commit 97ca46c): claude-code's --bare flag must drop for
  # OAuth-backed creds (skips OAuth/keychain reads → "Not logged in" lockout)
  # and stay for API-key-backed creds (kimi). Manifest schema v2 emits both
  # headless_command_oauth + headless_command_api_key arrays per harness.
  local name="$1"
  local class
  class=$(_cursus_cred_class "$name")
  local manifest
  manifest=$(_cursus_manifest_path)
  [ -f "$manifest" ] || _cursus_ensure_manifest
  command -v python3 >/dev/null 2>&1 || return 1
  # Manifest is keyed by harness name (claude-code/codex/opencode/kimi-cli),
  # not by provider — translate via _provider_to_harness so the lookup hits.
  local harness
  harness=$(_provider_to_harness "$CURRENT_PROVIDER")
  # Encoding: base64(JSON-list). Bash's `$()` command substitution strips
  # NUL bytes, which breaks NUL-separated argv. Plain space-separated breaks
  # on args with embedded spaces. base64-JSON is robust and tiny.
  python3 - "$manifest" "$harness" "$class" <<'PY'
import sys, yaml, json, base64
manifest_path, harness, cred_class = sys.argv[1:4]
try:
    with open(manifest_path) as f:
        m = yaml.safe_load(f) or {}
except Exception:
    sys.exit(1)
h = (m.get('harnesses') or {}).get(harness, {}) or {}
if cred_class == 'api_key':
    cmd = h.get('headless_command_api_key') or h.get('headless_command') or []
else:
    cmd = h.get('headless_command_oauth') or h.get('headless_command') or []
if not isinstance(cmd, list) or not cmd:
    sys.exit(1)
sys.stdout.write(base64.b64encode(json.dumps(cmd).encode()).decode())
PY
}

_cursus_daemon_env_var() {
  # Per-provider CONFIG_DIR env var name for the harness daemon. Arms split
  # explicitly (not `claude|kimi)`) so scripts/hats-fleet-symmetry-check's
  # case-arm parser sees each provider literal — alternation patterns are
  # treated as missing-arm by the static check.
  #
  # kimi-cli is a special case: the `kimi-cli` binary discovers its config
  # via the `--config-file` flag, NOT via KIMI_CONFIG_DIR env. The kimi-cli
  # launcher (api-key cred class) splices `--config-file <acct>/config.toml`
  # into argv instead of relying on the env var. KIMI_CONFIG_DIR is emitted
  # here only to satisfy the env_var-required gate in _cursus_spawn_daemon
  # and for parity with hats's RUNTIME_ENV_VAR convention; the daemon itself
  # ignores it.
  case "$CURRENT_PROVIDER" in
    claude)   echo "CLAUDE_CONFIG_DIR" ;;
    kimi)     echo "CLAUDE_CONFIG_DIR" ;;
    codex)    echo "CODEX_HOME" ;;
    opencode) echo "OPENCODE_CONFIG_DIR" ;;
    kimi-cli) echo "KIMI_CONFIG_DIR" ;;
    *)        echo "" ;;
  esac
}

_cursus_detach() {
  if command -v setsid >/dev/null 2>&1; then
    exec setsid nohup "$@"
  fi
  exec python3 -c 'import os, signal, sys; os.setsid(); signal.signal(signal.SIGHUP, signal.SIG_IGN); os.execvp(sys.argv[1], sys.argv[1:])' "$@"
}

_cursus_spawn_daemon() {
  # Spawn detached headless daemon for cred. Writes pid + transport_id +
  # endpoint markers. Returns 0 on success, 1 on failure (no command, env
  # var unknown, etc). Idempotent: returns 0 if already alive.
  local name="$1"
  if _cursus_daemon_alive "$name"; then
    local existing_pid
    existing_pid=$(cat "$(_cursus_daemon_pid_file "$name")")
    echo "  daemon already alive: pid=$existing_pid"
    return 0
  fi
  local cmd_packed
  cmd_packed=$(_cursus_resolve_headless_command "$name") || {
    echo "  FAIL no headless command resolved for cred '$name' (manifest harness section?)" >&2
    return 1
  }
  local env_var
  env_var=$(_cursus_daemon_env_var)
  [ -n "$env_var" ] || { echo "  FAIL unknown CONFIG_DIR env for provider '$CURRENT_PROVIDER'" >&2; return 1; }
  local acct_dir
  acct_dir=$(_account_dir "$name")
  [ -d "$acct_dir" ] || { echo "  FAIL acct dir missing: $acct_dir" >&2; return 1; }
  local daemon_dir
  daemon_dir=$(_cursus_daemon_dir "$name")
  mkdir -p "$daemon_dir" || return 1
  local stdin_fifo="$daemon_dir/stdin.fifo"
  [ -p "$stdin_fifo" ] || mkfifo -m 600 "$stdin_fifo" || return 1
  # Resolve cred_class + harness + hats-binary path for the launcher heredoc.
  # kimi-cli api-key launchers need: (a) per-invocation KIMI_API_KEY fetch via
  # `hats kimi-cli fetch-key` from Infisical, (b) env -u OPENAI_API_KEY/OPENAI_BASE_URL to
  # defuse kimi-cli #1165 footgun, (c) KIMI_CLI_NO_AUTO_UPDATE=1, (d)
  # --config-file flag spliced into argv (kimi-cli has no KIMI_CONFIG_DIR
  # env discovery — config-file flag is the only path). Mirrors the env shape
  # of _run_provider_command_kimi-cli (hats:2213-2268).
  local _cred_class
  _cred_class=$(_cursus_cred_class "$name")
  local _harness_name
  _harness_name=$(_provider_to_harness "$CURRENT_PROVIDER")
  local _hats_binary
  if [ -n "${HATS_REPO:-}" ] && [ -x "${HATS_REPO}/hats" ]; then
    _hats_binary="${HATS_REPO}/hats"
  elif command -v hats >/dev/null 2>&1; then
    _hats_binary=$(command -v hats)
  else
    _hats_binary=$(_realpath "${BASH_SOURCE[0]}")
  fi
  # Build a launcher.sh per cred — reproducible (operator can `cat` to inspect)
  # and avoids bash word-splitting edge cases on the cmd array.
  local launcher="$daemon_dir/launcher.sh"
  # MSH-1661: claude-code headless needs the account's token-file mode + the
  # canonical scrub flags so a long-lived daemon can't inherit ambient creds.
  # Bash has the provider capability + PRIMARY_AUTH_FILE; pass them into the gen.
  local _uses_token_file=0
  if [ "$CURRENT_PROVIDER" = "claude" ] && _claude_uses_oauth_token_file; then
    _uses_token_file=1
  fi
  local foundry_provider=""
  if _is_foundry_account "$acct_dir"; then
    foundry_provider="$CURRENT_PROVIDER"
  fi
  python3 - "$launcher" "$env_var" "$acct_dir" "$stdin_fifo" "$daemon_dir" "$cmd_packed" "$_harness_name" "$_cred_class" "$_hats_binary" "$PRIMARY_AUTH_FILE" "$_uses_token_file" "$(_hats_scrub_env_flags claude)" "$(_hats_scrub_env_flags kimi-cli)" "$foundry_provider" <<'PY'
import os, sys, shlex, json, base64
launcher, env_var, acct_dir, stdin_fifo, daemon_dir, packed, harness, cred_class, hats_bin, primary_auth_file, uses_token_file, claude_scrub, kimicli_scrub, foundry_provider = sys.argv[1:]
try:
    argv = json.loads(base64.b64decode(packed).decode()) if packed else []
except Exception:
    argv = []

stdout_path = daemon_dir + "/stdout"
stderr_path = daemon_dir + "/stderr"

# kimi-cli api-key class: special launcher with KIMI_API_KEY fetch + env-u OPENAI_API_KEY
# + KIMI_CLI_NO_AUTO_UPDATE=1 + --config-file splice. Mirrors _run_provider_command_kimi-cli
# (hats:2213-2268). kimi-cli's --config-file is a top-level option (before the subcommand);
# splice it as argv[1] (after the binary, before `acp`).
if foundry_provider:
    if foundry_provider == "kimi-cli" and argv[0] == "kimi-cli":
        argv[0] = "kimi"
    command = [hats_bin, foundry_provider, "_foundry-run", os.path.basename(acct_dir), "--", *argv]
    run = " ".join(shlex.quote(a) for a in command)
    script = ['#!/bin/bash',
              f'exec {run} < {shlex.quote(stdin_fifo)} > {shlex.quote(stdout_path)} 2> {shlex.quote(stderr_path)}',
              '']
elif harness == "kimi-cli" and cred_class == "api_key":
    spliced = list(argv)
    if len(spliced) >= 1:
        spliced = [spliced[0], "--config-file", acct_dir + "/config.toml"] + spliced[1:]
    else:
        spliced = ["kimi-cli", "--config-file", acct_dir + "/config.toml", "acp"]
    script = ['#!/bin/bash',
              '# Cursus per-cred headless launcher — kimi-cli api-key class.',
              '# Re-run by hats; do not invoke directly.',
              '#',
              '# Auth: KIMI_API_KEY fetched per-invocation via `hats kimi-cli fetch-key`',
              '# (sourced from Infisical universal-auth). env -u OPENAI_API_KEY/OPENAI_BASE_URL',
              '# (centralized via _hats_scrub_env_flags kimi-cli) defuses',
              '# the kimi-cli #1165 footgun (kimi-cli prefers OPENAI_API_KEY over',
              '# KIMI_API_KEY when both are set). KIMI_CLI_NO_AUTO_UPDATE=1 keeps the',
              '# long-running daemon hands-off from package self-updates.',
              'set -e',
              'set +x',
              f'_kimi_key=$({shlex.quote(hats_bin)} kimi-cli fetch-key 2>/dev/null)',
              '[ -n "$_kimi_key" ] || { echo "cursus-kimi-cli: fetched an empty KIMI_API_KEY" >&2; exit 1; }',
              f'export {env_var}={shlex.quote(acct_dir)}',
              f'unset {" ".join(shlex.split(kimicli_scrub)[1::2])}',
              'export KIMI_API_KEY="$_kimi_key" KIMI_CLI_NO_AUTO_UPDATE=1',
              f'exec {" ".join(shlex.quote(a) for a in spliced)} < {shlex.quote(stdin_fifo)} > {shlex.quote(stdout_path)} 2> {shlex.quote(stderr_path)}',
              '']
elif harness == "codex" and cred_class == "oauth":
    # codex OAuth class (astartes/slaanesh) — mirrors _run_provider_command_codex
    # (hats:2161-2167) but pinned to the bare `codex app-server` invocation from
    # the manifest. CODEX_HOME points at the shared acct dir (daemon is per-cred,
    # not per-pane — _codex_spawn_dir's TMUX_PANE branch is skipped intentionally;
    # daemon launchers run detached via setsid+nohup with no inherited TMUX_PANE).
    # `-c cli_auth_credentials_store="file"` matches the operator-TUI invocation
    # so the daemon resolves the same auth.json as the interactive session.
    spliced = list(argv)
    if len(spliced) >= 1:
        spliced = [spliced[0], "-c", 'cli_auth_credentials_store="file"'] + spliced[1:]
    else:
        spliced = ["codex", "-c", 'cli_auth_credentials_store="file"', "app-server"]
    script = ['#!/bin/bash',
              '# Cursus per-cred headless launcher — codex OAuth class.',
              '# Re-run by hats; do not invoke directly.',
              '#',
              '# Auth: OAuth via $CODEX_HOME/auth.json (codex resolves at session-init).',
              '# env -u OPENAI_API_KEY -u CODEX_API_KEY scrubs any operator-shell',
              '# leftovers that would override the codex-native auth path.',
              'set -e',
              f'export {env_var}={shlex.quote(acct_dir)}',
              f'exec env -u OPENAI_API_KEY -u CODEX_API_KEY \\',
              f'  {" ".join(shlex.quote(a) for a in spliced)} < {shlex.quote(stdin_fifo)} > {shlex.quote(stdout_path)} 2> {shlex.quote(stderr_path)}',
              '']
elif harness == "codex" and cred_class == "api_key":
    # codex-kimi (nurgle) — codex via LiteLLM proxy bridging codex's OpenAI-shape
    # /responses calls to Kimi's /chat/completions. Mirrors hats:2155-2164 special
    # branch in _run_provider_command_codex. Pre-spawn: ensure LiteLLM proxy is
    # alive (idempotent `hats codex kimi proxy start`; host-scoped so it survives
    # daemon stop — multiple consumers share one proxy). OPENAI_API_KEY is a
    # placeholder; the proxy doesn't validate (binds 127.0.0.1 only).
    spliced = list(argv)
    if len(spliced) >= 1:
        spliced = [spliced[0], "-c", 'cli_auth_credentials_store="file"'] + spliced[1:]
    else:
        spliced = ["codex", "-c", 'cli_auth_credentials_store="file"', "app-server"]
    script = ['#!/bin/bash',
              '# Cursus per-cred headless launcher — codex-kimi (nurgle) api-key class.',
              '# Re-run by hats; do not invoke directly.',
              '#',
              '# Pre-spawn: idempotent LiteLLM proxy start (host-scoped; survives',
              '# daemon stop). Proxy bridges codex /responses → Kimi /chat/completions;',
              '# without it, codex hits 404s. OPENAI_API_KEY is a placeholder — the',
              '# proxy binds 127.0.0.1 only and does not validate the key.',
              'set -e',
              f'{shlex.quote(hats_bin)} codex kimi proxy start >/dev/null 2>&1 \\',
              '  || { echo "cursus-codex-kimi: LiteLLM proxy failed to start — run \'hats codex kimi doctor\' for diagnostics" >&2; exit 1; }',
              f'export {env_var}={shlex.quote(acct_dir)}',
              f'exec env -u OPENAI_API_KEY -u CODEX_API_KEY \\',
              f'  OPENAI_API_KEY="hats-kimi-proxy-localhost" \\',
              f'  {" ".join(shlex.quote(a) for a in spliced)} < {shlex.quote(stdin_fifo)} > {shlex.quote(stdout_path)} 2> {shlex.quote(stderr_path)}',
              '']
elif harness == "claude-code":
    # claude-code class — mirror _run_provider_command_claude (MSH-1661). Without
    # this branch a claude-code daemon fell to the generic `else` below with NO
    # env scrub and NO token injection, so a long-lived headless daemon could run
    # on inherited/ambient creds (wrong account, durably). Scrub inherited
    # ANTHROPIC_*/OAuth, then inject the account's OAuth token (token-file mode)
    # or rely on the CLAUDE_CONFIG_DIR-scoped .credentials.json (non-token mode).
    _scrub = claude_scrub.strip()
    _run = " ".join(shlex.quote(a) for a in argv)
    _redir = f'< {shlex.quote(stdin_fifo)} > {shlex.quote(stdout_path)} 2> {shlex.quote(stderr_path)}'
    _header = ['#!/bin/bash',
               '# Cursus per-cred headless launcher — claude-code class (MSH-1661).',
               '# Re-run by hats; do not invoke directly.',
               'set -e',
               f'export {env_var}={shlex.quote(acct_dir)}']
    if uses_token_file == '1':
        _tokfile = acct_dir.rstrip('/') + '/' + primary_auth_file
        script = _header + [
            'set +x',
            f'_tok=$(cat {shlex.quote(_tokfile)} 2>/dev/null)',
            '[ -n "$_tok" ] || { echo "cursus-claude: empty/missing token file" >&2; exit 1; }',
            f'unset {" ".join(shlex.split(_scrub)[1::2])}',
            'export CLAUDE_CODE_OAUTH_TOKEN="$_tok"',
            f'exec {_run} {_redir}',
            '']
    else:
        script = _header + [
            f'exec env {_scrub} \\',
            f'  {_run} {_redir}',
            '']
else:
    script = ['#!/bin/bash',
              '# Cursus per-cred headless launcher — generated by `hats <p> headless start`.',
              '# Re-run by hats; do not invoke directly.',
              'set -e',
              f'export {env_var}={shlex.quote(acct_dir)}',
              f'exec {" ".join(shlex.quote(a) for a in argv)} < {shlex.quote(stdin_fifo)} > {shlex.quote(stdout_path)} 2> {shlex.quote(stderr_path)}',
              '']

with open(launcher, 'w') as f:
    f.write('\n'.join(script))
os.chmod(launcher, 0o700)
PY
  # setsid+nohup detaches daemon from this shell so it survives hats exit.
  _cursus_detach "$launcher" </dev/null >/dev/null 2>&1 &
  local pid=$!
  disown "$pid" 2>/dev/null || true
  # Brief wait + verify it's still alive (catches immediate-exit cmd failures).
  sleep 1
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "  FAIL daemon exited immediately — check $daemon_dir/stderr" >&2
    rm -f "$stdin_fifo"
    return 1
  fi
  # Write markers
  echo "$pid" > "$(_cursus_daemon_pid_file "$name")"
  local transport_id
  transport_id="headless-$(printf '%s' "$stdin_fifo" | sha256sum | head -c8)"
  echo "$transport_id" > "$(_cursus_daemon_transport_id_file "$name")"
  echo "$stdin_fifo" > "$(_cursus_daemon_endpoint_file "$name")"
  date -u +"%Y-%m-%dT%H:%M:%SZ" > "$acct_dir/.cursus.daemon.started_at"
  echo "  OK   daemon spawned: pid=$pid transport_id=$transport_id endpoint=$stdin_fifo"
  _audit_log "cursus-headless-start" "account" "$name" "pid" "$pid" "transport_id" "$transport_id"

  # Phase 2.1b: spawn the NATS+MCP adapter alongside the harness daemon.
  # Adapter subscribes to relay.transport.wake.<agent_id>.headless, dispatches
  # wake payloads to stdin_fifo, publishes ACK on relay.transport.wake_ack.<agent_id>.
  # Skips when CURSUS_AGENT_ID isn't provided (fallback: adapter not spawned;
  # synthetic-wake test still works against the FIFO directly via NATS pub).
  local agent_id="${CURSUS_HEADLESS_AGENT_ID:-${CURSUS_AGENT_ID:-}}"
  if [ -z "$agent_id" ]; then
    echo "  WARN no CURSUS_AGENT_ID env — adapter NOT spawned (FIFO-only mode)"
    echo "       Re-run with: CURSUS_AGENT_ID=ag-... $(_hats_cmd_prefix) headless start $name"
    return 0
  fi
  if [ -z "${CURSUS_MCP_URL:-$HATS_RELAY_MESH_MCP_URL}" ]; then
    echo "  WARN set CURSUS_MCP_URL to start the optional adapter"
    return 0
  fi
  local harness
  harness=$(_provider_to_harness "$CURRENT_PROVIDER")
  local class
  class=$(_cursus_cred_class "$name")
  # Locate adapter script: prefer $HATS_REPO/scripts, fall back to dirname
  # of the running hats binary (handles installed-vs-source layouts).
  local adapter_script
  if [ -n "${HATS_REPO:-}" ] && [ -x "${HATS_REPO}/scripts/cursus-headless-adapter.py" ]; then
    adapter_script="${HATS_REPO}/scripts/cursus-headless-adapter.py"
  else
    local here
    here=$(dirname "$(_realpath "${BASH_SOURCE[0]}")")
    if [ -x "$here/scripts/cursus-headless-adapter.py" ]; then
      adapter_script="$here/scripts/cursus-headless-adapter.py"
    else
      adapter_script=""
    fi
  fi
  if [ ! -x "$adapter_script" ]; then
    echo "  WARN adapter script not found at $adapter_script — adapter NOT spawned"
    return 0
  fi
  echo "$agent_id" > "$(_cursus_daemon_agent_id_file "$name")"
  # PEP-723 inline metadata in the script declares nats-py + requests; uv
  # provisions a transient venv on first run. Falls back to bare python3 if
  # uv is missing (degrades gracefully — adapter will FATAL on import error
  # and operator gets a clear stderr diagnostic).
  local _py_runner
  if command -v uv >/dev/null 2>&1; then
    _py_runner=(uv run --quiet --script)
  else
    _py_runner=(python3)
  fi
  CURSUS_MCP_URL="${CURSUS_MCP_URL:-$HATS_RELAY_MESH_MCP_URL}" \
  _cursus_detach "${_py_runner[@]}" "$adapter_script" \
    --agent-id "$agent_id" --kind headless --endpoint "$stdin_fifo" \
    --harness "$harness" --cred-class "$class" \
    --transport-id-out "$(_cursus_daemon_transport_id_file "$name")" \
    </dev/null >"$daemon_dir/adapter.stdout" 2>"$daemon_dir/adapter.stderr" &
  local apid=$!
  disown "$apid" 2>/dev/null || true
  sleep 1
  if ! kill -0 "$apid" 2>/dev/null; then
    echo "  WARN adapter exited immediately — check $daemon_dir/adapter.stderr"
    return 0
  fi
  echo "$apid" > "$(_cursus_daemon_adapter_pid_file "$name")"
  echo "  OK   adapter spawned: pid=$apid agent_id=$agent_id"
  _audit_log "cursus-adapter-start" "account" "$name" "pid" "$apid" "agent_id" "$agent_id"
  return 0
}

_cursus_kill_daemon() {
  # Graceful daemon shutdown. Stops adapter (gives it time to mesh_unregister_transport),
  # then harness daemon. SIGTERM → wait → SIGKILL escalation per process.
  # Cleans up pid + transport_id + endpoint + adapter_pid + agent_id markers.
  local name="$1"
  # Stop adapter FIRST so it gets a chance to call mesh_unregister_transport
  # before the FIFO it's writing to gets reaped.
  local apidfile
  apidfile=$(_cursus_daemon_adapter_pid_file "$name")
  if [ -f "$apidfile" ]; then
    local apid
    apid=$(cat "$apidfile" 2>/dev/null)
    if [ -n "$apid" ] && kill -0 "$apid" 2>/dev/null; then
      kill -TERM "$apid" 2>/dev/null || true
      sleep 2
      kill -0 "$apid" 2>/dev/null && kill -KILL "$apid" 2>/dev/null
      echo "  OK   adapter stopped: pid=$apid"
      _audit_log "cursus-adapter-stop" "account" "$name" "pid" "$apid"
    fi
  fi
  local pidfile
  pidfile=$(_cursus_daemon_pid_file "$name")
  if [ ! -f "$pidfile" ]; then
    echo "  no daemon recorded for cred '$name'"
    return 0
  fi
  local pid
  pid=$(cat "$pidfile" 2>/dev/null)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
    sleep 2
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
      echo "  OK   daemon SIGKILL'd: pid=$pid"
    else
      echo "  OK   daemon stopped: pid=$pid"
    fi
  else
    echo "  daemon pid=$pid was already dead"
  fi
  local acct_dir
  acct_dir=$(_account_dir "$name")
  rm -f "$pidfile" \
        "$(_cursus_daemon_transport_id_file "$name")" \
        "$(_cursus_daemon_endpoint_file "$name")" \
        "$(_cursus_daemon_adapter_pid_file "$name")" \
        "$(_cursus_daemon_agent_id_file "$name")" \
        "$acct_dir/.cursus.daemon.started_at"
  rm -rf "$(_cursus_daemon_dir "$name")"
  _audit_log "cursus-headless-stop" "account" "$name" "pid" "${pid:-unknown}"
  return 0
}

_registrar_resolve_uri() {
  # Resolve a registrar URI to (broker_path, project_uuid) for shape-(1)
  # `hats infisical fetch` calls. Requires the local registrar catalog and PyYAML.
  #
  # URI shapes accepted:
  #   registrar://Credential:<namespace>/<name>
  #   Credential:<namespace>/<name>        (registrar:// prefix optional)
  #
  # Stdout (on success, tab-separated single line):
  #   <broker_path>\t<project_uuid>\t<credential_uri>
  # Stderr on failure; stdout empty.
  local _uri="${1:?_registrar_resolve_uri: URI required}"
  local _registrar_dir="${HATS_REGISTRAR_DIR:-}"
  [ -d "$_registrar_dir" ] || { echo "registrar: set HATS_REGISTRAR_DIR to the registrar catalog directory." >&2; return 1; }
  command -v python3 >/dev/null 2>&1 || { echo "registrar: python3 required for yaml parse" >&2; return 1; }

  # Staleness check: warn if registrar working-tree is behind origin/main —
  # A stale checkout may lack recently added credentials. Resolve against
  # the local catalog regardless, and skip the warning when Git data is absent.
  local _registrar_repo_root _staleness=""
  _registrar_repo_root=$(git -C "$_registrar_dir" rev-parse --show-toplevel 2>/dev/null || true)
  if [ -n "$_registrar_repo_root" ]; then
    _staleness=$(git -C "$_registrar_repo_root" rev-list HEAD..origin/main --count 2>/dev/null || true)
    if [ -n "$_staleness" ] && [ "$_staleness" -gt 0 ] 2>/dev/null; then
      echo "registrar: WARN local checkout $_registrar_repo_root is $_staleness commits behind origin/main; freshly-merged Credentials may not resolve until 'git -C $_registrar_repo_root pull'" >&2
    fi
  fi

  # Strip optional registrar:// scheme prefix; parse Kind:ns/name.
  local _stripped="${_uri#registrar://}"
  python3 - "$_registrar_dir" "$_stripped" "$_uri" "${_staleness:-0}" <<'PYEOF'
import os, sys, re
try:
    import yaml
except Exception as e:
    print(f"registrar: PyYAML required for yaml parse ({e})", file=sys.stderr)
    sys.exit(1)
registrar_dir, stripped, full_uri, staleness = sys.argv[1:5]
try:
    staleness = int(staleness)
except Exception:
    staleness = 0
staleness_hint = f" (registrar checkout is {staleness} commits behind origin/main; PR may not be pulled yet)" if staleness > 0 else ""
# URI shape: [registrar://]Kind:ns/name[@env]
# An explicit @<env> suffix disambiguates credentials shared across environments.
# Default env = "prod" when not specified.
m = re.match(r"^(?P<kind>[A-Za-z]+):(?P<ns>[A-Za-z0-9_-]+)/(?P<name>[A-Za-z0-9_.-]+)(?:@(?P<env>[A-Za-z0-9_-]+))?$", stripped)
if not m:
    print(f"registrar: malformed URI '{full_uri}' (expected [registrar://]Kind:namespace/name[@env])", file=sys.stderr)
    sys.exit(1)
kind, ns, name = m["kind"], m["ns"], m["name"]
env = m["env"] or "prod"
if kind != "Credential":
    print(f"registrar: only Credential URIs supported; got kind={kind}", file=sys.stderr)
    sys.exit(1)
# File-path lookup order:
#   1. resources/Credential-<ns>-<name>-<env>.yaml  (full match incl env)
#   2. resources/Credential-<ns>-<name>-prod.yaml   (default env)
#   3. resources/Credential-<ns>-<name>.yaml        (env-less variant)
#   4. resources/Credential-<name>.yaml             (back-compat pre-#177 entries)
candidates = [
    os.path.join(registrar_dir, f"Credential-{ns}-{name}-{env}.yaml"),
    os.path.join(registrar_dir, f"Credential-{ns}-{name}-prod.yaml"),
    os.path.join(registrar_dir, f"Credential-{ns}-{name}.yaml"),
    os.path.join(registrar_dir, f"Credential-{name}.yaml"),
]
cred_path = next((p for p in candidates if os.path.isfile(p)), None)
if cred_path is None:
    tried = "\n  ".join(candidates)
    print(f"registrar: Credential {ns}/{name}@{env} not found{staleness_hint}\n  Tried:\n  {tried}", file=sys.stderr)
    sys.exit(1)
with open(cred_path) as f:
    cred = yaml.safe_load(f) or {}
spec = cred.get("spec") or {}
broker_path = spec.get("broker_path")
if not broker_path:
    # broker_path: null is expected for the 159 PR #177 bulk-import entries
    # until praetor-registrar Task #19 (discover_infisical broker_path backfill)
    # lands. Surface explicitly so operator knows fetch will be unavailable,
    # vs the resolver claiming "row not found" (which would be misleading).
    print(f"registrar: Credential {ns}/{name}@{env} has broker_path: null — fetch unavailable until praetor-registrar Task #19 backfills broker_path (resolved file: {cred_path})", file=sys.stderr)
    sys.exit(1)
project_slug = (cred.get("metadata") or {}).get("annotations", {}).get("infisical.com/project-id")
if not project_slug:
    print(f"registrar: Credential {ns}/{name} has no metadata.annotations['infisical.com/project-id']", file=sys.stderr)
    sys.exit(1)
ws_path = os.path.join(registrar_dir, "CloudResource-praetor-infisical-workspaces.yaml")
if not os.path.isfile(ws_path):
    print(f"registrar: workspaces resource not found at {ws_path}", file=sys.stderr)
    sys.exit(1)
with open(ws_path) as f:
    ws_doc = yaml.safe_load(f) or {}
project_uuid = None
for ws in ((ws_doc.get("spec") or {}).get("workspaces") or []):
    if ws.get("slug") == project_slug:
        project_uuid = ws.get("id")
        break
if not project_uuid:
    print(f"registrar: workspace slug '{project_slug}' not found in {ws_path}", file=sys.stderr)
    sys.exit(1)
# Tab-separated single-line output: broker_path, project_uuid, canonical URI.
# Canonical URI includes @<env> suffix when env != "prod" (matches inbound
# URI shape; "prod" stays unsuffixed per default-env convention).
env_suffix = f"@{env}" if env != "prod" else ""
canonical_uri = f"registrar://{kind}:{ns}/{name}{env_suffix}"
print(f"{broker_path}\t{project_uuid}\t{canonical_uri}")
PYEOF
}

_infisical_emit_consumer_declaration() {
  # Best-effort event emission. Append a JSONL line to the registrar state directory;
  # registrar drift-probe batches into used_by: yaml updates on its tick.
  # Failures non-fatal — fetch succeeded regardless.
  local _credential_uri="${1:?_infisical_emit_consumer_declaration: credential URI required}"
  local _caller="${HATS_AGENT_NAME:-${HATS_CALLER:-hats-lead}}"
  local _state_dir="${HATS_REGISTRAR_STATE_DIR:-$HOME/.local/state/praetor-registrar}"
  local _log="$_state_dir/consumer-declarations.jsonl"
  mkdir -p "$_state_dir" 2>/dev/null || return 0
  local _now
  _now=$(python3 -c 'import datetime; print(datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"))' 2>/dev/null) \
    || _now=$(date -u +"%Y-%m-%dT%H:%M:%S+00:00" 2>/dev/null) \
    || return 0
  # Single-line JSON via python3 for proper escaping.
  python3 - "$_credential_uri" "$_caller" "$_now" "$_log" <<'PYEOF' 2>/dev/null || true
import json, sys
uri, caller, now, log_path = sys.argv[1:5]
event = {
    "event": "consumer_declaration",
    "credential_uri": uri,
    "agent_name": caller,
    "fetched_at": now,
    "invocation_source": "hats",
}
with open(log_path, "a") as f:
    f.write(json.dumps(event, sort_keys=True) + "\n")
PYEOF
  return 0
}

cmd_infisical() {
  local sub="${1:-}"
  shift || true
  case "$sub" in
    fetch)            cmd_infisical_fetch "$@" ;;
    doctor)
      # Pending praetor-registrar v2 catalog landing. Until then, the
      # kimi-flow Infisical health is verified via `hats kimi doctor` +
      # `hats kimi-cli doctor` (Infisical: section).
      echo "hats infisical doctor requires a registrar catalog interface." >&2
      echo "Until then, run 'hats kimi doctor' or 'hats kimi-cli doctor' to verify the kimi-flow Infisical substrate." >&2
      return 2
      ;;
    list)
      echo "hats infisical list: pending praetor-registrar v2 catalog interface." >&2
      return 2
      ;;
    help|-h|--help|"")
      cat <<EOF
Usage: hats infisical <subcommand> [...]

Mesh-wide canonical Infisical helper for the multi-harness fleet.
Secrets never persist to disk; subshell-isolated env-file sourcing
keeps universal-auth creds out of the caller's shell.

Subcommands:
  fetch <secret-path>   Fetch a secret from Infisical and print its value
                        to stdout. See 'hats infisical fetch --help' for options.
  doctor                Substrate-check Infisical access. Pending registrar
                        catalog landing.
  list                  List available secrets from registrar catalog.
                        Pending registrar catalog landing.

Environment overrides:
  HATS_INFISICAL_ENV_FILE     Default env-file with INFISICAL_UNIVERSAL_AUTH_*
                              (default: \$HATS_KIMI_ENV_FILE → ~/.infisical.env)
  HATS_INFISICAL_PROJECT_ID   Default Infisical project UUID
                              (default: \$HATS_KIMI_INFISICAL_PROJECT_ID)
EOF
      ;;
    *) die "Unknown infisical subcommand: $sub. Run 'hats infisical help' for usage." ;;
  esac
}

cmd_infisical_fetch() {
  # JSON mode read from HATS_JSON env var per hats top-level convention
  # (the top-level arg parser eats `--json` and converts to HATS_JSON=1
  # BEFORE reaching subcommand arg handling — embedding a sub-level
  # --json flag here would never fire AND would leave operators believing
  # they'd opted into metadata-only mode while bare-mode actually ran +
  # printed the full secret. C-8 axis: argv-flag-mismatch class.
  local _env_file="" _project_id="" _secret_path=""
  local _json_mode=0
  [ "${HATS_JSON:-0}" = "1" ] && _json_mode=1
  while [ $# -gt 0 ]; do
    case "$1" in
      --env-file)               _env_file="${2:-}"; shift 2 ;;
      --env-file=*)             _env_file="${1#--env-file=}"; shift ;;
      --project|--project-id)   _project_id="${2:-}"; shift 2 ;;
      --project=*)              _project_id="${1#--project=}"; shift ;;
      --project-id=*)           _project_id="${1#--project-id=}"; shift ;;
      -h|--help)
        cat <<EOF
Usage: hats [--json] infisical fetch [--env-file <path>] [--project <id>] <secret-path>

Fetch a secret from Infisical and print its value to stdout. The value
NEVER persists to disk and NEVER logs (subshell-isolated env-file source
so universal-auth creds don't leak to caller's shell).

  <secret-path>          Full secret address, e.g. /apps/hats/KIMI_API_KEY.
                         Split on last '/' into Infisical path + secret name.
  --env-file <path>      Override env-file with INFISICAL_UNIVERSAL_AUTH_CLIENT_ID
                         + _SECRET. Default: \$HATS_INFISICAL_ENV_FILE →
                         \$HATS_KIMI_ENV_FILE → ~/.infisical.env.
  --project <id>         Override Infisical project UUID. Default:
                         \$HATS_INFISICAL_PROJECT_ID → \$HATS_KIMI_INFISICAL_PROJECT_ID.

JSON mode: use the hats top-level --json flag BEFORE the subcommand
(e.g. \`hats --json infisical fetch <path>\`). JSON output is
metadata-only — {ok, secret_path, prefix, length}; the secret value
is NOT included in JSON output (use bare invocation + capture stdout
for the value).

Exit 0 on success (stdout = raw secret value, or metadata JSON when
HATS_JSON=1); non-zero on any failure with a diagnostic on stderr
(stdout stays empty rather than leaking partial output).
EOF
        return 0
        ;;
      --*) die "Unknown infisical fetch flag '$1'. Try 'hats infisical fetch --help'." ;;
      *)
        if [ -z "$_secret_path" ]; then
          _secret_path="$1"
        else
          die "fetch takes at most one secret-path"
        fi
        shift
        ;;
    esac
  done
  [ -n "$_secret_path" ] || die "Usage: hats infisical fetch <secret-path> (try 'hats infisical fetch --help')"

  # Resolve a registrar URI to a broker path and emit a consumer declaration
  # event after a successful fetch.
  local _credential_uri=""
  case "$_secret_path" in
    registrar://*|Credential:*)
      local _resolved _r_rc=0
      _resolved=$(_registrar_resolve_uri "$_secret_path") || _r_rc=$?
      if [ "$_r_rc" -ne 0 ] || [ -z "$_resolved" ]; then
        echo "hats infisical fetch: URI resolution failed (see stderr); cannot fall back to bare broker_path without manual lookup" >&2
        return 1
      fi
      # tab-separated: broker_path, project_uuid, canonical_uri
      _secret_path=$(printf '%s' "$_resolved" | cut -f1)
      local _resolved_project
      _resolved_project=$(printf '%s' "$_resolved" | cut -f2)
      _credential_uri=$(printf '%s' "$_resolved" | cut -f3)
      # Caller-provided --project still wins; registrar-resolved is the default.
      [ -n "$_project_id" ] || _project_id="$_resolved_project"
      ;;
  esac

  if [ "$_json_mode" -eq 1 ]; then
    local _val _rc=0
    _val=$(_infisical_fetch "$_secret_path" "$_env_file" "$_project_id") || _rc=$?
    if [ "$_rc" -ne 0 ] || [ -z "$_val" ]; then
      python3 - "$_secret_path" <<'PYEOF'
import json, sys
print(json.dumps({"ok": False, "secret_path": sys.argv[1], "error": "fetch failed; see stderr"}, sort_keys=True))
PYEOF
      return 1
    fi
    python3 - "$_secret_path" "$(printf '%s' "$_val" | cut -c1-6)" "${#_val}" <<'PYEOF'
import json, sys
secret_path, prefix, length = sys.argv[1:]
print(json.dumps({"ok": True, "secret_path": secret_path, "prefix": prefix, "length": int(length)}, sort_keys=True))
PYEOF
    unset _val
    # Event-emit AFTER successful fetch + JSON output. Only fires when the
    # invocation came through a URI (we have a credential_uri to declare);
    # bare broker_path fetches lack the URI and skip the emit.
    [ -n "$_credential_uri" ] && _infisical_emit_consumer_declaration "$_credential_uri"
  else
    _infisical_fetch "$_secret_path" "$_env_file" "$_project_id"
    local _bare_rc=$?
    [ "$_bare_rc" -eq 0 ] && [ -n "$_credential_uri" ] && _infisical_emit_consumer_declaration "$_credential_uri"
    return "$_bare_rc"
  fi
}

cmd_codex_pin_schema() {
  # `hats codex pin-schema` — regenerate the canonical codex app-server v2 JSON
  # schema bundle and write it to $HATS_REPO/share/codex/cursus-codex-app-server-schema.json.
  # The pinned bundle is the diff-target for `cursus.codex.schema_drift` doctor
  # check (cmd_doctor codex branch). MSH-647 F-3b.
  #
  # Behavior: regenerate-only. Does NOT auto `git add` — operator stages
  # manually in their preferred worktree context (avoids accidental staging
  # sweeps in mixed-engineer trees; per feedback_shared_worktree_staging_hygiene).
  # Success output includes the copy-paste-ready `git add` suggestion.
  command -v codex >/dev/null 2>&1 \
    || { echo "hats codex pin-schema: codex not on PATH — install codex-cli first" >&2; return 1; }
  local _hats_repo
  if [ -n "${HATS_REPO:-}" ] && [ -d "${HATS_REPO}" ]; then
    _hats_repo="$HATS_REPO"
  else
    _hats_repo=$(dirname "$(_realpath "${BASH_SOURCE[0]}")")
  fi
  local _share_dir="$_hats_repo/share/codex"
  local _pinned_path="$_share_dir/cursus-codex-app-server-schema.json"
  mkdir -p "$_share_dir" || { echo "hats codex pin-schema: could not mkdir $_share_dir" >&2; return 1; }
  local _tmp_dir
  _tmp_dir=$(mktemp -d 2>/dev/null) || _tmp_dir="/tmp/hats-codex-pin-schema-$$"
  mkdir -p "$_tmp_dir"
  if ! codex app-server generate-json-schema --out "$_tmp_dir" >/dev/null 2>&1; then
    rm -rf "$_tmp_dir"
    echo "hats codex pin-schema: codex app-server generate-json-schema failed (run 'codex --version' to verify install)" >&2
    return 1
  fi
  local _runtime_bundle="$_tmp_dir/codex_app_server_protocol.v2.schemas.json"
  if [ ! -f "$_runtime_bundle" ]; then
    rm -rf "$_tmp_dir"
    echo "hats codex pin-schema: generate-json-schema ran but v2 bundle missing — codex version may not emit it (need 0.128+)" >&2
    return 1
  fi
  # Atomic-replace via tmp + mv so a concurrent doctor read never sees a partial file.
  local _staging="$_pinned_path.staging.$$"
  cp "$_runtime_bundle" "$_staging" || { rm -rf "$_tmp_dir" "$_staging"; return 1; }
  mv "$_staging" "$_pinned_path" || { rm -rf "$_tmp_dir" "$_staging"; return 1; }
  rm -rf "$_tmp_dir"
  local _bytes _sha
  _bytes=$(wc -c < "$_pinned_path" | tr -d ' ')
  _sha=$(sha256sum "$_pinned_path" 2>/dev/null | awk '{print $1}')
  local _runtime_ver
  _runtime_ver=$(codex --version 2>/dev/null | awk '{print $NF}' | tr -d '\n')
  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "$_pinned_path" "$_bytes" "$_sha" "${_runtime_ver:-unknown}" <<'PYEOF'
import json, sys
path, bytes_, sha, ver = sys.argv[1:]
print(json.dumps({
    "path": path,
    "bytes": int(bytes_),
    "sha256": sha,
    "codex_version": ver,
    "pinned": True,
    "next_step": f"git add {path}",
}, sort_keys=True))
PYEOF
  else
    echo "Pinned codex app-server v2 schema:"
    echo "  path:          $_pinned_path"
    echo "  bytes:         $_bytes"
    echo "  sha256:        $_sha"
    echo "  codex version: ${_runtime_ver:-unknown}"
    echo ""
    echo "Next step (operator-staged; not auto-git-added):"
    echo "  git add $_pinned_path"
    echo ""
    echo "Then update alt-transport.yml + docs/cursus-design.md if the codex"
    echo "version changed, and commit under the relevant MSH ticket."
  fi
  _audit_log "codex-pin-schema" "path" "$_pinned_path" "bytes" "$_bytes" "sha256" "$_sha" "codex_version" "${_runtime_ver:-unknown}"
  return 0
}

cmd_alt_transport() {
  # `hats alt-transport <subcommand>` — manage the fleet-wide Cursus manifest
  # at ~/.hats/alt-transport.yml. Top-level (not provider-scoped) because the
  # manifest is fleet-wide (single file, 4 harnesses); provider-scoping would
  # create confusion about which provider "owns" the regenerate.
  local sub="${1:-}"
  shift || true
  case "$sub" in
    regenerate)
      local force=0
      while [ $# -gt 0 ]; do
        case "$1" in
          --force|-f) force=1 ;;
          -h|--help)
            cat <<EOF
Usage: hats alt-transport regenerate [--force]

Force-regenerate ~/.hats/alt-transport.yml from the canonical heredoc-embedded
YAML, bypassing the file-existence-gate in _cursus_ensure_manifest. Prints
diff before regen + prompts for confirmation unless --force.

Operator-explicit pattern (mirror of \`hats codex pin-schema\`): avoids
accidental overwrite of operator-edited manifest customizations. Use this
when \`hats <p> doctor\` surfaces cursus.manifest.skew WARNs you want to
clear.
EOF
            return 0
            ;;
          *) die "Unknown 'hats alt-transport regenerate' flag '$1'. Try --help." ;;
        esac
        shift
      done
      local live_path tmp_canonical
      live_path=$(_cursus_manifest_path)
      tmp_canonical=$(mktemp 2>/dev/null) || { echo "hats alt-transport regenerate: mktemp failed" >&2; return 1; }
      if ! _cursus_manifest_canonical_yaml > "$tmp_canonical" 2>/dev/null; then
        rm -f "$tmp_canonical"
        echo "hats alt-transport regenerate: failed to generate canonical YAML" >&2
        return 1
      fi
      if [ -f "$live_path" ]; then
        # In JSON mode, skip diff print + confirm prompt — emit only the
        # machine-parsable JSON line at the end. HATS_JSON=1 callers want pure
        # JSON on stdout; mixed diff-then-JSON would break json.load consumers.
        if [ "${HATS_JSON:-0}" != "1" ]; then
          echo "Diff (live → canonical):"
          diff "$live_path" "$tmp_canonical" || true
          if [ "$force" -ne 1 ]; then
            echo ""
            printf 'Proceed with regeneration? [y/N] '
            local ans
            read -r ans
            case "$ans" in
              y|Y|yes|YES) ;;
              *) echo "Aborted."; rm -f "$tmp_canonical"; return 1 ;;
            esac
          fi
        fi
      else
        if [ "${HATS_JSON:-0}" != "1" ]; then
          echo "No live manifest at $live_path; will create from canonical."
        fi
      fi
      mkdir -p "$(dirname "$live_path")"
      # Atomic-replace via tmp + mv so a concurrent doctor read never sees a partial file.
      mv "$tmp_canonical" "$live_path"
      local _bytes
      _bytes=$(wc -c < "$live_path" | tr -d ' ')
      if [ "${HATS_JSON:-0}" = "1" ]; then
        python3 - "$live_path" "$_bytes" <<'PYEOF'
import json, sys
path, bytes_ = sys.argv[1:]
print(json.dumps({
    "path": path,
    "bytes": int(bytes_),
    "regenerated": True,
}, sort_keys=True))
PYEOF
      else
        echo "Regenerated $live_path from canonical ($_bytes bytes)."
      fi
      _audit_log "alt-transport-regenerate" "path" "$live_path" "bytes" "$_bytes"
      return 0
      ;;
    -h|--help|"")
      cat <<EOF
Usage: hats alt-transport <subcommand>

Subcommands:
  regenerate [--force]  Force-regenerate ~/.hats/alt-transport.yml from
                        canonical heredoc-embedded YAML (operator-explicit;
                        diff-before-rewrite with confirm prompt unless --force).

The Cursus manifest at ~/.hats/alt-transport.yml is generated on first hats
invocation via _cursus_ensure_manifest's file-existence-gate. After that,
the live file is preserved across hats upgrades — which means heredoc-canonical
updates DO NOT propagate to existing operator state. \`hats <p> doctor\`
surfaces this divergence as \`cursus.manifest.skew\` WARN. Use \`regenerate\`
to clear the WARN once operator has reviewed the canonical state.
EOF
      return 0
      ;;
    *)
      die "Unknown 'hats alt-transport' subcommand: $sub. Try 'hats alt-transport --help'."
      ;;
  esac
}

_cursus_synthetic_wake_test() {
  # Phase 2.1c: synthetic broker-wake roundtrip via NATS pub/sub.
  # Publishes a Shape A wake.v1 to relay.transport.wake.<agent_id>.headless,
  # listens for matching ACK on relay.transport.wake_ack.<agent_id> with
  # ack_timeout_seconds=5. Asserts status=delivered.
  # Independent of broker MCP-side readiness — pure NATS round-trip.
  local name="$1"
  if ! _cursus_adapter_alive "$name"; then
    echo "  FAIL adapter not running for cred '$name' — start it first" >&2
    return 1
  fi
  local agent_id_file
  agent_id_file=$(_cursus_daemon_agent_id_file "$name")
  [ -f "$agent_id_file" ] || { echo "  FAIL no agent_id recorded for cred '$name'" >&2; return 1; }
  local agent_id
  agent_id=$(cat "$agent_id_file")
  local transport_id
  transport_id=$(cat "$(_cursus_daemon_transport_id_file "$name")" 2>/dev/null)
  local endpoint
  endpoint=$(cat "$(_cursus_daemon_endpoint_file "$name")" 2>/dev/null)
  command -v python3 >/dev/null 2>&1 || { echo "  FAIL python3 missing" >&2; return 1; }
  python3 - "$agent_id" "$transport_id" "$endpoint" <<'PY'
import asyncio, json, sys, uuid, time
try:
    import nats
except ImportError:
    print("  FAIL nats-py not installed (uv add nats-py OR pip install nats-py)", file=sys.stderr)
    sys.exit(2)

agent_id, transport_id, endpoint = sys.argv[1:4]
WAKE_SUBJ = f"relay.transport.wake.{agent_id}.headless"
ACK_SUBJ  = f"relay.transport.wake_ack.{agent_id}"

async def run():
    nc = await nats.connect("nats://127.0.0.1:4222")
    ack_received = asyncio.Event()
    ack_data = {}
    wake_id = "wake-" + uuid.uuid4().hex[:16]
    async def on_ack(msg):
        try:
            d = json.loads(msg.data.decode())
        except Exception:
            return
        if d.get("wake_id") == wake_id:
            ack_data.update(d)
            ack_received.set()
    sub = await nc.subscribe(ACK_SUBJ, cb=on_ack)
    payload = {
        "payload_schema": "cursus.transport.wake.v1",
        "wake_id": wake_id,
        "task_id": "task-" + uuid.uuid4().hex[:16],
        "agent_id": agent_id,
        "agent_name": "synthetic-test",
        "transport_id": transport_id,
        "transport_kind": "headless",
        "endpoint": endpoint,
        "tier": "L0",
        "priority": "normal",
        "message_id": "msg-" + uuid.uuid4().hex[:16],
        "body_preview": "synthetic wake — hats Cursus test probe",
        "created_at": "",
        "broker_id": "synthetic-test",
    }
    await nc.publish(WAKE_SUBJ, json.dumps(payload).encode())
    await nc.flush(timeout=2)
    try:
        await asyncio.wait_for(ack_received.wait(), timeout=5.0)
    except asyncio.TimeoutError:
        print(f"  FAIL no ACK within 5s on {ACK_SUBJ} for wake_id={wake_id}", file=sys.stderr)
        await nc.close()
        sys.exit(3)
    await sub.unsubscribe()
    await nc.close()
    status = ack_data.get("status", "?")
    latency = ack_data.get("latency_ms", "?")
    if status == "delivered":
        print(f"  OK   synthetic wake roundtrip: ack status=delivered latency_ms={latency} wake_id={wake_id}")
        sys.exit(0)
    else:
        print(f"  FAIL synthetic wake ack status={status} error={ack_data.get('error_message','')}", file=sys.stderr)
        sys.exit(4)

asyncio.run(run())
PY
}

cmd_headless() {
  # `hats <provider> headless <subcmd>` — Cursus per-harness headless-
  # listener daemon lifecycle. See docs/cursus-design.md.
  local sub="${1:-}"
  shift || true
  case "$sub" in
    status)
      _cursus_ensure_manifest 2>/dev/null || true
      local target="${1:-}"
      local manifest
      manifest=$(_cursus_manifest_path)
      echo "Cursus headless status — manifest: $manifest"
      echo ""
      printf '%-20s %-10s %-7s %-10s %-7s %-10s\n' "credential" "cred-class" "daemon" "pid" "adapter" "apid"
      printf '%-20s %-10s %-7s %-10s %-7s %-10s\n' "----------" "----------" "------" "---" "-------" "----"
      local names
      if [ -n "$target" ]; then
        names="$target"
      else
        names=$(_accounts)
      fi
      for name in $names; do
        local class status pid astatus apid
        class=$(_cursus_cred_class "$name")
        if _cursus_daemon_alive "$name"; then
          status="ALIVE"
          pid=$(cat "$(_cursus_daemon_pid_file "$name")" 2>/dev/null)
        else
          status="-"
          pid="-"
        fi
        if _cursus_adapter_alive "$name"; then
          astatus="ALIVE"
          apid=$(cat "$(_cursus_daemon_adapter_pid_file "$name")" 2>/dev/null)
        else
          astatus="-"
          apid="-"
        fi
        printf '%-20s %-10s %-7s %-10s %-7s %-10s\n' "$name" "$class" "$status" "$pid" "$astatus" "$apid"
      done
      echo ""
      echo "Note: subcommands start/stop/test/logs/restart are live (phase 2.1)."
      echo "      End-to-end probe with real broker requires RELAY_TASKS_ENABLED + Phase-2 broker merge."
      return 0
      ;;
    start)
      _cursus_ensure_manifest 2>/dev/null || true
      local target="${1:-}"
      [ -n "$target" ] || { echo "Usage: $(_hats_cmd_prefix) headless start <credential>" >&2; return 2; }
      _account_exists "$target" || { echo "  FAIL account '$target' not found" >&2; return 1; }
      echo "Spawning Cursus headless daemon for $CURRENT_PROVIDER/$target..."
      _cursus_spawn_daemon "$target"
      ;;
    stop)
      local target="${1:-}"
      [ -n "$target" ] || { echo "Usage: $(_hats_cmd_prefix) headless stop <credential>" >&2; return 2; }
      _account_exists "$target" || { echo "  FAIL account '$target' not found" >&2; return 1; }
      echo "Stopping Cursus headless daemon for $CURRENT_PROVIDER/$target..."
      _cursus_kill_daemon "$target"
      ;;
    test)
      local target="${1:-}"
      [ -n "$target" ] || { echo "Usage: $(_hats_cmd_prefix) headless test <credential>" >&2; return 2; }
      _account_exists "$target" || { echo "  FAIL account '$target' not found" >&2; return 1; }
      echo "Cursus synthetic wake roundtrip on $CURRENT_PROVIDER/$target..."
      _cursus_synthetic_wake_test "$target"
      ;;
    logs)
      local target="${1:-}"
      [ -n "$target" ] || { echo "Usage: $(_hats_cmd_prefix) headless logs <credential>" >&2; return 2; }
      _account_exists "$target" || { echo "  FAIL account '$target' not found" >&2; return 1; }
      local daemon_dir
      daemon_dir=$(_cursus_daemon_dir "$target")
      [ -d "$daemon_dir" ] || { echo "  no daemon dir for cred '$target' (not running?)"; return 0; }
      echo "=== daemon stdout ($daemon_dir/stdout) ==="
      tail -n 50 "$daemon_dir/stdout" 2>/dev/null || echo "(empty)"
      echo "=== daemon stderr ($daemon_dir/stderr) ==="
      tail -n 50 "$daemon_dir/stderr" 2>/dev/null || echo "(empty)"
      echo "=== adapter stdout ($daemon_dir/adapter.stdout) ==="
      tail -n 50 "$daemon_dir/adapter.stdout" 2>/dev/null || echo "(empty)"
      echo "=== adapter stderr ($daemon_dir/adapter.stderr) ==="
      tail -n 50 "$daemon_dir/adapter.stderr" 2>/dev/null || echo "(empty)"
      return 0
      ;;
    restart)
      local target="${1:-}"
      [ -n "$target" ] || { echo "Usage: $(_hats_cmd_prefix) headless restart <credential>" >&2; return 2; }
      _account_exists "$target" || { echo "  FAIL account '$target' not found" >&2; return 1; }
      echo "Restarting Cursus headless daemon for $CURRENT_PROVIDER/$target..."
      _cursus_kill_daemon "$target"
      _cursus_spawn_daemon "$target"
      ;;
    ''|-h|--help)
      cat <<EOF
Usage: $(_hats_cmd_prefix) headless <subcommand> [<credential>]

Cursus per-harness headless-listener daemon lifecycle. Spawns a parallel
\`claude -p --verbose --input-format stream-json --output-format stream-json\`
(or harness-equivalent) process per credential as the L0 wake target,
running alongside the operator's TUI process. Both share the same
CONFIG_DIR; broker wakes the daemon via stdin JSON-RPC.

Subcommands:
  status [<cred>]   List creds + daemon + adapter state + pids.
  start <cred>      Spawn headless daemon + NATS+MCP adapter for cred.
                    Requires CURSUS_AGENT_ID env to spawn the adapter.
  stop <cred>       Graceful daemon + adapter shutdown.
  test <cred>       Synthetic NATS wake roundtrip (publish wake.v1, listen
                    for wake_ack.v1 within 5s; broker-independent probe).
  logs <cred>       Tail daemon + adapter stderr/stdout.
  restart <cred>    stop + start (auth-refresh / version upgrade).

Environment:
  CURSUS_AGENT_ID        agent_id for the adapter to subscribe on
                         relay.transport.wake.<agent_id>.<kind>
  CURSUS_NATS_URL        defaults to nats://127.0.0.1:4222
  CURSUS_MCP_URL         MCP gateway URL for the optional headless adapter

Manifest: $HATS_DIR/alt-transport.yml (auto-created on first invocation).
EOF
      return 0
      ;;
    *)
      echo "Unknown 'hats $CURRENT_PROVIDER headless' subcommand: $sub" >&2
      echo "Try '$(_hats_cmd_prefix) headless --help'." >&2
      return 2
      ;;
  esac
}

cmd_kimi() {
  # `hats kimi <subcmd>` — Kimi-specific operations that don't fit the
  # generic add/remove flow (Kimi is API-key-backed, not OAuth).
  local sub="${1:-}"
  shift || true
  case "$sub" in
    init)
      # shellcheck disable=SC2119  # dispatch helper; args forwarded via _call_provider_variant
      _ensure_kimi_account_dir
      local _shell_cmd="hats"
      local _acct_name="$HATS_KIMI_ACCOUNT_NAME"
      if [ "$CURRENT_PROVIDER" = "codex" ]; then
        _shell_cmd="hats codex"
        _acct_name="$HATS_KIMI_CODEX_ACCOUNT_NAME"
      fi
      if [ "${HATS_JSON:-0}" = "1" ]; then
        python3 - "$CURRENT_PROVIDER" "$(_account_dir "$_acct_name")" "$_shell_cmd" "$_acct_name" <<'PYEOF'
import json, sys
provider, account_dir, shell_cmd, account_name = sys.argv[1:]
print(json.dumps({
    "provider": provider,
    "account": account_name,
    "account_dir": account_dir,
    "initialized": True,
    "shell_init": f"{shell_cmd} shell-init",
    "doctor": f"{shell_cmd} kimi doctor",
}, sort_keys=True))
PYEOF
        return
      fi
      cat <<EOF
Kimi account '$_acct_name' ready at $(_account_dir "$_acct_name").

Shell function is emitted by '$_shell_cmd shell-init' — re-run:
    eval "\$($_shell_cmd shell-init)"

Verify end-to-end with: $_shell_cmd kimi doctor
EOF
      ;;
    doctor)
      cmd_kimi_doctor
      ;;
    fetch-key)
      # Dev convenience: print the key length + first 6 chars so operator
      # can sanity-check the Infisical path without leaking the full secret.
      local _k
      _k=$(_kimi_fetch_api_key) || return 1
      [ -n "$_k" ] || { echo "kimi: fetched an empty value" >&2; return 1; }
      if [ "${HATS_JSON:-0}" = "1" ]; then
        python3 - "$CURRENT_PROVIDER" "$HATS_KIMI_INFISICAL_SECRET_NAME" "$HATS_KIMI_INFISICAL_PATH" "$(printf '%s' "$_k" | cut -c1-6)" "${#_k}" <<'PYEOF'
import json, sys
provider, secret_name, path, prefix, length = sys.argv[1:6]
print(json.dumps({
    "provider": provider,
    "ok": True,
    "secret_name": secret_name,
    "path": path,
    "prefix": prefix,
    "length": int(length),
}, sort_keys=True))
PYEOF
      else
        echo "kimi api key fetched: prefix=$(printf '%s' "$_k" | cut -c1-6)... length=${#_k}"
      fi
      ;;
    proxy)
      # codex-kimi LiteLLM proxy lifecycle (MSH-647, 2026-05-16). Only
      # applicable in codex provider mode; the claude-kimi path uses
      # native Anthropic-compat and doesn't need a /responses bridge.
      if [ "$CURRENT_PROVIDER" != "codex" ]; then
        echo "hats kimi proxy is codex-only — try 'hats codex kimi proxy <sub>'" >&2
        return 2
      fi
      local proxy_sub="${1:-status}"
      shift || true
      case "$proxy_sub" in
        start)  _kimi_codex_proxy_start ;;
        stop)   _kimi_codex_proxy_stop ;;
        restart) _kimi_codex_proxy_stop; _kimi_codex_proxy_start ;;
        status) _kimi_codex_proxy_status ;;
        ''|-h|--help)
          cat <<EOF
Usage: hats codex kimi proxy <subcommand>

Subcommands:
  start    Fetch KIMI_API_KEY from Infisical, start LiteLLM proxy in
           background. Idempotent — no-op if already running.
  stop     Send SIGTERM to the running proxy (5s graceful, then SIGKILL).
  restart  stop + start.
  status   Show running PID, bind addr, health-check HTTP code, log path.
           Exit 0 if running, 1 if not.

The proxy exposes /v1/responses on ${HATS_KIMI_CODEX_PROXY_HOST}:${HATS_KIMI_CODEX_PROXY_PORT}
and bridges to Kimi's /v1/chat/completions upstream (via LiteLLM
\`use_chat_completions_api: true\`). codex talks /responses to the
proxy; the proxy translates to /chat/completions on api.kimi.com.

PID file: $(_kimi_codex_proxy_pid_file)
Log file: $(_kimi_codex_proxy_log_file)
EOF
          ;;
        *)
          echo "Unknown 'hats codex kimi proxy' subcommand: $proxy_sub. Try 'hats codex kimi proxy --help'." >&2
          return 2
          ;;
      esac
      ;;
    _approve_key)
      # Internal — called by the emitted kimi shell function per-invocation
      # with the just-fetched KIMI_API_KEY. Ensures ALL interactive-mode
      # bypass gates in $acct_dir/.claude.json are in place:
      # hasCompletedOnboarding, oauthAccount, mcpServers, customApiKeyResponses.
      # Consolidates in a single seed-from-donor call. Claude-only; codex
      # has no analogous interactive prompt class.
      set +x
      [ "${1:-}" = --stdin ] || die "kimi _approve_key receives the key on stdin."
      local _k
      IFS= read -r _k || die "kimi _approve_key: missing key on stdin."
      local _account="${2:-$HATS_KIMI_ACCOUNT_NAME}"
      [ -n "$_k" ] || die "kimi _approve_key: missing key on stdin."
      _validate_name "$_account"
      if [ "$CURRENT_PROVIDER" != "claude" ]; then
        return 0
      fi
      local _acct_dir
      _acct_dir=$(_account_dir "$_account")
      [ -d "$_acct_dir" ] || { echo "kimi _approve_key: $_acct_dir missing — run 'hats kimi init'" >&2; return 1; }
      _seed_kimi_claude_config_from_donor "$_acct_dir" "$_k"
      ;;
    ''|-h|--help)
      if [ "${HATS_JSON:-0}" = "1" ]; then
        local _base_url="$HATS_KIMI_BASE_URL"
        [ "$CURRENT_PROVIDER" = "codex" ] && _base_url="$HATS_KIMI_CODEX_BASE_URL"
        python3 - "$CURRENT_PROVIDER" "$_base_url" "$HATS_KIMI_INFISICAL_PATH" "$HATS_KIMI_INFISICAL_SECRET_NAME" <<'PYEOF'
import json, sys
provider, base_url, infisical_path, secret_name = sys.argv[1:]
print(json.dumps({
    "provider": provider,
    "subcommands": ["init", "doctor", "fetch-key"],
    "base_url": base_url,
    "infisical_path": infisical_path,
    "secret_name": secret_name,
}, sort_keys=True))
PYEOF
        return
      fi
      if [ "$CURRENT_PROVIDER" = "codex" ]; then
        cat <<EOF
Usage: hats codex kimi <subcommand>

Subcommands:
  init        Provision ~/.hats/codex/kimi/ with config.toml model_provider
              block + litellm.yaml for the bundled proxy.
  doctor      Verify Infisical fetch, proxy health, endpoint reachability,
              env-isolation, config.toml provider stanza.
  proxy       Manage the bundled LiteLLM proxy (start/stop/restart/status).
              The proxy bridges codex /responses → Kimi /chat/completions.
  fetch-key   Fetch + print a key-prefix summary (no secret leaked).

The \`codex_kimi\` shell function (emitted by \`hats codex shell-init\`)
inlines CODEX_HOME + OPENAI_API_KEY on the \`codex\` invocation — env
vars never leak to the parent shell or subsequent sessions. codex talks
/responses to the proxy at $HATS_KIMI_CODEX_PROXY_HOST:$HATS_KIMI_CODEX_PROXY_PORT;
the proxy translates to /chat/completions on Kimi's upstream.

Infisical path: $HATS_KIMI_INFISICAL_PATH/$HATS_KIMI_INFISICAL_SECRET_NAME
Upstream URL:   $HATS_KIMI_CODEX_BASE_URL (Kimi's OpenAI-compat)
Proxy URL:      http://$HATS_KIMI_CODEX_PROXY_HOST:$HATS_KIMI_CODEX_PROXY_PORT/v1 (what config.toml points at)
Model default:  ${HATS_KIMI_CODEX_MODEL:-(unset — codex routes to the endpoint-provided default)}
Overrides:      HATS_KIMI_CODEX_BASE_URL, HATS_KIMI_CODEX_MODEL,
                HATS_KIMI_CODEX_PROXY_PORT, HATS_KIMI_CODEX_PROXY_HOST

First-run setup:
  1. hats codex kimi init           # writes config.toml + litellm.yaml
  2. hats codex kimi proxy start    # starts the LiteLLM proxy (background)
  3. hats codex kimi doctor         # verifies the full path is healthy
  4. codex_kimi "..."               # use it (shell function from shell-init)
EOF
      else
        cat <<EOF
Usage: hats kimi <subcommand>

Subcommands:
  init        Provision ~/.hats/claude/$HATS_KIMI_ACCOUNT_NAME/ directory for Kimi-backed sessions.
  doctor      Verify Infisical fetch, endpoint reachability, env-isolation.
  fetch-key   Fetch + print a key-prefix summary (no secret leaked).

The 'kimi' shell function (emitted by 'hats kimi shell-init') inlines
ANTHROPIC_BASE_URL + ANTHROPIC_API_KEY + CLAUDE_CONFIG_DIR on the
\`claude --dangerously-skip-permissions\` invocation — env vars never
leak to the parent shell or subsequent sessions.

Infisical path: $HATS_KIMI_INFISICAL_PATH/$HATS_KIMI_INFISICAL_SECRET_NAME
Base URL:       $HATS_KIMI_BASE_URL
EOF
      fi
      ;;
    *)
      die "Unknown 'hats kimi' subcommand: $sub. Try 'hats kimi --help'."
      ;;
  esac
}

_sessions_usage() {
  cat <<'EOF'
Usage: hats kimi-cli sessions [--json]

Count LIVE kimi-cli (kimi-code) sessions per account by walking /proc and
attributing each running session to an account via its KIMI_CODE_HOME env
var. This is an AUTHORITATIVE concurrency signal for quota/credential
gating: it counts actual running sessions, not mesh registrations (which
can include exited agents) and is immune to the kimi-code binary's
process name (the `kimi` binary execs with comm 'kimi-code', which a
naive `pgrep kimi` proc-walk misses → undercount).

Flags:
  --json    Emit machine-readable JSON for gating consumers (e.g. QM):
            {"provider":"kimi-cli","env_var":"KIMI_CODE_HOME",
             "accounts":{"<name>":<n>,...},"total":<n>,"unattributed":<n>}
  -h,--help Show this help.
EOF
}

cmd_sessions() {
  # Live per-account session counter. kimi-cli-scoped for now: the kimi-code
  # session model is one top-level `kimi-code` process per session, so a
  # (comm in {kimi-code,kimi}) + KIMI_CODE_HOME attribution is exact. claude/
  # codex present node-wrapper + binary double-processes and inherit their
  # config-dir env into shell tooling, so generalizing needs per-harness comm
  # handling (tracked as a B-11 follow-up). Inline-guard keeps the dispatcher
  # fleet-symmetric (mirrors pin-schema) while preserving kimi-cli-only scope.
  [ "$CURRENT_PROVIDER" = "kimi-cli" ] \
    || die "sessions is only supported for hats kimi-cli (live kimi-code session count)"

  local json_mode=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json_mode=1 ;;
      -h|--help) _sessions_usage; return 0 ;;
      *) die "Unknown sessions flag '$1'"$'\n'"$(_sessions_usage)" ;;
    esac
    shift || true
  done
  [ "${HATS_JSON:-0}" = "1" ] && json_mode=1

  # Build name<TAB>dir blob for all kimi-cli accounts.
  local blob="" name
  for name in $(_accounts); do
    blob="${blob}${name}	$(_account_dir "$name")"$'\n'
  done

  python3 - "$CURRENT_PROVIDER" "$RUNTIME_ENV_VAR" "$json_mode" "$PROVIDER_TITLE" "$VERSION" "$blob" <<'PYEOF'
import json, os, sys

provider, env_var, json_mode, title, version, blob = sys.argv[1:7]
json_mode = json_mode == "1"

# Account name <-> dir map (normalize trailing slash; index realpath too).
# Data arrives via argv (not stdin): `python3 - <<HEREDOC` already binds stdin
# to the script body, so a piped payload would be silently swallowed.
name_order = []
dir_to_name = {}
for line in blob.splitlines():
    if not line.strip():
        continue
    parts = line.split("\t")
    if len(parts) != 2:
        continue
    n, d = parts[0], parts[1].rstrip("/")
    if not d:
        continue
    name_order.append(n)
    dir_to_name[d] = n
    try:
        dir_to_name.setdefault(os.path.realpath(d), n)
    except OSError:
        pass

counts = {n: 0 for n in name_order}
unattributed = 0  # kimi-code sessions on a non-hats / default credential

# Each kimi-code session is one top-level process with this comm; the binary
# is invoked as `kimi` but renames itself to `kimi-code`. Match both so a
# future rename of the on-disk binary name still counts.
comm_allow = {"kimi-code", "kimi"}
prefix = (env_var + "=").encode()

# /proc is Linux-only; on hosts without it (e.g. macOS) there is no procfs to
# walk, so report zero rather than crashing. The kimi-cli fleet runs on Linux.
try:
    pids = os.listdir("/proc")
except OSError:
    pids = []

for pid in pids:
    if not pid.isdigit():
        continue
    try:
        with open("/proc/%s/comm" % pid) as fh:
            comm = fh.read().strip()
    except (OSError, IOError):
        continue
    if comm not in comm_allow:
        continue
    try:
        with open("/proc/%s/environ" % pid, "rb") as fh:
            raw = fh.read()
    except (OSError, IOError):
        continue
    val = None
    for chunk in raw.split(b"\0"):
        if chunk.startswith(prefix):
            val = chunk[len(prefix):].decode("utf-8", "replace").rstrip("/")
            break
    n = dir_to_name.get(val) if val else None
    if n is None and val:
        try:
            n = dir_to_name.get(os.path.realpath(val))
        except OSError:
            n = None
    if n is not None:
        counts[n] += 1
    else:
        unattributed += 1

total = sum(counts.values())

if json_mode:
    print(json.dumps({
        "provider": provider,
        "env_var": env_var,
        "accounts": counts,
        "total": total,
        "unattributed": unattributed,
    }, sort_keys=True))
else:
    print("hats v%s — %s Live Sessions" % (version, title))
    print("=======================================")
    print("")
    if not name_order:
        print("  No accounts found.")
    else:
        for n in name_order:
            print("  %-14s %d live session(s)" % (n, counts[n]))
    if unattributed:
        print("  %-14s %d live session(s)" % ("(unattributed)", unattributed))
    print("")
    print("  %d live session(s) total  (attributed via %s)" % (total, env_var))
PYEOF
}

cmd_kimi_cli() {
  # `hats kimi-cli <subcmd>` — first-class native MoonshotAI kimi-cli
  # harness (v1.43.0+). API-key-only auth path; binary on PATH at
  # the user-local binary directory.
  local sub="${1:-}"
  shift || true
  case "$sub" in
    init)
      _ensure_kimi_cli_account_dir "$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME"
      local _shell_cmd="hats kimi-cli"
      if [ "${HATS_JSON:-0}" = "1" ]; then
        python3 - "$CURRENT_PROVIDER" "$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME" "$(_account_dir "$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME")" "$_shell_cmd" <<'PYEOF'
import json, sys
provider, account_name, account_dir, shell_cmd = sys.argv[1:]
print(json.dumps({
    "provider": provider,
    "account": account_name,
    "account_dir": account_dir,
    "initialized": True,
    "shell_init": f"{shell_cmd} shell-init",
    "doctor": f"{shell_cmd} doctor",
}, sort_keys=True))
PYEOF
        return
      fi
      cat <<EOF
Kimi-CLI account '$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME' ready at $(_account_dir "$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME").

Shell function is emitted by '$_shell_cmd shell-init' — run:
    eval "\$($_shell_cmd shell-init)"

Verify end-to-end with: $_shell_cmd doctor
EOF
      ;;
    doctor)
      cmd_kimi_cli_doctor
      ;;
    fetch-key)
      local _k
      _k=$(_kimi_fetch_api_key) || return 1
      [ -n "$_k" ] || { echo "kimi-cli: fetched an empty value" >&2; return 1; }
      if [ "${HATS_JSON:-0}" = "1" ]; then
        python3 - "$CURRENT_PROVIDER" "$HATS_KIMI_INFISICAL_SECRET_NAME" "$HATS_KIMI_INFISICAL_PATH" "$(printf '%s' "$_k" | cut -c1-6)" "${#_k}" <<'PYEOF'
import json, sys
provider, secret_name, path, prefix, length = sys.argv[1:6]
print(json.dumps({
    "provider": provider,
    "ok": True,
    "secret_name": secret_name,
    "path": path,
    "prefix": prefix,
    "length": int(length),
}, sort_keys=True))
PYEOF
      else
        echo "kimi-cli api key fetched: prefix=$(printf '%s' "$_k" | cut -c1-6)... length=${#_k}"
      fi
      ;;
    ''|-h|--help)
      if [ "${HATS_JSON:-0}" = "1" ]; then
        python3 - "$CURRENT_PROVIDER" "https://api.kimi.com/coding/v1" "$HATS_KIMI_INFISICAL_PATH" "$HATS_KIMI_INFISICAL_SECRET_NAME" <<'PYEOF'
import json, sys
provider, base_url, infisical_path, secret_name = sys.argv[1:]
print(json.dumps({
    "provider": provider,
    "subcommands": ["init", "doctor", "fetch-key"],
    "base_url": base_url,
    "infisical_path": infisical_path,
    "secret_name": secret_name,
}, sort_keys=True))
PYEOF
        return
      fi
      cat <<EOF
Usage: hats kimi-cli <subcommand>

Subcommands:
  init        Provision ~/.hats/kimi-cli/kimi/ with config.toml stub
              (providers.kimi-for-coding → api.kimi.com/coding/v1).
              No api_key stored — fetched per-invocation.
  doctor      Verify kimi-cli binary, Infisical fetch, endpoint
              reachability, env-isolation, config.toml integrity.
  fetch-key   Fetch + print a key-prefix summary (no secret leaked).

The \`kimi-cli\` shell function (emitted by \`hats kimi-cli shell-init\`)
inlines KIMI_API_KEY + --config-file on the \`kimi-cli\` invocation —
env vars never leak to the parent shell or subsequent sessions.

Infisical path: $HATS_KIMI_INFISICAL_PATH/$HATS_KIMI_INFISICAL_SECRET_NAME
Base URL:       https://api.kimi.com/coding/v1
Binary:         $(command -v kimi-cli 2>/dev/null || echo "(not on PATH — install with: uv tool install kimi-cli)")
EOF
      ;;
    *)
      die "Unknown 'hats kimi-cli' subcommand: $sub. Try 'hats kimi-cli --help'."
      ;;
  esac
}

cmd_kimi_doctor() {
  # Four-point verification of the Kimi backend wiring. Each check is
  # independent so a partial failure still reports the others.
  if [ "${HATS_JSON:-0}" = "1" ]; then
    local out rc=0 issues warnings
    out=$(HATS_JSON=0 cmd_kimi_doctor "$@" 2>&1) || rc=$?
    issues=$(printf '%s\n' "$out" | grep -c '^  FAIL ' || true)
    warnings=$(printf '%s\n' "$out" | grep -c '^  WARN ' || true)
    python3 - "$CURRENT_PROVIDER" "$rc" "${issues:-0}" "${warnings:-0}" "$out" <<'PYEOF'
import json, sys
provider, rc, issues, warnings, output = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
print(json.dumps({
    "provider": provider,
    "ok": rc == 0,
    "rc": rc,
    "issues": issues,
    "warnings": warnings,
    "lines": output.splitlines(),
}, sort_keys=True))
PYEOF
    return "$rc"
  fi

  echo "Running hats kimi doctor..."
  local issues=0

  # 1. Account dir present. Per-provider naming: claude uses "kimi"
  # (the backend-alias slot); codex uses "$HATS_KIMI_CODEX_ACCOUNT_NAME"
  # (default "nurgle" — first-class codex credential post-MSH-647).
  local acct_dir _acct_name
  if [ "$CURRENT_PROVIDER" = "codex" ]; then
    _acct_name="$HATS_KIMI_CODEX_ACCOUNT_NAME"
  else
    _acct_name="$HATS_KIMI_ACCOUNT_NAME"
  fi
  acct_dir=$(_account_dir "$_acct_name")
  if [ -d "$acct_dir" ]; then
    echo "  OK   account dir $acct_dir"
  else
    echo "  FAIL account dir missing — run 'hats kimi init'"
    issues=$((issues + 1))
  fi

  # 2. Infisical auth + fetch succeeds (key prefix looks Kimi-ish).
  local _kimi_key
  _kimi_key=$(_kimi_fetch_api_key 2>/dev/null) || true
  if [ -n "$_kimi_key" ] && printf '%s' "$_kimi_key" | head -c 6 | grep -q '^sk-'; then
    echo "  OK   Infisical fetch (key prefix sk-..., len ${#_kimi_key})"
  else
    echo "  FAIL Infisical fetch — check $HATS_KIMI_ENV_FILE + path $HATS_KIMI_INFISICAL_PATH/$HATS_KIMI_INFISICAL_SECRET_NAME"
    issues=$((issues + 1))
  fi

  # Checks 5-9 all inspect files INSIDE $acct_dir. If the account dir itself is
  # absent, every one of them fails on the same absence, and the run reports five
  # issues for one root cause — which is how a healthy machine came to show
  # `Done. 5 issue(s).` for a single stale config pointer (MSH-2342).
  #
  # Worse than the inflated count: each failure prescribes `hats kimi init`, so a
  # cascade of four derived failures shouts a remedy four extra times. When the
  # configured account was deliberately RETIRED, that remedy RECREATES it — a
  # dangling pointer tells you what used to be there, not what should be.
  #
  # So report the dependents as NOT EVALUATED rather than as failed. "Cannot
  # check" and "checked and broken" are different verdicts, and only one of them
  # is this run's finding.
  local _acct_dir_present=0
  [ -d "$acct_dir" ] && _acct_dir_present=1

  # 3. Endpoint reachability (provider-variant).
  if _kimi_doctor_endpoint "$acct_dir"; then :; else issues=$((issues + 1)); fi

  # 4. Env-isolation regression (provider-variant): check for leakage of
  # ANTHROPIC_* (claude) or OPENAI_*/CODEX_* (codex) into the parent shell.
  # shellcheck disable=SC2119  # dispatch helper; args forwarded via _call_provider_variant
  if _kimi_doctor_env_isolation; then :; else issues=$((issues + 1)); fi

  # 5. First-run-gate bypass (provider-variant): hasCompletedOnboarding
  # flag for claude, model_provider=kimi stanza in config.toml for codex.
  if [ "$_acct_dir_present" -eq 0 ]; then
    echo "  SKIP first-run-gate, api-key-approval, oauth-stanza, mcp-servers and fleet-symmetry"
    echo "       — all live inside the account dir, which is absent (reported above)."
    echo "       Not evaluated; this is NOT a pass. Fix the account dir first, then re-run."
  else
  if _kimi_doctor_onboarding_bypass "$acct_dir"; then :; else issues=$((issues + 1)); fi

  # 6. Interactive API-key-approval (claude-only variance): the current-
  # fetched key's last-20-char suffix must be in customApiKeyResponses.
  # approved[] and NOT in rejected[]. Without this claude hits the
  # "Custom API key detected — approve?" prompt; a prior "reject" caches
  # a permanent block. Shell function auto-heals per-invocation.
  if _kimi_doctor_apikey_approved "$acct_dir" "$_kimi_key"; then :; else issues=$((issues + 1)); fi

  # 7. oauthAccount stanza (claude-only variance): interactive mode checks
  # for this to render "logged in"; without it, `kimi "..."` shows
  # "Not logged in · Please run /login" even with valid API key.
  if _kimi_doctor_oauth_stanza "$acct_dir"; then :; else issues=$((issues + 1)); fi

  # 8. MCP server registration (claude-only variance): mcpServers.relay-mesh
  # must exist so /mcp slash-command lists tools and agents can call mesh.
  # Seeded from donor cred on init.
  if _kimi_doctor_mcp_servers "$acct_dir"; then :; else issues=$((issues + 1)); fi

  # 9. Fleet symmetry — kimi acct dir's shared-by-default resources (plugins,
  # agents, skills, .mcp.json, CLAUDE.md/AGENTS.md/CONSTITUTION.md, hooks)
  # MUST symlink to claude/base/ so kimi-backed sessions inherit the same
  # plugin-skill catalog + instruction files as shannon/monet/debussy. A
  # real file/dir at any of these paths silently shadows the shared
  # catalog — caught the kimi-plugins regression in commit 7b3f852;
  # this check catches that regression.
  if _kimi_doctor_fleet_symmetry "$acct_dir"; then :; else issues=$((issues + 1)); fi
  fi

  echo ""
  echo "Done. $issues issue(s)."
  [ "$issues" -eq 0 ]
}

cmd_kimi_cli_doctor() {
  # Verify the native kimi-cli wiring. Each check is independent so a
  # partial failure still reports the others. Detailed checks land in C5;
  # MVP runs the generic cmd_doctor PLUS a kimi-cli-specific tooling +
  # config-toml inspection so first-run operators get actionable signal.
  if [ "${HATS_JSON:-0}" = "1" ]; then
    local out rc=0 issues warnings
    out=$(HATS_JSON=0 cmd_kimi_cli_doctor "$@" 2>&1) || rc=$?
    # Parse [FAIL]/[WARN] counts from text output to surface canonical
    # issues + warnings keys. Cross-provider doctor JSON parity (B-11):
    # kimi-cli now matches kimi's {provider, ok, rc, issues, warnings,
    # summary} shape so JSON consumers don't need provider-specific
    # parsing. claude/codex/opencode use a richer {accounts, checks,
    # metrics, ...} shape because their per-account structure differs;
    # kimi/kimi-cli share the flat shape because their backend-health
    # checks aren't per-account.
    issues=$(printf '%s\n' "$out" | grep -c '\[FAIL\]' || true)
    warnings=$(printf '%s\n' "$out" | grep -c '\[WARN\]' || true)
    python3 - "$rc" "${issues:-0}" "${warnings:-0}" "$out" <<'PYEOF'
import json, sys
rc = int(sys.argv[1])
issues = int(sys.argv[2])
warnings = int(sys.argv[3])
out = sys.argv[4]
print(json.dumps({
    "provider": "kimi-cli",
    "ok": rc == 0,
    "rc": rc,
    "issues": issues,
    "warnings": warnings,
    "summary": out.splitlines(),
}, sort_keys=True))
PYEOF
    return "$rc"
  fi
  local issues=0
  echo "kimi-cli doctor"
  echo "==============="
  echo ""
  echo "Tooling:"
  local _kbin _krc=0
  _kbin=$(_resolve_harness_bin kimi) || _krc=$?
  if [ "$_krc" -le 1 ]; then
    local _ver
    _ver=$("$_kbin" --version 2>/dev/null | head -1) || true
    if [ "$_krc" -eq 0 ]; then
      echo "  [PASS] kimi (kimi-code) on PATH: $_kbin"
    else
      echo "  [WARN] kimi (kimi-code) present at $_kbin, off this shell's PATH"
    fi
    if [ -n "$_ver" ]; then echo "         version $_ver"; fi
  else
    echo "  [FAIL] kimi (kimi-code) not found on PATH or in any known install directory — install kimi-code (npm i -g, or the curl installer)"
    issues=$((issues + 1))
  fi
  echo ""
  echo "Layout:"
  local acct_dir default_account
  default_account=$(_default_account)
  default_account="${default_account:-$HATS_KIMI_CLI_DEFAULT_ACCOUNT_NAME}"
  acct_dir=$(_account_dir "$default_account")
  if [ -d "$acct_dir" ]; then
    echo "  [PASS] default account '$default_account' present: $acct_dir"
  else
    echo "  [FAIL] default account '$default_account' missing — run 'hats kimi-cli init'"
    issues=$((issues + 1))
  fi
  # Surface additional kimi-cli accounts if present.
  local extra_count=0 _n foundry_problem foundry_dir
  for _n in $(_accounts); do
    foundry_dir=$(_account_dir "$_n")
    if _is_foundry_account "$foundry_dir"; then
      foundry_problem=$(_foundry_layout_problem "$foundry_dir" "$_n")
      if [ -n "$foundry_problem" ]; then
        echo "  [FAIL] $_n: $foundry_problem"
        issues=$((issues + 1))
      else
        echo "  [PASS] $_n: Microsoft Foundry (Entra ID; run verify to check Azure sign-in)"
      fi
      continue
    fi
    [ "$_n" = "$default_account" ] && continue
    extra_count=$((extra_count + 1))
    echo "  [INFO] additional kimi-cli account: $_n ($(_account_dir "$_n"))"
  done
  if _is_foundry_account "$acct_dir"; then
    echo "Done. $issues issue(s)."
    [ "$issues" -eq 0 ]
    return
  fi
  local cfg="$acct_dir/config.toml"
  if [ -f "$cfg" ]; then
    if grep -q 'base_url = "https://api.kimi.com/coding/v1"' "$cfg" 2>/dev/null; then
      echo "  [PASS] config.toml has kimi-for-coding provider stanza"
    else
      # Relabel WARN→FAIL: missing base_url means kimi-cli won't actually
      # talk to Kimi — that's a hard failure, not a warning. Aligns with
      # JSON shape contract (issues = [FAIL] count) so rc=1 + issues=1
      # are coherent.
      echo "  [FAIL] config.toml present but kimi-for-coding base_url not detected"
      issues=$((issues + 1))
    fi
  else
    echo "  [FAIL] config.toml missing at $cfg — run 'hats kimi-cli init'"
    issues=$((issues + 1))
  fi
  if [ -L "$acct_dir/plugins" ]; then
    echo "  [PASS] plugins → $(readlink "$acct_dir/plugins")"
  elif [ -d "$acct_dir/plugins" ]; then
    # Relabel WARN→FAIL: real-dir-shadows-base is a fleet-symmetry
    # violation that silently breaks shared plugin-skills catalog (the
    # 7b3f852 regression class). Hard failure, not warning.
    echo "  [FAIL] plugins/ is a real dir — shadows shared base/plugins catalog"
    issues=$((issues + 1))
  fi
  echo ""
  echo "OAuth credentials:"
  local _cred="$acct_dir/credentials/kimi-code.json"
  if [ -f "$_cred" ]; then
    local _tokinfo _expired="" _refresh="" _exp=""
    _tokinfo=$(_token_info_kimi-cli "$_cred" 2>/dev/null)
    while IFS='=' read -r _k _v; do
      case "$_k" in expired) _expired="$_v" ;; refresh) _refresh="$_v" ;; expires) _exp="${_v%% *}" ;; esac
    done <<< "$_tokinfo"
    if [ "$_expired" = "False" ]; then
      echo "  [PASS] OAuth token present + valid (expires $_exp)"
    elif [ "$_refresh" = "True" ]; then
      echo "  [WARN] OAuth access token expired but refreshable (will auto-refresh on use)"
    else
      echo "  [FAIL] OAuth token missing/expired without refresh — run 'hats kimi-cli add $default_account'"
      issues=$((issues + 1))
    fi
  else
    echo "  [FAIL] credentials/kimi-code.json missing — authenticate: 'hats kimi-cli add $default_account' (OAuth device-code)"
    issues=$((issues + 1))
  fi
  echo ""
  echo "Binary exercise:"
  local _ex_bin _ex_rc=0
  _ex_bin=$(_resolve_harness_bin kimi) || _ex_rc=$?
  if [ "$_ex_rc" -le 1 ]; then
    local _dc_out _dc_rc
    _dc_out=$(KIMI_CODE_HOME="$acct_dir" "$_ex_bin" doctor config 2>&1)
    _dc_rc=$?
    if [ "$_dc_rc" -eq 0 ]; then
      echo "  [PASS] KIMI_CODE_HOME=<isolated> kimi doctor config → exit 0 (config valid)"
    else
      echo "  [WARN] kimi doctor config rc=$_dc_rc (may be benign on a fresh account dir)"
      printf '%s\n' "$_dc_out" | head -3 | sed 's/^/         /'
    fi
  else
    echo "  [SKIP] cannot exercise binary (kimi not found in any known install directory)"
  fi
  echo ""
  echo "Endpoint reachability:"
  if command -v curl >/dev/null 2>&1; then
    local _http_code
    _http_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
      "https://api.kimi.com/coding/v1" 2>/dev/null || echo "000")
    case "$_http_code" in
      2*|3*|4*) echo "  [PASS] api.kimi.com/coding/v1 reachable (HTTP $_http_code)" ;;
      000)      echo "  [FAIL] api.kimi.com/coding/v1 unreachable (DNS/network)"; issues=$((issues + 1)) ;;
      5*)       echo "  [WARN] api.kimi.com/coding/v1 returned HTTP $_http_code (server-side)" ;;
      *)        echo "  [WARN] api.kimi.com/coding/v1 returned HTTP $_http_code" ;;
    esac
  else
    echo "  [SKIP] curl not on PATH — cannot probe endpoint"
  fi
  echo ""
  echo "Global fallback MCP config (MSH-1754):"
  # ~/.kimi/mcp.json and ~/.kimi-code/mcp.json are GLOBAL fallback configs,
  # not scoped to any credential's isolated KIMI_CODE_HOME dir. A fresh
  # kimi-cli session appears to consult (or get confused by) these at boot
  # at least on the first connection attempt — exact precedence mechanism
  # not fully diagnosed. MSH-1754: both carried the dead pre-tailnet broker
  # URL (http://127.0.0.1:18808/mcp, stale since the tailnet HTTPS
  # migration), causing a ~15min stall for a freshly-spawned agent that
  # couldn't register on the mesh. Same recurring dead-URL defect class as
  # MSH-1630/MSH-1723 — sweep it here too so the next kimi-cli spawn can't
  # silently hit the same trap.
  local _kimi_dead_url_pattern='127\.0\.0\.1:18808'
  local _kimi_global_mcp_file _kimi_global_checked=0
  for _kimi_global_mcp_file in "$HOME/.kimi/mcp.json" "$HOME/.kimi-code/mcp.json"; do
    [ -f "$_kimi_global_mcp_file" ] || continue
    _kimi_global_checked=1
    if grep -qE "$_kimi_dead_url_pattern" "$_kimi_global_mcp_file" 2>/dev/null; then
      echo "  [FAIL] $_kimi_global_mcp_file has the dead pre-tailnet broker URL (127.0.0.1:18808) — update to \$HATS_RELAY_MESH_MCP_URL ($HATS_RELAY_MESH_MCP_URL)"
      issues=$((issues + 1))
    else
      echo "  [PASS] $_kimi_global_mcp_file clean of the dead pre-tailnet broker URL"
    fi
  done
  [ "$_kimi_global_checked" -eq 0 ] && echo "  [SKIP] neither ~/.kimi/mcp.json nor ~/.kimi-code/mcp.json present"
  echo ""
  echo "Done. $issues issue(s)."
  [ "$issues" -eq 0 ]
}

_kimi_doctor_fleet_symmetry_claude() {
  local acct_dir="$1"
  [ -d "$acct_dir" ] || return 0
  local base_dir="$PROVIDER_DIR/base"
  [ -d "$base_dir" ] || return 0
  local unlinked=0 bn item
  for item in "$acct_dir"/* "$acct_dir"/.*; do
    [ -e "$item" ] || continue
    [ -L "$item" ] && continue
    bn=$(basename "$item")
    case "$bn" in
      .|..) continue ;;
    esac
    _is_isolated "$bn" && continue
    _is_shared_by_default "$bn" || continue
    [ -e "$base_dir/$bn" ] || [ -L "$base_dir/$bn" ] || continue
    echo "  WARN fleet-symmetry: $bn is a real $([ -d "$item" ] && echo dir || echo file), expected symlink to base/$bn (silently shadows shared catalog — see commit 7b3f852)"
    unlinked=$((unlinked + 1))
  done
  if [ "$unlinked" -eq 0 ]; then
    echo "  OK   fleet-symmetry: shared resources symlink to claude/base"
    return 0
  fi
  return 1
}

_kimi_doctor_fleet_symmetry_kimi() {
  _kimi_doctor_fleet_symmetry_claude "$@"
}

_kimi_doctor_fleet_symmetry_codex() {
  # Codex-side kimi acct dir has its own thin layout (config.toml, plugins,
  # prompts, rules) that's structurally different from the claude-side one.
  # Skip — the existing cmd_kimi_doctor codex variants cover what's relevant
  # via _kimi_doctor_onboarding_bypass_codex (config.toml provider block).
  :
}

_kimi_doctor_fleet_symmetry() { _call_provider_variant kimi_doctor_fleet_symmetry "$@"; }

_kimi_doctor_endpoint_claude() {
  # HEAD on the Anthropic-compatible base URL. Kimi's endpoint responds to
  # /v1/messages; HEAD without auth returns 401/405 which is fine — we only
  # need "the host answers HTTP".
  if ! command -v curl >/dev/null 2>&1; then
    echo "  WARN curl not on PATH — skipping endpoint reachability probe"
    return 0
  fi
  local _http_status
  _http_status=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 \
    "$HATS_KIMI_BASE_URL/v1/messages" 2>/dev/null || echo "000")
  case "$_http_status" in
    401|403|405|4??) echo "  OK   endpoint $HATS_KIMI_BASE_URL responds (HTTP $_http_status)"; return 0 ;;
    000)             echo "  FAIL endpoint $HATS_KIMI_BASE_URL unreachable (network?)"; return 1 ;;
    *)               echo "  WARN endpoint $HATS_KIMI_BASE_URL returned HTTP $_http_status (unexpected but host is up)"; return 0 ;;
  esac
}

_kimi_doctor_endpoint_kimi() {
  _kimi_doctor_endpoint_claude "$@"
}

_kimi_doctor_endpoint_codex() {
  # HEAD on the OpenAI-compatible base URL. Kimi's coding-agent host
  # answers /chat/completions; without auth it returns 401/404 which
  # confirms the host is up.
  if ! command -v curl >/dev/null 2>&1; then
    echo "  WARN curl not on PATH — skipping endpoint reachability probe"
    return 0
  fi
  local _http_status
  _http_status=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 \
    "$HATS_KIMI_CODEX_BASE_URL/chat/completions" 2>/dev/null || echo "000")
  case "$_http_status" in
    401|403|404|405|4??) echo "  OK   endpoint $HATS_KIMI_CODEX_BASE_URL responds (HTTP $_http_status)"; return 0 ;;
    000)                 echo "  FAIL endpoint $HATS_KIMI_CODEX_BASE_URL unreachable (network?). Fallback: set HATS_KIMI_CODEX_BASE_URL=https://api.moonshot.ai/v1"; return 1 ;;
    *)                   echo "  WARN endpoint $HATS_KIMI_CODEX_BASE_URL returned HTTP $_http_status (unexpected but host is up)"; return 0 ;;
  esac
}

_kimi_doctor_endpoint() { _call_provider_variant kimi_doctor_endpoint "$@"; }

_kimi_doctor_env_isolation_claude() {
  local _leaked=0
  [ -n "${ANTHROPIC_BASE_URL:-}" ] && { echo "  FAIL ANTHROPIC_BASE_URL leaked into parent shell (value: ${ANTHROPIC_BASE_URL})" >&2; _leaked=1; }
  [ -n "${ANTHROPIC_API_KEY:-}" ]  && { echo "  FAIL ANTHROPIC_API_KEY set in parent shell — poisoning risk" >&2; _leaked=1; }
  if [ "$_leaked" = "0" ]; then
    echo "  OK   env-isolation: ANTHROPIC_BASE_URL + ANTHROPIC_API_KEY unset in parent shell"
    return 0
  fi
  return 1
}

_kimi_doctor_env_isolation_kimi() {
  _kimi_doctor_env_isolation_claude "$@"
}

_kimi_doctor_env_isolation_codex() {
  # OPENAI_BASE_URL is NOT honored by codex (documented variance) so its
  # presence in the parent shell is harmless for codex-kimi — but a leaked
  # OPENAI_API_KEY or CODEX_API_KEY WOULD poison a subsequent `hats codex
  # swap` into a non-kimi account. Flag both.
  local _leaked=0
  [ -n "${OPENAI_API_KEY:-}" ] && { echo "  FAIL OPENAI_API_KEY set in parent shell — poisoning risk for non-kimi codex accounts" >&2; _leaked=1; }
  [ -n "${CODEX_API_KEY:-}" ]  && { echo "  FAIL CODEX_API_KEY set in parent shell — poisoning risk for non-kimi codex accounts" >&2; _leaked=1; }
  if [ "$_leaked" = "0" ]; then
    echo "  OK   env-isolation: OPENAI_API_KEY + CODEX_API_KEY unset in parent shell"
    return 0
  fi
  return 1
}

# shellcheck disable=SC2120  # dispatch helper; args forwarded via _call_provider_variant
_kimi_doctor_env_isolation() { _call_provider_variant kimi_doctor_env_isolation "$@"; }

_kimi_doctor_onboarding_bypass_claude() {
  local acct_dir="$1"
  local _flag_file="$acct_dir/.claude.json"
  if [ -f "$_flag_file" ] && grep -q '"hasCompletedOnboarding"[[:space:]]*:[[:space:]]*true' "$_flag_file" 2>/dev/null; then
    echo "  OK   hasCompletedOnboarding:true in $_flag_file"
    return 0
  fi
  echo "  FAIL hasCompletedOnboarding flag missing in $_flag_file — OAuth wall will fire. Run 'hats kimi init'."
  return 1
}

_kimi_doctor_onboarding_bypass_kimi() {
  _kimi_doctor_onboarding_bypass_claude "$@"
}

_kimi_doctor_onboarding_bypass_codex() {
  # Codex has no OAuth-wall analog for api-key auth; the config.toml
  # provider block IS the bypass. Check the block is present + names
  # model_provider="kimi" so codex will pick it up at invocation.
  local acct_dir="$1"
  local _cfg="$acct_dir/config.toml"
  if [ ! -f "$_cfg" ]; then
    echo "  FAIL config.toml missing at $_cfg — run 'hats codex kimi init'."
    return 1
  fi
  if ! grep -q '^model_provider[[:space:]]*=[[:space:]]*"kimi"' "$_cfg" 2>/dev/null; then
    echo "  FAIL model_provider=\"kimi\" not set in $_cfg — run 'hats codex kimi init'."
    return 1
  fi
  if ! grep -q '^\[model_providers\.kimi\]' "$_cfg" 2>/dev/null; then
    echo "  FAIL [model_providers.kimi] block missing in $_cfg — run 'hats codex kimi init'."
    return 1
  fi
  echo "  OK   config.toml has model_provider=\"kimi\" + [model_providers.kimi] block"

  # Report a missing model pin as informational.
  # Kimi's release cadence (K2 → K2.5 → K2.6 in months) makes hardcoded
  # defaults stale; endpoint-default routing is the intended quieter state.
  # err only when HATS_KIMI_CODEX_MODEL is set but MALFORMED (whitespace-only
  # or otherwise non-actionable) — that's a config bug, not an intent.
  local _model_env="${HATS_KIMI_CODEX_MODEL-}"
  local _model_env_stripped
  _model_env_stripped=$(printf '%s' "$_model_env" | tr -d '[:space:]')
  if [ -n "$_model_env" ] && [ -z "$_model_env_stripped" ]; then
    echo "  FAIL HATS_KIMI_CODEX_MODEL is set to whitespace-only value — unset it or supply a real model name"
    return 1
  fi
  local _model_line
  _model_line=$(grep -E '^model[[:space:]]*=' "$_cfg" 2>/dev/null | head -1)
  if [ -n "$_model_line" ]; then
    echo "  info model pinned in $_cfg: $_model_line"
  else
    echo "  info no model pinned — codex routes to endpoint's provider default (override via HATS_KIMI_CODEX_MODEL or 'codex -m <name>')"
  fi

  # LiteLLM proxy health (MSH-647, 2026-05-16). The /responses→/chat/completions
  # bridge is what makes codex-kimi work end-to-end; the config.toml block
  # alone (wire_api="responses") still 404s if codex talks directly to
  # api.kimi.com. Verify the proxy is alive AND its health endpoint
  # responds. Operator opt-out for external-shim cases:
  # HATS_KIMI_CODEX_BYPASS_PROXY_CHECK=1 (and pre-2026-05-16 alias
  # HATS_KIMI_CODEX_BYPASS_COMPAT_CHECK=1).
  if [ "${HATS_KIMI_CODEX_BYPASS_PROXY_CHECK:-${HATS_KIMI_CODEX_BYPASS_COMPAT_CHECK:-0}}" = "1" ]; then
    echo "  WARN bundled-proxy check suppressed — assumes external /responses-bridging shim in front of $HATS_KIMI_CODEX_BASE_URL"
  elif _kimi_codex_proxy_alive; then
    local _health _http
    _health=$(_kimi_codex_proxy_health_url)
    _http=$(curl -sS -o /dev/null -m 2 -w '%{http_code}' "$_health" 2>/dev/null || echo "000")
    if printf '%s' "$_http" | grep -q '^2'; then
      echo "  OK   LiteLLM proxy alive on ${HATS_KIMI_CODEX_PROXY_HOST}:${HATS_KIMI_CODEX_PROXY_PORT} (HTTP $_http on $_health)"
    else
      echo "  FAIL LiteLLM proxy PID alive but health check returned HTTP $_http — check $(_kimi_codex_proxy_log_file)"
      return 1
    fi
  else
    echo "  FAIL LiteLLM proxy not running — start with: hats codex kimi proxy start"
    return 1
  fi

  # Verify config.toml points at the proxy (not directly at Kimi). Catches
  # operator hand-edits that bypass the proxy and reintroduce the
  # wire_api/chat-completions mismatch.
  local _expected_proxy="http://${HATS_KIMI_CODEX_PROXY_HOST}:${HATS_KIMI_CODEX_PROXY_PORT}/v1"
  if grep -qE "^base_url[[:space:]]*=[[:space:]]*\"${_expected_proxy}\"" "$_cfg" 2>/dev/null; then
    echo "  OK   config.toml base_url routes through proxy ($_expected_proxy)"
  else
    echo "  FAIL config.toml base_url does NOT point at the proxy — re-run 'hats codex kimi init'"
    return 1
  fi
  if grep -qE '^wire_api[[:space:]]*=[[:space:]]*"responses"' "$_cfg" 2>/dev/null; then
    echo "  OK   config.toml wire_api=\"responses\" (codex 0.118.0+ requirement)"
  else
    echo "  FAIL config.toml wire_api is not \"responses\" — re-run 'hats codex kimi init'"
    return 1
  fi
  return 0
}

_kimi_doctor_onboarding_bypass() { _call_provider_variant kimi_doctor_onboarding_bypass "$@"; }

_kimi_doctor_apikey_approved_claude() {
  local acct_dir="$1"
  local key="${2:-}"
  local _flag_file="$acct_dir/.claude.json"
  if [ -z "$key" ] || [ "${#key}" -lt 20 ]; then
    echo "  WARN cannot check apikey-approved — no fetched key (check #2 likely failed)"
    return 0
  fi
  if [ ! -f "$_flag_file" ]; then
    echo "  FAIL $_flag_file missing — run 'hats kimi init'."
    return 1
  fi
  command -v python3 >/dev/null 2>&1 \
    || { echo "  WARN python3 missing — skipping apikey-approved check"; return 0; }
  local suffix="${key: -20}"
  local verdict
  # The suffix reaches python3 in its environment, never in its arguments,
  # which any local user can read while the process runs.
  verdict=$(HATS_KIMI_KEY_SUFFIX="$suffix" python3 - "$_flag_file" <<'PY' 2>/dev/null
import json, os, sys
path = sys.argv[1]
suffix = os.environ.pop("HATS_KIMI_KEY_SUFFIX", "")
try:
    d = json.load(open(path))
except Exception:
    print("unreadable"); sys.exit(0)
car = d.get("customApiKeyResponses") or {}
approved = car.get("approved") or []
rejected = car.get("rejected") or []
if suffix in rejected: print("rejected")
elif suffix in approved: print("approved")
else: print("absent")
PY
) || verdict="unreadable"
  case "$verdict" in
    approved)  echo "  OK   customApiKeyResponses.approved[] contains current key suffix"; return 0 ;;
    rejected)  echo "  FAIL current key suffix is in customApiKeyResponses.rejected[] — interactive 'kimi' will fail 'Not logged in'. Next shell-function invocation will auto-heal."; return 1 ;;
    absent)    echo "  WARN current key suffix absent from approved[] — first interactive 'kimi' will prompt; shell-function auto-heals on next invocation"; return 0 ;;
    *)         echo "  WARN could not parse $_flag_file to check apikey-approved"; return 0 ;;
  esac
}

_kimi_doctor_apikey_approved_kimi() {
  _kimi_doctor_apikey_approved_claude "$@"
}

_kimi_doctor_apikey_approved_codex() {
  # B-11/A-28 variance: codex api_key auth has no interactive prompt.
  :
}

_kimi_doctor_apikey_approved() { _call_provider_variant kimi_doctor_apikey_approved "$@"; }

_kimi_doctor_oauth_stanza_claude() {
  local acct_dir="$1"
  local _flag_file="$acct_dir/.claude.json"
  if [ ! -f "$_flag_file" ]; then
    echo "  FAIL $_flag_file missing — run 'hats kimi init'."
    return 1
  fi
  command -v python3 >/dev/null 2>&1 \
    || { echo "  WARN python3 missing — skipping oauthAccount check"; return 0; }
  if python3 -c "
import json, sys
d = json.load(open('$_flag_file'))
oa = d.get('oauthAccount')
sys.exit(0 if isinstance(oa, dict) and oa else 1)
" 2>/dev/null; then
    echo "  OK   oauthAccount stanza present in $_flag_file"
    return 0
  fi
  echo "  FAIL oauthAccount stanza missing in $_flag_file — interactive 'kimi' will show 'Not logged in'. Run 'hats kimi init'."
  return 1
}

_kimi_doctor_oauth_stanza_kimi() {
  _kimi_doctor_oauth_stanza_claude "$@"
}

_kimi_doctor_oauth_stanza_codex() {
  # B-11/A-28 variance: codex has no oauthAccount analog.
  :
}

_kimi_doctor_oauth_stanza() { _call_provider_variant kimi_doctor_oauth_stanza "$@"; }

_kimi_doctor_mcp_servers_claude() {
  local acct_dir="$1"
  local _flag_file="$acct_dir/.claude.json"
  if [ ! -f "$_flag_file" ]; then
    echo "  FAIL $_flag_file missing — run 'hats kimi init'."
    return 1
  fi
  command -v python3 >/dev/null 2>&1 \
    || { echo "  WARN python3 missing — skipping mcpServers check"; return 0; }
  local verdict
  verdict=$(python3 - "$_flag_file" <<'PY' 2>/dev/null
import json, sys
d = json.load(open(sys.argv[1]))
ms = d.get("mcpServers") or {}
if not isinstance(ms, dict) or not ms:
    print("empty"); sys.exit(0)
rm = ms.get("relay-mesh")
if isinstance(rm, dict) and rm:
    print("has-relay-mesh " + str(len(ms)))
else:
    print("no-relay-mesh " + str(len(ms)))
PY
) || verdict="unreadable"
  case "$verdict" in
    has-relay-mesh*)  echo "  OK   mcpServers.relay-mesh registered ($verdict)"; return 0 ;;
    no-relay-mesh*)   echo "  WARN mcpServers present but no relay-mesh entry ($verdict) — mesh tool discovery degraded"; return 0 ;;
    empty)            echo "  FAIL mcpServers empty in $_flag_file — /mcp slash-command will return 'No MCP servers configured'. Run 'hats kimi init'."; return 1 ;;
    *)                echo "  WARN could not parse $_flag_file to check mcpServers"; return 0 ;;
  esac
}

_kimi_doctor_mcp_servers_kimi() {
  _kimi_doctor_mcp_servers_claude "$@"
}

_kimi_doctor_mcp_servers_codex() {
  # B-11/A-28 variance: codex's MCP servers live in ~/.codex/config.toml
  # globally, not per-account; hats-codex-engineer's canary confirmed
  # relay-mesh is pre-registered. No per-account check needed.
  :
}

_kimi_doctor_mcp_servers() { _call_provider_variant kimi_doctor_mcp_servers "$@"; }

cmd_providers() {
  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "$(_default_provider)" <<'PYEOF'
import json, sys
print(json.dumps({
    "default_provider": sys.argv[1],
    "providers": [
        {"name": "claude", "title": "Claude Code", "harness": "claude-code", "config_dir_env": "CLAUDE_CONFIG_DIR"},
        {"name": "codex", "title": "Codex CLI", "harness": "codex", "config_dir_env": "CODEX_HOME"},
        {"name": "kimi", "title": "Kimi via Claude Code Anthropic-compatible endpoint", "harness": "claude-code", "config_dir_env": "CLAUDE_CONFIG_DIR"},
        {"name": "opencode", "title": "OpenCode", "harness": "opencode", "config_dir_env": "OPENCODE_CONFIG_DIR"},
    ],
}, sort_keys=True))
PYEOF
    return
  fi
  echo "Supported providers:"
  echo "  claude     Claude Code (CLAUDE_CONFIG_DIR)"
  echo "  codex      Codex CLI (CODEX_HOME)"
  echo "  kimi       Kimi via Claude Code Anthropic-compatible endpoint"
  echo "  opencode   OpenCode (OPENCODE_CONFIG_DIR)"
  echo ""
  echo "Default provider: $(_default_provider)"
}

cmd_audit() {
  # Reader for the opt-in audit log. Prints the last N entries
  # (default 20) in a human-friendly form. Passes through `--raw` to
  # emit the underlying JSONL unmodified for piping into `jq` / other
  # tools. Non-fatal when the log doesn't exist yet.
  local n=20
  local raw=0
  while [ $# -gt 0 ]; do
    case "$1" in
      -n)
        shift || die "Usage: hats audit [-n <count>] [--raw]"
        [ $# -gt 0 ] || die "Usage: hats audit [-n <count>] [--raw]"
        n="$1"
        ;;
      --raw) raw=1 ;;
      -h|--help)
        if [ "${HATS_JSON:-0}" = "1" ]; then
          python3 - "$HATS_AUDIT_LOG" <<'PYEOF'
import json, sys
print(json.dumps({
    "audit_log": sys.argv[1],
    "usage": "hats audit [-n <count>] [--raw]",
    "flags": ["-n", "--raw"],
    "events": ["add", "remove", "rename", "default", "link", "unlink", "swap"],
}, sort_keys=True))
PYEOF
          return 0
        fi
        cat <<EOF
Usage: hats audit [-n <count>] [--raw]

Read the hats audit log. Opt-in via HATS_AUDIT=1 (writes to
\$HATS_AUDIT_LOG, default $HATS_DIR/audit.log). Events recorded:
add, remove, rename, default, link, unlink, swap.

  -n <count>   Show only the last <count> entries (default 20).
  --raw        Emit JSONL unmodified, for jq / log shippers.
EOF
        return 0
        ;;
      *) die "Unknown flag: $1. See 'hats audit --help'." ;;
    esac
    shift || true
  done

  if [ ! -f "$HATS_AUDIT_LOG" ]; then
    if [ "${HATS_JSON:-0}" = "1" ]; then
      echo "[]"
      return 0
    fi
    echo "No audit log at $HATS_AUDIT_LOG."
    if [ "$HATS_AUDIT" != "1" ]; then
      echo "Audit logging is disabled. Enable with: export HATS_AUDIT=1"
    fi
    return 0
  fi

  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "$HATS_AUDIT_LOG" "$n" <<'PYEOF'
import json, sys
from collections import deque
log_path, n_str = sys.argv[1], sys.argv[2]
try:
    n = int(n_str)
except ValueError:
    n = 20
entries = []
with open(log_path, "r", encoding="utf-8") as f:
    for raw in deque(f, maxlen=n):
        raw = raw.strip()
        if not raw:
            continue
        try:
            entries.append(json.loads(raw))
        except Exception:
            continue
print(json.dumps(entries, sort_keys=True))
PYEOF
    return 0
  fi

  if [ "$raw" -eq 1 ]; then
    tail -n "$n" "$HATS_AUDIT_LOG"
    return 0
  fi

  # Pretty-print: one line per event, fixed-width columns. python3 is
  # already a hats hard-dep (token inspection) so reusing it for JSON
  # decode is consistent with the rest of the script. Note: argv-style
  # invocation (log path + count passed as sys.argv), heredoc is
  # SINGLE-quoted so no shell substitution inside. Don't pipe tail |
  # python3 - << heredoc — the heredoc collides with the pipe on stdin.
  python3 - "$HATS_AUDIT_LOG" "$n" <<'PYEOF' 2>/dev/null || true
import json, sys
from collections import deque
log_path, n_str = sys.argv[1], sys.argv[2]
try:
    n = int(n_str)
except ValueError:
    n = 20
# Efficient tail: deque with maxlen keeps only the last N lines in memory
# even on huge logs.
with open(log_path, "r", encoding="utf-8") as f:
    lines = deque(f, maxlen=n)
for raw in lines:
    raw = raw.strip()
    if not raw:
        continue
    try:
        e = json.loads(raw)
    except Exception:
        # Skip malformed lines rather than aborting — audit readers
        # must be forgiving of partial writes.
        continue
    ts = e.pop("ts", "?")
    event = e.pop("event", "?")
    provider = e.pop("provider", "?")
    user = e.pop("user", "?")
    extras = " ".join(f"{k}={v}" for k, v in e.items())
    print(f"{ts}  {user:<10}  {provider:<6}  {event:<8}  {extras}")
PYEOF
}

cmd_version() {
  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "$VERSION" "$COMMIT" <<'PYEOF'
import json, sys
print(json.dumps({"version": sys.argv[1], "commit": sys.argv[2]}, sort_keys=True))
PYEOF
    return
  fi
  echo "hats $VERSION ($COMMIT)"
}

cmd_help() {
  if [ "${HATS_JSON:-0}" = "1" ]; then
    python3 - "$VERSION" "$COMMIT" <<'PYEOF'
import json, sys
version, commit = sys.argv[1:]
print(json.dumps({
    "version": version,
    "commit": commit,
    "providers": ["claude", "codex", "kimi", "opencode"],
    "global_commands": ["init", "add", "list", "swap", "shell-init", "doctor", "default", "flip", "completion", "providers", "audit", "usage", "shared", "rotation", "version", "help"],
    "provider_commands": ["init", "add", "remove", "rename", "list", "swap", "default", "link", "unlink", "status", "shell-init", "fix", "doctor", "verify", "refresh", "headless", "export", "import"],
    "global_flags": ["--no-color", "--json", "--verbose", "--debug"],
    "yolo_default": False,
    "yolo_opt_out": ["--no-skip-permissions", "HATS_NO_SKIP_PERMISSIONS=1", "skip_permissions = \"false\""],
}, sort_keys=True))
PYEOF
    return
  fi

  cat <<EOF
hats $VERSION — Switch between coding-agent accounts (Claude Code, Codex, Kimi, Kimi-CLI, OpenCode, Antigravity)

Usage:
  hats <provider> <command> [args]   # Provider-specific mode
  hats <provider> <backend> <cmd>    # Backend-alias on a specific provider (e.g. 'hats codex kimi')
  hats <global-command> [args]       # help, providers, completion, audit, rotation, version

Providers (first-class dispatch):
  claude      Claude Code — CLAUDE_CONFIG_DIR isolation
  codex       Codex CLI   — CODEX_HOME isolation
  kimi        Kimi (Moonshot) Anthropic-compat via claude-code
  kimi-cli    Kimi-CLI    — Moonshot's native CLI, api.kimi.com/coding/v1 (KIMI_CONFIG_DIR isolation)
  opencode   OpenCode — OPENCODE_CONFIG_DIR isolation
  antigravity Antigravity (Google Gemini) — agy CLI; usage via cloudcode-pa retrieveUserQuota (MSH-1572)

Backend compatibility path:
  codex kimi  Kimi OpenAI-compat via codex — 'hats codex kimi' (currently DISABLED,
              see docs/codex-kimi-compat.md for wire_api incompat + LiteLLM workaround)

Account Management:
  init                 Initialize hats for the active provider
  add [name]           Open guided account setup in your terminal
                       Specify a provider and auth flags to skip the menu.
                       For Claude Code, Codex, or Kimi Code with Microsoft Foundry:
                       add <name> --foundry <resource> --model <deployment>
  remove <name>        Remove an account
  rename <old> <new>   Rename an account
  default [name]       Get or set the default account
  list [flags]         Show all accounts and auth status
                       Flags: --rc-only --expired --provider <provider>

Session Management:
  swap <name> [args]   Run the provider CLI with the account's isolated home
                       Native permissions apply by default.
                       Use --skip-permissions to opt into bypass for a session.
                       --no-skip-permissions or HATS_NO_SKIP_PERMISSIONS=1
                       overrides a configured bypass.

Rotation (credential governance):
  flip <agent> --to <h>
                       Cross-harness credential rotation for mesh agents.
                       --to <harness>  Target: claude-code | codex |
                                       claude-via-kimi-anthropic | opencode
                       --reason <text> Rotation reason (logged)
                       --dry-run       Preview without executing
                       Trust-tier enforcement: ops agents cannot flip to
                       kimi (B-20). Rollback plan auto-recorded.

Resource Management:
  link <acct> <file>   Share a resource with base (symlink to base)
  unlink <acct> <file> Isolate a resource (copy from base, break symlink)
  status [account]     Show which resources are linked vs isolated

Shell Integration:
  shell-init           Output shell functions for your shell config
                       Native permissions apply unless explicitly overridden.

Maintenance:
  fix                  Repair symlinks, verify auth, detect issues
  doctor [--metrics]   Read-only health check (tooling, layout, symlinks, permissions)
                       --metrics adds per-account token-freshness readout
  verify [acct|--all]  Deep per-account token check (JSON, expiry, permissions,
                       provider-specific auth sanity, codex liveness probe) —
                       complements doctor's layout checks
  kimi-cli sessions [--json]
                       Count LIVE kimi-code sessions per account via /proc +
                       KIMI_CODE_HOME (authoritative concurrency-gate signal;
                       immune to the kimi->kimi-code comm rename). --json for
                       gating consumers (e.g. QM).

Rotation (credential governance):
  rotation status      Pool health report (accounts, quotas, readiness)
  rotation log         Show rotation event history
  rotation rollback <id>
                       Execute rollback plan for a rotation event

Portability:
  export <name>        Export an account to an age-encrypted tarball (or
                       raw with --no-encrypt). Pipe to stdout or --out.
  import <file>        Import an account bundle; --as renames, --force
                       overwrites. age-decrypts automatically.

Backends:
  kimi <subcmd>        Kimi (Moonshot) Anthropic-compatible endpoint.
                       Subcommands: init | doctor | fetch-key.
                       Shell function (from 'hats kimi shell-init') inlines
                       ANTHROPIC_BASE_URL + API key — env never leaks.
  codex kimi <subcmd>  Kimi OpenAI-compatible endpoint for codex.
                       Base URL lives in config.toml (codex ignores
                       OPENAI_BASE_URL env); only API key inline-prefixed.
                       'codex_kimi' shell function from 'hats codex shell-init'.
  completion <shell>   Emit tab-completion script for bash or zsh
  providers            Show supported providers
  audit [-n N] [--raw] Read the hats audit log (opt-in via HATS_AUDIT=1)
  usage                Show per-account swap usage counters
  shared <cmd>         Manage global shared agent context
  version              Show version

Examples:
  # Claude Code
  hats claude init
  hats claude add work
  hats claude rename work personal
  hats claude swap work -- --model opus

  # Codex
  hats codex init
  hats codex add personal
  hats codex add headless --api-key
  hats codex add remote --device-auth
  hats codex swap personal -- exec "summarize this repo"

  # Kimi (first-class provider, Claude Code Anthropic-compat)
  hats kimi init
  hats kimi doctor
  hats kimi swap -- "summarize this repo"
  eval "\$(hats kimi shell-init)" && kimi "summarize this repo"

  # Kimi Code (kimi-cli harness, OAuth) — live concurrency gate
  hats kimi-cli sessions            # human table of live sessions per account
  hats kimi-cli sessions --json     # machine-readable count for QM gating

  # OpenCode
  hats opencode init
  hats opencode add personal
  hats opencode swap personal -- run "summarize this repo"

  # Kimi (codex, OpenAI-compat — currently DISABLED, see docs/codex-kimi-compat.md)
  hats codex kimi init
  hats codex kimi doctor

Directory Structure:
  ~/.hats/claude/base/     Shared Claude resources
  ~/.hats/claude/<name>/   Per-account Claude config directory
  ~/.hats/codex/base/      Shared Codex resources
  ~/.hats/codex/<name>/    Per-account Codex home directory
  ~/.hats/opencode/base/   Shared OpenCode resources
  ~/.hats/opencode/<name>/ Per-account OpenCode config directory
  ~/.claude                Symlink to default Claude account
  ~/.codex                 Symlink to default Codex account
  ~/.config/opencode       Symlink to default OpenCode account

Environment Variables:
  HATS_DIR             Hats root directory (default: ~/.hats)
  NO_COLOR             Disable colored output (https://no-color.org)
  HATS_NO_COLOR        Same as NO_COLOR, hats-scoped alias
  HATS_AUDIT           Set to 1 to enable the audit log (default: 0 / off)
  HATS_AUDIT_LOG       Audit log path (default: \$HATS_DIR/audit.log)
  HATS_LOG             Operational JSONL log path (default: \$HATS_DIR/hats.log)
  HATS_USAGE           Usage stats path (default: \$HATS_DIR/usage.json)

Global flags:
  --no-color           Disable colored output for this invocation
  --json               Emit JSON for commands that support structured output
  --verbose, -v        Print resolution details to stderr
  --debug, -vv         Print verbose details plus lower-level paths/args

Config: $HATS_CONFIG
EOF
}

# ── Main ─────────────────────────────────────────────────────────

_migrate_legacy_default

# Parse global flags before provider/command dispatch. Preserve harness flags
# after the argument separator.
HATS_NO_COLOR="${HATS_NO_COLOR:-0}"
HATS_JSON="${HATS_JSON:-0}"
HATS_VERBOSE="${HATS_VERBOSE:-0}"
args=()
for a in "$@"; do
  case "$a" in
    --)         args+=("$@"); break ;;
    --no-color) HATS_NO_COLOR=1 ;;
    --json)     HATS_JSON=1 ;;
    --verbose|-v) HATS_VERBOSE=1 ;;
    --debug|-vv)  HATS_VERBOSE=2 ;;
    *) args+=("$a") ;;
  esac
  shift
done
set -- "${args[@]+"${args[@]}"}"
export HATS_NO_COLOR HATS_JSON HATS_VERBOSE

provider_candidate="${1:-}"
provider_explicit=0
if _is_supported_provider "$provider_candidate"; then
  _configure_provider "$provider_candidate"
  provider_explicit=1
  shift
else
  _configure_provider "claude"
fi

_require_provider_prefix() {
  [ "$provider_explicit" -eq 1 ] && return 0
  local cmd="${1:-command}"
  die "Provider required for '$cmd'. Use 'hats claude $cmd', 'hats codex $cmd', 'hats kimi $cmd', 'hats kimi-cli $cmd', or 'hats opencode $cmd'."
}

case "${1:-}" in
  init)
    if [ "$provider_explicit" -eq 1 ]; then
      cmd_init
    else
      shift; cmd_universal_init "$@"
    fi
    ;;
  add)
    if [ "$provider_explicit" -eq 1 ]; then
      shift; cmd_add "$@"
    else
      shift; cmd_universal_add "$@"
    fi
    ;;
  remove|rm)        _require_provider_prefix "${1:-remove}"; cmd_remove "${2:-}" ;;
  rename|mv)        _require_provider_prefix "${1:-rename}"; cmd_rename "${2:-}" "${3:-}" ;;
  list|ls)
    if [ "$provider_explicit" -eq 1 ]; then
      shift; cmd_list "$@"
    else
      shift; cmd_universal_list "$@"
    fi
    ;;
  swap)
    if [ "$provider_explicit" -eq 1 ]; then
      shift; cmd_swap "$@"
    else
      shift; cmd_universal_swap "$@"
    fi
    ;;
  flip)             shift; cmd_flip "$@" ;;
  default)
    if [ "$provider_explicit" -eq 1 ]; then
      cmd_default "${2:-}"
    else
      shift; cmd_universal_default "$@"
    fi
    ;;
  link)             _require_provider_prefix link; cmd_link "${2:-}" "${3:-}" ;;
  unlink)           _require_provider_prefix unlink; cmd_unlink "${2:-}" "${3:-}" ;;
  status)           _require_provider_prefix status; cmd_status "${2:-}" ;;
  shell-init)
    if [ "$provider_explicit" -eq 1 ]; then
      shift; cmd_shell_init "$@"
    else
      cmd_universal_shell_init "$@"
    fi
    ;;
  fix)
    _require_provider_prefix fix
    if [ "${HATS_JSON:-0}" = "1" ]; then
      cmd_fix
    else
      cmd_fix | _colorize_stream
      exit "${PIPESTATUS[0]}"
    fi
    ;;
  doctor)
    if [ "$provider_explicit" -eq 1 ]; then
      shift
      case "$CURRENT_PROVIDER" in
        kimi)     cmd_kimi_doctor "$@" | _colorize_stream ;;
        kimi-cli) cmd_kimi_cli_doctor "$@" | _colorize_stream ;;
        *)        cmd_doctor "$@" | _colorize_stream ;;
      esac
      exit "${PIPESTATUS[0]}"
    else
      shift
      cmd_universal_doctor "$@" | _colorize_stream
      exit "${PIPESTATUS[0]}"
    fi
    ;;
  verify)           _require_provider_prefix verify; shift; cmd_verify "$@" | _colorize_stream; exit "${PIPESTATUS[0]}" ;;
  refresh)          _require_provider_prefix refresh; shift; cmd_refresh "$@" ;;
  ensure-mcp)       _require_provider_prefix ensure-mcp; shift; cmd_ensure_mcp "$@" ;;
  _foundry-run)
    _require_provider_prefix _foundry-run
    shift
    [[ "$#" -ge 3 && "$2" = -- ]] || die "Foundry launcher requires an account and a command after --."
    _validate_name "$1"
    foundry_dir=$(_account_dir "$1")
    shift 2
    _is_foundry_account "$foundry_dir" || die "Foundry account not found."
    _run_foundry_command "$foundry_dir" "$foundry_dir" "$@"
    ;;
  headless)         _require_provider_prefix headless; shift; cmd_headless "$@" ;;
  cron)
    case "${2:-}" in
      install|uninstall|status)
        shift
        cmd_cron_install "$@"
        ;;
      *)
        if [ "$provider_explicit" -eq 1 ]; then
          cmd_cron
        else
          cmd_universal_cron
        fi
        ;;
    esac
    ;;
  completion)       cmd_completion "${2:-}" ;;
  providers)        cmd_providers ;;
  audit)            shift; cmd_audit "$@" ;;
  alt-transport)    shift; cmd_alt_transport "$@" ;;
  usage)            shift; cmd_usage "$@" ;;
  shared)           shift; cmd_shared "$@" ;;
  export)           _require_provider_prefix export; shift; cmd_export "$@" ;;
  import)           _require_provider_prefix import; shift; cmd_import "$@" ;;
  rotation)         shift; cmd_rotation "$@" ;;
  fetch-key)
    _require_provider_prefix fetch-key
    shift
    case "$CURRENT_PROVIDER" in
      kimi)     cmd_kimi fetch-key "$@" ;;
      kimi-cli) cmd_kimi_cli fetch-key "$@" ;;
      *)        die "fetch-key is only supported for hats kimi or hats kimi-cli" ;;
    esac
    ;;
  sessions)
    # Live per-account session count (authoritative concurrency gate signal).
    # kimi-cli-scoped; cmd_sessions inline-guards other providers. Inline guard
    # keeps the dispatcher fleet-symmetric (mirrors pin-schema) — no
    # case-on-CURRENT_PROVIDER arm-set for a kimi-cli-only command.
    _require_provider_prefix sessions
    shift
    cmd_sessions "$@"
    ;;
  pin-schema)
    # MSH-647 F-3b — `hats codex pin-schema` regenerates the pinned v2 app-server
    # schema bundle (canonical diff-target for cursus.codex.schema_drift doctor
    # check). codex-only; no other provider has an app-server schema to pin.
    # Intentionally NOT a case-on-CURRENT_PROVIDER (fleet-symmetry-check would
    # FAIL on a codex-only arm-set without a claude counterpart) — inline guard
    # keeps the dispatcher symmetric while preserving codex-only semantics.
    _require_provider_prefix pin-schema
    shift
    [ "$CURRENT_PROVIDER" = "codex" ] \
      || die "pin-schema is only supported for hats codex (codex app-server v2 JSON schema)"
    cmd_codex_pin_schema "$@"
    ;;
  _approve_key)     _require_provider_prefix _approve_key; shift; [ "$CURRENT_PROVIDER" = "kimi" ] || die "_approve_key is only supported for hats kimi"; _configure_provider "claude"; cmd_kimi _approve_key "$@" ;;
  infisical)        shift; cmd_infisical "$@" ;;
  kimi)             _require_provider_prefix kimi; shift; cmd_kimi "$@" ;;
  kimi-cli)         _require_provider_prefix kimi-cli; shift; cmd_kimi_cli "$@" ;;
  version|-v|--version) cmd_version ;;
  help|-h|--help|"") cmd_help ;;
  *)
    die "Unknown command: $1. Run 'hats help' for usage."
    ;;
esac
exit
}
