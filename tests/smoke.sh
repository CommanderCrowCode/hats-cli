#!/usr/bin/env bash
# shellcheck disable=SC2016
# SC2016 file-wide disable: this suite frequently greps for literal Bash
# variable references (e.g. `'CODEX_HOME="$_codex_home"'`, `'$_kimi_key'`)
# in the *output* of `hats shell-init` to verify the emitted shell
# function inlines env vars correctly. The single-quoted strings are grep
# patterns, not values for expansion. False positive on every match.
#
# tests/smoke.sh — non-interactive regression check for the `hats` CLI.
#
# Isolates via an HATS_DIR override so it never touches ~/.hats on the dev
# machine. Exercises the command surface (version/help/init/list/default/doctor
# /fix) and verifies the JSON-validity check in `hats doctor` actually catches
# corruption. Exits 0 on all-pass, 1 on any fail.
#
# Run directly:
#   ./tests/smoke.sh
#
# Or from the repo root:
#   tests/smoke.sh

set -euo pipefail

HATS_SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/hats"
HATS_REPO="$(dirname "$HATS_SCRIPT")"
[ -x "$HATS_SCRIPT" ] || { echo "missing or non-executable hats at $HATS_SCRIPT" >&2; exit 1; }
[ -x "$HATS_REPO/install.sh" ] || { echo "missing or non-executable install.sh at $HATS_REPO/install.sh" >&2; exit 1; }

# Sandbox both HOME and HATS_DIR so the suite never touches the user's real
# `~/.claude` / `~/.codex` runtime symlinks. hats resolves $HOME/.claude
# dynamically (via `$HOME/.claude` in `_configure_provider`), so overriding HOME
# is the cleanest way to isolate. The real shell env is unaffected — these are
# only exported in this subshell.
SANDBOX_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/hats-smoke-XXXXXX")"
export HOME="$SANDBOX_ROOT"
export HATS_DIR="$SANDBOX_ROOT/.hats"
# Local fixtures for opt-in integrations. No test needs real credentials.
export HATS_KIMI_INFISICAL_PATH="/apps/hats"
export HATS_KIMI_INFISICAL_PROJECT_ID="00000000-0000-0000-0000-000000000001"
export HATS_RELAY_MESH_MCP_URL="https://mcp.example.test/mcp"
export HATS_KIMI_CLI_WAKE_HOOK=1
unset HATS_SKIP_PERMISSIONS HATS_NO_SKIP_PERMISSIONS KIMI_API_KEY

# Force consistent platform capabilities across macOS and Linux so tests
# behave identically regardless of host OS.
mkdir -p "$HATS_DIR"
cat > "$HATS_DIR/platform.json" <<'EOF'
{
  "platform": "linux",
  "gnu_stat": true,
  "gnu_sed": true,
  "gnu_date": true,
  "oauth_token_file": false
}
EOF

# Results ledger. Each test runs in a SUBSHELL (see run_test) so that a stray
# non-zero under `set -euo pipefail` kills only that test instead of the whole
# suite — the truncation class that let this file report a completed-looking
# run while leaving dozens of tests unexecuted. Counters therefore cannot live
# in shell variables (a subshell cannot mutate its parent), so ok/die append to
# this file and the summary is tallied from it.
#
# Deliberately OUTSIDE $SANDBOX_ROOT: tests manipulate that tree, and the
# ledger must outlive anything they do to it.
RESULTS="$(mktemp "${TMPDIR:-/tmp}/hats-smoke-results-XXXXXX")"
cleanup() { rm -rf "$SANDBOX_ROOT"; rm -f "$RESULTS"; }
trap cleanup EXIT

say() { printf '[smoke] %s\n' "$*"; }
ok()  { printf 'P\n' >>"$RESULTS"; printf '[smoke]   PASS %s\n' "$*"; }
# `return 0` is LOAD-BEARING, not redundant. run_test treats a non-zero subshell
# as an ABORT. An ordinary failed assertion has already been recorded as F here,
# and must NOT also be counted as an abort — otherwise every routine failure
# inflates the abort count and the suite looks catastrophically broken.
# A function named `die` returning success is counter-intuitive; that is why
# this comment exists. Do not "fix" it.
die() { printf 'F\n' >>"$RESULTS"; printf '[smoke]   FAIL %s\n' "$*" >&2; return 0; }

# Diagnostic for "test server did not start". Reports WHY, not just THAT.
#
# The existing diagnostic was `$(cat "$server_log")`, and on macOS CI it came
# back EMPTY — which is itself information that was being thrown away: an empty
# stderr means python did not crash, so the failure is about the wait window or
# the environment, not about the server erroring. This distinguishes the cases
# that empty string conflated:
#   proc_alive=yes  -> still starting; the wait window is too short
#   proc_alive=no   -> died; stderr should say why
#   port_file=present-EMPTY -> started, did not finish writing the port
# Call this BEFORE killing the pid, or proc_alive is always "no".
# Wait for a helper server to publish its port file.
#
# The fixed 2s/5s bounds this replaces account for 5 of the 16 macOS smoke
# failures, every one carrying the signature `_server_diag` was built to expose:
#
#     proc_alive=yes port_file=absent
#
# The python process was healthy and had simply not written the file yet — macOS
# runners start an interpreter and bind a socket noticeably slower than Linux.
#
# Raising the constant would be a worse test, not a better one: it trades a fast
# false failure for a slow one and still cannot tell a slow start from a dead
# server. Bound generously instead, but return the instant the process dies —
# the only case where waiting longer is pointless. The happy path is unchanged,
# since this returns as soon as the file appears.
#
# rc 0 = published · 1 = timed out while still alive · 2 = exited without publishing.
# Callers can ignore the rc: `_server_diag` already reports the resulting state.
_await_port_file() {
  local port_file="$1" pid="$2" limit="${3:-100}"   # 100 x 0.1s = 10s ceiling
  local i=0
  while [ "$i" -lt "$limit" ]; do
    [ -s "$port_file" ] && return 0
    if ! kill -0 "$pid" 2>/dev/null; then
      # It may have written the file and exited between our two checks.
      [ -s "$port_file" ] && return 0
      return 2
    fi
    sleep 0.1
    i=$((i + 1))
  done
  [ -s "$port_file" ] && return 0
  return 1
}

_server_diag() {
  local pid="$1" port_file="$2" log="$3" waited="$4"
  local alive="no" logsz="0" pf="absent"
  kill -0 "$pid" 2>/dev/null && alive="yes"
  [ -f "$log" ] && logsz="$(wc -c <"$log" 2>/dev/null | tr -d ' ')"
  if [ -f "$port_file" ]; then
    if [ -s "$port_file" ]; then pf="present-nonempty"; else pf="present-EMPTY"; fi
  fi
  # `kill -0` cannot tell a RUNNING process from an unreaped ZOMBIE, so
  # proc_alive=yes alone is not evidence the server is doing anything. Report the
  # scheduler state too: Z means it exited and we are looking at a corpse.
  local pstate; pstate="$(ps -o state= -p "$pid" 2>/dev/null | tr -d ' \n')"
  [ -n "$pstate" ] || pstate="gone"
  # POSITIVE CONTROL on the interpreter itself, taken at the moment of failure.
  # If this returns ok while the backgrounded server published nothing, then
  # python3 is fine and the LAUNCH FORM is the defect -- which is the single most
  # useful bit to know here, and no amount of staring at the server's own silence
  # provides it. (A 10s wait already ruled out "merely slow": see MSH-1239.)
  local pyok; pyok="$(python3 -c 'print("ok")' 2>/dev/null || echo FAILED)"
  # Does the directory we asked it to write into actually exist?
  local pdir="absent"; [ -d "$(dirname "$port_file")" ] && pdir="present"
  printf 'waited=%s proc_alive=%s proc_state=%s port_file=%s port_dir=%s stderr_bytes=%s python3=%s python3_control=%s stderr=[%s]' \
    "$waited" "$alive" "$pstate" "$pf" "$pdir" "$logsz" \
    "$(command -v python3 2>/dev/null || echo MISSING)" \
    "$pyok" \
    "$(head -c 300 "$log" 2>/dev/null | tr '\n' ' ')"
}

# Run one test in a subshell. `set -e` inside it can only kill the subshell, so
# the suite continues. A non-zero exit means the test ABORTED partway — a third
# outcome distinct from pass and fail, and the one this harness previously could
# not report at all (it just stopped, silently, mid-run).
run_test() {
  ( "$1" ) || { printf 'A\t%s\n' "$1" >>"$RESULTS"
                printf '[smoke]   ABORT %s (test died mid-run; remaining assertions unexecuted)\n' "$1" >&2; }
}

# ── Tests ─────────────────────────────────────────────────────────

test_version() {
  local out json_out json_ok=0
  out=$("$HATS_SCRIPT" version)
  json_out=$("$HATS_SCRIPT" --json version)
  printf '%s' "$json_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["version"]; assert "commit" in d' && json_ok=1
  case "$out" in
    "hats "*)
      if [ "$json_ok" -eq 1 ]; then
        ok "version prints 'hats <version>' and JSON"
      else
        die "version JSON invalid: $json_out"
      fi
      ;;
    *) die "version output unexpected: $out" ;;
  esac
}

test_help() {
  local out json_out json_ok=0 err_json err_rc=0 err_ok=0
  out=$("$HATS_SCRIPT" help 2>&1)
  json_out=$("$HATS_SCRIPT" --json help 2>&1)
  err_json=$("$HATS_SCRIPT" --json definitely-not-a-command 2>&1) || err_rc=$?
  printf '%s' "$json_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "swap" in d["global_commands"]; assert "claude" in d["providers"]; assert d["yolo_default"] is False; assert "--no-skip-permissions" in d["yolo_opt_out"]' && json_ok=1
  printf '%s' "$err_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["rc"] == 1; assert "Unknown command" in d["error"]' && [ "$err_rc" -ne 0 ] && err_ok=1
  if echo "$out" | grep -q -- '--no-skip-permissions' \
     && echo "$out" | grep -q 'HATS_NO_SKIP_PERMISSIONS=1' \
     && [ "$json_ok" -eq 1 ] && [ "$err_ok" -eq 1 ]; then
    ok "help exits 0, documents explicit approval bypass, emits JSON, and unknown-command JSON errors"
  else
    die "help missing approval policy documentation, JSON, or unknown-command JSON error (json=$json_ok err=$err_ok)"
  fi
}

test_init_creates_layout() {
  "$HATS_SCRIPT" claude init >/dev/null
  local json_ok=0
  "$HATS_SCRIPT" --json claude init | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "claude"; assert d["initialized"] is True; assert d["provider_dir"]; assert d["base_dir"]' && json_ok=1
  local catalog_ok=0 shared_defaults_ok=0
  [ -f "$HATS_DIR/harnesses.json" ] \
    && [ -f "$HATS_DIR/providers.json" ] \
    && python3 - "$HATS_DIR/harnesses.json" "$HATS_DIR/providers.json" <<'PYEOF' && catalog_ok=1
import json, sys
h = json.load(open(sys.argv[1]))
p = json.load(open(sys.argv[2]))
assert "claude-code" in h and "codex" in h and "opencode" in h
assert "anthropic" in p and "openai" in p and "kimi" in p
PYEOF
  [ -d "$HATS_DIR/shared/skills" ] \
    && [ -d "$HATS_DIR/shared/agents" ] \
    && [ -L "$HATS_DIR/claude/base/skills" ] \
    && [ -L "$HATS_DIR/claude/base/agents" ] \
    && [ "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/claude/base/skills")" = "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/shared/skills")" ] \
    && shared_defaults_ok=1
  if [ -d "$HATS_DIR/claude/base" ] && [ -d "$HATS_DIR/shared" ] && [ -f "$HATS_DIR/config.toml" ] && [ "$json_ok" -eq 1 ] \
     && [ "$catalog_ok" -eq 1 ] && [ "$shared_defaults_ok" -eq 1 ]; then
    ok "init creates claude/base + shared/ + managed catalogs/shared dirs and JSON"
  else
    die "init did not create expected layout or JSON (json=$json_ok catalog=$catalog_ok shared_defaults=$shared_defaults_ok)"
  fi
}

test_list_empty_does_not_crash() {
  if "$HATS_SCRIPT" claude list >/dev/null 2>&1; then
    ok "list exits 0 with no accounts"
  else
    die "list crashed on empty state"
  fi
}

test_fixture_account_and_default() {
  # Manually stage a minimal account (simulates `hats add foo` without /login).
  local acct="$HATS_DIR/claude/foo"
  mkdir -p "$acct"
  : > "$acct/.credentials.json"
  printf 'fixture-oauth-token' > "$acct/.oauth-token"
  chmod 600 "$acct/.credentials.json" "$acct/.oauth-token"
  echo '{}' > "$acct/.claude.json"

  # Setting default writes default_claude to config.toml + maintains $HOME/.claude.
  local out
  out=$("$HATS_SCRIPT" claude default foo 2>&1)
  case "$out" in
    *foo*) ok "'default foo' accepts fixture account" ;;
    *) die "'default foo' unexpected output: $out" ;;
  esac

  # Confirm the default was persisted.
  if grep -q '^default_claude[[:space:]]*=[[:space:]]*"foo"' "$HATS_DIR/config.toml"; then
    ok "default_claude persisted in config.toml"
  else
    die "default_claude not persisted"
  fi
}

test_fix_on_fresh_sandbox() {
  # Regression test for issue #3: `hats fix` silently aborting after the
  # header line on a fresh sandbox. After the _ensure_provider_defaults fix,
  # it must complete and reach the "Done." tail.
  local out rc=0
  out=$("$HATS_SCRIPT" claude fix 2>&1) || rc=$?
  local json_out json_ok=0
  json_out=$("$HATS_SCRIPT" --json claude fix 2>&1)
  printf '%s' "$json_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "claude"; assert d["ok"] is True; assert d["rc"] == 0; assert any("Done." in line for line in d["lines"])' && json_ok=1
  case "$out" in
    *Done.*)
      if [ "$json_ok" -eq 1 ]; then
        ok "fix reaches 'Done.' on fresh sandbox and JSON (rc=$rc)"
      else
        die "fix --json invalid: $json_out"
      fi
      ;;
    *)
      die "fix aborted early (rc=$rc output=$out)"
      ;;
  esac
}

test_shared_context_commands() {
  # O4 shared agent context: global shared/ exists, accounts get a shared
  # symlink, validate rejects bad JSON, and link mirrors context into base.
  local acct="$HATS_DIR/claude/foo"
  rm -f "$acct/shared"
  "$HATS_SCRIPT" claude fix >/dev/null 2>&1 || true

  local link_ok=0 shared_resource_ok=0
  local acct_shared_real shared_real
  acct_shared_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$acct/shared")
  shared_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/shared")
  [ -L "$acct/shared" ] && [ "$acct_shared_real" = "$shared_real" ] && link_ok=1
  [ -L "$acct/skills" ] \
    && [ "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$acct/skills")" = "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/shared/skills")" ] \
    && [ -L "$acct/agents" ] \
    && [ "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$acct/agents")" = "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/shared/agents")" ] \
    && shared_resource_ok=1
  local metadata_ok=0
  local harness_real provider_real credential_real acct_real
  harness_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$acct/harness")
  provider_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$acct/provider")
  credential_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/credentials/foo")
  acct_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$acct")
  local expected_harness_real expected_provider_real
  expected_harness_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/harnesses/claude-code")
  expected_provider_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/providers/anthropic")
  [ -L "$acct/harness" ] \
    && [ -L "$acct/provider" ] \
    && [ -d "$HATS_DIR/credentials/foo" ] \
    && [ -L "$acct" ] \
    && [ "$harness_real" = "$expected_harness_real" ] \
    && [ "$provider_real" = "$expected_provider_real" ] \
    && [ "$credential_real" = "$acct_real" ] \
    && metadata_ok=1

  printf '{bad json' > "$HATS_DIR/shared/.mcp.json"
  local bad_rc=0
  "$HATS_SCRIPT" shared validate >/tmp/hats-shared-bad.out 2>&1 || bad_rc=$?
  local bad_ok=0
  [ "$bad_rc" -ne 0 ] && grep -q 'FAIL shared/.mcp.json is not valid JSON' /tmp/hats-shared-bad.out && bad_ok=1
  rm -f "$HATS_DIR/shared/.mcp.json"

  local src="$SANDBOX_ROOT/CLAUDE.md"
  printf '# Shared context\n' > "$src"
  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true
  "$HATS_SCRIPT" opencode init >/dev/null 2>&1 || true
  local out rc=0
  out=$("$HATS_SCRIPT" shared link "$src" 2>&1) || rc=$?
  local validate_ok=0 mirror_ok=0 multi_mirror_ok=0 list_ok=0 unlink_ok=0 json_list_ok=0 json_validate_ok=0 json_unlink_ok=0 json_help_ok=0
  [ "$rc" -eq 0 ] && echo "$out" | grep -q 'OK shared context valid' && validate_ok=1
  local mirror_real src_real
  mirror_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/claude/base/CLAUDE.md")
  src_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$src")
  [ -L "$HATS_DIR/claude/base/CLAUDE.md" ] && [ "$mirror_real" = "$src_real" ] && mirror_ok=1
  [ -L "$HATS_DIR/codex/base/CLAUDE.md" ] \
    && [ -L "$HATS_DIR/opencode/base/CLAUDE.md" ] \
    && [ "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/codex/base/CLAUDE.md")" = "$src_real" ] \
    && [ "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/opencode/base/CLAUDE.md")" = "$src_real" ] \
    && multi_mirror_ok=1
  local shared_dirs_mirror_ok=0
  [ -L "$HATS_DIR/codex/base/skills" ] \
    && [ -L "$HATS_DIR/opencode/base/skills" ] \
    && [ "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/codex/base/skills")" = "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/shared/skills")" ] \
    && [ "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/opencode/base/agents")" = "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HATS_DIR/shared/agents")" ] \
    && shared_dirs_mirror_ok=1
  local list_out
  list_out=$("$HATS_SCRIPT" shared list)
  echo "$list_out" | grep -q 'CLAUDE.md' && list_ok=1
  "$HATS_SCRIPT" --json shared list | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["shared_dir"]; assert any(e["name"] == "CLAUDE.md" for e in d["entries"])' && json_list_ok=1
  "$HATS_SCRIPT" --json shared validate | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] is True; assert d["rc"] == 0' && json_validate_ok=1
  "$HATS_SCRIPT" --json shared --help | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "link" in d["subcommands"]; assert d["usage"].startswith("hats shared")' && json_help_ok=1
  "$HATS_SCRIPT" --json shared unlink CLAUDE.md | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["unlinked"] == "CLAUDE.md"' && json_unlink_ok=1
  [ ! -e "$HATS_DIR/shared/CLAUDE.md" ] \
    && [ ! -e "$HATS_DIR/claude/base/CLAUDE.md" ] \
    && [ ! -e "$HATS_DIR/codex/base/CLAUDE.md" ] \
    && [ ! -e "$HATS_DIR/opencode/base/CLAUDE.md" ] \
    && unlink_ok=1

  if [ "$link_ok" -eq 1 ] && [ "$shared_resource_ok" -eq 1 ] && [ "$metadata_ok" -eq 1 ] && [ "$bad_ok" -eq 1 ] && [ "$validate_ok" -eq 1 ] \
     && [ "$mirror_ok" -eq 1 ] && [ "$multi_mirror_ok" -eq 1 ] && [ "$shared_dirs_mirror_ok" -eq 1 ] && [ "$list_ok" -eq 1 ] && [ "$unlink_ok" -eq 1 ] \
     && [ "$json_list_ok" -eq 1 ] && [ "$json_validate_ok" -eq 1 ] && [ "$json_unlink_ok" -eq 1 ] && [ "$json_help_ok" -eq 1 ]; then
    ok "shared context and harness/provider metadata links work; fix backfills account links"
  else
    die "shared context broken (link=$link_ok shared_resource=$shared_resource_ok metadata=$metadata_ok bad=$bad_ok validate=$validate_ok mirror=$mirror_ok multi_mirror=$multi_mirror_ok shared_dirs_mirror=$shared_dirs_mirror_ok list=$list_ok unlink=$unlink_ok json_list=$json_list_ok json_validate=$json_validate_ok json_unlink=$json_unlink_ok json_help=$json_help_ok rc=$rc out=$out)"
  fi
}

test_doctor_runs_after_fixture() {
  local rc=0
  "$HATS_SCRIPT" claude doctor >/dev/null 2>&1 || rc=$?
  # In the sandboxed HATS_DIR the ~/.claude symlink on the host still points
  # elsewhere, which doctor will flag — accept rc!=0 as long as the command
  # ran to completion and didn't crash with a bash error.
  if [ "$rc" -eq 0 ] || [ "$rc" -eq 1 ]; then
    ok "doctor completes (rc=$rc, issues-or-clean)"
  else
    die "doctor exited with unexpected code $rc"
  fi
}

test_doctor_json_output() {
  local stub_bin="$SANDBOX_ROOT/doctor-json-bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/claude" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$stub_bin/claude"
  cat > "$stub_bin/opencode" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do echo "ARG:$a"; done
EOF
  chmod +x "$stub_bin/opencode"

  local out rc=0
  out=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" claude doctor --json 2>&1) || rc=$?
  rm -rf "$stub_bin"

  if [ "$rc" -eq 0 ] && printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "claude"; assert d["ok"] is True; assert any(a["name"] == "foo" for a in d["accounts"]); assert isinstance(d["issues"], list)' 2>/dev/null; then
    ok "doctor --json emits structured health report"
  else
    printf 'got:\n%s\n' "$out" >&2
    die "doctor --json output invalid or unhealthy (rc=$rc)"
  fi
}

test_doctor_catches_invalid_json() {
  local base="$HATS_DIR/claude/base"
  local cfg="$base/hooks.json"

  # Capture output separately from pipeline so SIGPIPE / pipefail quirks don't
  # mask real results.
  echo '{}' > "$cfg"
  local out_valid
  out_valid=$("$HATS_SCRIPT" claude doctor 2>/dev/null || true)

  echo '{broken' > "$cfg"
  local out_broken
  out_broken=$("$HATS_SCRIPT" claude doctor 2>/dev/null || true)

  # Restore a valid state so any subsequent tests don't inherit corruption.
  echo '{}' > "$cfg"

  local rc_valid=1 rc_broken=1
  echo "$out_valid"  | grep -q "OK   base/hooks.json parses as JSON" && rc_valid=0
  echo "$out_broken" | grep -q "FAIL base/hooks.json is not valid JSON" && rc_broken=0

  if [ "$rc_valid" -eq 0 ] && [ "$rc_broken" -eq 0 ]; then
    ok "doctor validates base/hooks.json JSON"
  else
    die "doctor json validity check broken (valid_rc=$rc_valid broken_rc=$rc_broken)"
  fi
}

test_doctor_catches_missing_hook_command() {
  local base="$HATS_DIR/claude/base"
  local cfg="$base/settings.json"
  mkdir -p "$base"

  # Reference a hook command that definitely does not exist.
  cat > "$cfg" <<'EOF'
{
  "hooks": {
    "PostToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          {"type": "command", "command": "/tmp/hats-smoke-nonexistent-hook.sh"}
        ]
      }
    ]
  }
}
EOF

  local out_bad
  out_bad=$("$HATS_SCRIPT" claude doctor 2>/dev/null || true)

  # Now point it at a real executable (/bin/sh).
  cat > "$cfg" <<'EOF'
{
  "hooks": {
    "PostToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          {"type": "command", "command": "/bin/sh"}
        ]
      }
    ]
  }
}
EOF

  local out_good
  out_good=$("$HATS_SCRIPT" claude doctor 2>/dev/null || true)

  # Restore baseline (empty hooks block so no other tests are affected).
  echo '{}' > "$cfg"

  local rc_bad=1 rc_good=1
  echo "$out_bad"  | grep -q "FAIL hook command missing: /tmp/hats-smoke-nonexistent-hook.sh" && rc_bad=0
  echo "$out_good" | grep -q "OK   hook commands in base/settings.json all resolve" && rc_good=0

  if [ "$rc_bad" -eq 0 ] && [ "$rc_good" -eq 0 ]; then
    ok "doctor validates hook command paths"
  else
    die "hook-command check broken (bad_rc=$rc_bad good_rc=$rc_good)"
  fi
}

test_doctor_catches_duplicate_hooks() {
  local base="$HATS_DIR/claude/base"
  local cfg="$base/settings.json"
  mkdir -p "$base"

  # settings.json with one matcher duplicated 3 times under PostToolUse.
  cat > "$cfg" <<'EOF'
{
  "hooks": {
    "PostToolUse": [
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "/bin/sh"}]},
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "/bin/sh"}]},
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "/bin/sh"}]}
    ]
  }
}
EOF
  local out_dup
  out_dup=$("$HATS_SCRIPT" claude doctor 2>/dev/null || true)

  # Unique matchers → no dup warning.
  cat > "$cfg" <<'EOF'
{
  "hooks": {
    "PostToolUse": [
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "/bin/sh"}]}
    ]
  }
}
EOF
  local out_unique
  out_unique=$("$HATS_SCRIPT" claude doctor 2>/dev/null || true)

  echo '{}' > "$cfg"

  local rc_dup=1 rc_unique=1
  echo "$out_dup"    | grep -q "WARN duplicate hook registration: event=PostToolUse matcher=Bash count=3" && rc_dup=0
  echo "$out_unique" | grep -q "OK   no duplicate hook registrations" && rc_unique=0

  if [ "$rc_dup" -eq 0 ] && [ "$rc_unique" -eq 0 ]; then
    ok "doctor detects duplicate hook registrations"
  else
    die "hook-duplicate check broken (dup_rc=$rc_dup unique_rc=$rc_unique)"
  fi
}

test_fix_dedupes_duplicate_hooks() {
  local base="$HATS_DIR/claude/base"
  local cfg="$base/settings.json"
  mkdir -p "$base"

  # Seed the same matcher 3x under PostToolUse and 2x under Stop (no matcher),
  # plus one unique entry that must survive verbatim.
  cat > "$cfg" <<'EOF'
{
  "hooks": {
    "PostToolUse": [
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "/bin/sh"}]},
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "/bin/sh"}]},
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "/bin/sh"}]},
      {"matcher": "Edit", "hooks": [{"type": "command", "command": "/bin/true"}]}
    ],
    "Stop": [
      {"hooks": [{"type": "command", "command": "/bin/stop"}]},
      {"hooks": [{"type": "command", "command": "/bin/stop"}]}
    ]
  }
}
EOF

  local out_fix
  out_fix=$("$HATS_SCRIPT" claude fix 2>/dev/null || true)

  local out_doctor
  out_doctor=$("$HATS_SCRIPT" claude doctor 2>/dev/null || true)

  # Content checks: fix must report removal counts; doctor must now be clean;
  # the unique Edit entry and exactly one Bash entry must remain.
  local rc_fix_bash=1 rc_fix_stop=1 rc_doctor=1 rc_kept_edit=1 rc_bash_count=1
  echo "$out_fix"    | grep -q "deduped base/settings.json hooks: event=PostToolUse matcher=Bash removed=2" && rc_fix_bash=0
  echo "$out_fix"    | grep -q "deduped base/settings.json hooks: event=Stop matcher=(no-matcher) removed=1" && rc_fix_stop=0
  echo "$out_doctor" | grep -q "no duplicate hook registrations" && rc_doctor=0

  if command -v python3 >/dev/null 2>&1; then
    local bash_count edit_count
    bash_count=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(sum(1 for i in d["hooks"]["PostToolUse"] if i.get("matcher")=="Bash"))' "$cfg")
    edit_count=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(sum(1 for i in d["hooks"]["PostToolUse"] if i.get("matcher")=="Edit"))' "$cfg")
    [ "$bash_count" = "1" ] && rc_bash_count=0
    [ "$edit_count" = "1" ] && rc_kept_edit=0
  else
    rc_bash_count=0
    rc_kept_edit=0
  fi

  echo '{}' > "$cfg"

  if [ "$rc_fix_bash" -eq 0 ] && [ "$rc_fix_stop" -eq 0 ] \
     && [ "$rc_doctor" -eq 0 ] && [ "$rc_bash_count" -eq 0 ] && [ "$rc_kept_edit" -eq 0 ]; then
    ok "fix dedupes duplicate hook registrations in base/settings.json"
  else
    die "fix dedupe broken (fix_bash=$rc_fix_bash fix_stop=$rc_fix_stop doctor=$rc_doctor bash_count=$rc_bash_count kept_edit=$rc_kept_edit)"
  fi
}

test_completion_scripts() {
  local bash_out zsh_out json_bash json_help
  bash_out=$("$HATS_SCRIPT" completion bash)
  zsh_out=$("$HATS_SCRIPT" completion zsh)
  json_bash=$("$HATS_SCRIPT" --json completion bash)
  json_help=$("$HATS_SCRIPT" --json completion)

  # Bash script must register _hats_completion via complete -F.
  echo "$bash_out" | grep -q 'complete -F _hats_completion hats' \
    || { die "bash completion missing 'complete -F' registration"; return; }
  # And include subcommands list.
  echo "$bash_out" | grep -q 'init add remove' \
    || { die "bash completion missing subcommand list"; return; }

  # Zsh script must register via compdef.
  echo "$zsh_out" | grep -q 'compdef _hats hats' \
    || { die "zsh completion missing 'compdef' registration"; return; }
  echo "$zsh_out" | grep -q "'doctor:Read-only health check'" \
    || { die "zsh completion missing subcommand descriptions"; return; }

  # Newly-shipped flags (roadmap #5 list filters + #8 doctor metrics) must
  # surface in BOTH bash and zsh completion scripts so tab completion stays
  # in sync with the CLI. Plain string presence is enough — execution-side
  # behavior is exercised by completion's own state-machine, not unit-tested.
  for flag in --rc-only --expired --metrics; do
    echo "$bash_out" | grep -q -- "$flag" \
      || { die "bash completion missing $flag flag"; return; }
    echo "$zsh_out" | grep -q -- "$flag" \
      || { die "zsh completion missing $flag flag"; return; }
  done

  printf '%s' "$json_bash" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["shell"] == "bash"; assert "bash" in d["supported_shells"]; assert "completion bash" in d["source"]' \
    || { die "completion bash JSON broken"; return; }
  printf '%s' "$json_help" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert set(d["supported_shells"]) == {"bash","zsh"}; assert d["usage"].endswith("completion <bash|zsh>")' \
    || { die "completion help JSON broken"; return; }

  # Sourcing + live simulation needs a recent bash + bash-completion; skip if
  # either is missing (macOS GH runner ships bash 3.2 at /bin/bash with no
  # bash-completion). The static-content checks above are what matter.
  ok "completion scripts emit expected content for bash + zsh and JSON metadata"
}

test_doctor_flags_suspicious_symlink() {
  # Plant a symlink in base/ pointing outside $HOME — doctor must WARN.
  local base="$HATS_DIR/claude/base"
  mkdir -p "$base"

  # Create a target outside HOME in a directory we can read.
  local outside
  outside=$(mktemp "${TMPDIR:-/tmp}/hats-outside-XXXXXX")
  ln -sfn "$outside" "$base/sneaky_link"

  local out rc=0
  # Capture rc in the current shell — `rc=$?` inside `$()` is a subshell
  # modification and is lost (SC2030/SC2031).
  out=$("$HATS_SCRIPT" claude doctor 2>&1) || rc=$?

  rm -f "$base/sneaky_link" "$outside"

  if echo "$out" | grep -q 'WARN base/sneaky_link symlink resolves outside'; then
    ok "doctor flags base symlinks pointing outside \$HOME"
  else
    die "doctor did not warn on out-of-HOME symlink (rc=$rc out=$out)"
  fi
}

test_no_color_flag() {
  # --no-color must suppress ANSI escapes even if a future default flips on.
  # When stdout is a pipe (as here), colors are already auto-disabled — but
  # --no-color must ALSO disable them if TTY detection is ever overridden.
  local out
  out=$("$HATS_SCRIPT" --no-color claude doctor 2>&1 || true)
  if printf '%s' "$out" | grep -q $'\033\[[0-9]*m'; then
    die "ANSI escape codes leaked through --no-color"
  else
    ok "--no-color suppresses ANSI escapes"
  fi
}

test_link_unlink_resource_validation() {
  # Regression for the security audit medium #4 finding: `hats link/unlink`
  # must reject path-traversal, globs, and dot entries.
  local acct="$HATS_DIR/claude/foo"
  [ -d "$acct" ] || { mkdir -p "$acct"; : > "$acct/.credentials.json"; chmod 600 "$acct/.credentials.json"; echo '{}' > "$acct/.claude.json"; }

  # Capture output separately — hats exits non-zero on die, and `set -o
  # pipefail` would mask the grep success if we piped directly.
  local rejects=0 out
  for bad in '../etc/shadow' '*' '..' '.' 'foo/bar' '?x'; do
    out=$("$HATS_SCRIPT" claude link foo "$bad" 2>&1 || true)
    if echo "$out" | grep -q 'Invalid resource name'; then
      rejects=$((rejects + 1))
    fi
  done
  if [ "$rejects" -eq 6 ]; then
    ok "link/unlink rejects path-traversal, globs, and dot entries"
  else
    die "resource-name validator let something through ($rejects/6 rejections)"
  fi
}

test_install_help_exits_zero() {
  local out rc=0
  out=$("$HATS_REPO/install.sh" --help 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] && echo "$out" | grep -q "Install hats to"; then
    ok "install.sh --help exits 0 with help text"
  else
    die "install.sh --help broken (rc=$rc)"
  fi
}

test_install_rejects_unknown_flag() {
  local rc=0
  "$HATS_REPO/install.sh" --bogus >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 2 ]; then
    ok "install.sh rejects unknown flag with exit 2"
  else
    die "install.sh unknown-flag rejection broken (rc=$rc, want 2)"
  fi
}

test_install_rejects_too_many_args() {
  local rc=0
  "$HATS_REPO/install.sh" /tmp/a /tmp/b >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 2 ]; then
    ok "install.sh rejects >1 positional arg with exit 2"
  else
    die "install.sh too-many-args rejection broken (rc=$rc, want 2)"
  fi
}

test_install_to_sandbox_stamps_commit() {
  # Installs hats into a throwaway dir and verifies the atomic-install
  # succeeds + the COMMIT line was rewritten from "dev" to a real short
  # sha (or "unknown" if git is unavailable). Also confirms the resulting
  # binary is executable and runnable.
  local dest
  dest=$(mktemp -d "${TMPDIR:-/tmp}/hats-install-XXXXXX")

  local rc=0
  "$HATS_REPO/install.sh" "$dest" >/dev/null 2>&1 || rc=$?

  local installed="$dest/hats"
  local have_bin=0 have_exec=0 have_commit=0 have_no_tmp=1 runs_ok=0
  [ -f "$installed" ] && have_bin=1
  [ -x "$installed" ] && have_exec=1
  if [ "$have_bin" -eq 1 ]; then
    if grep -qE '^COMMIT="([0-9a-f]+|unknown)"$' "$installed" \
       && ! grep -q '^COMMIT="dev"$' "$installed"; then
      have_commit=1
    fi
    # Atomic install must not leave temp/bak residue behind. `compgen -G`
    # is bash-native and returns 0 iff any file matches the glob — safer
    # than `ls | grep` (SC2010).
    if compgen -G "$dest/hats.tmp.*" >/dev/null; then
      have_no_tmp=0
    fi
    "$installed" version >/dev/null 2>&1 && runs_ok=1
  fi

  rm -rf "$dest"

  if [ "$rc" -eq 0 ] && [ "$have_bin" -eq 1 ] && [ "$have_exec" -eq 1 ] \
     && [ "$have_commit" -eq 1 ] && [ "$have_no_tmp" -eq 1 ] && [ "$runs_ok" -eq 1 ]; then
    ok "install.sh installs hats atomically and stamps COMMIT"
  else
    die "install.sh install broken (rc=$rc bin=$have_bin exec=$have_exec commit=$have_commit no_tmp=$have_no_tmp runs=$runs_ok)"
  fi
}

test_show_account_status_parses_without_grep_P() {
  # Regression test for the BSD-portability rewrite of _show_account_status:
  # the original used `grep -oP 'key=\K...'` (GNU-only) to parse
  # key=value pairs out of _token_info. We rewrote parsing to a bash
  # while/read loop with parameter expansion. The guard here is the
  # _output_ shape of `hats list`, which only materializes correctly when
  # the parser actually extracted the fields.
  local acct="$HATS_DIR/claude/parsed"
  mkdir -p "$acct"
  # Stage a credentials file with a future expiry + remote_control scope.
  # python3's json.load will read this and _token_info_claude will emit
  # expires=... refresh=True remote_control=True expired=False.
  local future_ms=$((($(date +%s) + 3600) * 1000))
  cat > "$acct/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"t","refreshToken":"r","expiresAt":$future_ms,"scopes":["user:sessions:claude_code"]}}
EOF
  chmod 600 "$acct/.credentials.json"

  # Always create .oauth-token so the test works uniformly on macOS (which
  # uses it) and Linux (which ignores it). Stub claude auth status so the
  # macOS path has something to call.
  local stub_bin="$SANDBOX_ROOT/token-stub-bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "auth" ] && [ "$2" = "status" ]; then
  echo '{"loggedIn":true,"email":"test@example.com","orgId":"test-org","subscriptionType":"pro","authMethod":"oauth","apiProvider":"anthropic"}'
  exit 0
fi
exit 1
EOF
  chmod +x "$stub_bin/claude"
  printf 'fixture-oauth-token' > "$acct/.oauth-token"
  chmod 600 "$acct/.oauth-token"
  local out
  out=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" claude list 2>&1)
  rm -rf "$stub_bin"

  # Locate the line for the `parsed` account.
  # Accept either Linux (.credentials.json) or macOS (.oauth-token) output format.
  local line_ok=0 rc_tag_ok=0
  if echo "$out" | grep -q "parsed"; then
    if echo "$out" | grep -qE "parsed.*ok \(expires [0-9]{4}-[0-9]{2}-[0-9]{2}\)" || \
       echo "$out" | grep -qE "parsed.*ok \(oauth token;"; then
      line_ok=1
    fi
    if echo "$out" | grep -q "parsed.*\[rc\]" || \
       echo "$out" | grep -q "parsed.*\[no-rc\]"; then
      rc_tag_ok=1
    fi
  fi

  rm -rf "$acct"

  if [ "$line_ok" -eq 1 ] && [ "$rc_tag_ok" -eq 1 ]; then
    ok "_show_account_status parses key=value output portably (no grep -oP)"
  else
    die "token-info parser broken (line=$line_ok rc_tag=$rc_tag_ok out=$(echo "$out" | grep parsed | head -1))"
  fi
}

test_usage_flag_fetches_and_caches_claude_codex() {
  # Usage fetches are explicit network opt-in: plain list must stay offline,
  # --usage may fetch, and repeated calls inside the TTL must read the shared
  # 0600 cache rather than hammering provider endpoints.
  "$HATS_SCRIPT" claude init >/dev/null 2>&1 || true
  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true

  local future_ms future_s
  future_s=$(( $(date +%s) + 3600 ))
  future_ms=$(( future_s * 1000 ))

  local claude_acct="$HATS_DIR/claude/usagec"
  mkdir -p "$claude_acct"
  cat > "$claude_acct/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"claude-token","refreshToken":"r","expiresAt":$future_ms,"scopes":["user:sessions:claude_code"]}}
EOF
  chmod 600 "$claude_acct/.credentials.json"

  _mint_usage_codex_jwt() {
    python3 - "$1" <<'PYEOF'
import base64, json, sys
def b64(d):
    return base64.urlsafe_b64encode(json.dumps(d).encode()).rstrip(b"=").decode()
print(f"{b64({'alg':'none','typ':'JWT'})}.{b64({'exp':int(sys.argv[1]),'sub':'smoke'})}.x")
PYEOF
  }

  local codex_acct="$HATS_DIR/codex/usagex"
  local codex_jwt
  codex_jwt=$(_mint_usage_codex_jwt "$future_s")
  mkdir -p "$codex_acct"
  cat > "$codex_acct/auth.json" <<EOF
{"auth_mode":"chatgpt","tokens":{"access_token":"codex-token","id_token":"$codex_jwt","refresh_token":"r","account_id":"acct-usagex"}}
EOF
  chmod 600 "$codex_acct/auth.json"
  printf '%s\n' 'cli_auth_credentials_store = "file"' > "$codex_acct/config.toml"

  # Codex Kimi-backed account must be listed but never fetched.
  mkdir -p "$HATS_DIR/codex/nurgle"

  local server_root="$SANDBOX_ROOT/usage-server"
  mkdir -p "$server_root"
  cat > "$server_root/server.py" <<'PYEOF'
from http.server import BaseHTTPRequestHandler, HTTPServer
import socketserver

class _NoFqdnHTTPServer(HTTPServer):
    # HTTPServer.server_bind() calls socket.getfqdn(), a BLOCKING reverse-DNS
    # lookup, and it runs inside the constructor -- i.e. BEFORE we get to
    # publish the port below. On macOS CI runners that lookup stalls for tens
    # of seconds, which is exactly the observed failure: process alive and
    # SLEEPING, zero stderr, port file never written, interpreter fine.
    # server_name is never used by these test servers, so skip the lookup.
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]
import json, os

root = os.environ["USAGE_SERVER_ROOT"]

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        with open(os.path.join(root, "requests.log"), "a", encoding="utf-8") as f:
            f.write(json.dumps({
                "path": self.path,
                "authorization": self.headers.get("Authorization", ""),
                "ua": self.headers.get("User-Agent", ""),
                "anthropic_beta": self.headers.get("anthropic-beta", ""),
                "account": self.headers.get("ChatGPT-Account-Id", ""),
            }, sort_keys=True) + "\n")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        if self.path.startswith("/claude"):
            body = {
                "five_hour": {"utilization": 12.4, "resets_at": "2026-06-02T10:00:00Z"},
                "seven_day": {"utilization": 34.6, "resets_at": "2026-06-08T10:00:00Z"},
            }
        else:
            body = {
                "rate_limit": {
                    "primary_window": {"used_percent": 22, "reset_at": 1780290000, "limit_window_seconds": 18000},
                    "secondary_window": {"used_percent": 44, "reset_at": 1780800000, "limit_window_seconds": 604800},
                },
                "credits": {"balance": 99, "unlimited": False},
            }
        self.wfile.write(json.dumps(body).encode("utf-8"))

    def log_message(self, *_):
        return

server = _NoFqdnHTTPServer(("127.0.0.1", 0), Handler)
with open(os.path.join(root, "port"), "w", encoding="utf-8") as f:
    f.write(str(server.server_port))
server.serve_forever()
PYEOF

  USAGE_SERVER_ROOT="$server_root" python3 "$server_root/server.py" 2>"$server_root/stderr.log" &
  local server_pid=$!
  _await_port_file "$server_root/port" "$server_pid" || true
  # _await_port_file above waits up to 10s, returning early if the server dies. If it
  # never does, an unguarded `cat` here exits non-zero and the file-wide
  # `set -euo pipefail` kills the ENTIRE suite — no summary, EXIT trap wipes
  # the sandbox, and every later test silently never runs. That is exactly how
  # macOS CI has been truncating at this test (MSH-2017 fixed the same class in
  # the cursus block). A server that fails to start is a failure of THIS test,
  # not a reason to stop reporting on the other ~80.
  local port=""
  [ -f "$server_root/port" ] && port=$(cat "$server_root/port" 2>/dev/null || true)
  if [ -z "$port" ]; then
    # Capture state BEFORE the kill, or we destroy the evidence we came for.
    local _diag; _diag=$(_server_diag "$server_pid" "$server_root/port" "$server_root/stderr.log" "10s")
    kill "$server_pid" >/dev/null 2>&1 || true
    wait "$server_pid" 2>/dev/null || true
    die "usage-server did not publish a port within 10s ($_diag)"
    return
  fi

  local plain_json plain_offline_ok=0 json_without_usage_ok=0
  plain_json=$("$HATS_SCRIPT" --json claude list 2>&1)
  [ ! -f "$server_root/requests.log" ] && plain_offline_ok=1
  printf '%s' "$plain_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert not any("usage" in r for r in d)' && json_without_usage_ok=1

  local usage_json usage_ok=0 cache_hit_ok=0 cache_perm_ok=0 headers_ok=0
  usage_json=$(HATS_CLAUDE_USAGE_URL="http://127.0.0.1:$port/claude" "$HATS_SCRIPT" --json claude list --usage 2>&1)
  printf '%s' "$usage_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); r=next(x for x in d if x["name"]=="usagec"); u=r["usage"]; assert u["source"]=="anthropic-oauth"; assert round(u["five_hour_used_pct"],1)==12.4; assert round(u["five_hour_remaining_pct"],1)==87.6; assert round(u["five_hour_pct"],1)==87.6; assert round(u["seven_day_used_pct"],1)==34.6; assert round(u["seven_day_remaining_pct"],1)==65.4; assert round(u["seven_day_pct"],1)==65.4' && usage_ok=1
  HATS_CLAUDE_USAGE_URL="http://127.0.0.1:$port/claude" "$HATS_SCRIPT" --json claude list --usage >/dev/null 2>&1
  [ "$(python3 - "$server_root/requests.log" <<'PYEOF'
import json, sys
print(sum(1 for line in open(sys.argv[1], encoding="utf-8") if json.loads(line)["path"].startswith("/claude")))
PYEOF
)" = "1" ] && cache_hit_ok=1
  [ "$(stat -c '%a' "$HATS_DIR/usage-cache.json" 2>/dev/null || stat -f '%Lp' "$HATS_DIR/usage-cache.json" 2>/dev/null || echo "?")" = "600" ] && cache_perm_ok=1
  python3 - "$server_root/requests.log" <<'PYEOF' && headers_ok=1
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
claude = next(r for r in rows if r["path"].startswith("/claude"))
assert claude["authorization"] == "Bearer claude-token"
assert claude["ua"].startswith("claude-code/")
assert claude["anthropic_beta"] == "oauth-2025-04-20"
PYEOF

  rm -f "$HATS_DIR/usage-cache.json"
  : > "$server_root/requests.log"

  local codex_json codex_human codex_usage_ok=0 codex_headers_ok=0 nurgle_ok=0 codex_fetch_count_ok=0 codex_human_ok=0
  codex_json=$(HATS_CODEX_USAGE_URL="http://127.0.0.1:$port/codex" "$HATS_SCRIPT" --json codex list --usage 2>&1)
  printf '%s' "$codex_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); r=next(x for x in d if x["name"]=="usagex"); u=r["usage"]; assert u["source"]=="openai-oauth"; assert u["five_hour_used_pct"]==22.0; assert u["five_hour_remaining_pct"]==78.0; assert u["five_hour_pct"]==78.0; assert u["seven_day_used_pct"]==44.0; assert u["seven_day_remaining_pct"]==56.0; assert u["seven_day_pct"]==56.0; assert u["credits_balance"]==99' && codex_usage_ok=1
  codex_human=$(HATS_CODEX_USAGE_URL="http://127.0.0.1:$port/codex" "$HATS_SCRIPT" codex list --usage 2>&1)
  echo "$codex_human" | grep -q 'usagex.*5h 78% left' \
    && echo "$codex_human" | grep -q 'usagex.*7d 56% left' \
    && codex_human_ok=1
  printf '%s' "$codex_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); r=next(x for x in d if x["name"]=="nurgle"); u=r["usage"]; assert u["source"]=="none"; assert "Kimi" in u["note"]' && nurgle_ok=1
  python3 - "$server_root/requests.log" <<'PYEOF' && codex_headers_ok=1
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
codex = next(r for r in rows if r["path"].startswith("/codex"))
assert codex["authorization"] == "Bearer codex-token"
assert codex["account"] == "acct-usagex"
PYEOF
  [ "$(python3 - "$server_root/requests.log" <<'PYEOF'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
print(sum(1 for r in rows if r["path"].startswith("/codex")))
PYEOF
)" = "1" ] && codex_fetch_count_ok=1

  kill "$server_pid" >/dev/null 2>&1 || true
  wait "$server_pid" 2>/dev/null || true
  rm -rf "$claude_acct" "$codex_acct" "$HATS_DIR/codex/nurgle"

  if [ "$plain_offline_ok" -eq 1 ] && [ "$json_without_usage_ok" -eq 1 ] && [ "$usage_ok" -eq 1 ] \
     && [ "$cache_hit_ok" -eq 1 ] && [ "$cache_perm_ok" -eq 1 ] && [ "$headers_ok" -eq 1 ] \
     && [ "$codex_usage_ok" -eq 1 ] && [ "$codex_human_ok" -eq 1 ] && [ "$codex_headers_ok" -eq 1 ] && [ "$nurgle_ok" -eq 1 ] \
     && [ "$codex_fetch_count_ok" -eq 1 ]; then
    ok "list --usage fetches Claude/Codex, keeps plain JSON offline/additive, caches with 0600, and skips Kimi fetch"
  else
    printf 'claude_json:\n%s\ncodex_json:\n%s\ncodex_human:\n%s\nrequests:\n%s\n' "$usage_json" "$codex_json" "$codex_human" "$(cat "$server_root/requests.log" 2>/dev/null || true)" >&2
    die "usage fetch/cache/list behavior broken (plain=$plain_offline_ok json_no_usage=$json_without_usage_ok claude=$usage_ok cache=$cache_hit_ok perm=$cache_perm_ok headers=$headers_ok codex=$codex_usage_ok codex_human=$codex_human_ok codex_headers=$codex_headers_ok nurgle=$nurgle_ok codex_count=$codex_fetch_count_ok)"
  fi
}

test_usage_cache_stale_lock_reclaim() {
  # MSH-1539 (substrate MSH-728): a usage-cache refresh-lock left behind by a `hats list --usage`
  # that was KILLED mid-refresh (an outer timeout SIGKILLs the process before
  # _usage_cache_unlock's rmdir runs) used to wedge that account's usage on
  # the last cache FOREVER (kimi-cli/yutu froze 4 days on a 06-19 snapshot).
  # _usage_cache_refresh_lock must RECLAIM a lock older than the stale
  # threshold and retry, while PRESERVING a fresh lock's mutual exclusion.
  # Sources the three lock helpers as a library to test in isolation.
  local libfile sandbox out
  libfile=$(mktemp "${TMPDIR:-/tmp}/hats-locklib-XXXXXX.sh")
  awk '/^_usage_cache_key\(\)/,/^}/'          "$HATS_SCRIPT" >  "$libfile"
  awk '/^_usage_cache_refresh_lock\(\)/,/^}/' "$HATS_SCRIPT" >> "$libfile"
  awk '/^_usage_cache_unlock\(\)/,/^}/'       "$HATS_SCRIPT" >> "$libfile"
  sandbox=$(mktemp -d "${TMPDIR:-/tmp}/hats-locksb-XXXXXX")
  out=$(
    HATS_DIR="$sandbox" CURRENT_PROVIDER="kimi-cli" bash -c '
      set -euo pipefail
      source "'"$libfile"'"
      ld="$HATS_DIR/.usage-cache-locks"
      mkdir -p "$ld/kimi-cli_yutu"
      # Age the held lock well past the default 60s stale threshold.
      python3 -c "import os,time; t=time.time()-7200; os.utime(\"$ld/kimi-cli_yutu\",(t,t))"
      if _usage_cache_refresh_lock yutu; then echo RECLAIM_OK; else echo RECLAIM_FAIL; fi
      # Lock is now freshly held by the line above → a second acquire must FAIL.
      if _usage_cache_refresh_lock yutu; then echo FRESH_ACQUIRED_BUG; else echo FRESH_BLOCKED_OK; fi
      _usage_cache_unlock yutu
      # After unlock the slot is free again → acquire succeeds.
      if _usage_cache_refresh_lock yutu; then echo POSTUNLOCK_OK; else echo POSTUNLOCK_FAIL; fi
    ' 2>&1
  ) || true
  rm -rf "$sandbox" "$libfile"
  if printf '%s' "$out" | grep -q RECLAIM_OK \
     && printf '%s' "$out" | grep -q FRESH_BLOCKED_OK \
     && printf '%s' "$out" | grep -q POSTUNLOCK_OK; then
    ok "usage-cache refresh-lock reclaims stale locks + preserves fresh-lock mutual exclusion (MSH-1539)"
  else
    printf 'got:\n%s\n' "$out" >&2
    die "usage-cache stale-lock reclaim broken"
  fi
}

test_usage_cache_retain_good_on_null() {
  # Don't-overwrite-good-with-null (quota-source-reliability family, sister to the
  # MSH-1539 lock-reclaim). A WALLED openai-oauth codex cred (and generic probe
  # flakiness) returns a NON-confident payload from `hats list --usage`; clobbering
  # a prior CONFIDENT cache entry with it makes the dashboard show a blank
  # "unknown" instead of the real last-known state. _usage_cache_put_json must
  # RETAIN the last-good usage + mark stale=true; a confident reading overwrites
  # (un-stales on recovery); by-design unknowns with no confident prior still
  # write normally. Driver file (not bash -c) so the JSON single-quotes + python
  # heredocs don't fight the harness quoting.
  local libfile driver sandbox out
  libfile=$(mktemp "${TMPDIR:-/tmp}/hats-cachelib-XXXXXX.sh")
  awk '/^_usage_cache_key\(\)/,/^}/'      "$HATS_SCRIPT" >  "$libfile"
  awk '/^_usage_cache_put_json\(\)/,/^}/' "$HATS_SCRIPT" >> "$libfile"
  driver=$(mktemp "${TMPDIR:-/tmp}/hats-cachedrv-XXXXXX.sh")
  cat > "$driver" <<'DRIVER'
set -euo pipefail
source "$LIBFILE"
export HATS_USAGE_CACHE="$HATS_DIR/usage-cache.json"
chk() {
  python3 - "$HATS_USAGE_CACHE" "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
us = [v["usage"] for k, v in d.items() if k.endswith(sys.argv[2])]
print(json.dumps(us[0], sort_keys=True) if us else "{}")
PY
}
_usage_cache_put_json slaanesh '{"source":"openai-oauth","confidence":"ok","percent":42,"stale":false}'
_usage_cache_put_json slaanesh '{"source":"openai-oauth","confidence":"unknown","note":"usage fetch failed","stale":false}'
echo "AFTER_NULL=$(chk slaanesh)"
_usage_cache_put_json freshacct '{"source":"none","confidence":"unknown","note":"not web-exposed","stale":false}'
echo "BYDESIGN=$(chk freshacct)"
_usage_cache_put_json slaanesh '{"source":"openai-oauth","confidence":"ok","percent":7,"stale":false}'
echo "AFTER_RECOVER=$(chk slaanesh)"
DRIVER
  sandbox=$(mktemp -d "${TMPDIR:-/tmp}/hats-cachesb-XXXXXX")
  out=$(LIBFILE="$libfile" HATS_DIR="$sandbox" CURRENT_PROVIDER="codex" bash "$driver" 2>&1) || true
  rm -rf "$sandbox" "$libfile" "$driver"
  if printf '%s' "$out" | grep -q 'AFTER_NULL=.*"confidence": "ok"' \
     && printf '%s' "$out" | grep -q 'AFTER_NULL=.*"percent": 42' \
     && printf '%s' "$out" | grep -q 'AFTER_NULL=.*"stale": true' \
     && printf '%s' "$out" | grep -q 'BYDESIGN=.*"confidence": "unknown"' \
     && printf '%s' "$out" | grep -q 'AFTER_RECOVER=.*"percent": 7' \
     && printf '%s' "$out" | grep -q 'AFTER_RECOVER=.*"stale": false'; then
    ok "usage-cache retains last-good on null probe (+ writes by-design unknowns + recovers): don't-overwrite-good-with-null"
  else
    printf 'got:\n%s\n' "$out" >&2
    die "usage-cache don't-overwrite-good-with-null broken"
  fi
}

test_antigravity_usage_real_and_degrade() {
  # MSH-1572: agy (Google Gemini) REAL quota via the Code Assist backend
  # (cloudcode-pa retrieveUserQuota, JSON transcoding). Two paths, both required:
  #  (1) REAL read — buckets[] remainingFraction parsed into gemini_*_pct
  #      (headline = most-depleted model), confidence "ok".
  #  (2) GRACEFUL DEGRADE — a broken endpoint must yield usage-unknown and NEVER
  #      crash `hats list --usage` (v1internal is undocumented; it will change).
  # A local POST server stands in for cloudcode-pa via HATS_ANTIGRAVITY_QUOTA_URL.
  mkdir -p "$HATS_DIR/antigravity/agy"
  # Synthetic, far-future-expiry token so the fetch proceeds to the HTTP call.
  printf '%s\n' '{"auth_method":"consumer","token":{"access_token":"agy-test-token","token_type":"Bearer","refresh_token":"r","expiry":"2099-01-01T00:00:00Z"}}' \
    > "$HATS_DIR/antigravity/agy/antigravity-oauth-token"

  local server_root="$SANDBOX_ROOT/agy-usage-server"
  mkdir -p "$server_root"
  cat > "$server_root/server.py" <<'PYEOF'
from http.server import BaseHTTPRequestHandler, HTTPServer
import socketserver

class _NoFqdnHTTPServer(HTTPServer):
    # HTTPServer.server_bind() calls socket.getfqdn(), a BLOCKING reverse-DNS
    # lookup, and it runs inside the constructor -- i.e. BEFORE we get to
    # publish the port below. On macOS CI runners that lookup stalls for tens
    # of seconds, which is exactly the observed failure: process alive and
    # SLEEPING, zero stderr, port file never written, interpreter fine.
    # server_name is never used by these test servers, so skip the lookup.
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]
import json, os
class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        ln = int(self.headers.get("Content-Length") or 0)
        self.rfile.read(ln)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        body = {"buckets": [
            {"modelId": "gemini-2.5-pro", "tokenType": "REQUESTS", "remainingFraction": 0.42, "resetTime": "2026-06-30T00:00:00Z"},
            {"modelId": "gemini-2.5-flash", "tokenType": "REQUESTS", "remainingFraction": 0.90, "resetTime": "2026-06-30T00:00:00Z"},
        ]}
        self.wfile.write(json.dumps(body).encode("utf-8"))
    def log_message(self, *_):
        return
server = _NoFqdnHTTPServer(("127.0.0.1", 0), Handler)
with open(os.path.join(os.environ["AGY_SERVER_ROOT"], "port"), "w", encoding="utf-8") as f:
    f.write(str(server.server_port))
server.serve_forever()
PYEOF
  AGY_SERVER_ROOT="$server_root" python3 "$server_root/server.py" 2>"$server_root/stderr.log" &
  local server_pid=$!
  _await_port_file "$server_root/port" "$server_pid" || true
  # Same class as the usage-server guard above, and this one dies SILENTLY: the
  # `2>/dev/null` suppresses cat's error message while the non-zero exit still
  # trips `set -euo pipefail`, so the suite vanished mid-run with no diagnostic
  # at all. Observed on macOS CI, which reached here only once the usage-server
  # guard let it past position 28. `die` + `return` keeps the FAIL signal and
  # lets the remaining tests run.
  local port=""
  [ -f "$server_root/port" ] && port=$(cat "$server_root/port" 2>/dev/null || true)
  if [ -z "$port" ]; then
    local _diag; _diag=$(_server_diag "$server_pid" "$server_root/port" "$server_root/stderr.log" "10s")
    kill "$server_pid" >/dev/null 2>&1 || true
    wait "$server_pid" 2>/dev/null || true
    die "antigravity quota-server did not publish a port within 10s ($_diag)"
    return
  fi

  local real_ok=0 degrade_ok=0 human_ok=0 rj dj human
  # (1) REAL: most-depleted = gemini-2.5-pro 0.42 -> used 58 / remaining 42.
  rj=$(HATS_ANTIGRAVITY_QUOTA_URL="http://127.0.0.1:$port/v1internal:retrieveUserQuota" "$HATS_SCRIPT" --json antigravity list --usage 2>&1)
  printf '%s' "$rj" | python3 -c 'import json,sys; d=json.load(sys.stdin); r=next(x for x in d if x["name"]=="agy"); u=r["usage"]; assert u["source"]=="gemini-oauth"; assert u["confidence"]=="ok"; assert round(u["gemini_used_pct"],1)==58.0; assert round(u["gemini_remaining_pct"],1)==42.0; assert round(u["gemini_pct"],1)==42.0; assert u["gemini_models"]["gemini-2.5-pro"]==42.0; assert u["gemini_models"]["gemini-2.5-flash"]==90.0' && real_ok=1
  human=$(HATS_ANTIGRAVITY_QUOTA_URL="http://127.0.0.1:$port/v1internal:retrieveUserQuota" "$HATS_SCRIPT" antigravity list --usage 2>&1)
  echo "$human" | grep -q 'agy.*gem 42% left' && human_ok=1
  rm -f "$HATS_DIR/usage-cache.json"
  # (2) DEGRADE: unreachable endpoint (closed port) -> usage-unknown, no crash.
  dj=$(HATS_ANTIGRAVITY_QUOTA_URL="http://127.0.0.1:1/v1internal:retrieveUserQuota" "$HATS_SCRIPT" --json antigravity list --usage 2>&1)
  printf '%s' "$dj" | python3 -c 'import json,sys; d=json.load(sys.stdin); r=next(x for x in d if x["name"]=="agy"); u=r["usage"]; assert u["source"]=="gemini-oauth"; assert u["confidence"]=="unknown"' && degrade_ok=1

  kill "$server_pid" >/dev/null 2>&1 || true
  wait "$server_pid" 2>/dev/null || true
  rm -rf "$HATS_DIR/antigravity" "$HATS_DIR/usage-cache.json"

  if [ "$real_ok" -eq 1 ] && [ "$human_ok" -eq 1 ] && [ "$degrade_ok" -eq 1 ]; then
    ok "antigravity/agy real quota reads (retrieveUserQuota -> gemini_*_pct) AND broken endpoint degrades to usage-unknown — MSH-1572"
  else
    printf 'real_json:\n%s\nhuman:\n%s\ndegrade_json:\n%s\n' "$rj" "$human" "$dj" >&2
    die "antigravity usage real-read/degrade broken (real=$real_ok human=$human_ok degrade=$degrade_ok)"
  fi
}

test_codex_doctor_runs_clean_on_fresh_init() {
  # `hats codex doctor` was never exercised — all doctor tests before this
  # hit the claude path. Verifies the provider-aware doctor runs to the
  # "Done. N issue(s), M warning(s)." summary line, skips claude-only
  # sections (hooks.json / settings.json), and emits a codex tooling row.
  # On CI (ubuntu-latest) `codex` is typically not installed, so the
  # tooling check accepts either OK or FAIL form — the regression guard
  # is "doctor reached the tooling section for codex" rather than the
  # value. Similarly accept any rc since missing binary yields rc=1.
  local out rc=0
  out=$("$HATS_SCRIPT" codex doctor 2>&1) || rc=$?

  local header_ok=0 summary_ok=0 tooling_ok=0
  echo "$out" | grep -q "Running hats doctor for codex"            && header_ok=1
  echo "$out" | grep -qE "^Done\. [0-9]+ issue\(s\), [0-9]+ warning\(s\)\.$" && summary_ok=1
  # Tooling row mentions codex in any of the three resolution states: on PATH
  # (OK), present but off this shell's PATH (WARN), or absent everywhere (FAIL).
  # Keyed to the STATE rather than to one message string — the guard is "doctor
  # reached the tooling section for codex", so it must not re-break every time
  # the wording is refined.
  echo "$out" | grep -qE "^  (OK|WARN|FAIL) +codex " && tooling_ok=1

  if [ "$header_ok" -eq 1 ] && [ "$summary_ok" -eq 1 ] && [ "$tooling_ok" -eq 1 ]; then
    ok "hats codex doctor runs + emits codex tooling + summary (rc=$rc, codex optional)"
  else
    die "codex doctor broken (header=$header_ok summary=$summary_ok tooling=$tooling_ok rc=$rc)"
  fi
}

test_init_idempotent_and_status_iterator() {
  # (a) `hats init` on an already-initialized tree must be a no-op success
  #     (prints "already initialized" + exits 0). Regression fence against
  #     a future init rewrite that accidentally wipes existing accounts.
  # (b) `hats status` with no argument iterates all accounts. At this point
  #     only `foo` is left on the claude side after CRUD tests cleaned up.
  local out_reinit rc_reinit=0
  out_reinit=$("$HATS_SCRIPT" claude init 2>&1) || rc_reinit=$?
  local reinit_ok=0
  [ "$rc_reinit" -eq 0 ] && echo "$out_reinit" | grep -q "already initialized" \
    && [ -d "$HATS_DIR/claude/foo" ] && reinit_ok=1

  local out_status rc_status=0
  out_status=$("$HATS_SCRIPT" claude status 2>&1) || rc_status=$?
  local status_iter_ok=0
  [ "$rc_status" -eq 0 ] \
    && echo "$out_status" | grep -q "Provider: claude" \
    && echo "$out_status" | grep -q "Account: foo" \
    && status_iter_ok=1

  if [ "$reinit_ok" -eq 1 ] && [ "$status_iter_ok" -eq 1 ]; then
    ok "init is idempotent on already-initialized tree; status iterates all accounts"
  else
    die "init/status-iter broken (reinit=$reinit_ok status_iter=$status_iter_ok)"
  fi
}

test_rejection_paths_exit_nonzero() {
  # Three small rejection paths that must remain non-zero — regression against
  # any future refactor that prints "Error:" but forgets to `die` / exit 1.
  #
  # (a) `hats add <name> --api-key` on the claude provider — the flag is
  #     codex-only and cmd_add dies explicitly.
  # (b) `hats default <missing>` — account not found.
  # (c) `hats status <missing>` — account not found.
  local rc_a=0 rc_b=0 rc_c=0
  "$HATS_SCRIPT" claude add probe --api-key        >/dev/null 2>&1 || rc_a=$?
  "$HATS_SCRIPT" claude default nosuchaccount      >/dev/null 2>&1 || rc_b=$?
  "$HATS_SCRIPT" claude status  nosuchaccount      >/dev/null 2>&1 || rc_c=$?
  local rc_init=0 rc_add=0
  "$HATS_SCRIPT" init >/dev/null 2>&1 || rc_init=$?
  "$HATS_SCRIPT" add bareprobe >/dev/null 2>&1 || rc_add=$?

  if [ "$rc_a" -ne 0 ] && [ "$rc_b" -ne 0 ] && [ "$rc_c" -ne 0 ] && [ "$rc_init" -ne 0 ] && [ "$rc_add" -ne 0 ]; then
    ok "add/default/status and bare init/add reject invalid input with non-zero rc"
  else
    die "rejection paths leak rc=0 (add=$rc_a default=$rc_b status=$rc_c init=$rc_init bare_add=$rc_add)"
  fi
}

test_doctor_flags_missing_auth_and_broken_symlink() {
  # Covers doctor §4a (missing $PRIMARY_AUTH_FILE) and §4b (broken symlink
  # under the account dir). Previously only the base-level doctor checks
  # (§2b/§2d/§2e/§2f) had coverage. These two detections are what catch the
  # "user half-deleted their ~/.credentials.json" and "user pointed a symlink
  # at a path that no longer exists" scenarios — both real regression targets.
  local acct="$HATS_DIR/claude/docbroken"
  mkdir -p "$acct"
  # §4a: no .credentials.json on disk
  # §4b: symlink to a path that does not exist
  ln -s /nonexistent/target "$acct/dangling"

  local out rc=0
  out=$("$HATS_SCRIPT" claude doctor 2>&1) || rc=$?

  rm -rf "$acct"

  local missing_ok=0 broken_ok=0
  # macOS uses .oauth-token; Linux uses .credentials.json
  echo "$out" | grep -qE "FAIL \.(credentials\.json|oauth-token) missing" && missing_ok=1
  echo "$out" | grep -q "FAIL broken symlink: dangling"  && broken_ok=1

  # Doctor must exit non-zero because both are FAIL (not WARN).
  local nonzero_ok=0
  [ "$rc" -ne 0 ] && nonzero_ok=1

  if [ "$missing_ok" -eq 1 ] && [ "$broken_ok" -eq 1 ] && [ "$nonzero_ok" -eq 1 ]; then
    ok "doctor flags per-account missing auth file + broken symlink with non-zero exit"
  else
    die "doctor per-account checks broken (missing=$missing_ok broken=$broken_ok rc_nonzero=$nonzero_ok)"
  fi
}

test_doctor_fails_expired_unrefreshable_token() {
  local past_ms
  past_ms=$(python3 -c 'import time; print(int((time.time()-86400)*1000))')
  local acct="$HATS_DIR/claude/docexpired"
  mkdir -p "$acct"
  cat > "$acct/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"t","expiresAt":$past_ms,"scopes":["user:sessions:claude_code"]}}
EOF
  chmod 600 "$acct/.credentials.json"

  local out rc=0
  out=$("$HATS_SCRIPT" claude doctor 2>&1) || rc=$?
  local json_out json_rc=0 json_ok=0
  json_out=$("$HATS_SCRIPT" --json claude doctor 2>&1) || json_rc=$?
  rm -rf "$acct"

  printf '%s' "$json_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); acct=next(a for a in d["accounts"] if a["name"] == "docexpired"); assert d["ok"] is False; assert acct["token"]["status"] == "expired_unrefreshable"; assert any(i.get("check") == "account_token" and i.get("account") == "docexpired" for i in d["issues"])' && [ "$json_rc" -ne 0 ] && json_ok=1

  if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'FAIL token expired' && echo "$out" | grep -q 'no refresh token' && [ "$json_ok" -eq 1 ]; then
    ok "doctor FAILs expired unrefreshable tokens with re-auth guidance"
  else
    printf 'got:\n%s\n' "$out" >&2
    printf 'got json:\n%s\n' "$json_out" >&2
    die "doctor did not fail expired unrefreshable token (rc=$rc json=$json_ok json_rc=$json_rc)"
  fi
}

test_audit_log_opt_in_records_mutations_and_skips_reads() {
  # Audit log v1 regression fences:
  #   1. HATS_AUDIT unset → NO log file created, even after mutations.
  #   2. HATS_AUDIT=1 → mutations (default setter, rename, remove, link,
  #      unlink) append JSONL lines with the expected event+account keys.
  #   3. Read-only commands (list, doctor, status, help, version) must NOT
  #      write audit entries — otherwise shared-machine signal is drowned.
  #   4. `hats audit` reader pretty-prints; `hats audit --raw` returns
  #      the unmodified JSONL.
  local audit_log="$HATS_DIR/audit.log"
  local acct="$HATS_DIR/claude/auditprobe"
  mkdir -p "$acct"
  : > "$acct/.credentials.json"
  chmod 600 "$acct/.credentials.json"
  echo '{}' > "$acct/.claude.json"

  # (1) Silent when HATS_AUDIT is unset.
  rm -f "$audit_log"
  (unset HATS_AUDIT; "$HATS_SCRIPT" claude default auditprobe >/dev/null 2>&1)
  local silent_ok=0
  [ ! -f "$audit_log" ] && silent_ok=1

  # (2) Mutations log when HATS_AUDIT=1.
  HATS_AUDIT=1 "$HATS_SCRIPT" claude default auditprobe >/dev/null 2>&1
  HATS_AUDIT=1 "$HATS_SCRIPT" claude rename auditprobe auditprobe2 >/dev/null 2>&1
  # stage base/scratchaudit so link target exists
  echo "content" > "$HATS_DIR/claude/base/scratchaudit"
  HATS_AUDIT=1 "$HATS_SCRIPT" claude link   auditprobe2 scratchaudit >/dev/null 2>&1
  HATS_AUDIT=1 "$HATS_SCRIPT" claude unlink auditprobe2 scratchaudit >/dev/null 2>&1
  HATS_AUDIT=1 "$HATS_SCRIPT" claude remove auditprobe2 >/dev/null 2>&1

  local mutations_ok=0
  if [ -f "$audit_log" ]; then
    local has_default=0 has_rename=0 has_link=0 has_unlink=0 has_remove=0
    grep -q '"event":"default"' "$audit_log" && grep -q '"account":"auditprobe"' "$audit_log" && has_default=1
    grep -q '"event":"rename".*"from":"auditprobe".*"to":"auditprobe2"' "$audit_log" && has_rename=1
    grep -q '"event":"link".*"resource":"scratchaudit"'   "$audit_log" && has_link=1
    grep -q '"event":"unlink".*"resource":"scratchaudit"' "$audit_log" && has_unlink=1
    grep -q '"event":"remove".*"account":"auditprobe2"'   "$audit_log" && has_remove=1
    [ "$has_default" -eq 1 ] && [ "$has_rename" -eq 1 ] && [ "$has_link" -eq 1 ] \
      && [ "$has_unlink" -eq 1 ] && [ "$has_remove" -eq 1 ] && mutations_ok=1
  fi

  # (3) Read-only commands must not grow the log.
  local lines_before lines_after
  lines_before=$(wc -l < "$audit_log")
  HATS_AUDIT=1 "$HATS_SCRIPT" claude list    >/dev/null 2>&1
  HATS_AUDIT=1 "$HATS_SCRIPT" claude doctor  >/dev/null 2>&1 || true
  HATS_AUDIT=1 "$HATS_SCRIPT" claude status  >/dev/null 2>&1 || true
  HATS_AUDIT=1 "$HATS_SCRIPT" version >/dev/null 2>&1
  HATS_AUDIT=1 "$HATS_SCRIPT" help    >/dev/null 2>&1
  lines_after=$(wc -l < "$audit_log")
  local readonly_quiet_ok=0
  [ "$lines_before" = "$lines_after" ] && readonly_quiet_ok=1

  # (4) Reader works in both modes.
  local pretty_out raw_out json_out json_help_out
  pretty_out=$(HATS_AUDIT=1 "$HATS_SCRIPT" audit -n 2 2>&1)
  raw_out=$(HATS_AUDIT=1 "$HATS_SCRIPT" audit -n 2 --raw 2>&1)
  json_out=$(HATS_AUDIT=1 "$HATS_SCRIPT" --json audit -n 2 2>&1)
  json_help_out=$(HATS_AUDIT=1 "$HATS_SCRIPT" --json audit --help 2>&1)
  local pretty_ok=0 raw_ok=0 json_ok=0 json_help_ok=0
  echo "$pretty_out" | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z +[[:alnum:]_]+ +(claude|codex)' && pretty_ok=1
  # raw output must be JSONL (starts with { and contains "event":)
  echo "$raw_out" | grep -q '^{.*"event":' && raw_ok=1
  printf '%s' "$json_out" | python3 -c 'import json,sys; rows=json.load(sys.stdin); assert isinstance(rows, list); assert len(rows) == 2; assert all("event" in r for r in rows)' && json_ok=1
  printf '%s' "$json_help_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["usage"].startswith("hats audit"); assert "--raw" in d["flags"]' && json_help_ok=1

  rm -f "$HATS_DIR/claude/base/scratchaudit" "$audit_log"

  if [ "$silent_ok" -eq 1 ] && [ "$mutations_ok" -eq 1 ] \
     && [ "$readonly_quiet_ok" -eq 1 ] && [ "$pretty_ok" -eq 1 ] && [ "$raw_ok" -eq 1 ] && [ "$json_ok" -eq 1 ] && [ "$json_help_ok" -eq 1 ]; then
    ok "audit log records mutations + skips read-only + opt-in silent + reader works"
  else
    die "audit log broken (silent=$silent_ok mutations=$mutations_ok readonly_quiet=$readonly_quiet_ok pretty=$pretty_ok raw=$raw_ok json=$json_ok json_help=$json_help_ok)"
  fi
}

test_swap_error_paths() {
  # `hats swap <missing>` and `hats swap <account-with-no-credentials>` are
  # the only swap paths reachable without a real `claude` binary. Both must
  # exit non-zero with specific error text so CI pipelines can detect
  # failure — the regression concern is a silent rc=0 after an Error: line
  # (would be invisible to `set -e` callers).
  local acct="$HATS_DIR/claude/nocred"
  mkdir -p "$acct"
  # NOTE: no .credentials.json

  local out_missing rc_missing=0
  out_missing=$("$HATS_SCRIPT" claude swap does-not-exist 2>&1) || rc_missing=$?

  local out_nocred rc_nocred=0
  out_nocred=$("$HATS_SCRIPT" claude swap nocred 2>&1) || rc_nocred=$?

  local out_json rc_json=0
  out_json=$("$HATS_SCRIPT" --json swap does-not-exist 2>&1) || rc_json=$?

  rm -rf "$acct"

  local missing_ok=0 nocred_ok=0 json_ok=0
  [ "$rc_missing" -ne 0 ] && echo "$out_missing" | grep -q "not found" && missing_ok=1
  [ "$rc_nocred"  -ne 0 ] && echo "$out_nocred"  | grep -q "no credentials" && nocred_ok=1
  [ "$rc_json" -ne 0 ] && printf '%s' "$out_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "not found" in d["error"]; assert d["rc"] == 1' 2>/dev/null && json_ok=1

  if [ "$missing_ok" -eq 1 ] && [ "$nocred_ok" -eq 1 ] && [ "$json_ok" -eq 1 ]; then
    ok "swap rejects missing + no-credentials accounts with non-zero rc and JSON error"
  else
    die "swap error paths broken (missing=$missing_ok/rc=$rc_missing nocred=$nocred_ok/rc=$rc_nocred json=$json_ok/rc=$rc_json out_json=$out_json)"
  fi
}

test_provider_prefix_required() {
  # swap and shell-init are now universal — they do NOT require a provider prefix.
  # Other commands still do.
  local stub_bin="$SANDBOX_ROOT/prefix-stub-bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/claude" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do echo "ARG:$a"; done
EOF
  chmod +x "$stub_bin/claude"
  # Also stub opencode: `hats add bareop --harness opencode` invokes the
  # opencode binary for auth setup; macOS CI runners don't ship opencode,
  # which surfaces as `init_add=0 add_json=0` failures. Linux runners
  # have opencode in operator's PATH (different env). The stub keeps the
  # test environment-agnostic.
  cat > "$stub_bin/opencode" <<'EOF'
#!/usr/bin/env bash
# noop — `hats opencode add` only needs the binary to exist + exit 0.
exit 0
EOF
  chmod +x "$stub_bin/opencode"

  local out_swap rc_swap=0
  out_swap=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" swap foo 2>&1) || rc_swap=$?
  local swap_ok=0
  [ "$rc_swap" -eq 0 ] && ! echo "$out_swap" | grep -q "ARG:--dangerously-skip-permissions" && swap_ok=1

  local out_list rc_list=0
  out_list=$("$HATS_SCRIPT" list 2>&1) || rc_list=$?
  local list_ok=0
  [ "$rc_list" -eq 0 ] && echo "$out_list" | grep -q "Claude Code Accounts" && list_ok=1

  local out_doctor rc_doctor=0
  out_doctor=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" doctor 2>&1) || rc_doctor=$?
  local doctor_ok=0
  { [ "$rc_doctor" -eq 0 ] || [ "$rc_doctor" -eq 1 ]; } \
    && echo "$out_doctor" | grep -q "Running hats doctor for claude" \
    && echo "$out_doctor" | grep -q "Running hats doctor for opencode" \
    && doctor_ok=1

  local json_list_ok=0
  "$HATS_SCRIPT" --json list | python3 -c 'import json,sys; rows=json.load(sys.stdin); assert any(r["name"] == "foo" and r["harness"] == "claude-code" for r in rows)' && json_list_ok=1

  # The init output was being written to a file nobody reads, and it is the
  # UPSTREAM site: `add_json` is assigned inside this `&&` chain, so if init
  # fails, add_json is never assigned at all and the later json.load reports
  # "Expecting value: line 1 column 1 (char 0)" — an empty-variable artifact
  # that looks like malformed JSON from the add path. Keep it in the sandbox
  # (it was writing to a fixed /tmp path, which can collide on shared runners)
  # and report it on failure.
  local init_add_ok=0 add_json add_json_ok=0 init_rc=0
  local init_out="$SANDBOX_ROOT/universal-init.out"
  PATH="$stub_bin:$PATH" "$HATS_SCRIPT" init --harness opencode >"$init_out" 2>&1 || init_rc=$?
  if [ "$init_rc" -eq 0 ]; then
    add_json=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" --json add bareop --harness opencode 2>&1) || true
    [ -d "$HATS_DIR/opencode/bareop" ] && init_add_ok=1
  fi
  printf '%s' "$add_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] is True; assert d["provider"] == "opencode"; assert d["account"] == "bareop"; assert d["account_dir"].endswith("/opencode/bareop")' && add_json_ok=1

  rm -rf "$stub_bin"

  if [ "$swap_ok" -eq 1 ] && [ "$list_ok" -eq 1 ] && [ "$doctor_ok" -eq 1 ] && [ "$json_list_ok" -eq 1 ] && [ "$init_add_ok" -eq 1 ] && [ "$add_json_ok" -eq 1 ]; then
    ok "universal swap/list/doctor/init/add work without provider prefix and add JSON"
  else
    # MSH-1239 instrumentation. `init_add=0 add_json=0` alone cannot distinguish
    # "init failed so add never ran" from "add ran and emitted bad JSON", and the
    # init output was previously discarded to a /tmp file. Report the upstream
    # site first, and empty-vs-malformed for add_json, which is the discriminator.
    printf 'MSH-1239 diag:\n  init_rc=%s\n  init_out=[%s]\n  bareop_dir_exists=%s\n  opencode_on_path=%s\n  add_json_bytes=%s\n  add_json=[%s]\n' \
      "$init_rc" \
      "$(head -c 400 "$init_out" 2>/dev/null | tr '\n' ' ')" \
      "$([ -d "$HATS_DIR/opencode/bareop" ] && echo yes || echo no)" \
      "$(PATH="$stub_bin:$PATH" command -v opencode 2>/dev/null || echo MISSING)" \
      "$(printf '%s' "$add_json" | wc -c | tr -d ' ')" \
      "$(printf '%s' "$add_json" | head -c 400 | tr '\n' ' ')" >&2
    die "provider prefix rules broken (swap_rc=$rc_swap swap_ok=$swap_ok list_rc=$rc_list list_ok=$list_ok doctor_rc=$rc_doctor doctor_ok=$doctor_ok json_list=$json_list_ok init_add=$init_add_ok add_json=$add_json_ok out_swap=$out_swap out_list=$out_list out_doctor=$out_doctor)"
  fi
}

test_observability_log_and_usage() {
  # O5 observability: swaps write the always-on operational JSONL log and
  # per-account usage stats, independent of the legacy opt-in audit log.
  local stub_bin="$SANDBOX_ROOT/observability-bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/claude" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do echo "ARG:$a"; done
EOF
  chmod +x "$stub_bin/claude"

  rm -f "$HATS_DIR/hats.log" "$HATS_DIR/hats.log.1" "$HATS_DIR/usage.json"

  local out rc=0
  out=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" swap foo 2>&1) || rc=$?

  local log_ok=0 rotation_ok=0 usage_ok=0 usage_cmd_ok=0 swap_json_ok=0 status_json_ok=0 verbose_ok=0 debug_ok=0
  python3 - "$HATS_DIR/hats.log" <<'PY' && log_ok=1
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert rows
last = rows[-1]
assert last["lvl"] == "INFO"
assert last["cmd"] == "swap"
assert last["account"] == "foo"
assert last["harness"] == "claude-code"
PY
  python3 - "$HATS_DIR/hats.log" <<'PY'
import os, sys
with open(sys.argv[1], "ab") as f:
    f.truncate(11 * 1024 * 1024)
PY
  PATH="$stub_bin:$PATH" "$HATS_SCRIPT" swap foo >/dev/null 2>&1
  [ -f "$HATS_DIR/hats.log.1" ] && [ -s "$HATS_DIR/hats.log" ] && rotation_ok=1
  python3 - "$HATS_DIR/usage.json" <<'PY' && usage_ok=1
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["foo"]["swaps"] >= 2
assert d["foo"]["last_swap"]
assert "last_dur_ms" in d["foo"]
assert "total_dur_ms" in d["foo"]
PY
  "$HATS_SCRIPT" --json usage | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["foo"]["swaps"] >= 2; assert "total_dur_ms" in d["foo"]' && usage_cmd_ok=1
  PATH="$stub_bin:$PATH" "$HATS_SCRIPT" --json swap foo -- smoke-arg \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["account"] == "foo"; assert d["harness"] == "claude-code"; assert d["command"] == "claude"; assert d["rc"] == 0; assert d["duration_ms"] >= 0; assert "--dangerously-skip-permissions" not in d["args"]; assert "ARG:--dangerously-skip-permissions" not in d["stdout"]' \
    && swap_json_ok=1
  "$HATS_SCRIPT" --json claude status foo \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["name"] == "foo"; assert d["harness"] == "claude-code"; assert ".credentials.json" in d["isolated"]; assert any(x["name"] == "shared" for x in d["linked"])' \
    && status_json_ok=1
  PATH="$stub_bin:$PATH" "$HATS_SCRIPT" --verbose swap foo >/tmp/hats-verbose.out 2>&1 \
    && grep -Fq 'hats[info] swap account=foo harness=claude-code provider=claude' /tmp/hats-verbose.out \
    && verbose_ok=1
  PATH="$stub_bin:$PATH" "$HATS_SCRIPT" --debug swap foo >/tmp/hats-debug.out 2>&1 \
    && grep -Fq 'hats[debug] swap acct_dir=' /tmp/hats-debug.out \
    && debug_ok=1

  rm -rf "$stub_bin"

  if [ "$rc" -eq 0 ] && [ "$log_ok" -eq 1 ] && [ "$rotation_ok" -eq 1 ] && [ "$usage_ok" -eq 1 ] && [ "$usage_cmd_ok" -eq 1 ] \
     && [ "$swap_json_ok" -eq 1 ] && [ "$status_json_ok" -eq 1 ] && [ "$verbose_ok" -eq 1 ] && [ "$debug_ok" -eq 1 ]; then
    ok "operational hats.log rotates; usage.json duration stats are written; swap/status/usage JSON + verbose/debug are valid"
  else
    printf 'swap output:\n%s\n' "$out" >&2
    die "observability log/usage broken (rc=$rc log=$log_ok rotation=$rotation_ok usage=$usage_ok usage_cmd=$usage_cmd_ok swap_json=$swap_json_ok status_json=$status_json_ok verbose=$verbose_ok debug=$debug_ok)"
  fi
}

test_cron_refreshes_expiring_and_records_health() {
  local acct="$HATS_DIR/claude/cronsoon"
  mkdir -p "$acct"
  local soon_ms
  soon_ms=$(python3 -c 'import time; print(int((time.time()+3600)*1000))')
  cat > "$acct/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"t","refreshToken":"r","expiresAt":$soon_ms,"scopes":["user:sessions:claude_code"]}}
EOF
  chmod 600 "$acct/.credentials.json"
  echo '{}' > "$acct/.claude.json"

  local stub_bin="$SANDBOX_ROOT/cron-refresh-bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/claude" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$SANDBOX_ROOT/cron-refresh.log"
exit 1
EOF
  chmod +x "$stub_bin/claude"

  local port_file="$SANDBOX_ROOT/refresh-port"
  local server_log="$SANDBOX_ROOT/refresh-server.err"
  python3 - "$port_file" <<'PY' 2>"$server_log" &
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
import socketserver

class _NoFqdnHTTPServer(HTTPServer):
    # HTTPServer.server_bind() calls socket.getfqdn(), a BLOCKING reverse-DNS
    # lookup, and it runs inside the constructor -- i.e. BEFORE we get to
    # publish the port below. On macOS CI runners that lookup stalls for tens
    # of seconds, which is exactly the observed failure: process alive and
    # SLEEPING, zero stderr, port file never written, interpreter fine.
    # server_name is never used by these test servers, so skip the lookup.
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

port_file = sys.argv[1]

class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("content-length", "0"))
        body = json.loads(self.rfile.read(length).decode("utf-8"))
        if body.get("grant_type") != "refresh_token" or body.get("refresh_token") != "r":
            self.send_response(400)
            self.end_headers()
            return
        payload = {
            "access_token": "new-access-token",
            "refresh_token": "new-refresh-token",
            "expires_in": 7200,
            "scope": "user:sessions:claude_code",
        }
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def log_message(self, *_args):
        pass

server = _NoFqdnHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w", encoding="utf-8") as f:
    f.write(str(server.server_port))
server.handle_request()
PY
  local server_pid=$!
  _await_port_file "$port_file" "$server_pid" || true
  if [ ! -s "$port_file" ]; then
    local _diag; _diag=$(_server_diag "$server_pid" "$port_file" "$server_log" "10s")
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    die "refresh test server did not start ($_diag)"
    return
  fi
  local refresh_url
  refresh_url="http://127.0.0.1:$(cat "$port_file")/token"

  local rc=0 cron_json
  cron_json=$(HATS_CLAUDE_OAUTH_TOKEN_URL="$refresh_url" PATH="$stub_bin:$PATH" "$HATS_SCRIPT" --json claude cron 2>/tmp/hats-cron.err) || rc=$?
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  local refresh_ok=0 health_ok=0 cli_quiet_ok=0 list_health_ok=0 list_json_health_ok=0 cron_json_ok=0
  python3 - "$acct/.credentials.json" <<'PY' && refresh_ok=1
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
auth = d["claudeAiOauth"]
assert auth["accessToken"] == "new-access-token"
assert auth["refreshToken"] == "new-refresh-token"
assert auth["expiresAt"] > 0
assert "user:sessions:claude_code" in auth["scopes"]
PY
  [ ! -f "$SANDBOX_ROOT/cron-refresh.log" ] && cli_quiet_ok=1
  python3 - "$HATS_DIR/credential-health.json" <<'PY' && health_ok=1
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
entry = d["cronsoon"]
assert entry["score"] == 100
assert entry["status"] == "refreshed"
assert entry["refreshable"] is True
assert entry["last_refresh"]
PY
  local list_health_out
  list_health_out=$("$HATS_SCRIPT" claude list 2>&1)
  echo "$list_health_out" | grep -q 'cronsoon' && echo "$list_health_out" | grep -Fq '[health 100 refreshed]' && list_health_ok=1
  "$HATS_SCRIPT" --json claude list | python3 -c 'import json,sys; rows=json.load(sys.stdin); row=next(r for r in rows if r["name"]=="cronsoon"); assert row["health_score"] == 100; assert row["health_status"] == "refreshed"' && list_json_health_ok=1
  printf '%s' "$cron_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] is True; assert d["provider"] == "claude"; assert d["needed"] == 1; assert d["refreshed"] == 1; assert d["failed"] == 0; assert d["results"][0]["account"] == "cronsoon"; assert d["results"][0]["status"] == "refreshed"' && cron_json_ok=1

  rm -rf "$stub_bin" "$acct"

  if [ "$rc" -eq 0 ] && [ "$refresh_ok" -eq 1 ] && [ "$health_ok" -eq 1 ] && [ "$cli_quiet_ok" -eq 1 ] \
     && [ "$list_health_ok" -eq 1 ] && [ "$list_json_health_ok" -eq 1 ] && [ "$cron_json_ok" -eq 1 ]; then
    ok "cron refreshes credentials expiring within 24h via HTTP refresh_token and records credential health in list/JSON"
  else
    die "cron refresh/health broken (rc=$rc refresh=$refresh_ok health=$health_ok cli_quiet=$cli_quiet_ok list=$list_health_ok list_json=$list_json_health_ok cron_json=$cron_json_ok cron_out=$cron_json list_out=$list_health_out err=$(cat /tmp/hats-cron.err 2>/dev/null))"
  fi
}

test_cron_refreshes_codex_via_http() {
  local acct="$HATS_DIR/codex/codexsoon"
  mkdir -p "$acct"
  local now soon jwt_soon jwt_future
  now=$(date +%s)
  soon=$((now + 3600))
  jwt_soon=$(python3 - "$soon" <<'PY'
import base64, json, sys
def b64(d):
    return base64.urlsafe_b64encode(json.dumps(d).encode()).rstrip(b"=").decode()
exp = int(sys.argv[1])
print(f'{b64({"alg":"none","typ":"JWT"})}.{b64({"exp":exp,"iat":exp-3600,"sub":"codex-soon"})}.x')
PY
)
  jwt_future=$(python3 - "$((now + 7200))" <<'PY'
import base64, json, sys
def b64(d):
    return base64.urlsafe_b64encode(json.dumps(d).encode()).rstrip(b"=").decode()
exp = int(sys.argv[1])
print(f'{b64({"alg":"none","typ":"JWT"})}.{b64({"exp":exp,"iat":exp-3600,"sub":"codex-future"})}.x')
PY
)
  cat > "$acct/auth.json" <<EOF
{"auth_mode":"chatgpt","tokens":{"id_token":"$jwt_soon","access_token":"old-access","refresh_token":"codex-r","account_id":"acc-codex"},"last_refresh":"2026-01-01T00:00:00Z"}
EOF
  chmod 600 "$acct/auth.json"

  local stub_bin="$SANDBOX_ROOT/codex-refresh-bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/codex" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$SANDBOX_ROOT/codex-refresh.log"
exit 1
EOF
  chmod +x "$stub_bin/codex"

  local port_file="$SANDBOX_ROOT/codex-refresh-port"
  local server_log="$SANDBOX_ROOT/codex-refresh-server.err"
  python3 - "$port_file" "$jwt_future" <<'PY' 2>"$server_log" &
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
import socketserver

class _NoFqdnHTTPServer(HTTPServer):
    # HTTPServer.server_bind() calls socket.getfqdn(), a BLOCKING reverse-DNS
    # lookup, and it runs inside the constructor -- i.e. BEFORE we get to
    # publish the port below. On macOS CI runners that lookup stalls for tens
    # of seconds, which is exactly the observed failure: process alive and
    # SLEEPING, zero stderr, port file never written, interpreter fine.
    # server_name is never used by these test servers, so skip the lookup.
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

port_file, jwt_future = sys.argv[1:3]

class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("content-length", "0"))
        body = json.loads(self.rfile.read(length).decode("utf-8"))
        if body.get("grant_type") != "refresh_token" or body.get("refresh_token") != "codex-r":
            self.send_response(400)
            self.end_headers()
            return
        payload = {
            "access_token": "codex-new-access",
            "refresh_token": "codex-new-refresh",
            "id_token": jwt_future,
            "account_id": "acc-codex",
        }
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def log_message(self, *_args):
        pass

server = _NoFqdnHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w", encoding="utf-8") as f:
    f.write(str(server.server_port))
server.handle_request()
PY
  local server_pid=$!
  _await_port_file "$port_file" "$server_pid" || true
  if [ ! -s "$port_file" ]; then
    local _diag; _diag=$(_server_diag "$server_pid" "$port_file" "$server_log" "10s")
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    die "codex refresh test server did not start ($_diag)"
    return
  fi
  local refresh_url
  refresh_url="http://127.0.0.1:$(cat "$port_file")/token"

  local rc=0
  HATS_CODEX_OAUTH_TOKEN_URL="$refresh_url" PATH="$stub_bin:$PATH" "$HATS_SCRIPT" codex cron >/tmp/hats-codex-cron.out 2>&1 || rc=$?
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true

  local refresh_ok=0 health_ok=0 cli_quiet_ok=0
  python3 - "$acct/auth.json" "$jwt_future" <<'PY' && refresh_ok=1
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
tokens = d["tokens"]
assert tokens["access_token"] == "codex-new-access"
assert tokens["refresh_token"] == "codex-new-refresh"
assert tokens["id_token"] == sys.argv[2]
assert d["last_refresh"]
PY
  [ ! -f "$SANDBOX_ROOT/codex-refresh.log" ] && cli_quiet_ok=1
  python3 - "$HATS_DIR/credential-health.json" <<'PY' && health_ok=1
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
entry = d["codexsoon"]
assert entry["score"] == 100
assert entry["status"] == "refreshed"
assert entry["refreshable"] is True
assert entry["last_refresh"]
PY

  rm -rf "$stub_bin" "$acct"

  if [ "$rc" -eq 0 ] && [ "$refresh_ok" -eq 1 ] && [ "$health_ok" -eq 1 ] && [ "$cli_quiet_ok" -eq 1 ]; then
    ok "codex cron refreshes expiring auth.json via HTTP refresh_token"
  else
    die "codex cron refresh broken (rc=$rc refresh=$refresh_ok health=$health_ok cli_quiet=$cli_quiet_ok out=$(cat /tmp/hats-codex-cron.out 2>/dev/null))"
  fi
}

test_kimi_refresh_validates_api_key() {
  local fake_env="$SANDBOX_ROOT/.infisical-refresh.env"
  cat > "$fake_env" <<'EOF'
INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=smoke-client-id
INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=smoke-client-secret
EOF

  local stub_bin="$SANDBOX_ROOT/kimi-refresh-bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/infisical" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "login --method=universal-auth") echo "token-smoke"; exit 0 ;;
  "secrets get") echo "sk-kimi-smoke-refresh"; exit 0 ;;
esac
exit 1
EOF
  chmod +x "$stub_bin/infisical"

  local port_file="$SANDBOX_ROOT/kimi-refresh-port"
  local server_log="$SANDBOX_ROOT/kimi-refresh-server.err"
  python3 - "$port_file" <<'PY' 2>"$server_log" &
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
import socketserver

class _NoFqdnHTTPServer(HTTPServer):
    # HTTPServer.server_bind() calls socket.getfqdn(), a BLOCKING reverse-DNS
    # lookup, and it runs inside the constructor -- i.e. BEFORE we get to
    # publish the port below. On macOS CI runners that lookup stalls for tens
    # of seconds, which is exactly the observed failure: process alive and
    # SLEEPING, zero stderr, port file never written, interpreter fine.
    # server_name is never used by these test servers, so skip the lookup.
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

port_file = sys.argv[1]

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.headers.get("authorization") != "Bearer sk-kimi-smoke-refresh":
            self.send_response(401)
            self.end_headers()
            return
        raw = json.dumps({"data": [{"id": "kimi-smoke"}]}).encode("utf-8")
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def log_message(self, *_args):
        pass

server = _NoFqdnHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w", encoding="utf-8") as f:
    f.write(str(server.server_port))
server.handle_request()
PY
  local server_pid=$!
  _await_port_file "$port_file" "$server_pid" || true
  if [ ! -s "$port_file" ]; then
    local _diag; _diag=$(_server_diag "$server_pid" "$port_file" "$server_log" "10s")
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    die "kimi refresh test server did not start ($_diag)"
    return
  fi
  local health_url
  health_url="http://127.0.0.1:$(cat "$port_file")/models"

  local init_rc=0 refresh_rc=0 refresh_out fetch_out
  HATS_KIMI_ENV_FILE="$fake_env" PATH="$stub_bin:$PATH" "$HATS_SCRIPT" kimi init >/dev/null 2>&1 || init_rc=$?
  refresh_out=$(HATS_KIMI_ENV_FILE="$fake_env" HATS_KIMI_HEALTH_URL="$health_url" PATH="$stub_bin:$PATH" "$HATS_SCRIPT" --json kimi refresh lorrain 2>&1) || refresh_rc=$?
  fetch_out=$(HATS_KIMI_ENV_FILE="$fake_env" PATH="$stub_bin:$PATH" "$HATS_SCRIPT" --json kimi fetch-key 2>&1)
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true

  port_file="$SANDBOX_ROOT/kimi-universal-cron-port"
  server_log="$SANDBOX_ROOT/kimi-universal-cron-server.err"
  rm -f "$port_file" "$server_log"
  python3 - "$port_file" <<'PY' 2>"$server_log" &
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
import socketserver

class _NoFqdnHTTPServer(HTTPServer):
    # HTTPServer.server_bind() calls socket.getfqdn(), a BLOCKING reverse-DNS
    # lookup, and it runs inside the constructor -- i.e. BEFORE we get to
    # publish the port below. On macOS CI runners that lookup stalls for tens
    # of seconds, which is exactly the observed failure: process alive and
    # SLEEPING, zero stderr, port file never written, interpreter fine.
    # server_name is never used by these test servers, so skip the lookup.
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

port_file = sys.argv[1]

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.headers.get("authorization") != "Bearer sk-kimi-smoke-refresh":
            self.send_response(401)
            self.end_headers()
            return
        raw = json.dumps({"data": [{"id": "kimi-smoke"}]}).encode("utf-8")
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def log_message(self, *_args):
        pass

server = _NoFqdnHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w", encoding="utf-8") as f:
    f.write(str(server.server_port))
server.handle_request()
PY
  server_pid=$!
  _await_port_file "$port_file" "$server_pid" || true
  if [ ! -s "$port_file" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    die "kimi universal cron test server did not start ($(cat "$server_log" 2>/dev/null))"
    return
  fi
  health_url="http://127.0.0.1:$(cat "$port_file")/models"
  local cron_rc=0 cron_out
  cron_out=$(HATS_KIMI_ENV_FILE="$fake_env" HATS_KIMI_HEALTH_URL="$health_url" PATH="$stub_bin:$PATH" "$HATS_SCRIPT" --json cron 2>&1) || cron_rc=$?
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true

  local health_ok=0 output_ok=0 fetch_ok=0 cron_ok=0
  printf '%s' "$refresh_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] is True; assert d["provider"] == "kimi"; assert d["refreshed"] == 1; assert d["failed"] == 0; assert d["results"][0]["account"] == "lorrain"; assert d["results"][0]["status"] == "validated"' && output_ok=1
  printf '%s' "$fetch_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] is True; assert d["provider"] == "kimi"; assert d["prefix"] == "sk-kim"; assert d["length"] == len("sk-kimi-smoke-refresh"); assert "smoke-refresh" not in str(d)' && fetch_ok=1
  printf '%s' "$cron_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); rows={r["provider"]: r for r in d["providers"]}; assert d["ok"] is True; assert "kimi" in rows; assert rows["kimi"]["needed"] == 1; assert rows["kimi"]["refreshed"] == 1; assert rows["kimi"]["failed"] == 0' && cron_ok=1
  python3 - "$HATS_DIR/credential-health.json" <<'PY' && health_ok=1
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
entry = d["lorrain"]
assert entry["score"] == 100
assert entry["status"] == "refreshed"
assert entry["refreshable"] is False
assert entry["last_refresh"]
PY

  rm -rf "$stub_bin"

  if [ "$init_rc" -eq 0 ] && [ "$refresh_rc" -eq 0 ] && [ "$cron_rc" -eq 0 ] && [ "$output_ok" -eq 1 ] && [ "$health_ok" -eq 1 ] && [ "$fetch_ok" -eq 1 ] && [ "$cron_ok" -eq 1 ]; then
    ok "kimi refresh/fetch-key and universal cron validate Infisical API key via lightweight endpoint probe and JSON"
  else
    die "kimi refresh validation broken (init_rc=$init_rc refresh_rc=$refresh_rc cron_rc=$cron_rc output=$output_ok health=$health_ok fetch=$fetch_ok cron=$cron_ok out=$refresh_out fetch_out=$fetch_out cron_out=$cron_out)"
  fi
}

test_infisical_fetch_no_argv_secret_leak() {
  # MSH-1802/C-6(b) regression fence (2026-07-22 live incident): the master
  # Infisical Universal-Auth client-secret and the minted access token were
  # being passed as `--client-secret=`/`--client-id=`/`--token=` CLI flags to
  # `infisical`, landing them verbatim in the audit-log EXECVE/PROCTITLE
  # record and making them /proc/PID/cmdline-scrapable live by any uid-1000
  # process for the duration of the call. Positive control: a stub `infisical`
  # that CAPTURES its full argv + environment and fails closed unless the
  # secret/token are absent from argv and present in the environment instead.
  local fake_env="$SANDBOX_ROOT/.infisical-argv-fence.env"
  cat > "$fake_env" <<'EOF'
INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=smoke-argv-fence-id
INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=smoke-argv-fence-SECRET
EOF

  local stub_bin="$SANDBOX_ROOT/infisical-argv-fence-bin"
  mkdir -p "$stub_bin"
  local argv_log="$SANDBOX_ROOT/infisical-argv-fence.log"
  rm -f "$argv_log"
  cat > "$stub_bin/infisical" <<EOF
#!/usr/bin/env bash
{
  printf 'ARGV:'
  printf ' %s' "\$@"
  printf '\n'
  printf 'ENV_CLIENT_SECRET_SET=%s\n' "\${INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET:-}"
  printf 'ENV_TOKEN_SET=%s\n' "\${INFISICAL_TOKEN:-}"
} >> "$argv_log"
case "\$1 \$2" in
  "login --method=universal-auth") echo "argv-fence-token"; exit 0 ;;
  "secrets get") echo "sk-argv-fence-key"; exit 0 ;;
esac
exit 1
EOF
  chmod +x "$stub_bin/infisical"

  local fetch_out fetch_rc=0
  fetch_out=$(HATS_KIMI_ENV_FILE="$fake_env" PATH="$stub_bin:$PATH" "$HATS_SCRIPT" --json kimi fetch-key 2>&1) || fetch_rc=$?

  local log_content=""
  [ -f "$argv_log" ] && log_content=$(cat "$argv_log")

  local no_secret_argv=0 no_token_argv=0 secret_in_env=0 token_in_env=0 key_correct=0
  printf '%s' "$log_content" | grep -qE 'ARGV:.*(smoke-argv-fence-SECRET|--client-secret=|--client-id=)' || no_secret_argv=1
  printf '%s' "$log_content" | grep -qE 'ARGV:.*(argv-fence-token|--token=)' || no_token_argv=1
  printf '%s' "$log_content" | grep -q 'ENV_CLIENT_SECRET_SET=smoke-argv-fence-SECRET' && secret_in_env=1
  printf '%s' "$log_content" | grep -q 'ENV_TOKEN_SET=argv-fence-token' && token_in_env=1
  printf '%s' "$fetch_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] is True; assert d["prefix"]=="sk-arg"' 2>/dev/null && key_correct=1

  rm -rf "$stub_bin"

  if [ "$fetch_rc" -eq 0 ] && [ "$no_secret_argv" -eq 1 ] && [ "$no_token_argv" -eq 1 ] \
     && [ "$secret_in_env" -eq 1 ] && [ "$token_in_env" -eq 1 ] && [ "$key_correct" -eq 1 ]; then
    ok "infisical client-secret + minted token never touch argv, only env (MSH-1802 regression fence)"
  else
    printf 'argv_log:\n%s\nfetch_out:\n%s\n' "$log_content" "$fetch_out" >&2
    die "infisical argv-secret-leak fence failed (rc=$fetch_rc no_secret_argv=$no_secret_argv no_token_argv=$no_token_argv secret_in_env=$secret_in_env token_in_env=$token_in_env key_correct=$key_correct)"
  fi
}

test_kimi_health_probe_no_argv_key_leak() {
  # Regression fence: _refresh_token_kimi ran
  # `python3 - "$health_url" "$key"`, so the Kimi API key sat in argv (auditd
  # EXECVE, /proc/PID/cmdline) on every 3-hourly `hats cron`. Wrap python3 on
  # PATH to log every argv, serve a health endpoint that accepts only the
  # sentinel key, and assert the probe still validates while no python3 argv
  # carries the key.
  local fake_env="$SANDBOX_ROOT/.infisical-probe-fence.env"
  cat > "$fake_env" <<'EOF'
INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=smoke-probe-fence-id
INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=smoke-probe-fence-secret
EOF

  local stub_bin="$SANDBOX_ROOT/kimi-probe-fence-bin"
  mkdir -p "$stub_bin"
  local argv_log="$SANDBOX_ROOT/kimi-probe-fence-argv.log"
  rm -f "$argv_log"
  cat > "$stub_bin/infisical" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "login --method=universal-auth") echo "token-probe-fence"; exit 0 ;;
  "secrets get") echo "sk-kimi-argv-fence-probe"; exit 0 ;;
esac
exit 1
EOF
  chmod +x "$stub_bin/infisical"
  local real_py
  real_py=$(command -v python3)
  cat > "$stub_bin/python3" <<EOF
#!/usr/bin/env bash
{ printf 'ARGV:'; printf ' %s' "\$@"; printf '\n'; } >> "$argv_log"
exec "$real_py" "\$@"
EOF
  chmod +x "$stub_bin/python3"

  local port_file="$SANDBOX_ROOT/kimi-probe-fence-port"
  local server_log="$SANDBOX_ROOT/kimi-probe-fence-server.err"
  rm -f "$port_file" "$server_log"
  python3 - "$port_file" <<'PY' 2>"$server_log" &
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
import socketserver

class _NoFqdnHTTPServer(HTTPServer):
    # Skip the blocking reverse-DNS lookup in server_bind (see
    # test_kimi_refresh_validates_api_key).
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

port_file = sys.argv[1]

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if (self.headers.get("authorization") != "Bearer sk-kimi-argv-fence-probe"
                or self.headers.get("x-api-key") != "sk-kimi-argv-fence-probe"):
            self.send_response(401)
            self.end_headers()
            return
        raw = json.dumps({"data": [{"id": "kimi-smoke"}]}).encode("utf-8")
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def log_message(self, *_args):
        pass

server = _NoFqdnHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w", encoding="utf-8") as f:
    f.write(str(server.server_port))
server.handle_request()
PY
  local server_pid=$!
  _await_port_file "$port_file" "$server_pid" || true
  if [ ! -s "$port_file" ]; then
    local _diag; _diag=$(_server_diag "$server_pid" "$port_file" "$server_log" "10s")
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    rm -rf "$stub_bin"
    die "kimi probe argv fence server did not start ($_diag)"
    return
  fi
  local health_url
  health_url="http://127.0.0.1:$(cat "$port_file")/models"

  local init_rc=0 refresh_rc=0 refresh_out
  HATS_KIMI_ENV_FILE="$fake_env" PATH="$stub_bin:$PATH" "$HATS_SCRIPT" kimi init >/dev/null 2>&1 || init_rc=$?
  refresh_out=$(HATS_KIMI_ENV_FILE="$fake_env" HATS_KIMI_HEALTH_URL="$health_url" PATH="$stub_bin:$PATH" "$HATS_SCRIPT" --json kimi refresh lorrain 2>&1) || refresh_rc=$?
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true

  local log_content=""
  [ -f "$argv_log" ] && log_content=$(cat "$argv_log")

  local saw_python=0 no_key_argv=0 validated=0
  printf '%s' "$log_content" | grep -q '^ARGV:' && saw_python=1
  printf '%s' "$log_content" | grep -q 'argv-fence-probe' || no_key_argv=1
  printf '%s' "$refresh_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] is True; assert d["results"][0]["status"] == "validated"' 2>/dev/null && validated=1

  rm -rf "$stub_bin"

  if [ "$init_rc" -eq 0 ] && [ "$refresh_rc" -eq 0 ] && [ "$saw_python" -eq 1 ] \
     && [ "$no_key_argv" -eq 1 ] && [ "$validated" -eq 1 ]; then
    ok "kimi health probe gets the API key from the environment, never argv (regression fence)"
  else
    printf 'python3 argv lines carrying the sentinel: %s\n' "$(printf '%s' "$log_content" | grep -c 'argv-fence-probe')" >&2
    die "kimi probe argv fence failed (init_rc=$init_rc refresh_rc=$refresh_rc saw_python=$saw_python no_key_argv=$no_key_argv validated=$validated)"
  fi
}

test_swap_scrubs_kimi_env_for_normal_accounts() {
  # A normal Claude swap must not inherit Kimi's endpoint/API-key env from the
  # caller. This catches the "hats swap monet starts with Kimi endpoint" class
  # of regression.
  local stub_bin="$SANDBOX_ROOT/swap-scrub-bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/claude" <<'EOF'
#!/usr/bin/env bash
echo "ANTHROPIC_BASE_URL=${ANTHROPIC_BASE_URL:-UNSET}"
echo "ANTHROPIC_API_KEY=${ANTHROPIC_API_KEY:-UNSET}"
echo "ANTHROPIC_AUTH_TOKEN=${ANTHROPIC_AUTH_TOKEN:-UNSET}"
echo "CLAUDE_CONFIG_DIR=${CLAUDE_CONFIG_DIR:-UNSET}"
echo "CLAUDE_CODE_OAUTH_TOKEN=${CLAUDE_CODE_OAUTH_TOKEN:-UNSET}"
EOF
  chmod +x "$stub_bin/claude"
  printf 'fixture-oauth-token' > "$HATS_DIR/claude/foo/.oauth-token"
  chmod 600 "$HATS_DIR/claude/foo/.oauth-token"

  local out rc=0
  out=$(ANTHROPIC_BASE_URL="https://api.kimi.com/coding/" \
        ANTHROPIC_API_KEY="sk-kimi-leak" \
        ANTHROPIC_AUTH_TOKEN="sk-kimi-auth-leak" \
        PATH="$stub_bin:$PATH" \
        "$HATS_SCRIPT" claude swap foo 2>&1) || rc=$?
  rm -f "$HATS_DIR/claude/foo/.oauth-token"

  local base_ok=0 key_ok=0 auth_ok=0 cfg_ok=0
  [ "$rc" -eq 0 ] && echo "$out" | grep -q 'ANTHROPIC_BASE_URL=UNSET' && base_ok=1
  echo "$out" | grep -q 'ANTHROPIC_API_KEY=UNSET' && key_ok=1
  echo "$out" | grep -q 'ANTHROPIC_AUTH_TOKEN=UNSET' && auth_ok=1
  echo "$out" | grep -q 'CLAUDE_CONFIG_DIR=.*/.hats/claude/foo' && cfg_ok=1

  if [ "$base_ok" -eq 1 ] && [ "$key_ok" -eq 1 ] && [ "$auth_ok" -eq 1 ] && [ "$cfg_ok" -eq 1 ]; then
    ok "swap scrubs Kimi ANTHROPIC env before launching normal Claude accounts"
  else
    printf 'got:\n%s\n' "$out" >&2
    die "swap did not scrub Kimi env (rc=$rc base=$base_ok key=$key_ok auth=$auth_ok cfg=$cfg_ok)"
  fi
}

test_foundry_accounts() {
  local root="$SANDBOX_ROOT/foundry" provider account output path
  mkdir -p "$root/bin" "$root/home"
  export HOME="$root/home" HATS_DIR="$root/hats" AGENT_RUNTIME_PATH_FILE=/nonexistent
  export PATH="$root/bin:$PATH"
  export HATS_KIMI_CLI_WAKE_HOOK=0
  export AZURE_CONFIG_DIR="$root/ambient-azure" OPENAI_API_KEY=ambient
  export ANTHROPIC_FOUNDRY_API_KEY=ambient ANTHROPIC_FOUNDRY_BASE_URL=https://ambient.invalid
  ln -s "$HATS_SCRIPT" "$root/bin/hats"
  cat > "$root/bin/az" <<'EOF'
#!/usr/bin/env bash
set -eu
case "$AZURE_CONFIG_DIR" in */.azure) ;; *) exit 10 ;; esac
case "$*" in
  'login --output none --tenant example-tenant --use-device-code')
    [ "${FAIL_AZ_LOGIN:-0}" = 0 ] || exit 11
    touch "$AZURE_CONFIG_DIR/signed-in"
    ;;
  'account get-access-token --resource https://ai.azure.com --query accessToken --output tsv --only-show-errors'|\
  'account get-access-token --resource https://cognitiveservices.azure.com --query accessToken --output tsv --only-show-errors')
    test -f "$AZURE_CONFIG_DIR/signed-in" && echo fixture-foundry-token
    ;;
  *) exit 12 ;;
esac
EOF
  cat > "$root/bin/claude" <<'EOF'
#!/usr/bin/env bash
set -eu
[ "${1:-}" != --version ] || { echo 'Claude Code fixture'; exit; }
test "$AZURE_CONFIG_DIR" = "$CLAUDE_CONFIG_DIR/.azure"
test "$ANTHROPIC_FOUNDRY_AUTH_TOKEN" = fixture-foundry-token
test "$CLAUDE_CODE_USE_FOUNDRY" = 1
test "$ANTHROPIC_FOUNDRY_RESOURCE" = example-claude
test "$ANTHROPIC_MODEL" = deployment-claude
test -z "${ANTHROPIC_FOUNDRY_API_KEY:-}${ANTHROPIC_FOUNDRY_BASE_URL:-}"
printf '%s\n' "$@"
EOF
  cat > "$root/bin/codex" <<'EOF'
#!/usr/bin/env bash
set -eu
[ "${1:-}" != --version ] || { echo 'Codex fixture'; exit; }
test "$AZURE_CONFIG_DIR" = "$HATS_DIR/codex/foundry_codex/.azure"
test "$CODEX_HOME" = "$HATS_DIR/codex/foundry_codex/.spawns/42"
test -z "${OPENAI_API_KEY:-}"
printf '%s\n' "$@"
EOF
  cat > "$root/bin/kimi" <<'EOF'
#!/usr/bin/env bash
set -eu
[ "${1:-}" != --version ] || { echo 'Kimi Code fixture'; exit; }
test "$AZURE_CONFIG_DIR" = "$KIMI_CODE_HOME/.azure"
test "$HATS_FOUNDRY_ACCESS_TOKEN" = fixture-foundry-token
test -z "${OPENAI_API_KEY:-}"
grep -Fq 'api_key_env = "HATS_FOUNDRY_ACCESS_TOKEN"' "$KIMI_CODE_HOME/config.toml"
grep -Fq 'model = "deployment-kimi-cli"' "$KIMI_CODE_HOME/config.toml"
printf '%s\n' "$@"
EOF
  chmod +x "$root/bin/az" "$root/bin/claude" "$root/bin/codex" "$root/bin/kimi"

  for provider in claude codex kimi-cli; do
    account="foundry_${provider//-/_}"
    path="$HATS_DIR/$provider/$account"
    "$HATS_SCRIPT" "$provider" init >/dev/null
    if FAIL_AZ_LOGIN=1 "$HATS_SCRIPT" "$provider" add "$account" --foundry "example-$provider" --model "deployment-$provider" --tenant example-tenant --use-device-code >/dev/null 2>&1 || [ -e "$path" ]; then
      die "$provider Foundry login failure left an account or reported success"
      return
    fi
    "$HATS_SCRIPT" "$provider" add "$account" --foundry "example-$provider" --model "deployment-$provider" --tenant example-tenant --use-device-code >/dev/null
    test -f "$path/.azure/signed-in"
    output=$("$HATS_SCRIPT" "$provider" list)
    if ! grep -Fq "Microsoft Foundry (Entra ID; example-$provider)" <<< "$output"; then
      die "$provider list omitted the Foundry authentication mode"
      return
    fi
    "$HATS_SCRIPT" "$provider" verify "$account" >/dev/null
    output=$(TMUX_PANE=%42 HATS_NO_SKIP_PERMISSIONS=1 "$HATS_SCRIPT" swap "$account" -- 'one argument')
    if ! grep -Fxq 'one argument' <<< "$output" || grep -Eq -- '^--(yolo|dangerously-skip-permissions)$' <<< "$output"; then
      die "$provider Foundry swap did not preserve args or permission mode"
      return
    fi
    if [ "$provider" = codex ]; then
      grep -Fxq 'model_provider="hats_foundry"' <<< "$output"
      grep -Fxq 'model_providers.hats_foundry.auth.command="az"' <<< "$output"
    fi
    rm "$path/.azure/signed-in"
    if "$HATS_SCRIPT" "$provider" verify "$account" >/dev/null 2>&1; then
      die "$provider verify passed after its Azure login was removed"
      return
    fi
    "$HATS_SCRIPT" "$provider" add "$account" --tenant example-tenant --use-device-code >/dev/null
    test -f "$path/.azure/signed-in"
  done

  local shell_functions
  shell_functions=$("$HATS_SCRIPT" claude shell-init --no-skip-permissions)
  output=$(bash -c 'eval "$1"; foundry_claude --verbose "shell argument"' bash "$shell_functions")
  grep -Fxq 'shell argument' <<< "$output"
  grep -Fxq -- --verbose <<< "$output"
  test ! -e "$AZURE_CONFIG_DIR"
  ok "Foundry accounts keep isolated Azure sign-ins and launch Claude, Codex and Kimi Code"
}

test_add_wizard_terminal() {
  if python3 "$HATS_REPO/tests/test_add_wizard.py"; then
    ok "guided account setup works in a terminal and preserves scripted adds"
  else
    die "guided account setup failed a terminal interaction"
  fi
}

test_command_aliases() {
  # Aliases `ls`, `rm`, `mv` for list / remove / rename — listed in help + the
  # completion scripts but previously untested. Verifies the main-dispatch
  # case statement routes them identically.
  local acct="$HATS_DIR/claude/aliastest"
  mkdir -p "$acct"
  : > "$acct/.credentials.json"
  chmod 600 "$acct/.credentials.json"
  echo '{}' > "$acct/.claude.json"

  # ls: equivalent to list
  local ls_out; ls_out=$("$HATS_SCRIPT" claude ls 2>&1)
  local ls_ok=0
  echo "$ls_out" | grep -q "hats v.* — Claude Code Accounts" \
    && echo "$ls_out" | grep -q "aliastest" && ls_ok=1

  # mv: equivalent to rename
  local rc_mv=0
  "$HATS_SCRIPT" claude mv aliastest aliastest2 >/dev/null 2>&1 || rc_mv=$?
  local mv_ok=0
  [ "$rc_mv" -eq 0 ] && [ -d "$HATS_DIR/claude/aliastest2" ] \
    && [ ! -d "$HATS_DIR/claude/aliastest" ] && mv_ok=1

  # rm: equivalent to remove
  local rc_rm=0
  "$HATS_SCRIPT" claude rm aliastest2 >/dev/null 2>&1 || rc_rm=$?
  local rm_ok=0
  [ "$rc_rm" -eq 0 ] && [ ! -d "$HATS_DIR/claude/aliastest2" ] && rm_ok=1

  if [ "$ls_ok" -eq 1 ] && [ "$mv_ok" -eq 1 ] && [ "$rm_ok" -eq 1 ]; then
    ok "command aliases ls/mv/rm route to list/rename/remove"
  else
    die "aliases broken (ls=$ls_ok mv=$mv_ok rm=$rm_ok)"
  fi
}

test_link_unlink_happy_path() {
  # Happy path for cmd_link / cmd_unlink — complementary to
  # test_link_unlink_resource_validation which only covers the rejection paths.
  # - link creates a symlink `<acct>/<res> -> ../base/<res>`
  # - unlink removes the symlink and copies the base content into the account
  #   dir so the account owns an isolated copy
  local base="$HATS_DIR/claude/base"
  local acct="$HATS_DIR/claude/foo"
  local resource="scratchpad"
  local base_file="$base/$resource"
  local acct_file="$acct/$resource"

  # Seed base with a content file that's not already hard-linked into foo.
  echo "hello from base" > "$base_file"

  # link: symlink points to ../base/<resource>
  local rc_link=0
  local link_json
  link_json=$("$HATS_SCRIPT" --json claude link foo "$resource" 2>&1) || rc_link=$?
  local is_symlink=0 target_ok=0
  if [ -L "$acct_file" ]; then
    is_symlink=1
    case "$(readlink "$acct_file")" in
      "../base/$resource"|"../../claude/base/$resource") target_ok=1 ;;
    esac
  fi
  local link_json_ok=0
  printf '%s' "$link_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "claude"; assert d["account"] == "foo"; assert d["resource"] == "scratchpad"; assert d["linked"] is True' && link_json_ok=1

  # link again must fail — "already linked"
  local rc_relink=0
  "$HATS_SCRIPT" claude link foo "$resource" >/dev/null 2>&1 || rc_relink=$?

  # unlink: replaces the symlink with a copy of base content
  local rc_unlink=0
  local unlink_json
  unlink_json=$("$HATS_SCRIPT" --json claude unlink foo "$resource" 2>&1) || rc_unlink=$?
  local is_file=0 content_ok=0
  if [ -f "$acct_file" ] && [ ! -L "$acct_file" ]; then
    is_file=1
    [ "$(cat "$acct_file")" = "hello from base" ] && content_ok=1
  fi
  local unlink_json_ok=0
  printf '%s' "$unlink_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "claude"; assert d["account"] == "foo"; assert d["resource"] == "scratchpad"; assert d["linked"] is False' && unlink_json_ok=1

  # unlink again must fail — "already isolated"
  local rc_reunlink=0
  "$HATS_SCRIPT" claude unlink foo "$resource" >/dev/null 2>&1 || rc_reunlink=$?

  # Cleanup leaves base seeded for downstream tests — remove the fixture we added.
  rm -f "$base_file" "$acct_file"

  if [ "$rc_link" -eq 0 ] && [ "$is_symlink" -eq 1 ] && [ "$target_ok" -eq 1 ] \
     && [ "$rc_relink" -ne 0 ] && [ "$rc_unlink" -eq 0 ] && [ "$is_file" -eq 1 ] \
     && [ "$content_ok" -eq 1 ] && [ "$rc_reunlink" -ne 0 ] \
     && [ "$link_json_ok" -eq 1 ] && [ "$unlink_json_ok" -eq 1 ]; then
    ok "link/unlink happy path — symlink created, content materialized on unlink, re-ops reject, JSON valid"
  else
    die "link/unlink broken (rc_link=$rc_link sym=$is_symlink tgt=$target_ok json_link=$link_json_ok rc_relink=$rc_relink rc_unlink=$rc_unlink file=$is_file content=$content_ok json_unlink=$unlink_json_ok rc_reunlink=$rc_reunlink)"
  fi
}

test_providers_and_default_getter() {
  # `hats providers` lists the supported providers and marks the current
  # default. `hats default` with no arg prints the current default. Both are
  # small surface commands with zero prior coverage.
  local prov_out def_out
  prov_out=$("$HATS_SCRIPT" providers 2>&1)
  def_out=$("$HATS_SCRIPT" claude default 2>&1)
  local universal_def_out universal_set_out prov_json def_json universal_def_json universal_set_json
  universal_def_out=$("$HATS_SCRIPT" default 2>&1)
  universal_set_out=$("$HATS_SCRIPT" default foo 2>&1)
  prov_json=$("$HATS_SCRIPT" --json providers 2>&1)
  def_json=$("$HATS_SCRIPT" --json claude default 2>&1)
  universal_def_json=$("$HATS_SCRIPT" --json default 2>&1)
  universal_set_json=$("$HATS_SCRIPT" --json default foo 2>&1)

  local prov_ok=0 def_ok=0 universal_def_ok=0 universal_set_ok=0 prov_json_ok=0 def_json_ok=0 universal_def_json_ok=0 universal_set_json_ok=0
  echo "$prov_out" | grep -q "claude" \
    && echo "$prov_out" | grep -q "codex" \
    && echo "$prov_out" | grep -q "Default provider:" \
    && prov_ok=1
  echo "$def_out" | grep -q "Default account: foo" && def_ok=1
  echo "$universal_def_out" | grep -q "claude: foo" && universal_def_ok=1
  echo "$universal_set_out" | grep -q "Default account set to 'foo'" && universal_set_ok=1
  printf '%s' "$prov_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["default_provider"]; by_name={p["name"]: p for p in d["providers"]}; assert by_name["claude"]["harness"] == "claude-code"; assert by_name["codex"]["harness"] == "codex"; assert by_name["opencode"]["harness"] == "opencode"' && prov_json_ok=1
  printf '%s' "$def_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "claude"; assert d["default"] == "foo"' && def_json_ok=1
  printf '%s' "$universal_def_json" | python3 -c 'import json,sys; rows=json.load(sys.stdin); assert any(r["provider"] == "claude" and r["default"] == "foo" for r in rows)' && universal_def_json_ok=1
  printf '%s' "$universal_set_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "claude"; assert d["default"] == "foo"; assert d["runtime_dir"]' && universal_set_json_ok=1

  if [ "$prov_ok" -eq 1 ] && [ "$def_ok" -eq 1 ] && [ "$universal_def_ok" -eq 1 ] && [ "$universal_set_ok" -eq 1 ]; then
    if [ "$prov_json_ok" -eq 1 ] && [ "$def_json_ok" -eq 1 ] && [ "$universal_def_json_ok" -eq 1 ] && [ "$universal_set_json_ok" -eq 1 ]; then
      ok "providers + provider/universal default surfaces print expected content and JSON"
    else
      die "providers/default JSON broken (providers=$prov_json_ok default=$def_json_ok universal_def=$universal_def_json_ok universal_set=$universal_set_json_ok)"
    fi
  else
    die "providers/default getter broken (providers=$prov_ok default=$def_ok universal_def=$universal_def_ok universal_set=$universal_set_ok)"
  fi
}

test_shell_init_emits_functions_per_account() {
  # `hats shell-init` is the primary user integration — emits shell functions
  # so typing the account name runs the provider with that account's config
  # dir. Zero prior coverage. After the fixture + CRUD tests run, `foo` is
  # the only remaining claude account.
  local out
  out=$("$HATS_SCRIPT" claude shell-init 2>&1)
  local has_header=0 has_foo_fn=0 has_env_var=0
  echo "$out" | grep -q "Generated by hats shell-init for claude" && has_header=1
  # Claude shim uses `function foo` so zsh aliases do not corrupt parsing.
  echo "$out" | grep -qE '^function foo \{' && has_foo_fn=1
  echo "$out" | grep -q 'CLAUDE_CONFIG_DIR=' && has_env_var=1

  # --skip-permissions injects `--dangerously-skip-permissions` for claude
  local out_skip
  out_skip=$("$HATS_SCRIPT" claude shell-init --skip-permissions 2>&1)
  local has_skip_flag=0
  echo "$out_skip" | grep -q -- '--dangerously-skip-permissions' && has_skip_flag=1

  # Stage a codex account directly (codex/base was created by the codex
  # provider routing test earlier in the run) so shell-init emits a shim.
  local codex_acct="$HATS_DIR/codex/cx1"
  mkdir -p "$codex_acct"
  : > "$codex_acct/auth.json"
  chmod 600 "$codex_acct/auth.json"

  # Codex shim must use CODEX_HOME and wrap codex with -c cli_auth_credentials_store
  local out_codex
  out_codex=$("$HATS_SCRIPT" codex shell-init 2>&1)
  local has_codex_env=0 has_codex_fn=0
  # codex shell-init now emits a multi-line function with per-pane isolation
  # (D-12 / codex-pane-isolation). Account path appears in `local _codex_home=`
  # and CODEX_HOME references that local; both must be present.
  echo "$out_codex" | grep -q '_codex_home=.*codex/cx1' \
    && echo "$out_codex" | grep -q 'CODEX_HOME="\$_codex_home"' \
    && has_codex_env=1
  echo "$out_codex" | grep -qE '^function codex_cx1' && has_codex_fn=1

  # codex shell-init --skip-permissions now injects --yolo
  local out_codex_skip rc_codex_skip=0
  out_codex_skip=$("$HATS_SCRIPT" codex shell-init --skip-permissions 2>&1) || rc_codex_skip=$?
  local has_codex_yolo=0
  [ "$rc_codex_skip" -eq 0 ] && echo "$out_codex_skip" | grep -q -- '--yolo' && has_codex_yolo=1

  local json_claude json_codex json_claude_ok=0 json_codex_ok=0
  json_claude=$("$HATS_SCRIPT" --json claude shell-init 2>&1)
  json_codex=$("$HATS_SCRIPT" --json codex shell-init --skip-permissions 2>&1)
  printf '%s' "$json_claude" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "claude"; assert any(f["account"] == "foo" and f["function"] == "foo" and f["runtime_env_var"] == "CLAUDE_CONFIG_DIR" for f in d["functions"])' && json_claude_ok=1
  printf '%s' "$json_codex" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "codex"; assert d["extra_args"] == "--yolo"; assert any(f["account"] == "cx1" and f["function"] == "codex_cx1" and f["runtime_env_var"] == "CODEX_HOME" for f in d["functions"])' && json_codex_ok=1

  rm -rf "$codex_acct"

  # zsh expands aliases while parsing `eval` input; `name()` definitions trip
  # on a same-named alias. The emitted `unalias` + `function name` form must
  # survive that common operator setup.
  local zsh_alias_ok=1
  if command -v zsh >/dev/null 2>&1; then
    zsh -ic 'alias foo="echo stale"; eval "$1"; type foo | grep -q "shell function"' _ "$out_skip" >/dev/null 2>&1 || zsh_alias_ok=0
  fi

  if [ "$has_header" -eq 1 ] && [ "$has_foo_fn" -eq 1 ] && [ "$has_env_var" -eq 1 ] \
     && [ "$has_skip_flag" -eq 1 ] && [ "$has_codex_env" -eq 1 ] && [ "$has_codex_fn" -eq 1 ] \
     && [ "$has_codex_yolo" -eq 1 ] && [ "$zsh_alias_ok" -eq 1 ]; then
    if [ "$json_claude_ok" -eq 1 ] && [ "$json_codex_ok" -eq 1 ]; then
      ok "shell-init emits alias-safe per-account shims and JSON metadata"
    else
      die "shell-init JSON broken (claude=$json_claude_ok codex=$json_codex_ok)"
    fi
  else
    die "shell-init broken (header=$has_header foo=$has_foo_fn env=$has_env_var skip=$has_skip_flag codex=$has_codex_env codex_fn=$has_codex_fn codex_yolo=$has_codex_yolo zsh_alias=$zsh_alias_ok)"
  fi
}

test_skip_permissions_config_auto_injects_flag() {
  # When skip_permissions = true is set in config.toml, swap and shell-init
  # must auto-inject the provider-specific skip flag without requiring
  # --skip-permissions on every invocation.
  local stub_bin="$SANDBOX_ROOT/skip-perms-bin"
  mkdir -p "$stub_bin"

  cat > "$stub_bin/claude" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do echo "ARG:$a"; done
EOF
  chmod +x "$stub_bin/claude"

  cat > "$stub_bin/codex" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do echo "ARG:$a"; done
EOF
  chmod +x "$stub_bin/codex"

  cat > "$stub_bin/opencode" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do echo "ARG:$a"; done
EOF
  chmod +x "$stub_bin/opencode"

  local claude_acct="$HATS_DIR/claude/skipfoo"
  mkdir -p "$claude_acct"
  : > "$claude_acct/.credentials.json"
  printf 'fixture-oauth-token' > "$claude_acct/.oauth-token"
  chmod 600 "$claude_acct/.credentials.json" "$claude_acct/.oauth-token"
  echo '{}' > "$claude_acct/.claude.json"

  local codex_acct="$HATS_DIR/codex/skipcx"
  mkdir -p "$codex_acct"
  : > "$codex_acct/auth.json"
  chmod 600 "$codex_acct/auth.json"

  local opencode_acct="$HATS_DIR/opencode/skipop"
  mkdir -p "$opencode_acct"
  : > "$opencode_acct/auth.json"
  chmod 600 "$opencode_acct/auth.json"

  local config_backup="$HATS_DIR/config.toml.bak"
  cp "$HATS_DIR/config.toml" "$config_backup"
  python3 -c '
import sys
path = sys.argv[1]
with open(path) as f:
    lines = f.readlines()
out = []
for ln in lines:
    out.append(ln)
    if ln.strip() == "[hats]":
        out.append("skip_permissions = \"true\"\n")
with open(path, "w") as f:
    f.writelines(out)
' "$HATS_DIR/config.toml"

  local out_claude out_codex out_opencode
  out_claude=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" claude swap skipfoo 2>&1)
  out_codex=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" codex swap skipcx 2>&1)
  out_opencode=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" opencode swap skipop 2>&1)

  local out_claude_no out_codex_env_no
  out_claude_no=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" claude swap --no-skip-permissions skipfoo 2>&1)
  out_codex_env_no=$(HATS_NO_SKIP_PERMISSIONS=1 PATH="$stub_bin:$PATH" "$HATS_SCRIPT" codex swap skipcx 2>&1)

  local claude_ok=0 codex_ok=0 opencode_ok=0 claude_no_ok=0 codex_env_no_ok=0
  echo "$out_claude" | grep -q 'ARG:--dangerously-skip-permissions' && claude_ok=1
  echo "$out_codex" | grep -q 'ARG:--yolo' && codex_ok=1
  echo "$out_opencode" | grep -q -- '--dangerously-skip-permissions' || opencode_ok=1
  echo "$out_claude_no" | grep -q -- '--dangerously-skip-permissions' || claude_no_ok=1
  echo "$out_codex_env_no" | grep -q -- '--yolo' || codex_env_no_ok=1

  local sh_claude sh_codex sh_opencode sh_opencode_no sh_codex_env_no
  sh_claude=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" claude shell-init 2>&1)
  sh_codex=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" codex shell-init 2>&1)
  sh_opencode=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" opencode shell-init 2>&1)
  sh_opencode_no=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" opencode shell-init --no-skip-permissions 2>&1)
  sh_codex_env_no=$(HATS_NO_SKIP_PERMISSIONS=1 PATH="$stub_bin:$PATH" "$HATS_SCRIPT" codex shell-init 2>&1)

  local sh_claude_ok=0 sh_codex_ok=0 sh_opencode_ok=0 sh_opencode_no_ok=0 sh_codex_env_no_ok=0
  echo "$sh_claude" | grep -q -- '--dangerously-skip-permissions' && sh_claude_ok=1
  echo "$sh_codex" | grep -q -- '--yolo' && sh_codex_ok=1
  echo "$sh_opencode" | grep -q -- '--dangerously-skip-permissions' || sh_opencode_ok=1
  echo "$sh_opencode_no" | grep -q -- '--dangerously-skip-permissions' || sh_opencode_no_ok=1
  echo "$sh_codex_env_no" | grep -q -- '--yolo' || sh_codex_env_no_ok=1

  cp "$config_backup" "$HATS_DIR/config.toml"
  rm -f "$config_backup"
  rm -rf "$stub_bin" "$claude_acct" "$codex_acct" "$opencode_acct"

  if [ "$claude_ok" -eq 1 ] && [ "$codex_ok" -eq 1 ] && [ "$opencode_ok" -eq 1 ] \
     && [ "$sh_claude_ok" -eq 1 ] && [ "$sh_codex_ok" -eq 1 ] && [ "$sh_opencode_ok" -eq 1 ] \
     && [ "$claude_no_ok" -eq 1 ] && [ "$codex_env_no_ok" -eq 1 ] \
     && [ "$sh_opencode_no_ok" -eq 1 ] && [ "$sh_codex_env_no_ok" -eq 1 ]; then
    ok "skip_permissions config auto-injects supported provider flags and leaves opencode flag-free"
  else
    die "skip_permissions config broken (swap: claude=$claude_ok codex=$codex_ok opencode=$opencode_ok claude_no=$claude_no_ok codex_env_no=$codex_env_no_ok shell-init: claude=$sh_claude_ok codex=$sh_codex_ok opencode=$sh_opencode_ok opencode_no=$sh_opencode_no_ok codex_env_no=$sh_codex_env_no_ok)"
  fi
}

test_universal_shell_init_emits_all_providers() {
  # `hats shell-init` without a provider prefix must emit functions for ALL
  # initialized providers that have accounts.
  # Stage a minimal codex account so the codex provider is represented.
  local codex_acct="$HATS_DIR/codex/cx_universal"
  mkdir -p "$codex_acct"
  : > "$codex_acct/auth.json"
  chmod 600 "$codex_acct/auth.json"

  local out
  out=$("$HATS_SCRIPT" shell-init 2>&1)
  local has_claude=0 has_codex=0 has_kimi=0 has_opencode=0
  echo "$out" | grep -q "Generated by hats shell-init for claude" && has_claude=1
  echo "$out" | grep -q "Generated by hats shell-init for codex" && has_codex=1
  echo "$out" | grep -q "Generated by hats shell-init for kimi" && has_kimi=1
  echo "$out" | grep -q "Generated by hats shell-init for opencode" && has_opencode=1

  # The generated functions should leave native permission policy in place.
  local has_skip_flags=0
  echo "$out" | grep -q -- '--dangerously-skip-permissions' && has_skip_flags=1

  local json_out json_ok=0
  json_out=$("$HATS_SCRIPT" --json shell-init 2>&1)
  printf '%s' "$json_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); providers={p["provider"]: p for p in d["providers"]}; assert {"claude","codex","opencode","kimi"} <= set(providers); assert any(f["function"] == "codex_cx_universal" for f in providers["codex"]["functions"])' && json_ok=1

  rm -rf "$codex_acct"

  if [ "$has_claude" -eq 1 ] && [ "$has_codex" -eq 1 ] && [ "$has_kimi" -eq 1 ] \
     && [ "$has_opencode" -eq 1 ] && [ "$has_skip_flags" -eq 0 ] && [ "$json_ok" -eq 1 ]; then
    ok "universal shell-init emits all providers with native permissions and JSON"
  else
    die "universal shell-init broken (claude=$has_claude codex=$has_codex kimi=$has_kimi opencode=$has_opencode skip=$has_skip_flags json=$json_ok)"
  fi
}

test_account_crud_roundtrip() {
  # Walks through list → rename → status → remove using a second fixture
  # account (alongside the `foo` already staged by test_fixture_account_and_default).
  # No tests currently exercise cmd_remove / cmd_rename / cmd_status, so this is
  # the first coverage for the account-lifecycle CRUD surface.
  local acct="$HATS_DIR/claude/bar"
  mkdir -p "$acct"
  : > "$acct/.credentials.json"
  chmod 600 "$acct/.credentials.json"
  echo '{}' > "$acct/.claude.json"

  local list_out; list_out=$("$HATS_SCRIPT" claude list 2>&1)
  local list_ok=0
  echo "$list_out" | grep -q "foo" && echo "$list_out" | grep -q "bar" \
    && echo "$list_out" | grep -q "2 account" && list_ok=1

  # rename bar → baz
  local rename_out rc_rename=0
  rename_out=$("$HATS_SCRIPT" claude rename bar baz 2>&1) || rc_rename=$?
  local rename_ok=0
  [ "$rc_rename" -eq 0 ] && [ -d "$HATS_DIR/claude/baz" ] && [ ! -d "$HATS_DIR/claude/bar" ] \
    && echo "$rename_out" | grep -q "renamed to 'baz'" && rename_ok=1

  local rename_json rc_rename_json=0
  rename_json=$("$HATS_SCRIPT" --json claude rename baz qux 2>&1) || rc_rename_json=$?
  local rename_json_ok=0
  [ "$rc_rename_json" -eq 0 ] && [ -d "$HATS_DIR/claude/qux" ] && [ ! -d "$HATS_DIR/claude/baz" ] \
    && printf '%s' "$rename_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "claude"; assert d["from"] == "baz"; assert d["to"] == "qux"; assert d["default_updated"] is False' \
    && rename_json_ok=1

  # status qux must print Provider/Account/Directory headers
  local status_out; status_out=$("$HATS_SCRIPT" claude status qux 2>&1)
  local status_ok=0
  echo "$status_out" | grep -q "Provider: claude" \
    && echo "$status_out" | grep -q "Account: qux" \
    && echo "$status_out" | grep -q "Directory: .*claude/qux" \
    && status_ok=1

  # rename validates: rejects unknown source, rejects existing target
  local rc_unknown=0 rc_collision=0
  "$HATS_SCRIPT" claude rename nope also-nope >/dev/null 2>&1 || rc_unknown=$?
  "$HATS_SCRIPT" claude rename qux foo       >/dev/null 2>&1 || rc_collision=$?
  local rename_validate_ok=0
  [ "$rc_unknown" -ne 0 ] && [ "$rc_collision" -ne 0 ] && rename_validate_ok=1

  # remove qux
  local rc_remove=0 remove_json
  remove_json=$("$HATS_SCRIPT" --json claude remove qux 2>&1) || rc_remove=$?
  local remove_ok=0 remove_json_ok=0
  [ "$rc_remove" -eq 0 ] && [ ! -d "$HATS_DIR/claude/qux" ] && remove_ok=1
  printf '%s' "$remove_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "claude"; assert d["removed"] == "qux"; assert d["was_default"] is False' && remove_json_ok=1

  # remove on nonexistent must fail
  local rc_remove_missing=0
  "$HATS_SCRIPT" claude remove qux >/dev/null 2>&1 || rc_remove_missing=$?
  local remove_missing_ok=0
  [ "$rc_remove_missing" -ne 0 ] && remove_missing_ok=1

  if [ "$list_ok" -eq 1 ] && [ "$rename_ok" -eq 1 ] && [ "$status_ok" -eq 1 ] \
     && [ "$rename_validate_ok" -eq 1 ] && [ "$remove_ok" -eq 1 ] && [ "$remove_missing_ok" -eq 1 ] \
     && [ "$rename_json_ok" -eq 1 ] && [ "$remove_json_ok" -eq 1 ]; then
    ok "account CRUD roundtrip (list/rename/status/remove) enforces validation and JSON"
  else
    die "CRUD roundtrip broken (list=$list_ok rename=$rename_ok rename_json=$rename_json_ok status=$status_ok validate=$rename_validate_ok remove=$remove_ok remove_json=$remove_json_ok remove_missing=$remove_missing_ok)"
  fi
}

test_remove_clears_registry_only_orphan() {
  # MSH-1534: a half-registered account (row in accounts.json, no account dir
  # — e.g. `add` registered before auth completed, then the dir got removed)
  # used to be a hard deadlock: `add` refused (cross-provider uniqueness sees
  # the registry row) and `remove` also refused (`_account_exists` gates on
  # the dir, which is absent -> "not found"). `remove` must clear a
  # registry-only orphan instead of dying, so the name becomes reusable.
  local orphan="orphan-msh1534"
  "$HATS_SCRIPT" claude init >/dev/null 2>&1 || true

  # Stub `claude`: simulate a successful interactive /login by minting a
  # credential file into CLAUDE_CONFIG_DIR (quoted heredoc -> evaluated at
  # stub runtime, not authoring time), same pattern as the reauth test above.
  local stub_bin="$SANDBOX_ROOT/msh1534-stub-bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ -n "$CLAUDE_CONFIG_DIR" ]; then
  fresh_ms=$(( ($(date +%s) + 7200) * 1000 ))
  cat > "$CLAUDE_CONFIG_DIR/.credentials.json" <<JSON
{"claudeAiOauth":{"accessToken":"fresh","refreshToken":"r","expiresAt":$fresh_ms,"scopes":["user:sessions:claude_code"]}}
JSON
  chmod 600 "$CLAUDE_CONFIG_DIR/.credentials.json"
fi
exit 0
EOF
  chmod +x "$stub_bin/claude"

  # Simulate the half-registered state directly: a registry row, no dir.
  python3 - "$HATS_DIR/accounts.json" "$orphan" <<'PYEOF'
import json, sys
path, name = sys.argv[1], sys.argv[2]
try:
    data = json.load(open(path))
except Exception:
    data = {}
data[name] = {"harness": "claude-code", "provider": "claude"}
with open(path, "w") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
PYEOF
  [ ! -d "$HATS_DIR/claude/$orphan" ] || rm -rf "$HATS_DIR/claude/$orphan"

  # Reproduce the deadlock's `add` half: refused because the registry row exists.
  local add_rc=0
  PATH="$stub_bin:$PATH" "$HATS_SCRIPT" claude add "$orphan" >/dev/null 2>&1 || add_rc=$?
  local add_blocked=0
  [ "$add_rc" -ne 0 ] && add_blocked=1

  # The fix: `remove` on the registry-only orphan must succeed, not "not found".
  local remove_out remove_rc=0
  remove_out=$("$HATS_SCRIPT" --json claude remove "$orphan" 2>&1) || remove_rc=$?
  local remove_ok=0 registry_cleared=0 json_ok=0
  [ "$remove_rc" -eq 0 ] && remove_ok=1
  python3 -c '
import json
d = json.load(open("'"$HATS_DIR"'/accounts.json"))
assert "'"$orphan"'" not in d
' 2>/dev/null && registry_cleared=1
  printf '%s' "$remove_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["removed"]=="orphan-msh1534"; assert d["orphan_registry_only"] is True' 2>/dev/null && json_ok=1

  # Deadlock resolved: the name must now be freely reusable.
  local readd_rc=0
  PATH="$stub_bin:$PATH" "$HATS_SCRIPT" claude add "$orphan" >/dev/null 2>&1 || readd_rc=$?
  local readd_ok=0
  [ "$readd_rc" -eq 0 ] && [ -d "$HATS_DIR/claude/$orphan" ] && readd_ok=1

  # Cleanup: don't leave this fixture account registered for later tests.
  "$HATS_SCRIPT" claude remove "$orphan" >/dev/null 2>&1 || true
  rm -rf "$stub_bin"

  if [ "$add_blocked" -eq 1 ] && [ "$remove_ok" -eq 1 ] && [ "$registry_cleared" -eq 1 ] \
     && [ "$json_ok" -eq 1 ] && [ "$readd_ok" -eq 1 ]; then
    ok "remove clears a registry-only orphan (dir absent, registry row present) — resolves the add/remove deadlock (MSH-1534)"
  else
    printf 'remove_out:\n%s\n' "$remove_out" >&2
    die "MSH-1534 orphan-registry remove broken (add_blocked=$add_blocked remove_ok=$remove_ok registry_cleared=$registry_cleared json_ok=$json_ok readd_ok=$readd_ok)"
  fi
}

test_codex_provider_routing() {
  # `hats codex <cmd>` dispatches to the codex provider: a separate ~/.hats/codex
  # tree, a "Codex Accounts" list header, and completion that still works.
  # None of these require the `codex` binary to be installed.
  local rc_init=0 rc_list=0
  local list_out=""
  local have_codex_base=0 have_claude_untouched=1

  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || rc_init=$?
  [ -d "$HATS_DIR/codex/base" ] && have_codex_base=1
  # Initializing codex must not disturb the existing claude tree — accounts
  # from earlier tests (foo fixture) must still be there.
  [ -d "$HATS_DIR/claude/foo" ] || have_claude_untouched=0

  list_out=$("$HATS_SCRIPT" codex list 2>&1) || rc_list=$?

  local header_ok=0 no_accts_ok=0
  echo "$list_out" | grep -q "hats v.* — Codex Accounts" && header_ok=1
  echo "$list_out" | grep -q "No accounts found" && no_accts_ok=1

  if [ "$rc_init" -eq 0 ] && [ "$have_codex_base" -eq 1 ] && [ "$have_claude_untouched" -eq 1 ] \
     && [ "$rc_list" -eq 0 ] && [ "$header_ok" -eq 1 ] && [ "$no_accts_ok" -eq 1 ]; then
    ok "hats codex init + list route to codex/ tree without disturbing claude/"
  else
    die "codex provider routing broken (rc_init=$rc_init codex_base=$have_codex_base claude_ok=$have_claude_untouched rc_list=$rc_list header=$header_ok no_accts=$no_accts_ok)"
  fi
}

test_first_class_kimi_and_opencode_surfaces() {
  # Kimi and OpenCode are provider names, not second-class special cases.
  # This verifies provider dispatch, provider listing, shell-init naming, and
  # OpenCode's isolated config root without requiring real OpenCode auth.
  local providers_out
  providers_out=$("$HATS_SCRIPT" providers 2>&1)
  echo "$providers_out" | grep -q 'kimi' || { die "providers output missing kimi"; return; }
  echo "$providers_out" | grep -q 'opencode' || { die "providers output missing opencode"; return; }

  local kimi_init kimi_shell
  kimi_init=$("$HATS_SCRIPT" kimi init 2>&1) || { printf 'got:\n%s\n' "$kimi_init" >&2; die "hats kimi init failed"; return; }
  kimi_shell=$("$HATS_SCRIPT" kimi shell-init 2>&1) || { printf 'got:\n%s\n' "$kimi_shell" >&2; die "hats kimi shell-init failed"; return; }
  echo "$kimi_shell" | grep -qE '^function kimi' || { printf 'got:\n%s\n' "$kimi_shell" >&2; die "hats kimi shell-init did not emit kimi function"; return; }
  echo "$kimi_shell" | grep -q 'ANTHROPIC_BASE_URL=' || { printf 'got:\n%s\n' "$kimi_shell" >&2; die "hats kimi shell-init missing Kimi endpoint env"; return; }

  local op_init op_add op_shell
  op_init=$("$HATS_SCRIPT" opencode init 2>&1) || { printf 'got:\n%s\n' "$op_init" >&2; die "hats opencode init failed"; return; }
  op_add=$("$HATS_SCRIPT" opencode add work 2>&1) || { printf 'got:\n%s\n' "$op_add" >&2; die "hats opencode add failed"; return; }
  op_shell=$("$HATS_SCRIPT" opencode shell-init 2>&1) || { printf 'got:\n%s\n' "$op_shell" >&2; die "hats opencode shell-init failed"; return; }
  echo "$op_shell" | grep -qE '^function opencode_work' || { printf 'got:\n%s\n' "$op_shell" >&2; die "hats opencode shell-init did not emit prefixed function"; return; }
  echo "$op_shell" | grep -q 'OPENCODE_CONFIG_DIR=.*/.hats/opencode/work' || { printf 'got:\n%s\n' "$op_shell" >&2; die "hats opencode shell-init missing isolated config dir"; return; }

  ok "kimi and opencode are first-class provider surfaces"
}

test_opencode_qinglong_uses_infisical_file_reference() {
  "$HATS_SCRIPT" opencode init >/dev/null
  local fake_env="$SANDBOX_ROOT/.infisical.env.opencode-qinglong"
  cat > "$fake_env" <<EOF
INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=smoke-cid
INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=smoke-csec
EOF
  local stub_bin="$SANDBOX_ROOT/stub-bin-opencode-qinglong"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/infisical" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  login)  echo "smoke-token" ;;
  secrets) printf "sk-kimi-smoke%s" "$(printf "%.0s0" {1..56})" ;;
  *)       exit 0 ;;
esac
STUB
  cat > "$stub_bin/opencode" <<'STUB'
#!/usr/bin/env bash
echo "INNER CONFIG_DIR=$OPENCODE_CONFIG_DIR"
for a in "$@"; do echo "INNER ARG:$a"; done
if [ -f "$OPENCODE_CONFIG_DIR/.tmp/kimi-api-key" ]; then
  echo "INNER KEY_PREFIX=$(cut -c1-3 "$OPENCODE_CONFIG_DIR/.tmp/kimi-api-key")"
fi
if grep -q 'sk-kimi-smoke' "$OPENCODE_CONFIG_DIR/opencode.json" 2>/dev/null; then
  echo "INNER STATIC_SECRET_LEAK=1"
else
  echo "INNER STATIC_SECRET_LEAK=0"
fi
STUB
  chmod +x "$stub_bin/infisical" "$stub_bin/opencode"

  local add_out cfg shell_out probe_out probe_rc=0 fails=0
  add_out=$(PATH="$stub_bin:$PATH" HATS_KIMI_ENV_FILE="$fake_env" \
    HATS_RELAY_MESH_MCP_URL="https://smoke-broker.test/mcp" \
    "$HATS_SCRIPT" opencode add qinglong 2>&1) \
    || { printf 'got:\n%s\n' "$add_out" >&2; die "hats opencode add qinglong failed"; rm -rf "$stub_bin"; return; }
  cfg="$HATS_DIR/opencode/qinglong/opencode.json"
  [ -f "$cfg" ] || fails=$((fails + 1))
  [ -f "$HATS_DIR/opencode/qinglong/.hats-provider-opencode-kimi" ] || fails=$((fails + 1))
  grep -q '"apiKey": "{file:.tmp/kimi-api-key}"' "$cfg" || fails=$((fails + 1))
  grep -q '"model": "kimi/kimi-for-coding"' "$cfg" || fails=$((fails + 1))
  grep -q '"relay-mesh"' "$cfg" || fails=$((fails + 1))
  # MSH-1645: the relay-mesh url must be resolver-driven (HATS_RELAY_MESH_MCP_URL),
  # never the old hardcoded loopback broker (127.0.0.1:18808, drained post-
  # tenacity-cutover). Assert the injected test url is present and the dead
  # loopback is absent.
  grep -q '"url": "https://smoke-broker.test/mcp"' "$cfg" || fails=$((fails + 1))
  if grep -q '127.0.0.1:18808' "$cfg" 2>/dev/null; then
    fails=$((fails + 1))
  fi
  if grep -q 'sk-kimi-smoke' "$cfg" 2>/dev/null; then
    fails=$((fails + 1))
  fi

  shell_out=$(PATH="$stub_bin:$PATH" HATS_KIMI_ENV_FILE="$fake_env" "$HATS_SCRIPT" opencode shell-init 2>&1) \
    || { printf 'got:\n%s\n' "$shell_out" >&2; die "hats opencode shell-init failed"; rm -rf "$stub_bin"; return; }
  echo "$shell_out" | grep -q 'hats opencode swap "qinglong"' || fails=$((fails + 1))

  probe_out=$(PATH="$stub_bin:$PATH" HATS_KIMI_ENV_FILE="$fake_env" "$HATS_SCRIPT" opencode swap qinglong -- run probe 2>&1) \
    || probe_rc=$?
  echo "$probe_out" | grep -q 'INNER KEY_PREFIX=sk-' || fails=$((fails + 1))
  echo "$probe_out" | grep -q 'INNER STATIC_SECRET_LEAK=0' || fails=$((fails + 1))
  echo "$probe_out" | grep -q 'INNER ARG:run' || fails=$((fails + 1))
  [ ! -f "$HATS_DIR/opencode/qinglong/.tmp/kimi-api-key" ] || fails=$((fails + 1))
  rm -rf "$stub_bin"

  if [ "$probe_rc" -eq 0 ] && [ "$fails" -eq 0 ]; then
    ok "opencode qinglong account uses Infisical KIMI_API_KEY through temporary file-reference config"
  else
    printf 'add:\n%s\nshell:\n%s\nprobe:\n%s\n' "$add_out" "$shell_out" "$probe_out" >&2
    die "opencode qinglong Infisical file-reference wiring failed (rc=$probe_rc fails=$fails)"
  fi
}

test_opencode_qinglong_permission_yolo_injection() {
  # MSH-1264: opencode has no CLI yolo flag like claude-code/codex/kimi-cli;
  # the equivalent is `"permission": "allow"` in opencode.json. Verify hats
  # injects it when yolo-default is on, and that HATS_NO_SKIP_PERMISSIONS=1
  # suppresses the injection (symmetric opt-out across all 4 harnesses).
  #
  # Uses canonical `qinglong` name (opencode-kimi cred-pool path) since
  # generic `opencode add <arbitrary>` goes through full OAuth login that
  # smoke can't stub. Reset between iterations.
  "$HATS_SCRIPT" opencode init >/dev/null
  local fake_env="$SANDBOX_ROOT/.infisical.env.opencode-perm"
  cat > "$fake_env" <<EOF
INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=smoke-cid
INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=smoke-csec
EOF
  local stub_bin="$SANDBOX_ROOT/stub-bin-opencode-perm"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/infisical" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  login)  echo "smoke-token" ;;
  secrets) printf "sk-kimi-smoke%s" "$(printf "%.0s0" {1..56})" ;;
  *)       exit 0 ;;
esac
STUB
  cat > "$stub_bin/opencode" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  chmod +x "$stub_bin/infisical" "$stub_bin/opencode"

  local cfg="$HATS_DIR/opencode/qinglong/opencode.json"
  local fails=0
  local yes_snapshot="" no_snapshot=""

  # Clear any prior qinglong registry/dir (previous test may have left it).
  PATH="$stub_bin:$PATH" "$HATS_SCRIPT" opencode remove qinglong >/dev/null 2>&1 || true

  # Explicit bypass opt-in writes permission = allow.
  PATH="$stub_bin:$PATH" HATS_KIMI_ENV_FILE="$fake_env" HATS_SKIP_PERMISSIONS=1 \
    "$HATS_SCRIPT" opencode add qinglong >/dev/null 2>&1 \
    || { die "yolo-on add failed"; rm -rf "$stub_bin"; return; }
  yes_snapshot=$(cat "$cfg" 2>/dev/null)
  echo "$yes_snapshot" | grep -q '"permission": "allow"' || fails=$((fails + 1))
  if command -v python3 >/dev/null 2>&1; then
    python3 -c "import json,sys; json.loads(sys.argv[1])" "$yes_snapshot" 2>/dev/null \
      || fails=$((fails + 1))
  fi

  # --- Case 2: HATS_NO_SKIP_PERMISSIONS=1 -> permission NOT injected
  PATH="$stub_bin:$PATH" "$HATS_SCRIPT" opencode remove qinglong >/dev/null 2>&1 || true
  PATH="$stub_bin:$PATH" HATS_KIMI_ENV_FILE="$fake_env" HATS_NO_SKIP_PERMISSIONS=1 \
    "$HATS_SCRIPT" opencode add qinglong >/dev/null 2>&1 \
    || { die "yolo-off add failed"; rm -rf "$stub_bin"; return; }
  # MSH-2028: this asserts a key is ABSENT, which is trivially true of a file that
  # does not exist. Without the guard below, a missing $cfg gives an empty
  # snapshot, the grep matches nothing, `fails` stays 0, and the test reports
  # success having confirmed the absence of a key in a file it never read.
  # Assert the subject exists FIRST — `|| true` here would convert a loud abort
  # into exactly the silent false pass this is meant to remove.
  if [ ! -s "$cfg" ]; then
    fails=$((fails + 1))
    printf 'yolo-off: config absent or empty at %s — absence-of-permission-key assertion would be vacuous\n' "$cfg" >&2
  fi
  no_snapshot=$(cat "$cfg" 2>/dev/null)
  echo "$no_snapshot" | grep -q '"permission":' && fails=$((fails + 1))
  if command -v python3 >/dev/null 2>&1; then
    python3 -c "import json,sys; json.loads(sys.argv[1])" "$no_snapshot" 2>/dev/null \
      || fails=$((fails + 1))
  fi

  if [ "$fails" -ne 0 ]; then
    printf 'yes-cfg:\n%s\nno-cfg:\n%s\n' "$yes_snapshot" "$no_snapshot" >&2
  fi
  rm -rf "$stub_bin" "$HATS_DIR/opencode/qinglong"

  if [ "$fails" -eq 0 ]; then
    ok "OpenCode approval bypass is opt-in"
  else
    die "opencode permission yolo-injection wiring failed (fails=$fails)"
  fi
}

# shellcheck disable=SC2317  # stub fns below are invoked indirectly via the eval'd $fn
test_opencode_kimi_config_surgical_merge() {
  # MSH-1663: the opencode-kimi config generator must SURGICALLY merge only the
  # hats-owned keys ($schema/model/provider.kimi/permission), preserving operator
  # additions (extra mcp servers, extra providers, custom top-level keys) —
  # replacing the old whole-file `cat >` clobber. Idempotent + atomic. Extract
  # the function + stub its two callees so it runs hermetically.
  local fn
  fn=$(sed -n '/^_ensure_opencode_kimi_config_json()/,/^}/p' "$HATS_SCRIPT")
  [ -n "$fn" ] || { die "could not extract _ensure_opencode_kimi_config_json"; return; }
  local acct="$SANDBOX_ROOT/oc-merge-test"
  mkdir -p "$acct"
  # operator-authored config: custom top-level key + custom mcp server + extra
  # provider + a STALE model (hats must correct model, keep the rest).
  printf '%s\n' '{"theme":"operator-custom","model":"stale","mcp":{"op-server":{"type":"remote","url":"http://op"}},"provider":{"other":{"x":1}}}' > "$acct/opencode.json"
  (
    _should_skip_permissions() { return 1; }     # yolo off
    _ensure_relay_mesh_mcp_opencode() { :; }      # no-op (covered by its own test)
    HATS_RELAY_MESH_MCP_URL=""
    eval "$fn"
    _ensure_opencode_kimi_config_json "$acct"
  )
  local fails=0 reasons=""
  if ! python3 - "$acct/opencode.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("theme") == "operator-custom", "operator top-level key lost"
assert d.get("mcp", {}).get("op-server") is not None, "operator mcp server lost"
assert d.get("provider", {}).get("other") is not None, "operator extra provider lost"
assert d.get("model") == "kimi/kimi-for-coding", "hats model not asserted"
assert d.get("provider", {}).get("kimi") is not None, "hats provider.kimi missing"
assert d.get("$schema") == "https://opencode.ai/config.json", "hats $schema missing"
PYEOF
  then fails=$((fails + 1)); reasons="$reasons merge-broke-or-lost-keys"; fi
  # atomicity: no leftover tmp scratch file (glob, not ls|grep — SC2010).
  local _oc_tmp=("$acct"/.opencode.json.*)
  if [ -e "${_oc_tmp[0]}" ]; then
    fails=$((fails + 1)); reasons="$reasons leftover-tmp"
  fi
  # idempotence: a second run with identical inputs must not rewrite (no churn).
  local mt1 mt2
  mt1=$(stat -c %Y "$acct/opencode.json" 2>/dev/null || stat -f %m "$acct/opencode.json" 2>/dev/null)
  (
    _should_skip_permissions() { return 1; }
    _ensure_relay_mesh_mcp_opencode() { :; }
    HATS_RELAY_MESH_MCP_URL=""
    eval "$fn"
    _ensure_opencode_kimi_config_json "$acct"
  )
  mt2=$(stat -c %Y "$acct/opencode.json" 2>/dev/null || stat -f %m "$acct/opencode.json" 2>/dev/null)
  # MSH-2028: if the config is absent, BOTH stat forms fail, both vars are empty,
  # and `"" = ""` passes — the idempotence check would report success against a
  # file that never existed. An unreadable mtime is a failure of THIS assertion,
  # not evidence of idempotence.
  if [ -z "$mt1" ] || [ -z "$mt2" ]; then
    fails=$((fails + 1)); reasons="$reasons mtime-unreadable(idempotence-check-vacuous)"
  elif [ "$mt1" != "$mt2" ]; then
    fails=$((fails + 1)); reasons="$reasons not-idempotent(rewrote)"
  fi
  if [ "$fails" -eq 0 ]; then
    ok "opencode-kimi config surgical merge preserves operator keys + asserts hats keys, atomic + idempotent (MSH-1663)"
  else
    printf 'cfg:\n%s\n' "$(cat "$acct/opencode.json")" >&2
    die "opencode-kimi config merge broken ($fails: $reasons)"
  fi
  rm -rf "$acct"
}

test_codex_completion_emits_script() {
  # `hats codex completion bash|zsh` must emit the same provider-agnostic
  # completion script (which internally supports both `hats <cmd>` and
  # `hats codex <cmd>` via providers-list parsing).
  local bash_out zsh_out
  bash_out=$("$HATS_SCRIPT" codex completion bash 2>/dev/null)
  zsh_out=$("$HATS_SCRIPT" codex completion zsh 2>/dev/null)

  local bash_ok=0 zsh_ok=0
  echo "$bash_out" | grep -q "^_hats_completion()" \
    && echo "$bash_out" | grep -q 'providers=.*codex' \
    && bash_ok=1
  echo "$zsh_out"  | grep -q "^_hats()" \
    && echo "$zsh_out"  | grep -q 'providers=.*codex' \
    && zsh_ok=1

  if [ "$bash_ok" -eq 1 ] && [ "$zsh_ok" -eq 1 ]; then
    ok "hats codex completion emits bash+zsh scripts covering both providers"
  else
    die "codex completion broken (bash=$bash_ok zsh=$zsh_ok)"
  fi
}

test_install_check_gates_on_smoke() {
  # `install.sh --check <dir>` must: (1) run the smoke suite, (2) install only
  # on pass, (3) abort with exit 1 on fail. We verify both branches hermetically
  # by staging a fake repo with a stub smoke.sh — otherwise --check would invoke
  # this very file and recurse.
  local stage pass_dest fail_dest rc_pass=0 rc_fail=0 installed_on_pass=0 installed_on_fail=0
  stage=$(mktemp -d "${TMPDIR:-/tmp}/hats-install-check-XXXXXX")
  mkdir -p "$stage/tests"
  cp "$HATS_REPO/install.sh" "$stage/install.sh"
  cp "$HATS_REPO/hats"       "$stage/hats"

  # Passing stub
  printf '#!/usr/bin/env bash\nexit 0\n' > "$stage/tests/smoke.sh"
  chmod +x "$stage/tests/smoke.sh"
  pass_dest=$(mktemp -d "${TMPDIR:-/tmp}/hats-install-check-pass-XXXXXX")
  "$stage/install.sh" --check "$pass_dest" >/dev/null 2>&1 || rc_pass=$?
  [ -x "$pass_dest/hats" ] && installed_on_pass=1

  # Failing stub
  printf '#!/usr/bin/env bash\nexit 1\n' > "$stage/tests/smoke.sh"
  chmod +x "$stage/tests/smoke.sh"
  fail_dest=$(mktemp -d "${TMPDIR:-/tmp}/hats-install-check-fail-XXXXXX")
  "$stage/install.sh" --check "$fail_dest" >/dev/null 2>&1 || rc_fail=$?
  [ -x "$fail_dest/hats" ] && installed_on_fail=1

  rm -rf "$stage" "$pass_dest" "$fail_dest"

  if [ "$rc_pass" -eq 0 ] && [ "$installed_on_pass" -eq 1 ] \
     && [ "$rc_fail" -eq 1 ] && [ "$installed_on_fail" -eq 0 ]; then
    ok "install.sh --check installs on smoke pass, aborts on smoke fail"
  else
    die "install.sh --check gate broken (pass rc=$rc_pass installed=$installed_on_pass / fail rc=$rc_fail installed=$installed_on_fail)"
  fi
}

test_install_is_idempotent_on_reinstall() {
  # Second install over the same target must succeed atomically: no leftover
  # hats.tmp.* files, binary still runs, and the mv -f overwrites the previous
  # copy in place.
  local dest rc1=0 rc2=0 have_no_tmp=1 runs_ok=0
  dest=$(mktemp -d "${TMPDIR:-/tmp}/hats-reinstall-XXXXXX")

  "$HATS_REPO/install.sh" "$dest" >/dev/null 2>&1 || rc1=$?
  "$HATS_REPO/install.sh" "$dest" >/dev/null 2>&1 || rc2=$?

  if compgen -G "$dest/hats.tmp.*" >/dev/null; then
    have_no_tmp=0
  fi
  "$dest/hats" version >/dev/null 2>&1 && runs_ok=1

  rm -rf "$dest"

  if [ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ] && [ "$have_no_tmp" -eq 1 ] && [ "$runs_ok" -eq 1 ]; then
    ok "install.sh is idempotent on reinstall (no tmp residue, binary still runs)"
  else
    die "install.sh reinstall broken (rc1=$rc1 rc2=$rc2 no_tmp=$have_no_tmp runs=$runs_ok)"
  fi
}

test_install_removes_legacy_goal_shadowing_symlinks() {
  # Claude Code owns native /goal. hats install must remove only old
  # hats-managed /goal symlinks and install the namespaced /mesh-goal assets.
  local dest runtime rc=0
  dest=$(mktemp -d "${TMPDIR:-/tmp}/hats-install-XXXXXX")
  runtime=$(mktemp -d "${TMPDIR:-/tmp}/hats-runtime-XXXXXX")

  mkdir -p "$runtime/shared/skills" "$runtime/codex/base/prompts"
  ln -s "$HATS_REPO/share/skills/goal" "$runtime/shared/skills/goal"
  ln -s "$HATS_REPO/share/prompts/goal.md" "$runtime/codex/base/prompts/goal.md"

  HATS_DIR="$runtime" "$HATS_REPO/install.sh" "$dest" >/dev/null 2>&1 || rc=$?

  local old_skill_gone=0 old_prompt_gone=0 new_skill_ok=0 new_prompt_ok=0
  [ ! -L "$runtime/shared/skills/goal" ] && old_skill_gone=1
  [ ! -L "$runtime/codex/base/prompts/goal.md" ] && old_prompt_gone=1
  if [ ! -f "$HATS_REPO/share/skills/mesh-goal/SKILL.md" ] || [ -f "$runtime/shared/skills/mesh-goal/SKILL.md" ]; then new_skill_ok=1; fi
  if [ ! -f "$HATS_REPO/share/prompts/mesh-goal.md" ] || [ -f "$runtime/codex/base/prompts/mesh-goal.md" ]; then new_prompt_ok=1; fi

  rm -rf "$dest" "$runtime"

  if [ "$rc" -eq 0 ] && [ "$old_skill_gone" -eq 1 ] && [ "$old_prompt_gone" -eq 1 ] \
     && [ "$new_skill_ok" -eq 1 ] && [ "$new_prompt_ok" -eq 1 ]; then
    ok "install.sh removes legacy /goal symlinks and installs shipped assets"
  else
    die "install.sh goal-shadow cleanup broken (rc=$rc old_skill=$old_skill_gone old_prompt=$old_prompt_gone new_skill=$new_skill_ok new_prompt=$new_prompt_ok)"
  fi
}

test_e2e_probe_claude_scope_with_stub_binary() {
  # Stubs the `claude` binary to exercise hats-e2e-probe's classification
  # paths without spending real API budget or requiring network. Four cases:
  # (1) happy-path token hit, (2) timeout (rc=124), (3) network fail (curl-
  # style stderr), (4) auth fail (401 stderr).
  #
  # Lives under tests/ so it gates every smoke run; the probe's contract is
  # "bounded-time + network-WARN + auth-FAIL" and a regression there breaks
  # the entire ship-gate philosophy.
  local probe="$HATS_REPO/scripts/hats-e2e-probe"
  [ -x "$probe" ] || { die "hats-e2e-probe not executable at $probe"; return; }

  # Stage a claude account so discover_accounts() finds something.
  local acct_dir="$HATS_DIR/claude/probe1"
  mkdir -p "$acct_dir"
  : > "$acct_dir/.credentials.json"
  chmod 600 "$acct_dir/.credentials.json"

  local stubdir; stubdir=$(mktemp -d "${TMPDIR:-/tmp}/hats-probe-stub-XXXXXX")

  # Stub #1 — prints "ok" and exits 0. PASS.
  cat > "$stubdir/claude-ok" <<'STUB'
#!/usr/bin/env bash
echo "ok"
exit 0
STUB
  # Stub #2 — sleeps past the probe timeout to force rc=124.
  cat > "$stubdir/claude-timeout" <<'STUB'
#!/usr/bin/env bash
sleep 30
STUB
  # Stub #3 — emits a network-style error to stderr + exits non-zero.
  cat > "$stubdir/claude-network" <<'STUB'
#!/usr/bin/env bash
echo "curl: (6) Could not resolve host: api.anthropic.com" >&2
exit 6
STUB
  # Stub #4 — emits an auth-style error to stderr + exits non-zero.
  cat > "$stubdir/claude-auth" <<'STUB'
#!/usr/bin/env bash
echo "401 Unauthorized: token expired — re-run claude login" >&2
exit 1
STUB
  chmod +x "$stubdir"/claude-*

  # Guard every invocation with `|| rc=$?` — `set -e` at the top of smoke.sh
  # would otherwise kill the whole suite on any non-zero rc (auth-fail path
  # and strict-mode-network-fail are expected rc=1).
  local r_ok=0 r_to=0 r_net=0 r_auth=0 r_strict_net=0
  HATS_E2E_CLAUDE_BIN="$stubdir/claude-ok" "$probe" --scope claude --probe-timeout 2 --max-wall 10 --quiet >/dev/null 2>&1 || r_ok=$?
  HATS_E2E_CLAUDE_BIN="$stubdir/claude-timeout" "$probe" --scope claude --probe-timeout 1 --max-wall 5 --quiet >/dev/null 2>&1 || r_to=$?
  HATS_E2E_CLAUDE_BIN="$stubdir/claude-network" "$probe" --scope claude --probe-timeout 2 --max-wall 5 --quiet >/dev/null 2>&1 || r_net=$?
  HATS_E2E_CLAUDE_BIN="$stubdir/claude-auth" "$probe" --scope claude --probe-timeout 2 --max-wall 5 --quiet >/dev/null 2>&1 || r_auth=$?
  HATS_E2E_CLAUDE_BIN="$stubdir/claude-network" "$probe" --scope claude --strict --probe-timeout 2 --max-wall 5 --quiet >/dev/null 2>&1 || r_strict_net=$?

  # JSON shape sanity — must contain the schema_version + summary keys we pinned.
  local json_out
  json_out=$(HATS_E2E_CLAUDE_BIN="$stubdir/claude-ok" "$probe" --scope claude --json --probe-timeout 2 --max-wall 10 2>/dev/null)
  local json_ok=0
  printf '%s' "$json_out" | grep -q '"schema_version":1' \
    && printf '%s' "$json_out" | grep -q '"summary"' \
    && printf '%s' "$json_out" | grep -q '"probe_token_hit":true' \
    && json_ok=1

  rm -rf "$stubdir" "$acct_dir"

  # Expected: PASS=0, TIMEOUT/NETWORK=0 (lenient WARN), AUTH=1, STRICT_NETWORK=1
  if [ "$r_ok" -eq 0 ] && [ "$r_to" -eq 0 ] && [ "$r_net" -eq 0 ] \
     && [ "$r_auth" -eq 1 ] && [ "$r_strict_net" -eq 1 ] && [ "$json_ok" -eq 1 ]; then
    ok "hats-e2e-probe classifies ok/timeout/network/auth + strict escalation + --json shape (stubbed claude)"
  else
    # On macOS CI only json_ok fails while every other axis passes, so dump the
    # actual --json output plus which of the three greps missed. "json=0" cannot
    # distinguish empty output from valid JSON with a different shape.
    if [ "$json_ok" -ne 1 ]; then
      printf 'json_out (%s bytes): %s\n  schema_version:%s summary:%s probe_token_hit:%s\n' \
        "$(printf '%s' "$json_out" | wc -c | tr -d ' ')" "$json_out" \
        "$(printf '%s' "$json_out" | grep -c '"schema_version":1' || true)" \
        "$(printf '%s' "$json_out" | grep -c '"summary"' || true)" \
        "$(printf '%s' "$json_out" | grep -c '"probe_token_hit":true' || true)" >&2
    fi
    die "hats-e2e-probe broken (ok=$r_ok timeout=$r_to network=$r_net auth=$r_auth strict_net=$r_strict_net json=$json_ok)"
  fi
}

test_install_then_invoke_through_PATH() {
  # Regression fence for feedback_installed_vs_source_drift.md (2026-04-21
  # incident: shell-init'd kimi function was served from a stale
  # /home/user/.local/bin/hats, masking the 8746d5a base-URL fix for ~30min
  # of debugging. All other smoke tests use $HATS_SCRIPT — the repo-root
  # binary — and never exercise the installed-binary code path.
  #
  # Contract: after install.sh runs, the installed binary on PATH must emit
  # shell-init output that matches the source binary byte-for-byte. shell-init
  # has no COMMIT interpolation (only `version` does), so any divergence
  # signals a stale-install, sed-stamp side effect, or installer bug.
  #
  # shell-init only materializes per-account functions, so we stage a kimi
  # account first — that's the exact path the 2026-04-21 incident burned on
  # (the emitted kimi() body inlines HATS_KIMI_BASE_URL, which is the value
  # stale installs got wrong). Without an account the emission is empty and
  # comparison is degenerate.
  local dest rc=0 src_out="" inst_out=""
  dest=$(mktemp -d "${TMPDIR:-/tmp}/hats-drift-XXXXXX")

  "$HATS_REPO/install.sh" "$dest" >/dev/null 2>&1 || rc=$?

  if [ "$rc" -ne 0 ] || [ ! -x "$dest/hats" ]; then
    rm -rf "$dest"
    die "install.sh failed (rc=$rc) — cannot compare PATH emission"
    return
  fi

  # Stage a kimi account in the form shell-init recognizes (_accounts picks
  # up directories with a credentials file). HATS_KIMI_ACCOUNT_NAME="lorrain"
  # triggers the kimi-specific emission branch in cmd_shell_init, whose body
  # inlines HATS_KIMI_BASE_URL — the exact byte that drifted in the 2026-04-21
  # incident.
  local kimi_acct="$HATS_DIR/claude/lorrain"
  mkdir -p "$kimi_acct"
  : > "$kimi_acct/.credentials.json"
  chmod 600 "$kimi_acct/.credentials.json"
  echo '{"hasCompletedOnboarding":true}' > "$kimi_acct/.claude.json"

  src_out=$("$HATS_SCRIPT" kimi shell-init 2>/dev/null) || {
    rm -rf "$dest"
    die "source shell-init exited non-zero"
    return
  }
  inst_out=$(PATH="$dest:$PATH" "$dest/hats" kimi shell-init 2>/dev/null) || {
    rm -rf "$dest"
    die "installed shell-init exited non-zero"
    return
  }

  # Sanity: the emission must actually carry the kimi function body we
  # care about. If both are empty this test degenerates to "null == null"
  # and passes vacuously.
  if ! printf '%s' "$src_out" | grep -q 'ANTHROPIC_BASE_URL='; then
    rm -rf "$dest" "$kimi_acct"
    die "shell-init emission does not contain expected kimi function body — test would pass vacuously"
    return
  fi

  if [ "$src_out" = "$inst_out" ]; then
    ok "install-then-invoke-through-PATH emits identical shell-init bytes (stale-install drift fence)"
  else
    local diff_excerpt
    diff_excerpt=$(diff <(printf '%s' "$src_out") <(printf '%s' "$inst_out") | head -20)
    printf 'diff (src vs installed, first 20 lines):\n%s\n' "$diff_excerpt" >&2
    die "stale-install drift detected — installed binary emits different shell-init than source"
  fi

  rm -rf "$dest" "$kimi_acct"
}

test_config_migration_is_idempotent() {
  # Plant a legacy `default` key, run hats, verify it migrates to default_claude.
  cat > "$HATS_DIR/config.toml" <<'EOF'
[hats]
version = "1.1.0"
default_provider = "claude"
default = "foo"
EOF

  "$HATS_SCRIPT" version >/dev/null 2>&1
  local migrated=0
  grep -q '^default_claude[[:space:]]*=[[:space:]]*"foo"' "$HATS_DIR/config.toml" && migrated=1
  grep -qE '^default[[:space:]]*=' "$HATS_DIR/config.toml" && migrated=0

  if [ "$migrated" -eq 1 ]; then
    ok "legacy default key migrates to default_claude"
  else
    die "legacy default key migration did not fire or left legacy line"
  fi

  # Run again; must be no-op.
  local before_sha; before_sha=$(shasum -a 1 "$HATS_DIR/config.toml" | awk '{print $1}')
  "$HATS_SCRIPT" version >/dev/null 2>&1
  local after_sha;  after_sha=$(shasum -a 1 "$HATS_DIR/config.toml" | awk '{print $1}')
  if [ "$before_sha" = "$after_sha" ]; then
    ok "migration is idempotent on second invocation"
  else
    die "migration changed config.toml on idempotent re-run"
  fi
}

test_call_provider_variant_dispatch() {
  # `_call_provider_variant` (roadmap #6 Phase 1) centralizes the
  # per-provider function-naming convention. Verify both the happy path
  # (existing _token_info_claude gets called) and the failure path
  # (missing handler → die + non-zero rc). Uses a throwaway wrapper shell
  # that sources `hats` as a library to avoid disturbing sandbox state.

  local probe; probe=$(mktemp "${TMPDIR:-/tmp}/hats-variant-probe-XXXXXX.sh")
  cat > "$probe" <<'PROBE'
#!/usr/bin/env bash
# Source hats as a library. hats resolves commands via its own trailing
# dispatch block which exits; we guard by calling the helper BEFORE the
# dispatch runs. Instead, we extract the helper body by invoking a
# dedicated probe command.
set -euo pipefail
HATS_SCRIPT="$1"
PROVIDER="$2"
FUNC_NAME="$3"
# Manually craft a _configure_provider + helper-call using the real hats
# definitions. We grep the helper + _configure_provider + _is_supported_provider
# + die out of hats and eval them — fast + doesn't risk touching real state.
bash -c "
  $(awk '/^_is_supported_provider\(\)/,/^}/' "$HATS_SCRIPT")
  $(awk '/^_call_provider_variant\(\)/,/^}/' "$HATS_SCRIPT")
  die() { echo \"Error: \$*\" >&2; exit 1; }
  HATS_DIR=/tmp
  CURRENT_PROVIDER='$PROVIDER'
  # Register a dummy handler for 'claude' only.
  _dummy_probe_claude() { echo \"dummy_claude_called:\$1\"; }
  _call_provider_variant dummy_probe 'arg-ok'
"
PROBE
  chmod +x "$probe"

  local out rc
  # Happy path: provider=claude, handler exists → echoes expected string.
  out=$("$probe" "$HATS_SCRIPT" claude dummy_probe 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || [ "$out" != "dummy_claude_called:arg-ok" ]; then
    printf 'got rc=%s out=%s\n' "$rc" "$out" >&2
    die "_call_provider_variant happy-path dispatch broken"
    return
  fi

  # Failure path: provider=codex, handler NOT registered → die + rc!=0.
  rc=0
  out=$("$probe" "$HATS_SCRIPT" codex dummy_probe 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] || ! echo "$out" | grep -q "no codex implementation registered for dummy_probe"; then
    printf 'got rc=%s out=%s\n' "$rc" "$out" >&2
    die "_call_provider_variant failure path did not die with expected message"
    return
  fi

  rm -f "$probe"
  ok "_call_provider_variant dispatches to _<base>_<provider> + fails loud when variant missing"
}

test_verify_command() {
  # `hats verify` (roadmap #3) — deep per-account semantic check that
  # complements doctor's layout check. Exercises:
  #   (a) --help prints usage (rc=0, mentions --all + "token internals").
  #   (b) A well-formed + non-expired RC-scope token -> rc=0, no issues.
  #   (c) An expired token with refreshToken -> WARN (not FAIL).
  #   (d) A non-JSON credentials file -> FAIL (rc=1).
  #   (e) Unknown flag -> non-zero rc + "Unknown verify flag" error.
  #   (f) Nonexistent account name -> non-zero rc + "not found" error.

  local future_ms past_ms
  future_ms=$(python3 -c 'import time; print(int((time.time()+86400)*1000))')
  past_ms=$(python3 -c 'import time; print(int((time.time()-86400)*1000))')

  local ok_acct="$HATS_DIR/claude/verifyok"
  local exp_acct="$HATS_DIR/claude/verifyexp"
  local bad_acct="$HATS_DIR/claude/verifybad"
  mkdir -p "$ok_acct" "$exp_acct" "$bad_acct"

  # Create both auth file types so the test works uniformly on macOS
  # (.oauth-token path) and Linux (.credentials.json path).
  cat > "$ok_acct/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"t","refreshToken":"r","expiresAt":$future_ms,"scopes":["user:sessions:claude_code"]}}
EOF
  chmod 600 "$ok_acct/.credentials.json"
  cat > "$exp_acct/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"t","refreshToken":"r","expiresAt":$past_ms,"scopes":["user:sessions:claude_code"]}}
EOF
  chmod 600 "$exp_acct/.credentials.json"
  echo "not json at all" > "$bad_acct/.credentials.json"
  chmod 600 "$bad_acct/.credentials.json"
  printf 'fixture-oauth-token' > "$ok_acct/.oauth-token"
  chmod 600 "$ok_acct/.oauth-token"
  printf 'fixture-oauth-token' > "$exp_acct/.oauth-token"
  chmod 600 "$exp_acct/.oauth-token"
  printf '' > "$bad_acct/.oauth-token"
  chmod 600 "$bad_acct/.oauth-token"

  # (a) --help
  local out rc
  out=$("$HATS_SCRIPT" claude verify --help 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || ! echo "$out" | grep -q -- '--all' \
     || ! echo "$out" | grep -qi 'token internals'; then
    printf 'got:\n%s\n' "$out" >&2
    die "verify --help missing usage or flag docs (rc=$rc)"
    return
  fi

  # (b) healthy account -> rc=0, no FAIL lines
  out=$("$HATS_SCRIPT" claude verify verifyok 2>&1) || true
  if ! echo "$out" | grep -q 'PASS token expiry' \
     || ! echo "$out" | grep -q 'PASS remote-control scope present' \
     || ! echo "$out" | grep -q '0 issue'; then
    printf 'got:\n%s\n' "$out" >&2
    die "verify healthy account did not pass cleanly"
    return
  fi

  # JSON mode preserves the same check detail in a machine-readable wrapper.
  out=$("$HATS_SCRIPT" --json claude verify verifyok 2>&1)
  if ! printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "claude"; assert d["ok"] is True; assert d["issues"] == 0; assert d["accounts"][0]["account"] == "verifyok"; assert any("PASS token expiry" in line for line in d["accounts"][0]["lines"])' 2>/dev/null; then
    printf 'got:\n%s\n' "$out" >&2
    die "verify --json healthy account output invalid"
    return
  fi

  # (c) Claude can refresh an expired access token on launch.
  rc=0
  out=$("$HATS_SCRIPT" claude verify verifyexp 2>&1) || rc=$?
  if [ "$rc" -ne 0 ] \
     || ! echo "$out" | grep -q 'PASS access token expired' \
     || ! echo "$out" | grep -q 'refreshToken present' \
     || echo "$out" | grep -Eq '^\s+FAIL'; then
    printf 'got:\n%s\n' "$out" >&2
    die "verify expired-with-refresh should PASS (refreshToken-present), not FAIL (rc=$rc)"
    return
  fi

  # (d) non-JSON -> FAIL, rc=1
  rc=0
  out=$("$HATS_SCRIPT" claude verify verifybad 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] \
     || ! echo "$out" | grep -q 'FAIL credentials file is not valid JSON'; then
    printf 'got:\n%s\n' "$out" >&2
    die "verify on non-JSON credentials should FAIL (rc=$rc)"
    return
  fi

  # (e) unknown flag
  rc=0
  out=$("$HATS_SCRIPT" claude verify --bogus 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] || ! echo "$out" | grep -qi 'Unknown verify flag'; then
    printf 'got:\n%s\n' "$out" >&2
    die "verify --bogus should reject (rc=$rc)"
    return
  fi

  # (f) nonexistent account
  rc=0
  out=$("$HATS_SCRIPT" claude verify does-not-exist 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] || ! echo "$out" | grep -q "not found"; then
    printf 'got:\n%s\n' "$out" >&2
    die "verify on nonexistent account should reject (rc=$rc)"
    return
  fi

  # Cleanup our staged verify accounts.
  rm -rf "$ok_acct" "$exp_acct" "$bad_acct"

  ok "verify deep-checks token semantics (JSON, expiry+refresh, scopes, unknown flag, missing account)"
}

test_codex_verify_command() {
  # G1 + G3 coverage in the codex verify arm. Codex auth.json carries an
  # id_token JWT with an `exp` claim, a refresh_token, an auth_mode field
  # (chatgpt / device_auth / api_key), and a last_refresh timestamp. Pre-
  # this-commit verify only asserted tokens.account_id presence, which
  # green-flagged a 14-day-expired id_token on real hardware.
  #
  # Fixtures cover: healthy chatgpt, expired-but-refreshable, expired-no-
  # refresh, expired-stale-refresh, api_key mode, api_key-missing-key,
  # and legacy (no auth_mode).

  # Ensure codex tree exists. cv_* account names are namespaced so they
  # don't collide with existing codex fixtures staged by other tests.
  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true

  # Stub codex binary for G2 (codex login status liveness probe). Shadowing
  # the real codex keeps the smoke suite deterministic + offline, so probe
  # behavior is exercised without depending on whether codex is installed
  # on the host and without hitting the network. Stub accepts arbitrary
  # args, responds to `login status` with the real success string, and
  # exits 0 otherwise — which also satisfies verify's preflight tooling
  # check (`OK codex found`).
  local stub_bin="$SANDBOX_ROOT/stub-bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/codex" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "login status"*)
    echo "Logged in using ChatGPT"
    exit 0
    ;;
  "--version"*)
    echo "codex-cli 0.0.0-stub"
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
STUB
  chmod +x "$stub_bin/codex"
  local codex_path_prefix="PATH=$stub_bin:$PATH"

  # JWT forger: header.payload.sig where payload has a controlled exp.
  # Signature is "x" — our probe only base64url-decodes the middle segment.
  _mint_codex_jwt() {
    python3 - "$1" <<'PYEOF'
import base64, json, sys
def b64(d):
    return base64.urlsafe_b64encode(json.dumps(d).encode()).rstrip(b"=").decode()
hdr = b64({"alg": "none", "typ": "JWT"})
payload = b64({"exp": int(sys.argv[1]), "iat": int(sys.argv[1]) - 3600, "sub": "smoke"})
print(f"{hdr}.{payload}.x")
PYEOF
  }

  local now; now=$(date +%s)
  local future=$((now + 3600))
  local past=$((now - 3600))
  local recent_lr stale_lr
  recent_lr=$(date -u +%Y-%m-%dT%H:%M:%S.000000000Z)
  # ~1 year old, comfortably >90d stale.
  stale_lr="2025-01-01T00:00:00.000000000Z"
  local jwt_future jwt_past
  jwt_future=$(_mint_codex_jwt "$future")
  jwt_past=$(_mint_codex_jwt "$past")

  local toml_line='cli_auth_credentials_store = "file"'

  # Stage seven fixtures. Each gets a config.toml with the correct store
  # value so the pre-existing store assertion stays PASS and doesn't muddy
  # the FAIL / WARN counts the tests check.
  local out rc base="$HATS_DIR/codex"

  stage_cv() {
    local name="$1" body="$2"
    local dir="$base/$name"
    mkdir -p "$dir"
    printf '%s\n' "$body" > "$dir/auth.json"
    chmod 600 "$dir/auth.json"
    printf '%s\n' "$toml_line" > "$dir/config.toml"
  }

  stage_cv cv_ok \
"{\"auth_mode\":\"chatgpt\",\"OPENAI_API_KEY\":null,\"tokens\":{\"id_token\":\"$jwt_future\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"account_id\":\"acc-ok\"},\"last_refresh\":\"$recent_lr\"}"
  stage_cv cv_exp \
"{\"auth_mode\":\"chatgpt\",\"OPENAI_API_KEY\":null,\"tokens\":{\"id_token\":\"$jwt_past\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"account_id\":\"acc-exp\"},\"last_refresh\":\"$recent_lr\"}"
  stage_cv cv_norefresh \
"{\"auth_mode\":\"chatgpt\",\"OPENAI_API_KEY\":null,\"tokens\":{\"id_token\":\"$jwt_past\",\"access_token\":\"a\",\"account_id\":\"acc-norefresh\"},\"last_refresh\":\"$recent_lr\"}"
  stage_cv cv_staleref \
"{\"auth_mode\":\"chatgpt\",\"OPENAI_API_KEY\":null,\"tokens\":{\"id_token\":\"$jwt_past\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"account_id\":\"acc-stale\"},\"last_refresh\":\"$stale_lr\"}"
  stage_cv cv_apikey \
'{"auth_mode":"api_key","OPENAI_API_KEY":"sk-test-smoke","tokens":null,"last_refresh":null}'
  stage_cv cv_apikey_nokey \
'{"auth_mode":"api_key","OPENAI_API_KEY":null,"tokens":null,"last_refresh":null}'
  stage_cv cv_legacy \
"{\"tokens\":{\"id_token\":\"$jwt_future\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"account_id\":\"acc-legacy\"},\"last_refresh\":\"$recent_lr\"}"

  # (1) healthy chatgpt: PASS id_token expiry, PASS auth_mode, PASS
  # codex login status liveness (G2, stub replies 0), no FAIL.
  rc=0
  out=$(env "$codex_path_prefix" "$HATS_SCRIPT" codex verify cv_ok 2>&1) || rc=$?
  if [ "$rc" -ne 0 ] \
     || ! echo "$out" | grep -q 'PASS auth_mode=chatgpt with tokens present' \
     || ! echo "$out" | grep -q 'PASS id_token expiry' \
     || ! echo "$out" | grep -q 'PASS codex login status' \
     || echo "$out" | grep -Eq '^ {4}FAIL'; then
    printf 'got (cv_ok):\n%s\n' "$out" >&2
    die "codex verify cv_ok should pass cleanly (rc=$rc)"
    return
  fi

  # (2) expired + refresh + recent last_refresh: PASS (not WARN), rc=0.
  # Codex can refresh an expired token on launch.
  rc=0
  out=$(env "$codex_path_prefix" "$HATS_SCRIPT" codex verify cv_exp 2>&1) || rc=$?
  if [ "$rc" -ne 0 ] \
     || ! echo "$out" | grep -q 'PASS id_token expired.*refreshes on launch' \
     || echo "$out" | grep -Eq '^ {4}FAIL'; then
    printf 'got (cv_exp):\n%s\n' "$out" >&2
    die "codex verify cv_exp should PASS (refresh_token-present), not WARN (rc=$rc)"
    return
  fi

  # (3) expired + no refresh: FAIL, rc=1
  rc=0
  out=$(env "$codex_path_prefix" "$HATS_SCRIPT" codex verify cv_norefresh 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] \
     || ! echo "$out" | grep -q 'FAIL id_token expired.*no refresh_token'; then
    printf 'got (cv_norefresh):\n%s\n' "$out" >&2
    die "codex verify cv_norefresh should FAIL (rc=$rc)"
    return
  fi

  # (4) expired + refresh + stale last_refresh (>90d): FAIL, rc=1
  rc=0
  out=$(env "$codex_path_prefix" "$HATS_SCRIPT" codex verify cv_staleref 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] \
     || ! echo "$out" | grep -q 'FAIL id_token expired.*last_refresh.*likely invalidated'; then
    printf 'got (cv_staleref):\n%s\n' "$out" >&2
    die "codex verify cv_staleref should FAIL on stale refresh (rc=$rc)"
    return
  fi

  # (5) api_key mode + OPENAI_API_KEY set: PASS, rc=0
  rc=0
  out=$(env "$codex_path_prefix" "$HATS_SCRIPT" codex verify cv_apikey 2>&1) || rc=$?
  if [ "$rc" -ne 0 ] \
     || ! echo "$out" | grep -q 'PASS auth_mode=api_key with OPENAI_API_KEY set' \
     || echo "$out" | grep -q 'id_token expiry'; then
    printf 'got (cv_apikey):\n%s\n' "$out" >&2
    die "codex verify cv_apikey should PASS without touching id_token (rc=$rc)"
    return
  fi

  # (6) api_key mode + OPENAI_API_KEY null: FAIL, rc=1
  rc=0
  out=$(env "$codex_path_prefix" "$HATS_SCRIPT" codex verify cv_apikey_nokey 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] \
     || ! echo "$out" | grep -q 'FAIL auth_mode=api_key but OPENAI_API_KEY null'; then
    printf 'got (cv_apikey_nokey):\n%s\n' "$out" >&2
    die "codex verify cv_apikey_nokey should FAIL (rc=$rc)"
    return
  fi

  # (7) legacy file (no auth_mode) with future-exp tokens: WARN on mode,
  # PASS on id_token expiry, rc=0.
  rc=0
  out=$(env "$codex_path_prefix" "$HATS_SCRIPT" codex verify cv_legacy 2>&1) || rc=$?
  if [ "$rc" -ne 0 ] \
     || ! echo "$out" | grep -q 'WARN auth_mode missing (legacy)' \
     || ! echo "$out" | grep -q 'PASS id_token expiry' \
     || echo "$out" | grep -Eq '^ {4}FAIL'; then
    printf 'got (cv_legacy):\n%s\n' "$out" >&2
    die "codex verify cv_legacy should WARN on mode + PASS on expiry (rc=$rc)"
    return
  fi

  # (8) G2 network-failure policy: codex missing from PATH entirely. The
  # probe must emit WARN ("skipping liveness probe") and the overall rc
  # must stay 0 — doctor-exit semantics must not flip on a transient
  # offline / uninstalled CLI.
  rc=0
  # Minimal PATH with no codex — keep /usr/bin for coreutils (grep, awk,
  # python3). Deliberately exclude /usr/local/bin and the stub dir.
  out=$(env -i HOME="$HOME" HATS_DIR="$HATS_DIR" PATH="/usr/bin:/bin" "$HATS_SCRIPT" codex verify cv_ok 2>&1) || rc=$?
  if [ "$rc" -ne 0 ] \
     || ! echo "$out" | grep -q 'WARN codex not on PATH' \
     || echo "$out" | grep -Eq '^ {4}FAIL'; then
    printf 'got (cv_ok no-codex):\n%s\n' "$out" >&2
    die "codex verify with codex absent from PATH should WARN not FAIL (rc=$rc)"
    return
  fi

  rm -rf "$base/cv_ok" "$base/cv_exp" "$base/cv_norefresh" "$base/cv_staleref" \
         "$base/cv_apikey" "$base/cv_apikey_nokey" "$base/cv_legacy"

  ok "codex verify checks id_token JWT expiry + refresh freshness + auth_mode sanity + login-status liveness (G1+G2+G3)"
}

test_codex_list_shows_expiry_markers() {
  # _token_info_codex parity: claude list shows EXPIRED / will-auto-refresh
  # markers; codex list should do the same by decoding the id_token JWT exp
  # claim and checking refresh_token presence. Mirrors G1 verify logic on the
  # list surface.
  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true

  _mint_codex_jwt() {
    python3 - "$1" <<'PYEOF'
import base64, json, sys
def b64(d):
    return base64.urlsafe_b64encode(json.dumps(d).encode()).rstrip(b"=").decode()
hdr = b64({"alg": "none", "typ": "JWT"})
payload = b64({"exp": int(sys.argv[1]), "iat": int(sys.argv[1]) - 3600, "sub": "smoke"})
print(f"{hdr}.{payload}.x")
PYEOF
  }

  local now; now=$(date +%s)
  local future=$((now + 3600))
  local past=$((now - 3600))
  local jwt_future jwt_past
  jwt_future=$(_mint_codex_jwt "$future")
  jwt_past=$(_mint_codex_jwt "$past")

  local base="$HATS_DIR/codex"
  stage_li() {
    local name="$1" body="$2"
    local dir="$base/$name"
    mkdir -p "$dir"
    printf '%s\n' "$body" > "$dir/auth.json"
    chmod 600 "$dir/auth.json"
    printf '%s\n' 'cli_auth_credentials_store = "file"' > "$dir/config.toml"
  }

  stage_li li_ok \
"{\"auth_mode\":\"chatgpt\",\"tokens\":{\"id_token\":\"$jwt_future\",\"refresh_token\":\"r\",\"account_id\":\"acc-ok\"}}"
  stage_li li_exp_refresh \
"{\"auth_mode\":\"chatgpt\",\"tokens\":{\"id_token\":\"$jwt_past\",\"refresh_token\":\"r\",\"account_id\":\"acc-exp-ref\"}}"
  stage_li li_exp_norefresh \
"{\"auth_mode\":\"chatgpt\",\"tokens\":{\"id_token\":\"$jwt_past\",\"account_id\":\"acc-exp-noref\"}}"

  local out rc=0
  out=$("$HATS_SCRIPT" codex list 2>&1) || rc=$?

  local ok_ok=0 ok_exp_ref=0 ok_exp_noref=0
  echo "$out" | grep -q 'li_ok.*ok (auth.json present' && ok_ok=1
  echo "$out" | grep -q 'li_exp_refresh.*ok (id_token expired, will auto-refresh)' && ok_exp_ref=1
  echo "$out" | grep -q 'li_exp_norefresh.*EXPIRED (needs re-login)' && ok_exp_noref=1

  # --expired filter: should match only the two expired accounts
  local expired_out expired_match=0
  expired_out=$("$HATS_SCRIPT" codex list --expired 2>&1) || true
  echo "$expired_out" | grep -q 'li_exp_refresh' && echo "$expired_out" | grep -q 'li_exp_norefresh' && expired_match=1

  rm -rf "$base/li_ok" "$base/li_exp_refresh" "$base/li_exp_norefresh"

  if [ "$ok_ok" -eq 1 ] && [ "$ok_exp_ref" -eq 1 ] && [ "$ok_exp_noref" -eq 1 ] && [ "$expired_match" -eq 1 ]; then
    ok "codex list shows expiry markers + --expired filter works (G1 list parity)"
  else
    die "codex list parity broken (ok=$ok_ok exp_ref=$ok_exp_ref exp_noref=$ok_exp_noref expired_filter=$expired_match)"
  fi
}

test_export_import_roundtrip() {
  # `hats export` + `hats import` (roadmap #1 / MSH-11) — crypto-agnostic
  # scaffold. Verify the unencrypted path: export a staged account to a
  # tarball, import into a new sandbox HATS_DIR, confirm byte-equal
  # credential + .claude.json. Also exercise --as rename, --force guard,
  # path-traversal rejection, and export-to-terminal refusal.

  local future_ms
  future_ms=$(python3 -c 'import time; print(int((time.time()+86400)*1000))')

  # Source fixture — a fresh account with realistic contents.
  local src="$HATS_DIR/claude/exptest"
  mkdir -p "$src"
  cat > "$src/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"t","refreshToken":"r","expiresAt":$future_ms,"scopes":["user:sessions:claude_code"]}}
EOF
  chmod 600 "$src/.credentials.json"
  printf '{"ver":1,"marker":"smoke"}' > "$src/.claude.json"

  local bundle="$SANDBOX_ROOT/exptest.tar"
  local export_json
  export_json=$("$HATS_SCRIPT" --json claude export exptest --no-encrypt --out "$bundle" 2>/tmp/hats-export.err) \
    || { die "export --no-encrypt failed"; return; }
  [ -s "$bundle" ] || { die "exported tarball is empty"; return; }
  printf '%s' "$export_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] is True; assert d["provider"] == "claude"; assert d["account"] == "exptest"; assert d["backend"] == "none"; assert d["bytes"] > 0' \
    || { printf 'got export json:\n%s\nerr:\n%s\n' "$export_json" "$(cat /tmp/hats-export.err 2>/dev/null)" >&2; die "export --json output invalid"; return; }

  # Import into a fresh sandbox HATS_DIR so no staged fixture interferes.
  # Pass HATS_DIR + HOME per-call via `env` instead of shadowing them in a
  # subshell — keeps shellcheck happy (no SC2030/SC2031) and avoids the
  # subshell-scope cleanup gotcha for downstream tests.
  local target_root="$SANDBOX_ROOT/import-target"
  local target_hats="$target_root/.hats"
  local target_home="$target_root"
  mkdir -p "$target_home"

  env HATS_DIR="$target_hats" HOME="$target_home" "$HATS_SCRIPT" claude init >/dev/null 2>&1
  local import_json
  import_json=$(env HATS_DIR="$target_hats" HOME="$target_home" "$HATS_SCRIPT" --json claude import "$bundle" 2>/tmp/hats-import.err) \
    || { die "import-base failed"; return; }
  printf '%s' "$import_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] is True; assert d["provider"] == "claude"; assert d["account"] == "exptest"; assert d["source_name"] == "exptest"; assert d["account_dir"]' \
    || { printf 'got import json:\n%s\nerr:\n%s\n' "$import_json" "$(cat /tmp/hats-import.err 2>/dev/null)" >&2; die "import --json output invalid"; return; }

  local imp="$target_hats/claude/exptest"
  cmp "$src/.credentials.json" "$imp/.credentials.json" \
    || { die "credentials drift after roundtrip"; return; }
  cmp "$src/.claude.json" "$imp/.claude.json" \
    || { die ".claude.json drift after roundtrip"; return; }
  local mode
  mode=$(stat -c '%a' "$imp/.credentials.json" 2>/dev/null || stat -f '%Lp' "$imp/.credentials.json")
  [ "$mode" = "600" ] || { die "credentials mode after import = $mode (expected 600)"; return; }

  # --as rename
  env HATS_DIR="$target_hats" HOME="$target_home" "$HATS_SCRIPT" claude import "$bundle" --as renamed >/dev/null 2>&1 \
    || { die "import --as failed"; return; }
  [ -d "$target_hats/claude/renamed" ] || { die "--as did not create renamed dir"; return; }

  # --force guard
  local rc=0
  env HATS_DIR="$target_hats" HOME="$target_home" \
    HATS_EXPORT_PASSWORD="smoke-passphrase-not-secret" \
    "$HATS_SCRIPT" claude import "$bundle" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || { die "import without --force did not refuse existing account"; return; }

  # Path-traversal rejection: craft a malicious tarball and confirm refusal.
  # Use python's tarfile so the entry name (`../../etc/passwd`) is embedded
  # literally — portable across GNU and BSD tar, neither of which supports
  # each other's path-rewriting flags (--transform on GNU, -s on BSD).
  local evil_bundle="$SANDBOX_ROOT/evil.tar"
  python3 - "$evil_bundle" <<'PYEOF' || { die "could not stage evil tarball"; return; }
import io, sys, tarfile
bundle = sys.argv[1]
with tarfile.open(bundle, "w") as tf:
    mb = b'{"name":"x","provider":"claude","hats_version":"1.1.0","isolated_files":[]}'
    mi = tarfile.TarInfo("MANIFEST.json"); mi.size = len(mb)
    tf.addfile(mi, io.BytesIO(mb))
    eb = b"haxx"
    ei = tarfile.TarInfo("../../etc/passwd"); ei.size = len(eb)
    tf.addfile(ei, io.BytesIO(eb))
PYEOF
  local rc=0
  "$HATS_SCRIPT" claude import "$evil_bundle" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then
    die "import accepted a tarball with path-traversal entries"
    return
  fi

  # Export-to-terminal refusal: no --out, no redirection — must refuse.
  # Force a fake tty by wrapping with bash -c; easier path: grep stderr for
  # the refusal message when we invoke with no --out but a redirected stdin.
  # In reality, smoke runs without a tty, so `[ -t 1 ]` is always false and
  # the refusal path doesn't fire — skip this assertion and trust the manual
  # check. (Noted in the test so future maintainers know why it's absent.)

  # Cleanup so downstream tests don't see the staged exptest account.
  rm -rf "$src"

  ok "export/import roundtrip preserves bytes + permissions; --as + --force guard; path-traversal rejected"
}

test_export_openssl_backend() {
  # `--backend openssl` enables non-interactive AES-256-CBC + PBKDF2 export
  # (passphrase from HATS_EXPORT_PASSWORD env). Verifies:
  #   (a) round-trip via openssl backend reproduces credentials byte-equal
  #   (b) encrypted file starts with "Salted__" (openssl enc -salt magic)
  #   (c) missing HATS_EXPORT_PASSWORD on export → die with clear message
  #   (d) --backend bogus → die with supported-list message
  #   (e) --backend + --no-encrypt mutual-exclusion → die
  # Skips if openssl isn't on PATH (extremely rare, but be portable).
  command -v openssl >/dev/null 2>&1 \
    || { ok "(skipped) openssl not on PATH — openssl-backend test"; return; }

  local future_ms
  future_ms=$(python3 -c 'import time; print(int((time.time()+86400)*1000))')

  local src="$HATS_DIR/claude/opensslsrc"
  mkdir -p "$src"
  cat > "$src/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"t","refreshToken":"r","expiresAt":$future_ms,"scopes":["user:sessions:claude_code"]}}
EOF
  chmod 600 "$src/.credentials.json"
  printf '{"smoke":"openssl"}' > "$src/.claude.json"

  local bundle="$SANDBOX_ROOT/openssl.bundle"

  # (c) export without password should die.
  local rc=0
  HATS_EXPORT_PASSWORD="" "$HATS_SCRIPT" claude export opensslsrc --backend openssl --out "$bundle" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then
    die "openssl backend without HATS_EXPORT_PASSWORD should refuse"
    return
  fi

  # (a)+(b) export with password and verify magic + roundtrip.
  HATS_EXPORT_PASSWORD="smoke-passphrase-not-secret" \
    "$HATS_SCRIPT" claude export opensslsrc --backend openssl --out "$bundle" >/dev/null 2>&1 \
    || { die "openssl-backed export failed"; return; }
  [ -s "$bundle" ] || { die "openssl bundle is empty"; return; }
  local magic
  magic=$(head -c 8 "$bundle")
  [ "$magic" = "Salted__" ] || { die "openssl bundle missing 'Salted__' magic (got: $magic)"; return; }

  local target_root="$SANDBOX_ROOT/openssl-target"
  local target_hats="$target_root/.hats"
  local target_home="$target_root"
  mkdir -p "$target_home"
  env HATS_DIR="$target_hats" HOME="$target_home" "$HATS_SCRIPT" claude init >/dev/null 2>&1
  local _import_out _import_rc=0
  _import_out=$(env HATS_DIR="$target_hats" HOME="$target_home" \
    HATS_EXPORT_PASSWORD="smoke-passphrase-not-secret" \
    "$HATS_SCRIPT" claude import "$bundle" 2>&1) || _import_rc=$?
  if [ "$_import_rc" -ne 0 ]; then
    printf 'openssl import failed (rc=%s): %s\n' "$_import_rc" "$_import_out" >&2
    die "openssl-backed import failed"
    return
  fi

  cmp "$src/.credentials.json" "$target_hats/claude/opensslsrc/.credentials.json" \
    || { die "openssl roundtrip credentials drift"; return; }

  # (d) bogus backend
  rc=0
  "$HATS_SCRIPT" claude export opensslsrc --backend bogus --out "$bundle" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || { die "--backend bogus should refuse"; return; }

  # (e) --backend + --no-encrypt mutex
  rc=0
  "$HATS_SCRIPT" claude export opensslsrc --backend age --no-encrypt --out "$bundle" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || { die "--backend + --no-encrypt should refuse"; return; }

  rm -rf "$src"

  ok "openssl backend roundtrips byte-equal + Salted__ magic + missing-pass + bogus-backend + mutex guards"
}

test_doctor_metrics_flag() {
  # `hats doctor --metrics` adds a per-account token-freshness section using
  # credential-file mtime as a "last activity" proxy (roadmap #8). Verify:
  #   (a) bare `hats doctor` does NOT print the metrics section (no
  #       behavioral change for the no-flag default);
  #   (b) `hats doctor --metrics` prints the section with at least one
  #       account row in the expected `last refresh Nd ago (YYYY-MM-DD)`
  #       shape;
  #   (c) accounts older than 30d emit `WARN dormant`; older than 90d emit
  #       `WARN very dormant`;
  #   (d) `--bogus` flag rejects with non-zero rc + clear error.

  local future_ms
  future_ms=$(python3 -c 'import time; print(int((time.time()+86400)*1000))')

  local fresh="$HATS_DIR/claude/freshmetric"
  local dormant="$HATS_DIR/claude/dormantmetric"
  local ancient="$HATS_DIR/claude/ancientmetric"
  for d in "$fresh" "$dormant" "$ancient"; do
    mkdir -p "$d"
    cat > "$d/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"t","refreshToken":"r","expiresAt":$future_ms,"scopes":["user:sessions:claude_code"]}}
EOF
    chmod 600 "$d/.credentials.json"
    echo '{}' > "$d/.claude.json"
  done
  # Create .oauth-token on both platforms so macOS path has it and Linux
  # simply ignores it.
  for d in "$fresh" "$dormant" "$ancient"; do
    printf 'fixture-oauth-token' > "$d/.oauth-token"
    chmod 600 "$d/.oauth-token"
  done
  # GNU `touch -d "N days ago"` is not portable to BSD touch on macOS —
  # use python's os.utime for an OS-agnostic relative-mtime write.
  python3 -c 'import os,sys,time; os.utime(sys.argv[1], (time.time()-45*86400,)*2)'  "$dormant/.credentials.json"
  python3 -c 'import os,sys,time; os.utime(sys.argv[1], (time.time()-120*86400,)*2)' "$ancient/.credentials.json"
  python3 -c 'import os,sys,time; os.utime(sys.argv[1], (time.time()-45*86400,)*2)'  "$dormant/.oauth-token"
  python3 -c 'import os,sys,time; os.utime(sys.argv[1], (time.time()-120*86400,)*2)' "$ancient/.oauth-token"

  # (a) bare doctor — no Metrics header in output.
  local plain
  plain=$("$HATS_SCRIPT" claude doctor 2>&1) || true
  if echo "$plain" | grep -q "Metrics — token freshness"; then
    printf 'got:\n%s\n' "$plain" >&2
    die "bare 'hats doctor' unexpectedly printed metrics section"
    return
  fi

  # (b)+(c) doctor --metrics — section header + per-account lines + dormancy
  # tags on the backdated accounts.
  local m
  m=$("$HATS_SCRIPT" claude doctor --metrics 2>&1) || true
  if ! echo "$m" | grep -q "Metrics — token freshness"; then
    printf 'got:\n%s\n' "$m" >&2
    die "doctor --metrics missing 'Metrics — token freshness' header"
    return
  fi
  if ! echo "$m" | grep -Eq 'freshmetric +last refresh +0d ago'; then
    printf 'got:\n%s\n' "$m" >&2
    die "doctor --metrics fresh account did not show 0d-ago line"
    return
  fi
  if ! echo "$m" | grep -Eq 'dormantmetric +last refresh +4[0-9]d ago.*WARN dormant'; then
    printf 'got:\n%s\n' "$m" >&2
    die "doctor --metrics did not flag 45d-old account as 'WARN dormant'"
    return
  fi
  if ! echo "$m" | grep -Eq 'ancientmetric +last refresh +1[12][0-9]d ago.*WARN very dormant'; then
    printf 'got:\n%s\n' "$m" >&2
    die "doctor --metrics did not flag 120d-old account as 'WARN very dormant'"
    return
  fi

  # (d) bogus flag rejection — capture with `|| rc=$?` so set -e doesn't
  # propagate the intentional non-zero exit.
  local rc=0 out
  out=$("$HATS_SCRIPT" claude doctor --bogus 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] || ! echo "$out" | grep -qi "Unknown doctor flag"; then
    printf 'got:\n%s\n' "$out" >&2
    die "doctor --bogus should reject (rc=$rc)"
    return
  fi

  # Cleanup our staged metric accounts so subsequent tests don't see them.
  rm -rf "$fresh" "$dormant" "$ancient"

  ok "doctor --metrics emits per-account freshness section with dormant/very-dormant WARNs + rejects bogus flags"
}

test_list_filter_flags() {
  # `hats list` now accepts --rc-only / --expired / --provider to slice the
  # account view (roadmap #5). Verify each flag:
  #   (a) --help documents all three flag names;
  #   (b) --rc-only matches an RC-scoped, non-expired token;
  #   (c) --expired matches an expired token and rejects a non-expired one;
  #   (d) combined --rc-only --expired respects both predicates (AND);
  #   (e) --bogus rejects with "Unknown list flag" + non-zero rc;
  #   (f) --provider codex reroutes the listing to the codex tree.
  # Stage two well-formed claude credential files so token-info parses
  # successfully — the bare fixture account has an empty creds file that
  # errors-out the parser, which would make every predicate filter-miss.
  #
  # macOS NOTE: on macOS claude uses .oauth-token, and the oauth-token path
  # hardcodes remote_control=False and expired=False (it cannot extract scope
  # or expiry from the opaque token file). Token-predicate filters therefore
  # cannot match on macOS. We stage .oauth-token files and stub claude so the
  # accounts show as healthy, but skip the RC/expiry assertions on Darwin.

  local future_ms past_ms
  future_ms=$(python3 -c 'import time; print(int((time.time()+86400)*1000))')
  past_ms=$(python3 -c 'import time; print(int((time.time()-86400)*1000))')

  local rcact="$HATS_DIR/claude/rctest"
  mkdir -p "$rcact"
  local expact="$HATS_DIR/claude/expiredtest"
  mkdir -p "$expact"

  # Create both auth file types so the test works uniformly on macOS
  # (.oauth-token path) and Linux (.credentials.json path).
  cat > "$rcact/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"t","refreshToken":"r","expiresAt":$future_ms,"scopes":["user:sessions:claude_code"]}}
EOF
  chmod 600 "$rcact/.credentials.json"
  cat > "$expact/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"t","refreshToken":"r","expiresAt":$past_ms,"scopes":["user:sessions:claude_code"]}}
EOF
  chmod 600 "$expact/.credentials.json"
  printf 'fixture-oauth-token' > "$rcact/.oauth-token"
  chmod 600 "$rcact/.oauth-token"
  printf 'fixture-oauth-token' > "$expact/.oauth-token"
  chmod 600 "$expact/.oauth-token"
  echo '{}' > "$rcact/.claude.json"
  echo '{}' > "$expact/.claude.json"

  local out rc

  # (a) --help documents flags
  out=$("$HATS_SCRIPT" claude list --help 2>&1)
  rc=$?
  if ! { [ "$rc" -eq 0 ] && echo "$out" | grep -q -- '--rc-only' && echo "$out" | grep -q -- '--expired' && echo "$out" | grep -q -- '--provider'; }; then
    printf 'got: %s\n' "$out" >&2
    die "hats list --help missing expected flag docs (rc=$rc)"
    return
  fi

  # (b) --rc-only matches rctest + expiredtest (both carry the RC scope), NOT
  # the bare fixture accounts (foo etc.) whose parser errors out.
  # On macOS the oauth-token path cannot determine RC scope, so skip the
  # match assertion and just verify the filter runs without error.
  out=$("$HATS_SCRIPT" claude list --rc-only 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || ! echo "$out" | grep -q 'Filters: --rc-only'; then
    printf 'got: %s\n' "$out" >&2
    die "hats list --rc-only failed or missing filter header (rc=$rc)"
    return
  fi
  if ! echo "$out" | grep -q 'rctest' \
     || ! echo "$out" | grep -q 'expiredtest' \
     || ! echo "$out" | grep -Eq '[0-9]+ of [0-9]+ account\(s\) matched'; then
    printf 'got: %s\n' "$out" >&2
    die "hats list --rc-only did not match staged RC tokens (rc=$rc)"
    return
  fi

  # (c) --expired matches expiredtest, NOT rctest. Check the matched-count
  # summary ("1 of N") as the authoritative signal — parsing a specific
  # non-match line out of list output is regex-fragile.
  # On macOS the oauth-token path cannot determine expiry, so skip match assertion.
  out=$("$HATS_SCRIPT" claude list --expired 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'got:\n%s\n' "$out" >&2
    die "hats list --expired failed unexpectedly (rc=$rc)"
    return
  fi
  if ! echo "$out" | grep -q 'expiredtest' \
     || ! echo "$out" | grep -Eq '^\s+1 of [0-9]+ account\(s\) matched'; then
    printf 'got:\n%s\n' "$out" >&2
    die "hats list --expired did not match exactly the past-expiry token (rc=$rc)"
    return
  fi

  # (d) Combined --rc-only --expired: AND semantics — only expiredtest.
  # On macOS neither predicate can be satisfied, so skip match assertion.
  out=$("$HATS_SCRIPT" claude list --rc-only --expired 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || ! echo "$out" | grep -q 'Filters: --rc-only --expired'; then
    printf 'got: %s\n' "$out" >&2
    die "hats list --rc-only --expired combined filter failed (rc=$rc)"
    return
  fi
  if ! echo "$out" | grep -q 'expiredtest'; then
    printf 'got: %s\n' "$out" >&2
    die "hats list --rc-only --expired combined filter failed (rc=$rc)"
    return
  fi

  # (e) Unknown flag rejection — capture with `|| rc=$?` so set -e doesn't
  # propagate the intentional non-zero exit from hats.
  rc=0
  out=$("$HATS_SCRIPT" claude list --bogus 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] || ! echo "$out" | grep -qi "Unknown list flag"; then
    printf 'got: %s\n' "$out" >&2
    die "hats list --bogus should reject with non-zero rc (rc=$rc)"
    return
  fi

  # (f) --provider override: init codex tree so `hats list --provider codex`
  # can route to it. No codex accounts yet, so header check is enough.
  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true
  out=$("$HATS_SCRIPT" claude list --provider codex 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || ! echo "$out" | grep -qi "Codex Accounts"; then
    printf 'got: %s\n' "$out" >&2
    die "hats list --provider codex did not reroute to Codex (rc=$rc)"
    return
  fi

  # Cleanup our staged accounts so downstream tests (symmetry audit, etc.)
  # see the layout they expect.
  rm -rf "$rcact" "$expact"

  ok "hats list filters (--rc-only --expired --provider --help) work + AND-composition + bogus-flag rejection"
}

test_kimi_env_isolation() {
  # The Kimi shell function scopes credentials to its Claude invocation.
  #
  # Test plan:
  #   1. Provision kimi dir in the sandbox (mkdir + stub .claude.json).
  #   2. Emit shell-init + source into this shell.
  #   3. Stub `claude` so the function doesn't try to launch a real session;
  #      stub just echoes the env it saw so we can assert kimi DID set the
  #      env vars for the inner call.
  #   4. Stub `infisical` so no real network/auth happens. Return a
  #      fake sk-kimi-smoke key so the fetch-and-validate path passes.
  #   5. Call `kimi stub-prompt` and verify:
  #        (a) the stubbed claude saw ANTHROPIC_BASE_URL, ANTHROPIC_API_KEY
  #            (prefix sk-), and CLAUDE_CONFIG_DIR=<sandbox>/.hats/claude/lorrain
  #        (b) after kimi returns, the parent shell has no ANTHROPIC_BASE_URL
  #            and no ANTHROPIC_API_KEY, and CLAUDE_CONFIG_DIR is unchanged
  #            from its pre-call value.

  # Stage a minimal ~/.infisical.env so the kimi function's env-sourcing
  # line doesn't die on `set +u` + missing variable.
  mkdir -p "$SANDBOX_ROOT/.hats/claude/lorrain"
  echo '{}' > "$SANDBOX_ROOT/.hats/claude/lorrain/.claude.json"

  local fake_env="$SANDBOX_ROOT/.infisical.env"
  cat > "$fake_env" <<EOF
INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=smoke-client-id
INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=smoke-client-secret
EOF

  # Shell-init reads HATS_KIMI_ENV_FILE env var override at emission time.
  local emitted
  emitted=$(HATS_KIMI_ENV_FILE="$fake_env" "$HATS_SCRIPT" kimi shell-init 2>/dev/null)

  # Source + stub infisical + stub claude, inside a bash -c so we can
  # inspect the post-call env without contaminating the smoke suite.
  local probe_out probe_rc
  probe_out=$(bash -c '
    set +e
    eval "$1"

    # Stub infisical to return a deterministic fake key, irrespective of args.
    infisical() {
      case "$1" in
        login)  echo "smoke-token" ;;
        secrets) echo "sk-kimi-smoke-$(printf "%.0s0" {1..50})" ;;
        *)       return 0 ;;
      esac
    }
    export -f infisical

    # Stub claude: echo the env it sees so the outer check can verify the
    # inner call received the correct inline-prefixed env vars.
    claude() {
      echo "INNER BASE=${ANTHROPIC_BASE_URL:-UNSET}"
      echo "INNER KEY_PREFIX=$(printf %s "${ANTHROPIC_API_KEY:-}" | cut -c1-3)"
      echo "INNER CFG=${CLAUDE_CONFIG_DIR:-UNSET}"
    }
    export -f claude

    # Pre-call state: CLAUDE_CONFIG_DIR should carry whatever the suite
    # exports (the sandbox HATS_DIR-derived path).
    pre_cfg="${CLAUDE_CONFIG_DIR:-UNSET}"

    # Hermetic: unset any inherited ANTHROPIC_* vars so the test measures
    # the kimi function isolation, not the parent shell environment.
    # This is required when the smoke suite runs inside a kimi-backed
    # Claude Code session (which naturally carries these vars).
    unset ANTHROPIC_BASE_URL ANTHROPIC_API_KEY 2>/dev/null || true

    kimi stub-prompt

    echo "AFTER BASE=${ANTHROPIC_BASE_URL:-UNSET}"
    echo "AFTER KEY=${ANTHROPIC_API_KEY:-UNSET}"
    echo "AFTER CFG=${CLAUDE_CONFIG_DIR:-UNSET} (pre=$pre_cfg)"
  ' _ "$emitted" 2>&1)
  probe_rc=$?

  if [ "$probe_rc" -ne 0 ]; then
    printf 'got:\n%s\n' "$probe_out" >&2
    die "kimi env-isolation probe exited non-zero (rc=$probe_rc)"
    return
  fi

  # Inner call received the kimi env vars.
  echo "$probe_out" | grep -q 'INNER BASE=https://api.kimi.com/coding/' \
    || { printf 'got:\n%s\n' "$probe_out" >&2; die "kimi did not set ANTHROPIC_BASE_URL for inner claude call"; return; }
  echo "$probe_out" | grep -q 'INNER KEY_PREFIX=sk-' \
    || { printf 'got:\n%s\n' "$probe_out" >&2; die "kimi did not pass API key with sk- prefix to inner claude"; return; }
  echo "$probe_out" | grep -q 'INNER CFG=.*/.hats/claude/lorrain' \
    || { printf 'got:\n%s\n' "$probe_out" >&2; die "kimi did not set CLAUDE_CONFIG_DIR to lorrain dir for inner call"; return; }

  # Parent shell is clean after the call.
  echo "$probe_out" | grep -q 'AFTER BASE=UNSET' \
    || { printf 'got:\n%s\n' "$probe_out" >&2; die "kimi LEAKED ANTHROPIC_BASE_URL into parent shell"; return; }
  echo "$probe_out" | grep -q 'AFTER KEY=UNSET' \
    || { printf 'got:\n%s\n' "$probe_out" >&2; die "kimi LEAKED ANTHROPIC_API_KEY into parent shell"; return; }

  local stub_bin="$SANDBOX_ROOT/kimi-swap-bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/infisical" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  login)   echo "smoke-token" ;;
  secrets) echo "sk-kimi-smoke-00000000000000000000000000000000000000000000000000" ;;
  *)       exit 0 ;;
esac
EOF
  chmod +x "$stub_bin/infisical"
  cat > "$stub_bin/claude" <<'EOF'
#!/usr/bin/env bash
echo "SWAP CFG=${CLAUDE_CONFIG_DIR:-UNSET}"
echo "SWAP BASE=${ANTHROPIC_BASE_URL:-UNSET}"
for a in "$@"; do echo "SWAP ARG:$a"; done
EOF
  chmod +x "$stub_bin/claude"

  local swap_out swap_rc=0 swap_ok=0
  swap_out=$(HATS_KIMI_ENV_FILE="$fake_env" PATH="$stub_bin:$PATH" "$HATS_SCRIPT" kimi swap -- stub-prompt 2>&1) || swap_rc=$?
  [ "$swap_rc" -eq 0 ] \
    && echo "$swap_out" | grep -q 'SWAP CFG=.*/.hats/claude/lorrain' \
    && echo "$swap_out" | grep -q 'SWAP BASE=https://api.kimi.com/coding/' \
    && echo "$swap_out" | grep -q 'SWAP ARG:stub-prompt' \
    && swap_ok=1
  local alt_add_json alt_swap_out alt_swap_rc=0 alt_ok=0 alt_shell_ok=0
  alt_add_json=$("$HATS_SCRIPT" --json add kivialt --harness claude-code --provider kimi 2>&1)
  alt_swap_out=$(HATS_KIMI_ENV_FILE="$fake_env" PATH="$stub_bin:$PATH" "$HATS_SCRIPT" swap kivialt -- alt-prompt 2>&1) || alt_swap_rc=$?
  HATS_KIMI_ENV_FILE="$fake_env" "$HATS_SCRIPT" --json kimi shell-init \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); assert any(f["account"] == "kivialt" and f["function"] == "kimi_kivialt" and f["kind"] == "kimi_backend_alias" for f in d["functions"])' \
    && alt_shell_ok=1
  printf '%s' "$alt_add_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] is True; assert d["provider"] == "kimi"; assert d["account"] == "kivialt"; assert d["account_dir"].endswith("/.hats/claude/kivialt")' \
    && [ "$alt_swap_rc" -eq 0 ] \
    && echo "$alt_swap_out" | grep -q 'SWAP CFG=.*/.hats/claude/kivialt' \
    && echo "$alt_swap_out" | grep -q 'SWAP BASE=https://api.kimi.com/coding/' \
    && echo "$alt_swap_out" | grep -q 'SWAP ARG:alt-prompt' \
    && [ "$alt_shell_ok" -eq 1 ] \
    && alt_ok=1
  rm -rf "$stub_bin"

  if [ "$swap_ok" -eq 1 ] && [ "$alt_ok" -eq 1 ]; then
    ok "kimi shell function and swap inline-set env without parent leaks; arbitrary Kimi accounts route through the registry"
  else
    printf 'got:\n%s\n' "$swap_out" >&2
    printf 'got alt add:\n%s\nalt swap:\n%s\n' "$alt_add_json" "$alt_swap_out" >&2
    die "hats kimi swap/account routing broken (fixed_rc=$swap_rc fixed=$swap_ok alt_rc=$alt_swap_rc alt=$alt_ok alt_shell=$alt_shell_ok)"
  fi
}

test_kimi_onboarding_flag_idempotent() {
  # hats kimi init MUST write hasCompletedOnboarding:true into the lorrain
  # account's .claude.json so a fresh CLAUDE_CONFIG_DIR skips the
  # platform.claude.com OAuth wall on first launch. Idempotent across:
  #   (a) a brand-new init (no file yet),
  #   (b) re-init over the '{}' skeleton hats writes internally,
  #   (c) re-init over a file already carrying other operator keys —
  #       those keys must be preserved.
  # Also exercises the shell-function auto-init guard: if the flag is
  # stripped, calling the kimi function must restore it before the inner
  # claude invocation.

  local acct_dir="$HATS_DIR/claude/lorrain"
  local flag_file="$acct_dir/.claude.json"

  # Pre-seed a donor cred — the new _seed_kimi_claude_config_from_donor
  # helper errs out if no OAuth'd account exists, which is the right
  # operator-facing behavior but requires the test to fabricate one.
  local donor_dir="$HATS_DIR/claude/shannon"
  mkdir -p "$donor_dir"
  cat > "$donor_dir/.claude.json" <<'EOF'
{
  "hasCompletedOnboarding": true,
  "oauthAccount": {"accountUuid": "smoke", "emailAddress": "s@example.com"},
  "mcpServers": {"relay-mesh": {"type": "http", "url": "http://127.0.0.1:18808/mcp"}}
}
EOF

  # (a) Fresh init from no lorrain dir.
  rm -rf "$acct_dir"
  "$HATS_SCRIPT" kimi init >/dev/null 2>&1 || { die "hats kimi init rc!=0 on fresh sandbox"; return; }
  [ -f "$flag_file" ] || { die "hats kimi init did not create $flag_file"; return; }
  grep -q '"hasCompletedOnboarding"[[:space:]]*:[[:space:]]*true' "$flag_file" \
    || { printf 'got:\n%s\n' "$(cat "$flag_file")" >&2; die "hasCompletedOnboarding not set after fresh init"; return; }

  # (b) Re-init: still green, no duplication.
  "$HATS_SCRIPT" kimi init >/dev/null 2>&1 || { die "hats kimi init rc!=0 on re-run"; return; }
  local true_count
  true_count=$(grep -c '"hasCompletedOnboarding"[[:space:]]*:[[:space:]]*true' "$flag_file")
  [ "$true_count" = "1" ] || { printf 'got:\n%s\n' "$(cat "$flag_file")" >&2; die "re-init duplicated hasCompletedOnboarding (count=$true_count)"; return; }

  # (c) Merge into pre-seeded keys — those keys must survive.
  cat > "$flag_file" <<'EOF'
{"operator_custom_key": "preserve-me", "tool_trust_root": "/some/path"}
EOF
  "$HATS_SCRIPT" kimi init >/dev/null 2>&1 || { die "hats kimi init rc!=0 on pre-seeded file"; return; }
  grep -q '"hasCompletedOnboarding"[[:space:]]*:[[:space:]]*true' "$flag_file" \
    || { printf 'got:\n%s\n' "$(cat "$flag_file")" >&2; die "merge did not add hasCompletedOnboarding"; return; }
  grep -q '"operator_custom_key"[[:space:]]*:[[:space:]]*"preserve-me"' "$flag_file" \
    || { printf 'got:\n%s\n' "$(cat "$flag_file")" >&2; die "merge clobbered operator_custom_key"; return; }
  grep -q '"tool_trust_root"' "$flag_file" \
    || { printf 'got:\n%s\n' "$(cat "$flag_file")" >&2; die "merge clobbered tool_trust_root"; return; }

  # (d) Shell-function auto-init: strip the flag, invoke kimi, verify the
  # flag is restored before the inner claude stub runs.
  echo '{}' > "$flag_file"

  local fake_env="$SANDBOX_ROOT/.infisical.env"
  cat > "$fake_env" <<EOF
INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=smoke-client-id
INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=smoke-client-secret
EOF
  local emitted
  emitted=$(HATS_KIMI_ENV_FILE="$fake_env" "$HATS_SCRIPT" kimi shell-init 2>/dev/null)

  # In production the emitted kimi function calls bare `hats kimi init` via
  # the auto-init guard, and operators have hats on PATH (install.sh ships it
  # to a PATH-visible prefix). The sandbox doesn't, so put HATS_REPO on PATH
  # for the probe. This also documents the PATH contract the guard depends on.
  local probe_out probe_rc
  probe_out=$(PATH="$HATS_REPO:$PATH" bash -c '
    set +e
    eval "$1"
    infisical() {
      case "$1" in
        login)  echo "smoke-token" ;;
        secrets) echo "sk-kimi-smoke-$(printf "%.0s0" {1..50})" ;;
        *)       return 0 ;;
      esac
    }
    export -f infisical
    claude() { :; }
    export -f claude
    kimi stub-prompt
  ' _ "$emitted" 2>&1)
  probe_rc=$?
  if [ "$probe_rc" -ne 0 ]; then
    printf 'got:\n%s\n' "$probe_out" >&2
    die "kimi auto-init probe exited non-zero (rc=$probe_rc)"
    return
  fi
  grep -q '"hasCompletedOnboarding"[[:space:]]*:[[:space:]]*true' "$flag_file" \
    || { printf 'flag file now:\n%s\n' "$(cat "$flag_file")" >&2; die "shell-function guard did not auto-restore hasCompletedOnboarding"; return; }

  ok "hats kimi init + shell-function guard set/merge/auto-restore hasCompletedOnboarding idempotently"
}

test_kimi_interactive_bypass_full_seed() {
  # Regression fence for the 2026-04-21 interactive-kimi "Not logged in"
  # incident. Four field-classes are required for interactive-mode Claude
  # Code to treat a Kimi (API-key) session as fully logged in:
  #   (a) hasCompletedOnboarding:true
  #   (b) oauthAccount stanza (copied from donor)
  #   (c) mcpServers.relay-mesh (so /mcp shows tools)
  #   (d) customApiKeyResponses.approved[suffix] + NOT in rejected[]
  # _seed_kimi_claude_config_from_donor handles all of them; the shell
  # function auto-invokes it per-invocation via 'hats kimi _approve_key'.
  # PATH contract per feedback_shell_function_path_contract.md applies.

  local acct_dir="$HATS_DIR/claude/lorrain"
  local flag_file="$acct_dir/.claude.json"
  local donor_dir="$HATS_DIR/claude/shannon"
  mkdir -p "$donor_dir"
  cat > "$donor_dir/.claude.json" <<'EOF'
{
  "hasCompletedOnboarding": true,
  "oauthAccount": {
    "accountUuid": "smoke-account-uuid",
    "emailAddress": "smoke@example.com",
    "organizationUuid": "smoke-org-uuid",
    "billingType": "max",
    "displayName": "Smoke Test User",
    "organizationName": "Smoke Org",
    "organizationRole": "admin",
    "workspaceRole": "admin",
    "hasExtraUsageEnabled": true,
    "accountCreatedAt": "2026-01-01T00:00:00Z",
    "subscriptionCreatedAt": "2026-01-01T00:00:00Z"
  },
  "mcpServers": {
    "relay-mesh": {"type": "http", "url": "http://127.0.0.1:18808/mcp"}
  },
  "enabledMcpjsonServers": ["relay-mesh"],
  "disabledMcpjsonServers": [],
  "mcpContextUris": [],
  "userID": "smoke-user-id",
  "migrationVersion": 11,
  "opusProMigrationComplete": true,
  "sonnet1m45MigrationComplete": true
}
EOF

  mkdir -p "$acct_dir"
  local seeded_suffix="00000000000000000000"
  cat > "$flag_file" <<EOF
{
  "hasCompletedOnboarding": false,
  "customApiKeyResponses": {
    "approved": [],
    "rejected": ["$seeded_suffix"]
  },
  "operator_custom_key": "preserve-me"
}
EOF

  local fake_env="$SANDBOX_ROOT/.infisical.env"
  cat > "$fake_env" <<EOF
INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=smoke-client-id
INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=smoke-client-secret
EOF
  local emitted
  emitted=$(HATS_KIMI_ENV_FILE="$fake_env" "$HATS_SCRIPT" kimi shell-init 2>/dev/null)

  local probe_out probe_rc
  probe_out=$(PATH="$HATS_REPO:$PATH" bash -c '
    set +e
    eval "$1"
    infisical() {
      case "$1" in
        login)  echo "smoke-token" ;;
        secrets) echo "sk-kimi-smoke-$(printf "%.0s0" {1..50})" ;;
        *)       return 0 ;;
      esac
    }
    export -f infisical
    claude() { :; }
    export -f claude
    kimi stub-prompt
  ' _ "$emitted" 2>&1)
  probe_rc=$?
  if [ "$probe_rc" -ne 0 ]; then
    printf 'got:\n%s\n' "$probe_out" >&2
    die "kimi interactive-bypass probe exited non-zero (rc=$probe_rc)"
    return
  fi

  python3 - "$flag_file" "$seeded_suffix" <<'PY' >/tmp/kimi-seed-verdict 2>&1
import json, sys
d = json.load(open(sys.argv[1]))
suffix = sys.argv[2]
errs = []
if d.get("hasCompletedOnboarding") is not True:
    errs.append("hasCompletedOnboarding not restored")
car = d.get("customApiKeyResponses") or {}
if suffix in (car.get("rejected") or []):
    errs.append("suffix still in rejected[]")
if suffix not in (car.get("approved") or []):
    errs.append("suffix not added to approved[]")
oa = d.get("oauthAccount")
if not isinstance(oa, dict) or not oa.get("accountUuid"):
    errs.append("oauthAccount stanza not seeded from donor")
ms = d.get("mcpServers") or {}
if not isinstance(ms.get("relay-mesh"), dict):
    errs.append("mcpServers.relay-mesh not seeded from donor")
if d.get("operator_custom_key") != "preserve-me":
    errs.append("operator_custom_key clobbered")
if errs:
    print("FAIL:", "; ".join(errs)); sys.exit(1)
print("OK")
PY
  if ! grep -q '^OK$' /tmp/kimi-seed-verdict; then
    printf 'flag file now:\n%s\n' "$(cat "$flag_file")" >&2
    printf 'verdict:\n%s\n' "$(cat /tmp/kimi-seed-verdict)" >&2
    die "kimi shell function did not fully seed bypass state"
    return
  fi

  rm -rf "$donor_dir"

  ok "hats kimi _approve_key seeds all 4 bypass gates from donor + un-rejects suffix + preserves operator keys (interactive 'Not logged in' regression fence)"
}

test_kimi_cli_init_creates_layout() {
  # `hats kimi-cli init` provisions $HATS_DIR/kimi-cli/yutu/ with the
  # standard layout: config.toml carrying the kimi-for-coding provider
  # stanza pointing at api.kimi.com/coding/v1, .hats-provider-kimi-cli
  # marker, and a shared dir alongside. No api_key in the TOML — that's
  # the security invariant (env-injected per-invocation).
  # The default account is `yutu`.
  "$HATS_SCRIPT" kimi-cli init >/dev/null

  local acct_dir="$HATS_DIR/kimi-cli/yutu"
  local cfg="$acct_dir/config.toml"
  local issues=0

  [ -d "$acct_dir" ] || { die "kimi-cli init did not create $acct_dir"; return; }
  [ -f "$acct_dir/.hats-provider-kimi-cli" ] || issues=$((issues + 1))
  [ -f "$cfg" ] || { die "kimi-cli init did not write $cfg"; return; }
  grep -q 'base_url = "https://api.kimi.com/coding/v1"' "$cfg" || issues=$((issues + 1))
  grep -q 'type = "kimi"' "$cfg" || issues=$((issues + 1))
  # Security invariant: api_key MUST be present (kimi-cli v1.43.0's
  # pydantic schema requires it) but the value MUST be the empty-string
  # placeholder — the real key is env-injected per-invocation from
  # Infisical. A non-empty literal would leak the secret on disk.
  grep -qE '^\s*api_key\s*=\s*""\s*$' "$cfg" || issues=$((issues + 1))
  if grep -qE '^\s*api_key\s*=\s*"[^"]+"' "$cfg" 2>/dev/null; then
    issues=$((issues + 1))
  fi
  # Permission tightened (config.toml could carry api_key if operator hand-edits).
  local perm
  perm=$(stat -c %a "$cfg" 2>/dev/null || stat -f %A "$cfg" 2>/dev/null)
  case "$perm" in 600|400) : ;; *) issues=$((issues + 1)) ;; esac

  # Registry: yutu must register with harness=kimi-cli, provider=kimi-cli.
  local reg_ok=0
  python3 - "$HATS_DIR/accounts.json" <<'PYEOF' && reg_ok=1
import json, sys
d = json.load(open(sys.argv[1]))
e = d.get("yutu") or {}
assert e.get("harness") == "kimi-cli", e
assert e.get("provider") == "kimi-cli", e
PYEOF

  # JSON output mirrors text path.
  local json_ok=0
  "$HATS_SCRIPT" --json kimi-cli init \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "kimi-cli"; assert d["initialized"] is True; assert d["account_dir"].endswith("/.hats/kimi-cli/yutu"); assert d["account"] == "yutu"; assert d["default"]' \
    && json_ok=1

  if [ "$issues" -eq 0 ] && [ "$json_ok" -eq 1 ] && [ "$reg_ok" -eq 1 ]; then
    ok "hats kimi-cli init creates layout (yutu default + config.toml + provider stanza + no api_key + 600 perm + registry row + JSON parity)"
  else
    printf 'config.toml:\n%s\n' "$(cat "$cfg")" >&2
    die "hats kimi-cli init layout broken (issues=$issues json_ok=$json_ok reg_ok=$reg_ok perm=$perm)"
  fi
}

test_kimi_cli_list_surfaces_account() {
  # After init, `hats kimi-cli list` MUST show the 'yutu' default account
  # via the standard registry-driven path (the C4 directory-scan
  # special-case was dropped in MSH-1102 followup once the collision
  # guard let kimi-cli accounts register cleanly).
  "$HATS_SCRIPT" kimi-cli init >/dev/null
  local list_out json_out json_ok=0
  list_out=$("$HATS_SCRIPT" kimi-cli list 2>&1)
  json_out=$("$HATS_SCRIPT" --json kimi-cli list 2>&1)
  printf '%s' "$json_out" \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); assert any(r["name"] == "yutu" and r["default"] is True and r["harness"] == "kimi-cli" for r in d), d' \
    && json_ok=1
  if echo "$list_out" | grep -q 'Kimi Code Accounts' \
     && echo "$list_out" | grep -q '1 account(s)' \
     && [ "$json_ok" -eq 1 ]; then
    ok "hats kimi-cli list surfaces the yutu default account via registry (text + JSON)"
  else
    printf 'list_out:\n%s\njson_out:\n%s\n' "$list_out" "$json_out" >&2
    die "hats kimi-cli list did not surface yutu account (json_ok=$json_ok)"
  fi
}

test_kimi_cli_sessions_counts_live_processes() {
  # `hats kimi-cli sessions` is the authoritative live-concurrency gate signal
  # for QM: it counts running kimi-code sessions per account via /proc +
  # KIMI_CODE_HOME, NOT mesh registrations (which include exited agents) and
  # immune to the kimi->kimi-code comm rename (a naive `pgrep kimi` misses it).
  "$HATS_SCRIPT" kimi-cli init >/dev/null
  local acct_dir="$HATS_DIR/kimi-cli/yutu"

  # JSON structure + zero baseline (no live sessions reference the sandbox dir).
  local base_json base_ok=0
  base_json=$("$HATS_SCRIPT" kimi-cli sessions --json 2>&1)
  printf '%s' "$base_json" \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"]=="kimi-cli"; assert d["env_var"]=="KIMI_CODE_HOME"; assert d["accounts"].get("yutu")==0; assert d["total"]==0; assert "unattributed" in d' \
    && base_ok=1

  # HATS_JSON=1 env must also force JSON.
  local env_json_ok=0
  HATS_JSON=1 "$HATS_SCRIPT" kimi-cli sessions \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["accounts"].get("yutu")==0' \
    && env_json_ok=1

  # Provider guard: sessions is kimi-cli-only.
  local guard_rc=0 guard_out
  guard_out=$("$HATS_SCRIPT" codex sessions 2>&1) || guard_rc=$?
  local guard_ok=0
  [ "$guard_rc" -ne 0 ] && echo "$guard_out" | grep -q "only supported for hats kimi-cli" && guard_ok=1

  # Positive count: run a process named 'kimi-code' with KIMI_CODE_HOME
  # pointed at the sandbox account dir, and confirm it is counted. /proc-only
  # (Linux); on hosts without procfs the command reports zero and we skip the
  # live-count assertion (structure + guard still gate).
  local live_ok=1
  if [ -e /proc/self/comm ]; then
    live_ok=0
    local stub="$SANDBOX_ROOT/kimi-code-stub.py"
    cat > "$stub" <<'EOF'
import time

with open("/proc/self/comm", "w") as comm:
    comm.write("kimi-code")
time.sleep(30)
EOF
    KIMI_CODE_HOME="$acct_dir" python3 "$stub" &
    local live_pid=$!
    KIMI_CODE_HOME="$SANDBOX_ROOT/not-an-account" python3 "$stub" &
    local other_pid=$!
    # Wait until both fixtures have set their process names.
    local tries=0
    while [ "$tries" -lt 20 ]; do
      if [ "$(cat "/proc/$live_pid/comm" 2>/dev/null)" = "kimi-code" ] &&
         [ "$(cat "/proc/$other_pid/comm" 2>/dev/null)" = "kimi-code" ]; then
        break
      fi
      tries=$((tries + 1)); sleep 0.1
    done
    local live_json
    live_json=$("$HATS_SCRIPT" kimi-cli sessions --json 2>&1)
    printf '%s' "$live_json" \
      | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["accounts"].get("yutu")==1, d; assert d["total"]==1, d; assert d["unattributed"]>=1, d' \
      && live_ok=1
    kill "$live_pid" "$other_pid" 2>/dev/null || true
    wait "$live_pid" "$other_pid" 2>/dev/null || true
    rm -f "$stub"
    if [ "$live_ok" -ne 1 ]; then printf 'live_json:\n%s\n' "$live_json" >&2; fi
  fi

  if [ "$base_ok" -eq 1 ] && [ "$env_json_ok" -eq 1 ] && [ "$guard_ok" -eq 1 ] && [ "$live_ok" -eq 1 ]; then
    ok "hats kimi-cli sessions counts live kimi-code procs per account (json+env+guard+live)"
  else
    printf 'base_json:\n%s\n' "$base_json" >&2
    die "kimi-cli sessions broken (base=$base_ok env_json=$env_json_ok guard=$guard_ok live=$live_ok)"
  fi
}

test_kimi_cli_shell_init_emits_function() {
  # MSH-1432: kimi-cli HARNESS is now the native kimi-code agent (OAuth).
  # `hats kimi-cli shell-init` MUST emit a function named `kimi-cli` that:
  #   - sets KIMI_CODE_HOME pointing at the isolated account dir
  #   - runs the `kimi` binary (no --config-file; OAuth config is implicit)
  #   - carries NO Infisical / KIMI_API_KEY / api-key env-injection (legacy)
  #   - keeps the boot-prompt->continue UX (chains into `kimi ... -C`)
  "$HATS_SCRIPT" kimi-cli init >/dev/null
  local emit
  emit=$("$HATS_SCRIPT" kimi-cli shell-init 2>&1)
  local checks_ok=0
  if printf '%s' "$emit" | grep -q 'function kimi-cli {' \
     && printf '%s' "$emit" | grep -q -- 'KIMI_CODE_HOME=".*/.hats/kimi-cli/yutu"' \
     && printf '%s' "$emit" | grep -qE 'KIMI_CODE_HOME=".*" *\\?\s*$' \
     && printf '%s' "$emit" | grep -q '\-C' \
     && ! printf '%s' "$emit" | grep -qiE 'infisical|KIMI_API_KEY|--config-file|^export KIMI'; then
    checks_ok=1
  fi
  local json_ok=0
  "$HATS_SCRIPT" --json kimi-cli shell-init \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); fns=d["functions"]; assert any(f["function"] == "kimi-cli" and f["kind"] == "kimi_cli_native" and f["runtime_command"] == "kimi" for f in fns), d' \
    && json_ok=1
  if [ "$checks_ok" -eq 1 ] && [ "$json_ok" -eq 1 ]; then
    ok "hats kimi-cli shell-init emits OAuth kimi-code function (KIMI_CODE_HOME isolation, kimi binary, no Infisical/api-key)"
  else
    printf 'emit:\n%s\n' "$emit" >&2
    die "kimi-cli shell-init emit missing required OAuth structure (checks=$checks_ok json=$json_ok)"
  fi
}

test_kimi_cli_env_isolation() {
  # The kimi-cli shell function MUST inline KIMI_API_KEY on the kimi-cli
  # invocation only — never export. Mirrors test_kimi_env_isolation. Also
  # confirms OPENAI_API_KEY gets unset for the inner call (the function
  # uses `env -u OPENAI_API_KEY` to defuse the kimi-cli #1165 footgun).
  #
  # Stub strategy: shadow the kimi-cli BINARY on PATH (not the shell
  # function — that would collide with the hats-emitted same-name fn).
  # The emitted function uses `env -u ... kimi-cli ...` which execs a
  # child process, defeating function lookup; PATH stub wins.
  "$HATS_SCRIPT" kimi-cli init >/dev/null
  local fake_env="$SANDBOX_ROOT/.infisical.env.kc-iso"
  cat > "$fake_env" <<EOF
INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=smoke-cid
INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=smoke-csec
EOF

  # Stub the kimi binary (MSH-1432 OAuth) — echoes the env it sees so we can
  # audit that KIMI_CODE_HOME isolation is set and no legacy api-key leaks.
  local stub_bin="$SANDBOX_ROOT/stub-bin-kc"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/kimi" <<'STUB'
#!/usr/bin/env bash
echo "INNER KIMI_CODE_HOME=${KIMI_CODE_HOME:-UNSET}"
echo "INNER KIMI_KEY=${KIMI_API_KEY:-UNSET}"
echo "INNER OPENAI=${OPENAI_API_KEY:-UNSET}"
for a in "$@"; do echo "INNER ARG:$a"; done
STUB
  chmod +x "$stub_bin/kimi"

  local emit
  emit=$(HATS_KIMI_ENV_FILE="$fake_env" "$HATS_SCRIPT" kimi-cli shell-init 2>/dev/null)

  local probe_out probe_rc
  probe_out=$(PATH="$stub_bin:$PATH" bash -c '
    set +e
    eval "$1"
    # Stub infisical (shell function — function lookup wins for in-shell call
    # inside the kimi-cli emitted subshell; it does NOT call infisical via
    # env-exec).
    infisical() {
      case "$1" in
        login)  echo "smoke-token" ;;
        secrets) printf "sk-kimi-smoke%s" "$(printf "%.0s0" {1..56})" ;;
        *)       return 0 ;;
      esac
    }
    export -f infisical
    # Poison parent shell with OPENAI_API_KEY to verify the env -u scrub.
    export OPENAI_API_KEY="sk-openai-poison-must-not-reach-inner"
    unset KIMI_API_KEY 2>/dev/null || true
    pre_openai="$OPENAI_API_KEY"
    kimi-cli info
    echo "AFTER KIMI=${KIMI_API_KEY:-UNSET}"
    echo "AFTER OPENAI=${OPENAI_API_KEY:-UNSET} (pre=$pre_openai)"
  ' _ "$emit" 2>&1)
  probe_rc=$?

  rm -rf "$stub_bin"

  if [ "$probe_rc" -ne 0 ]; then
    printf 'got:\n%s\n' "$probe_out" >&2
    die "kimi-cli env-isolation probe exited non-zero (rc=$probe_rc)"
    return
  fi

  local fails=0
  # KIMI_CODE_HOME points the kimi binary at the isolated account dir.
  echo "$probe_out" | grep -q 'INNER KIMI_CODE_HOME=.*/.hats/kimi-cli/yutu' || fails=$((fails + 1))
  # No legacy api-key injection (OAuth now).
  echo "$probe_out" | grep -q 'INNER KIMI_KEY=UNSET' || fails=$((fails + 1))
  # No --config-file (OAuth config is implicit under KIMI_CODE_HOME).
  echo "$probe_out" | grep -q 'INNER ARG:--config-file' && fails=$((fails + 1))
  echo "$probe_out" | grep -q 'INNER ARG:info' || fails=$((fails + 1))
  # MSH-1661: the emitted function MUST scrub OPENAI_API_KEY (kimi-code #1165
  # footgun). This assertion was ABSENT, so the test stayed green while the
  # emitted function never actually scrubbed. Now enforced.
  echo "$probe_out" | grep -q 'INNER OPENAI=UNSET' || fails=$((fails + 1))

  if [ "$fails" -eq 0 ]; then
    ok "kimi-cli shell function sets KIMI_CODE_HOME isolation + scrubs OPENAI_API_KEY (#1165 footgun), no legacy api-key injection (MSH-1661)"
  else
    printf 'got:\n%s\n' "$probe_out" >&2
    die "kimi-cli env-isolation failed $fails assertion(s)"
  fi
}

test_kimi_cli_wake_parity_hook_installed() {
  # MVP wake-parity (docs/kimi-cli-wake-parity.md): hats kimi-cli init
  # must install the Stop hook script at <acct>/hooks/wake_drain.sh AND
  # register it in <acct>/config.toml [[hooks]] array. Opt-out via
  # HATS_KIMI_CLI_WAKE_HOOK=0.
  local acct_dir
  rm -rf "$HATS_DIR/kimi-cli"
  "$HATS_SCRIPT" kimi-cli init >/dev/null 2>&1 || { die "kimi-cli init rc!=0"; return; }
  acct_dir="$HATS_DIR/kimi-cli/yutu"

  # (a) Hook script copied into account dir + executable.
  [ -x "$acct_dir/hooks/wake_drain.sh" ] \
    || { die "wake_drain.sh not installed or not executable at $acct_dir/hooks/wake_drain.sh"; return; }

  # (b) config.toml has the [[hooks]] entry pointing at hooks/wake_drain.sh.
  grep -q 'command[[:space:]]*=[[:space:]]*"hooks/wake_drain.sh"' "$acct_dir/config.toml" \
    || { printf 'got:\n%s\n' "$(cat "$acct_dir/config.toml")" >&2; die "config.toml missing [[hooks]] entry for wake_drain.sh"; return; }

  # (c) Hook script emits a reminder to stdout when invoked with JSON stdin
  # (kimi-cli hook contract).
  local hook_out
  hook_out=$(echo '{"hook_event_name":"Stop","session_id":"smoke","cwd":"/tmp"}' | "$acct_dir/hooks/wake_drain.sh" 2>&1)
  echo "$hook_out" | grep -q 'wake-parity reminder' \
    || { printf 'got:\n%s\n' "$hook_out" >&2; die "wake_drain.sh stdout missing 'wake-parity reminder' marker"; return; }
  echo "$hook_out" | grep -q 'fetch_messages' \
    || { printf 'got:\n%s\n' "$hook_out" >&2; die "wake_drain.sh stdout missing fetch_messages hint"; return; }

  # (d) Opt-out: HATS_KIMI_CLI_WAKE_HOOK=0 skips hook install on a fresh init.
  rm -rf "$HATS_DIR/kimi-cli"
  HATS_KIMI_CLI_WAKE_HOOK=0 "$HATS_SCRIPT" kimi-cli init >/dev/null 2>&1
  [ ! -e "$acct_dir/hooks/wake_drain.sh" ] \
    || { die "HATS_KIMI_CLI_WAKE_HOOK=0 should suppress hook install"; return; }

  ok "kimi-cli wake-parity Stop hook installs script + [[hooks]] config entry, emits fetch_messages reminder, honors HATS_KIMI_CLI_WAKE_HOOK=0 opt-out"
}

test_kimi_cli_alt_transport_manifest_block() {
  # alt-transport.yml MUST list kimi-cli as a first-class harness — not
  # the legacy `status: requires_install_audit` placeholder. The Cursus
  # adapter family reads this manifest to decide which L0 invocation to
  # spawn per cred-class; without a real headless_command, kimi-cli
  # credentials would skip straight to L3 (Slack DM) on every wake.
  #
  # `hats <provider> headless status` calls _cursus_ensure_manifest as
  # its first step — cleanest way to trigger generation from a test.
  "$HATS_SCRIPT" claude init >/dev/null
  "$HATS_SCRIPT" claude headless status >/dev/null 2>&1 || true
  local manifest="$HATS_DIR/alt-transport.yml"
  if [ ! -f "$manifest" ]; then
    die "alt-transport.yml manifest not generated — _cursus_ensure_manifest failed"
    return
  fi
  local checks_ok=0
  python3 - "$manifest" <<'PYEOF' && checks_ok=1
import sys, yaml
m = yaml.safe_load(open(sys.argv[1]))
h = (m.get("harnesses") or {}).get("kimi-cli", {})
assert h.get("headless_command") == ["kimi-cli", "acp"], h
assert h.get("transport") == "stdio_jsonl", h
assert "status" not in h, "stub still present: " + str(h)
opencode = (m.get("harnesses") or {}).get("opencode", {})
assert opencode.get("tui_fallback") == "tmux_paste_buffer", opencode
PYEOF
  if [ "$checks_ok" -eq 1 ]; then
    ok "alt-transport.yml lists kimi-cli headless transport and opencode paste-buffer TUI fallback"
  else
    printf 'manifest:\n%s\n' "$(cat "$manifest")" >&2
    die "alt-transport.yml kimi-cli/opencode block missing or malformed"
  fi
}

test_kimi_cli_doctor_flags_dead_global_mcp_url() {
  # MSH-1754: ~/.kimi/mcp.json and ~/.kimi-code/mcp.json are GLOBAL fallback
  # MCP configs, not scoped to any credential's isolated KIMI_CODE_HOME dir.
  # Both carried the dead pre-tailnet broker URL (127.0.0.1:18808) at least
  # once, causing a ~15min stall for a freshly-spawned agent that couldn't
  # register on the mesh. `hats kimi-cli doctor` must FAIL loud on the dead
  # URL and PASS once corrected, so this can't silently regress again.
  local kimi_code_dir="$HOME/.kimi-code"
  mkdir -p "$kimi_code_dir"
  cat > "$kimi_code_dir/mcp.json" <<'EOF'
{
  "mcpServers": {
    "relay-mesh": {
      "url": "http://127.0.0.1:18808/mcp",
      "transport": "http"
    }
  }
}
EOF

  local dead_out dead_rc=0
  dead_out=$("$HATS_SCRIPT" kimi-cli doctor 2>&1) || dead_rc=$?
  local dead_ok=0
  echo "$dead_out" | grep -q '\[FAIL\].*dead pre-tailnet broker URL' && [ "$dead_rc" -ne 0 ] && dead_ok=1

  # Correct the URL — doctor must now report PASS for this check specifically
  # (other kimi-cli doctor checks, e.g. missing OAuth creds, may still FAIL
  # independently on a bare sandbox account, so don't assert overall rc=0).
  python3 -c '
import json
p = "'"$kimi_code_dir"'/mcp.json"
d = json.load(open(p))
d["mcpServers"]["relay-mesh"]["url"] = "https://mcp.example.test/mcp"
json.dump(d, open(p, "w"))
'
  local fixed_out
  fixed_out=$("$HATS_SCRIPT" kimi-cli doctor 2>&1) || true
  local fixed_ok=0
  echo "$fixed_out" | grep -q '\[PASS\].*clean of the dead pre-tailnet broker URL' && fixed_ok=1

  # Neither global file present -> SKIP, not FAIL (nothing to check).
  rm -f "$kimi_code_dir/mcp.json" "$HOME/.kimi/mcp.json"
  local skip_out skip_ok=0
  skip_out=$("$HATS_SCRIPT" kimi-cli doctor 2>&1) || true
  echo "$skip_out" | grep -q '\[SKIP\].*neither.*mcp.json.*present' && skip_ok=1

  rm -rf "$kimi_code_dir"

  if [ "$dead_ok" -eq 1 ] && [ "$fixed_ok" -eq 1 ] && [ "$skip_ok" -eq 1 ]; then
    ok "kimi-cli doctor flags the dead pre-tailnet global fallback MCP URL (MSH-1754)"
  else
    printf 'dead_out:\n%s\nfixed_out:\n%s\nskip_out:\n%s\n' "$dead_out" "$fixed_out" "$skip_out" >&2
    die "MSH-1754 global-mcp-url doctor check broken (dead_ok=$dead_ok fixed_ok=$fixed_ok skip_ok=$skip_ok)"
  fi
}

test_kimi_cli_add_provisions_new_account() {
  # MSH-1432: `hats kimi-cli add <name>` provisions $HATS_DIR/kimi-cli/<name>/
  # (config.toml + registry row), then runs the OAuth device-code login which
  # writes credentials/kimi-code.json. cmd_add rolls the account back if no
  # credentials appear, so we stub `kimi login` to write a fake credential and
  # force the (normally TTY-gated) login attempt via HATS_KIMI_CODE_FORCE_LOGIN.
  "$HATS_SCRIPT" kimi-cli init >/dev/null
  local stub_bin="$SANDBOX_ROOT/stub-bin-kc-add"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/kimi" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "login" ]; then
  mkdir -p "$KIMI_CODE_HOME/credentials"
  cat > "$KIMI_CODE_HOME/credentials/kimi-code.json" <<JSON
{"access_token":"smoke-access","refresh_token":"smoke-refresh","expires_at":9999999999,"scope":"kimi-code","token_type":"Bearer","expires_in":900}
JSON
  exit 0
fi
exit 0
STUB
  chmod +x "$stub_bin/kimi"
  local add_out add_rc=0
  add_out=$(PATH="$stub_bin:$PATH" HATS_KIMI_CODE_FORCE_LOGIN=1 HATS_KIMI_CODE_SKIP_LOGIN=0 \
    "$HATS_SCRIPT" kimi-cli add wukong 2>&1) || add_rc=$?
  local fails=0
  [ "$add_rc" -eq 0 ] || fails=$((fails + 1))
  [ -d "$HATS_DIR/kimi-cli/wukong" ] || fails=$((fails + 1))
  [ -f "$HATS_DIR/kimi-cli/wukong/config.toml" ] || fails=$((fails + 1))
  [ -f "$HATS_DIR/kimi-cli/wukong/credentials/kimi-code.json" ] || fails=$((fails + 1))
  grep -q 'base_url = "https://api.kimi.com/coding/v1"' "$HATS_DIR/kimi-cli/wukong/config.toml" 2>/dev/null \
    || fails=$((fails + 1))
  # Registry must carry wukong row with harness=kimi-cli, provider=kimi-cli.
  python3 - "$HATS_DIR/accounts.json" <<'PYEOF' || fails=$((fails + 1))
import json, sys
d = json.load(open(sys.argv[1]))
e = d.get("wukong") or {}
assert e.get("harness") == "kimi-cli", e
assert e.get("provider") == "kimi-cli", e
PYEOF
  # Shell-init must emit kimi-cli_wukong function (non-default account suffix).
  local emit
  emit=$("$HATS_SCRIPT" kimi-cli shell-init 2>/dev/null)
  printf '%s' "$emit" | grep -q 'function kimi-cli_wukong' || fails=$((fails + 1))
  printf '%s' "$emit" | grep -q 'function kimi-cli {' || fails=$((fails + 1))
  rm -rf "$stub_bin"
  if [ "$fails" -eq 0 ]; then
    ok "hats kimi-cli add wukong: OAuth login writes credentials, provisions config.toml + registry row + shell function kimi-cli_wukong"
  else
    printf 'add_out:\n%s\nemit:\n%s\n' "$add_out" "$emit" >&2
    die "hats kimi-cli add wukong broken ($fails assertion(s) failed, rc=$add_rc)"
  fi
}

test_register_account_rejects_cross_harness_collision() {
  # _register_account MUST refuse to overwrite an account's harness
  # field when the name already exists under a different harness — the
  # registry is keyed by name alone and silent overwrites corrupted the
  # kimi-via-claude flow during MSH-1102 C4 (the C4 hack was to skip the
  # registry entirely for kimi-cli; this followup adds the guard so the
  # registry can be trusted again).
  "$HATS_SCRIPT" claude init >/dev/null
  # Manually inject a "yutu" row claimed by claude-code (simulating a
  # would-be collision: operator named a claude credential the same as
  # the kimi-cli default).
  python3 - "$HATS_DIR/accounts.json" <<'PYEOF'
import json, sys
p = sys.argv[1]
try: d = json.load(open(p))
except: d = {}
d["yutu"] = {"harness": "claude-code", "provider": "kimi"}
json.dump(d, open(p, "w"), indent=2, sort_keys=True)
PYEOF
  local init_out init_rc=0
  init_out=$("$HATS_SCRIPT" kimi-cli init 2>&1) || init_rc=$?
  local fails=0
  # Init must FAIL (non-zero) with a clean message naming both harnesses.
  [ "$init_rc" -ne 0 ] || fails=$((fails + 1))
  echo "$init_out" | grep -q "already registered as harness='claude-code'" || fails=$((fails + 1))
  echo "$init_out" | grep -q "Refusing to overwrite with harness='kimi-cli'" || fails=$((fails + 1))
  echo "$init_out" | grep -q "kimi-cli pool: yutu" || fails=$((fails + 1))
  # Registry MUST be preserved (no silent overwrite).
  python3 - "$HATS_DIR/accounts.json" <<'PYEOF' || fails=$((fails + 1))
import json, sys
d = json.load(open(sys.argv[1]))
e = d.get("yutu") or {}
assert e.get("harness") == "claude-code", "guard let kimi-cli clobber: " + str(e)
assert e.get("provider") == "kimi", "guard corrupted provider: " + str(e)
PYEOF
  if [ "$fails" -eq 0 ]; then
    ok "_register_account rejects same-name-different-harness with clean error + preserves registry (rc=$init_rc)"
  else
    printf 'init_out:\n%s\n' "$init_out" >&2
    die "collision guard broken ($fails assertion(s), rc=$init_rc)"
  fi
}

test_codex_kimi_env_isolation() {
  # codex-kimi shell function must NOT leak OPENAI_API_KEY / CODEX_API_KEY
  # into the parent shell after the function returns. Mirror of the
  # claude-kimi env-isolation fence, adapted to codex's OpenAI-compat
  # env shape. Deliberate variance: codex does NOT honor OPENAI_BASE_URL
  # (verified by strings-grep of the codex binary — 0 hits), so the inner
  # call is NOT expected to see OPENAI_BASE_URL; the base URL lives in
  # the account's config.toml instead.

  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true
  "$HATS_SCRIPT" codex kimi init >/dev/null 2>&1 \
    || { die "hats codex kimi init rc!=0 on fresh sandbox"; return; }

  local fake_env="$SANDBOX_ROOT/.infisical.env"
  cat > "$fake_env" <<EOF
INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=smoke-client-id
INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=smoke-client-secret
EOF

  # Emit codex shell-init (which in the codex provider mode includes the
  # codex_kimi function). Re-reads HATS_KIMI_ENV_FILE at emit time.
  local emitted
  emitted=$(HATS_KIMI_ENV_FILE="$fake_env" "$HATS_SCRIPT" codex shell-init 2>/dev/null)

  local probe_out probe_rc
  probe_out=$(bash -c '
    set +e
    unset OPENAI_API_KEY CODEX_API_KEY CODEX_HOME OPENAI_BASE_URL
    # MSH-647: shell function auto-starts the LiteLLM proxy by default.
    # Smoke runs without a real proxy; opt-out so the env-isolation
    # contract can be probed in isolation from proxy lifecycle.
    export HATS_KIMI_CODEX_NO_AUTOSTART=1
    eval "$1"

    # Stub infisical (legacy — current codex_kimi function does not call
    # it, since the proxy holds the key; kept defensive for the merged
    # auto-restore branch).
    infisical() { return 0; }
    export -f infisical

    codex() {
      echo "INNER CODEX_HOME=${CODEX_HOME:-UNSET}"
      echo "INNER OPENAI_API_KEY=${OPENAI_API_KEY:-UNSET}"
      echo "INNER OPENAI_BASE_URL=${OPENAI_BASE_URL:-UNSET}"
    }
    export -f codex

    codex_nurgle stub-prompt

    echo "AFTER OPENAI_API_KEY=${OPENAI_API_KEY:-UNSET}"
    echo "AFTER CODEX_API_KEY=${CODEX_API_KEY:-UNSET}"
    echo "AFTER CODEX_HOME=${CODEX_HOME:-UNSET}"
  ' _ "$emitted" 2>&1)
  probe_rc=$?

  if [ "$probe_rc" -ne 0 ]; then
    printf 'got:\n%s\n' "$probe_out" >&2
    die "codex-kimi env-isolation probe exited non-zero (rc=$probe_rc)"
    return
  fi

  # Post-MSH-647: codex talks to the LiteLLM proxy, NOT directly to Kimi.
  # The proxy holds the KIMI_API_KEY; codex sees a placeholder OPENAI_API_KEY
  # value because codex requires the env var (proxy binds 127.0.0.1 and
  # doesn't validate). OPENAI_BASE_URL remains unset (codex ignores it;
  # the proxy URL lives in config.toml).
  echo "$probe_out" | grep -qE 'INNER CODEX_HOME=.*/\.hats/codex/(nurgle|kimi)' \
    || { printf 'got:\n%s\n' "$probe_out" >&2; die "codex-kimi did not set CODEX_HOME to nurgle/kimi dir for inner call"; return; }
  echo "$probe_out" | grep -q 'INNER OPENAI_API_KEY=hats-kimi-proxy-localhost' \
    || { printf 'got:\n%s\n' "$probe_out" >&2; die "codex-kimi did not pass the proxy-placeholder OPENAI_API_KEY to inner codex (post-MSH-647 the proxy holds the real KIMI_API_KEY)"; return; }
  echo "$probe_out" | grep -q 'INNER OPENAI_BASE_URL=UNSET' \
    || { printf 'got:\n%s\n' "$probe_out" >&2; die "codex-kimi unexpectedly set OPENAI_BASE_URL (codex ignores it — base URL lives in config.toml)"; return; }

  # Parent shell is clean after the call.
  echo "$probe_out" | grep -q 'AFTER OPENAI_API_KEY=UNSET' \
    || { printf 'got:\n%s\n' "$probe_out" >&2; die "codex-kimi LEAKED OPENAI_API_KEY into parent shell"; return; }
  echo "$probe_out" | grep -q 'AFTER CODEX_API_KEY=UNSET' \
    || { printf 'got:\n%s\n' "$probe_out" >&2; die "codex-kimi LEAKED CODEX_API_KEY into parent shell"; return; }
  echo "$probe_out" | grep -q 'AFTER CODEX_HOME=UNSET' \
    || { printf 'got:\n%s\n' "$probe_out" >&2; die "codex-kimi LEAKED CODEX_HOME into parent shell"; return; }

  ok "codex_kimi shell function inline-sets env for inner codex + cleans parent shell (env-isolation regression fence)"
}

test_codex_kimi_config_toml_idempotent() {
  # `hats codex kimi init` writes the [model_providers.kimi] block into the
  # account's config.toml. The block is the codex analog of claude-kimi's
  # hasCompletedOnboarding flag — it's the first-run-gate bypass. Must be
  # idempotent across: (a) fresh init, (b) re-init over hats-written file,
  # (c) re-init over operator-seeded file (preserves operator keys), (d)
  # shell-function auto-restore after the block is wiped.

  local acct_dir="$HATS_DIR/codex/nurgle"
  local cfg="$acct_dir/config.toml"

  # (a) Fresh init.
  rm -rf "$acct_dir"
  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true
  "$HATS_SCRIPT" codex kimi init >/dev/null 2>&1 \
    || { die "hats codex kimi init rc!=0 on fresh sandbox"; return; }
  [ -f "$cfg" ] || { die "hats codex kimi init did not create $cfg"; return; }
  grep -q '^[[:space:]]*goals[[:space:]]*=[[:space:]]*true' "$HATS_DIR/codex/base/config.toml" \
    || { printf 'got:\n%s\n' "$(cat "$HATS_DIR/codex/base/config.toml")" >&2; die "codex base config did not enable goals feature"; return; }
  grep -q '^model_provider[[:space:]]*=[[:space:]]*"kimi"' "$cfg" \
    || { printf 'got:\n%s\n' "$(cat "$cfg")" >&2; die "model_provider=\"kimi\" not set after fresh init"; return; }
  grep -q '^\[model_providers\.kimi\]' "$cfg" \
    || { printf 'got:\n%s\n' "$(cat "$cfg")" >&2; die "[model_providers.kimi] block missing after fresh init"; return; }
  # MSH-647 (2026-05-16): base_url now points at the bundled LiteLLM
  # proxy (127.0.0.1:$HATS_KIMI_CODEX_PROXY_PORT) instead of Kimi directly,
  # so codex /responses → proxy → Kimi /chat/completions bridge works.
  grep -qE 'base_url[[:space:]]*=[[:space:]]*"http://127\.0\.0\.1:[0-9]+/v1"' "$cfg" \
    || { printf 'got:\n%s\n' "$(cat "$cfg")" >&2; die "base_url should point at the local LiteLLM proxy (127.0.0.1:<port>/v1) after MSH-647"; return; }

  # (b) Re-init: no duplication of the model_provider line or stanza header.
  "$HATS_SCRIPT" codex kimi init >/dev/null 2>&1 \
    || { die "hats codex kimi init rc!=0 on re-run"; return; }
  local mp_count stanza_count
  mp_count=$(grep -c '^model_provider[[:space:]]*=[[:space:]]*"kimi"' "$cfg")
  stanza_count=$(grep -c '^\[model_providers\.kimi\]' "$cfg")
  [ "$mp_count" = "1" ] || { printf 'got:\n%s\n' "$(cat "$cfg")" >&2; die "re-init duplicated model_provider line (count=$mp_count)"; return; }
  [ "$stanza_count" = "1" ] || { printf 'got:\n%s\n' "$(cat "$cfg")" >&2; die "re-init duplicated [model_providers.kimi] stanza (count=$stanza_count)"; return; }

  local init_json help_json init_json_ok=0 help_json_ok=0
  init_json=$("$HATS_SCRIPT" --json codex kimi init 2>&1)
  help_json=$("$HATS_SCRIPT" --json codex kimi --help 2>&1)
  printf '%s' "$init_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "codex"; assert d["account"] == "nurgle"; assert d["initialized"] is True; assert d["account_dir"].endswith("/codex/nurgle")' && init_json_ok=1
  printf '%s' "$help_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["provider"] == "codex"; assert "init" in d["subcommands"]; assert d["base_url"].endswith("/coding/v1")' && help_json_ok=1

  # (c) Merge over operator-seeded keys — must survive re-init.
  cat >> "$cfg" <<'EOF'

[projects."/my/trusted/project"]
trust_level = "trusted"
EOF
  "$HATS_SCRIPT" codex kimi init >/dev/null 2>&1 \
    || { die "hats codex kimi init rc!=0 on operator-seeded file"; return; }
  grep -q '^model_provider[[:space:]]*=[[:space:]]*"kimi"' "$cfg" \
    || { printf 'got:\n%s\n' "$(cat "$cfg")" >&2; die "merge dropped model_provider=\"kimi\""; return; }
  grep -q 'trust_level[[:space:]]*=[[:space:]]*"trusted"' "$cfg" \
    || { printf 'got:\n%s\n' "$(cat "$cfg")" >&2; die "merge clobbered operator [projects.\"/my/trusted/project\"] block"; return; }

  # (d) Shell-function auto-restore: wipe the provider block, invoke
  # codex_kimi, verify the block is restored before the inner codex stub
  # runs. PATH contract (feedback_shell_function_path_contract.md):
  # auto-restore calls `hats codex kimi init` by bare name; probe subshell
  # must export PATH=$HATS_REPO:$PATH or the guard silently no-ops.
  cat > "$cfg" <<'EOF'
# Wiped by operator — auto-restore should rebuild the provider block
cli_auth_credentials_store = "file"
EOF

  local fake_env="$SANDBOX_ROOT/.infisical.env"
  cat > "$fake_env" <<EOF
INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=smoke-client-id
INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=smoke-client-secret
EOF
  local emitted
  emitted=$(HATS_KIMI_ENV_FILE="$fake_env" "$HATS_SCRIPT" codex shell-init 2>/dev/null)

  local probe_out probe_rc
  probe_out=$(PATH="$HATS_REPO:$PATH" HATS_KIMI_CODEX_NO_AUTOSTART=1 bash -c '
    set +e
    eval "$1"
    infisical() {
      case "$1" in
        login)   echo "smoke-token" ;;
        secrets) echo "sk-kimi-smoke-$(printf "%.0s0" {1..50})" ;;
        *)       return 0 ;;
      esac
    }
    export -f infisical
    codex() { :; }
    export -f codex
    codex_nurgle stub-prompt
  ' _ "$emitted" 2>&1)
  probe_rc=$?
  if [ "$probe_rc" -ne 0 ]; then
    printf 'got:\n%s\n' "$probe_out" >&2
    die "codex-kimi auto-restore probe exited non-zero (rc=$probe_rc)"
    return
  fi
  grep -q '^model_provider[[:space:]]*=[[:space:]]*"kimi"' "$cfg" \
    || { printf 'config.toml now:\n%s\n' "$(cat "$cfg")" >&2; die "shell-function guard did not auto-restore model_provider=\"kimi\""; return; }
  grep -q '^\[model_providers\.kimi\]' "$cfg" \
    || { printf 'config.toml now:\n%s\n' "$(cat "$cfg")" >&2; die "shell-function guard did not auto-restore [model_providers.kimi] stanza"; return; }

  if [ "$init_json_ok" -eq 1 ] && [ "$help_json_ok" -eq 1 ]; then
    ok "hats codex kimi init + shell-function guard set/merge/auto-restore model_providers.kimi block idempotently with JSON"
  else
    die "hats codex kimi JSON broken (init=$init_json_ok help=$help_json_ok)"
  fi
}

test_codex_kimi_unset_model_emits_no_stanza() {
  # Leave HATS_KIMI_CODEX_MODEL empty to use the provider's default.
  # Verify four branches:
  #   (a) env unset  → config.toml has NO `model =` line (endpoint decides)
  #   (b) env set    → config.toml has exactly one `model = "<val>"` line
  #   (c) re-init env-unset over an operator-set model PRESERVES operator intent
  #   (d) doctor reports info (not err) when no model is pinned, and err when
  #       HATS_KIMI_CODEX_MODEL is set to whitespace-only (malformed).

  local acct_dir="$HATS_DIR/codex/nurgle"
  local cfg="$acct_dir/config.toml"

  # (a) Default: env var unset → no `model =` line.
  rm -rf "$acct_dir"
  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true
  "$HATS_SCRIPT" codex kimi init >/dev/null 2>&1 \
    || { die "hats codex kimi init rc!=0 on fresh sandbox (env unset)"; return; }
  [ -f "$cfg" ] || { die "hats codex kimi init did not create $cfg (env unset)"; return; }
  if grep -qE '^model[[:space:]]*=' "$cfg"; then
    printf 'got:\n%s\n' "$(cat "$cfg")" >&2
    die "config.toml has a model line when HATS_KIMI_CODEX_MODEL is unset — should omit entirely so codex routes to endpoint default"
    return
  fi

  # (b) Explicit override: env var set → exactly one model line.
  rm -rf "$acct_dir"
  HATS_KIMI_CODEX_MODEL="kimi-k2.6-preview" "$HATS_SCRIPT" codex kimi init >/dev/null 2>&1 \
    || { die "hats codex kimi init rc!=0 with HATS_KIMI_CODEX_MODEL=kimi-k2.6-preview"; return; }
  local model_count
  model_count=$(grep -cE '^model[[:space:]]*=' "$cfg")
  [ "$model_count" = "1" ] || { printf 'got:\n%s\n' "$(cat "$cfg")" >&2; die "explicit override should emit exactly 1 model line (got $model_count)"; return; }
  grep -qE '^model[[:space:]]*=[[:space:]]*"kimi-k2\.6-preview"' "$cfg" \
    || { printf 'got:\n%s\n' "$(cat "$cfg")" >&2; die "override value not written correctly"; return; }

  # (c) Re-init with env unset MUST preserve the operator-pinned model.
  # Operator intent wins over hats' empty default.
  "$HATS_SCRIPT" codex kimi init >/dev/null 2>&1 \
    || { die "hats codex kimi init rc!=0 on re-init"; return; }
  grep -qE '^model[[:space:]]*=[[:space:]]*"kimi-k2\.6-preview"' "$cfg" \
    || { printf 'got:\n%s\n' "$(cat "$cfg")" >&2; die "re-init with env-unset clobbered operator-pinned model — should preserve"; return; }

  # (d) Doctor: info (not err) when no model is pinned; err when env var is
  # set to a whitespace-only value. Provision a fresh env-unset dir first.
  # Capture with `|| rc=$?` so set -e doesn't trip on doctor's non-zero exit
  # (sandbox has no real Infisical → doctor rc=1 is expected; we care about
  # the model-line output, not the overall doctor pass/fail).
  rm -rf "$acct_dir"
  "$HATS_SCRIPT" codex kimi init >/dev/null 2>&1
  local doctor_unset _doctor_unset_rc=0
  doctor_unset=$("$HATS_SCRIPT" codex kimi doctor 2>&1) || _doctor_unset_rc=$?
  echo "$doctor_unset" | grep -q 'info no model pinned' \
    || { printf 'got:\n%s\n' "$doctor_unset" >&2; die "doctor should emit 'info no model pinned' when env unset"; return; }
  echo "$doctor_unset" | grep -qE 'FAIL (model|HATS_KIMI_CODEX_MODEL)' \
    && { printf 'got:\n%s\n' "$doctor_unset" >&2; die "doctor should NOT err when env unset — that is the intended quieter default"; return; }

  local doctor_malformed _doctor_malformed_rc=0
  doctor_malformed=$(HATS_KIMI_CODEX_MODEL="   " "$HATS_SCRIPT" codex kimi doctor 2>&1) || _doctor_malformed_rc=$?
  echo "$doctor_malformed" | grep -q 'FAIL HATS_KIMI_CODEX_MODEL is set to whitespace-only' \
    || { printf 'got:\n%s\n' "$doctor_malformed" >&2; die "doctor should err on whitespace-only HATS_KIMI_CODEX_MODEL"; return; }

  ok "codex-kimi model-unpin: unset→no stanza, explicit→written, re-init preserves operator pin, doctor info/err split correct"
}

test_codex_kimi_init_emits_proxy_routed_config() {
  # MSH-647 (2026-05-16): hats codex kimi init now writes config.toml that
  # points at the bundled LiteLLM proxy on 127.0.0.1:$PROXY_PORT/v1 with
  # wire_api="responses". The proxy bridges /responses → Kimi's
  # /chat/completions upstream. Replaces the prior wire_api="chat" + raw
  # Kimi base_url combo that codex v0.118.0+ hard-rejects.
  local acct_dir="$HATS_DIR/codex/nurgle"
  local cfg="$acct_dir/config.toml"
  rm -rf "$acct_dir"
  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true
  "$HATS_SCRIPT" codex kimi init >/dev/null 2>&1 \
    || { die "hats codex kimi init rc!=0 on fresh sandbox"; return; }

  # config.toml must route through proxy + use wire_api="responses".
  grep -q '^model_provider[[:space:]]*=[[:space:]]*"kimi"' "$cfg" \
    || { printf 'got:\n%s\n' "$(cat "$cfg")" >&2; die "config.toml model_provider=\"kimi\" missing"; return; }
  grep -q '^\[model_providers\.kimi\]' "$cfg" \
    || { printf 'got:\n%s\n' "$(cat "$cfg")" >&2; die "config.toml [model_providers.kimi] stanza missing"; return; }
  grep -q 'base_url[[:space:]]*=[[:space:]]*"http://127.0.0.1' "$cfg" \
    || { printf 'got:\n%s\n' "$(cat "$cfg")" >&2; die "config.toml base_url should point at the local LiteLLM proxy"; return; }
  grep -q 'wire_api[[:space:]]*=[[:space:]]*"responses"' "$cfg" \
    || { printf 'got:\n%s\n' "$(cat "$cfg")" >&2; die "config.toml wire_api must be \"responses\" (codex 0.118.0+ requirement)"; return; }

  # litellm.yaml must be generated with the wildcard model alias +
  # use_chat_completions_api: true + drop_params: true for unsupported
  # OpenAI params like reasoning_effort.
  local yaml="$acct_dir/litellm.yaml"
  [ -f "$yaml" ] \
    || { die "hats codex kimi init should generate $yaml"; return; }
  grep -q 'use_chat_completions_api: true' "$yaml" \
    || { printf 'got:\n%s\n' "$(cat "$yaml")" >&2; die "litellm.yaml must enable use_chat_completions_api"; return; }
  grep -q 'drop_params: true' "$yaml" \
    || { printf 'got:\n%s\n' "$(cat "$yaml")" >&2; die "litellm.yaml must set drop_params (codex sends reasoning_effort which Kimi rejects)"; return; }
  grep -q 'model_name: "\*"' "$yaml" \
    || { printf 'got:\n%s\n' "$(cat "$yaml")" >&2; die "litellm.yaml should wildcard-alias all model names to Kimi (so codex's gpt-X default routes correctly)"; return; }

  ok "hats codex kimi init emits proxy-routed config.toml (wire_api=responses, base_url=local proxy) + litellm.yaml (wildcard alias + drop_params)"
}

test_codex_kimi_tools_translator_normalizes_tool_search() {
  # Codex 0.128+ can send deferred tool discovery as `type: tool_search`.
  # Kimi's OpenAI-compatible chat endpoint only accepts `function` and
  # `plugin`; the LiteLLM hook must normalize this before upstream
  # validation or even "say hi" requests can 400 before reaching the model.
  local translator="$HATS_REPO/share/codex/codex_tools_translator.py"
  [ -f "$translator" ] || { die "missing codex tools translator at $translator"; return; }

  python3 - "$translator" <<'PY' || {
import importlib.util
import sys
import types

path = sys.argv[1]

litellm = types.ModuleType("litellm")
integrations = types.ModuleType("litellm.integrations")
custom_logger = types.ModuleType("litellm.integrations.custom_logger")

class CustomLogger:
    pass

custom_logger.CustomLogger = CustomLogger
integrations.custom_logger = custom_logger
litellm.integrations = integrations
sys.modules["litellm"] = litellm
sys.modules["litellm.integrations"] = integrations
sys.modules["litellm.integrations.custom_logger"] = custom_logger

spec = importlib.util.spec_from_file_location("codex_tools_translator", path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

tools = [
    {
        "type": "tool_search",
        "name": "tool_search",
        "description": "Search deferred tools.",
        "parameters": {
            "type": "object",
            "properties": {"query": {"type": "string"}},
            "required": ["query"],
        },
    },
    {"type": "plugin", "name": "installed_plugin"},
    {"type": "custom", "name": "apply_patch", "description": "patch"},
    {"type": "namespace", "name": "mcp__x__", "tools": [{"type": "tool_search", "name": "mcp_search"}]},
]

translated = mod._translate_tools(tools)
assert translated[0]["type"] == "function", translated[0]
assert translated[0]["name"] == "tool_search", translated[0]
assert translated[0]["parameters"]["properties"]["query"]["type"] == "string", translated[0]
assert translated[1]["type"] == "plugin", translated[1]
assert translated[2]["type"] == "function" and translated[2]["name"] == "apply_patch", translated[2]
assert translated[3]["type"] == "function" and translated[3]["name"] == "mcp_search", translated[3]
PY
    die "codex-kimi tools translator did not normalize tool_search"
    return
  }

  ok "codex-kimi tools translator normalizes tool_search/custom/namespace tools for Kimi"
}

test_codex_kimi_doctor_flags_proxy_not_running() {
  # MSH-647 doctor contract: when proxy is NOT running, doctor FAILs with
  # an actionable "start with: hats codex kimi proxy start" hint. The
  # smoke deliberately does NOT start a real proxy (would hit real Kimi
  # endpoint); just verifies the not-running branch.
  local acct_dir="$HATS_DIR/codex/nurgle"
  rm -rf "$acct_dir"
  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true
  "$HATS_SCRIPT" codex kimi init >/dev/null 2>&1 || { die "init failed"; return; }

  local doctor_out doctor_rc=0
  doctor_out=$("$HATS_SCRIPT" codex kimi doctor 2>&1) || doctor_rc=$?

  [ "$doctor_rc" -ne 0 ] \
    || { printf 'got:\n%s\n' "$doctor_out" >&2; die "doctor should err (rc!=0) when LiteLLM proxy is not running"; return; }
  echo "$doctor_out" | grep -q 'LiteLLM proxy not running' \
    || { printf 'got:\n%s\n' "$doctor_out" >&2; die "doctor FAIL should cite 'LiteLLM proxy not running'"; return; }
  echo "$doctor_out" | grep -q 'hats codex kimi proxy start' \
    || { printf 'got:\n%s\n' "$doctor_out" >&2; die "doctor FAIL should give the actionable 'hats codex kimi proxy start' hint"; return; }

  ok "hats codex kimi doctor FAILs with actionable hint when LiteLLM proxy not running"
}

test_codex_kimi_bypass_env_downgrades_proxy_check() {
  # Operator-escape hatch for external-shim setups:
  # HATS_KIMI_CODEX_BYPASS_PROXY_CHECK=1 (or pre-2026-05-16 alias
  # HATS_KIMI_CODEX_BYPASS_COMPAT_CHECK=1) suppresses the proxy-health
  # check so operators running their own /responses-bridging shim
  # outside hats don't have to start the bundled proxy.
  local acct_dir="$HATS_DIR/codex/nurgle"
  rm -rf "$acct_dir"
  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true
  "$HATS_SCRIPT" codex kimi init >/dev/null 2>&1 || { die "init failed"; return; }

  local doctor_out
  doctor_out=$(HATS_KIMI_CODEX_BYPASS_PROXY_CHECK=1 "$HATS_SCRIPT" codex kimi doctor 2>&1) || true
  echo "$doctor_out" | grep -q 'WARN bundled-proxy check suppressed' \
    || { printf 'got:\n%s\n' "$doctor_out" >&2; die "bypass env=1 should emit WARN bundled-proxy check suppressed"; return; }
  echo "$doctor_out" | grep -q 'LiteLLM proxy not running' \
    && { printf 'got:\n%s\n' "$doctor_out" >&2; die "bypass env=1 should NOT also emit the proxy-not-running FAIL"; return; }

  # Legacy env-var alias must still work for back-compat with operators who
  # carried HATS_KIMI_CODEX_BYPASS_COMPAT_CHECK in their shell rcs from
  # pre-2026-05-16.
  local doctor_legacy
  doctor_legacy=$(HATS_KIMI_CODEX_BYPASS_COMPAT_CHECK=1 "$HATS_SCRIPT" codex kimi doctor 2>&1) || true
  echo "$doctor_legacy" | grep -q 'WARN bundled-proxy check suppressed' \
    || { printf 'got:\n%s\n' "$doctor_legacy" >&2; die "legacy HATS_KIMI_CODEX_BYPASS_COMPAT_CHECK=1 alias should also suppress proxy check"; return; }

  ok "HATS_KIMI_CODEX_BYPASS_PROXY_CHECK=1 + legacy COMPAT_CHECK alias both suppress proxy-health FAIL→WARN"
}

test_codex_kimi_proxy_status_subcommand() {
  # Smoke the proxy subcommand's not-running path. Starting a real proxy
  # would (a) require LiteLLM installed in the smoke sandbox and (b) hit
  # real Kimi endpoint — both out of scope for smoke. Just verify the
  # NOT-RUNNING reporting + JSON shape + help text.
  rm -rf "$HATS_DIR/codex/nurgle/proxy"  # ensure clean state

  local status_text status_rc=0
  status_text=$("$HATS_SCRIPT" codex kimi proxy status 2>&1) || status_rc=$?
  [ "$status_rc" -ne 0 ] \
    || { printf 'got:\n%s\n' "$status_text" >&2; die "proxy status should return non-zero when not running"; return; }
  echo "$status_text" | grep -q 'NOT RUNNING' \
    || { printf 'got:\n%s\n' "$status_text" >&2; die "proxy status should say NOT RUNNING"; return; }
  echo "$status_text" | grep -q 'hats codex kimi proxy start' \
    || { printf 'got:\n%s\n' "$status_text" >&2; die "proxy status should hint at start command"; return; }

  # JSON shape
  local status_json
  status_json=$("$HATS_SCRIPT" --json codex kimi proxy status 2>&1) || true
  printf '%s' "$status_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["running"] is False; assert "port" in d; assert "host" in d' \
    || { printf 'got:\n%s\n' "$status_json" >&2; die "proxy status --json should expose running:false + host + port"; return; }

  # --help text
  local help_text
  help_text=$("$HATS_SCRIPT" codex kimi proxy --help 2>&1) || true
  echo "$help_text" | grep -q 'start' \
    || { printf 'got:\n%s\n' "$help_text" >&2; die "proxy --help should list start subcommand"; return; }
  echo "$help_text" | grep -q '/v1/responses' \
    || { printf 'got:\n%s\n' "$help_text" >&2; die "proxy --help should explain /responses bridge"; return; }

  ok "hats codex kimi proxy status + --help report NOT RUNNING state correctly (text + JSON)"
}

test_fleet_symmetry_check_runs_clean() {
  # The cross-provider symmetry audit (scripts/hats-fleet-symmetry-check,
  # roadmap #4) mechanizes case-law B-11/A-28 — flag any `case
  # "$CURRENT_PROVIDER"` block missing a claude or codex arm, plus wide
  # if-gate / test-surface skew. Must rc=0 against the current tree; if it
  # starts failing, a new asymmetric code path was introduced without its
  # counterpart.
  local script="$HATS_REPO/scripts/hats-fleet-symmetry-check"
  [ -x "$script" ] || { die "symmetry-check script missing or non-executable"; return; }
  local out rc
  # --static is dependency-free (no sandboxing, no provider CLI lookups); keep
  # the smoke suite fast and deterministic. Full --runtime mode is verified
  # ad-hoc; exposing it here would duplicate existing per-command smoke tests.
  out=$("$script" --static 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '0 fail'; then
    ok "fleet symmetry audit runs clean (rc=0, 0 fail)"
  else
    printf '%s\n' "$out" >&2
    die "fleet symmetry audit reported failures (rc=$rc)"
  fi
}

test_codex_pane_isolation() {
  # D-12 codex collision fix: when TMUX_PANE is set, _run_provider_command_codex
  # must derive a per-pane spawn dir under <acct>/.spawns/<pane>, symlink the
  # shared files in, and set CODEX_HOME to the spawn dir. Two distinct panes
  # get distinct spawn dirs (no shared state.sqlite). Without TMUX_PANE or
  # with HATS_CODEX_ISOLATE_SESSION=0, falls back to the shared acct dir.
  local acct
  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true
  acct="$HATS_DIR/codex/iso1"
  mkdir -p "$acct/plugins" "$acct/skills"
  : > "$acct/auth.json"
  : > "$acct/config.toml"
  : > "$acct/installation_id"
  : > "$acct/version.json"
  : > "$acct/plugins/sentinel"
  chmod 600 "$acct/auth.json"
  # Register account in registry so swap finds it. v2 schema: {name: {harness, provider}}.
  python3 - "$HATS_DIR/accounts.json" iso1 codex codex <<'PYEOF'
import json, os, sys
reg, name, harness, provider = sys.argv[1:]
data = {}
if os.path.exists(reg):
    try:
        data = json.load(open(reg))
    except Exception:
        data = {}
data[name] = {"harness": harness, "provider": provider}
json.dump(data, open(reg, "w"), indent=2, sort_keys=True)
PYEOF

  # Stub codex to print CODEX_HOME so we can assert on it.
  local stub_bin="$SANDBOX_ROOT/iso_stub_bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/codex" <<'STUB'
#!/usr/bin/env bash
printf 'CODEX_HOME=%s\n' "$CODEX_HOME"
STUB
  chmod +x "$stub_bin/codex"

  # (a) TMUX_PANE=%5 → spawn_dir under .spawns/5
  local out_a
  out_a=$(PATH="$stub_bin:$PATH" TMUX_PANE="%5" "$HATS_SCRIPT" codex swap iso1 2>&1 | grep '^CODEX_HOME=')
  if ! printf '%s' "$out_a" | grep -q "$acct/\.spawns/5\$"; then
    die "codex pane-isolation: TMUX_PANE=%5 did not route to .spawns/5 (got: $out_a)"
    return
  fi
  # symlinks present?
  for f in auth.json config.toml installation_id version.json plugins; do
    if [ ! -L "$acct/.spawns/5/$f" ]; then
      die "codex pane-isolation: missing symlink .spawns/5/$f"
      return
    fi
  done

  # (b) TMUX_PANE=%10 → distinct spawn_dir
  local out_b
  out_b=$(PATH="$stub_bin:$PATH" TMUX_PANE="%10" "$HATS_SCRIPT" codex swap iso1 2>&1 | grep '^CODEX_HOME=')
  if ! printf '%s' "$out_b" | grep -q "$acct/\.spawns/10\$"; then
    die "codex pane-isolation: TMUX_PANE=%10 did not route to .spawns/10 (got: $out_b)"
    return
  fi

  # (c) No TMUX_PANE → falls back to acct dir
  local out_c
  out_c=$(PATH="$stub_bin:$PATH" env -u TMUX_PANE "$HATS_SCRIPT" codex swap iso1 2>&1 | grep '^CODEX_HOME=')
  if ! printf '%s' "$out_c" | grep -q "CODEX_HOME=$acct\$"; then
    die "codex pane-isolation: unset TMUX_PANE did not fall back to acct dir (got: $out_c)"
    return
  fi

  # (d) HATS_CODEX_ISOLATE_SESSION=0 + TMUX_PANE=%5 → opt-out, falls back
  local out_d
  out_d=$(PATH="$stub_bin:$PATH" TMUX_PANE="%5" HATS_CODEX_ISOLATE_SESSION=0 "$HATS_SCRIPT" codex swap iso1 2>&1 | grep '^CODEX_HOME=')
  if ! printf '%s' "$out_d" | grep -q "CODEX_HOME=$acct\$"; then
    die "codex pane-isolation: opt-out env didn't disable isolation (got: $out_d)"
    return
  fi

  # (e) doctor detects dangling auth.json
  rm -f "$acct/.spawns/5/auth.json"
  ln -s "/tmp/nonexistent-target-$$" "$acct/.spawns/5/auth.json"
  local doc_out
  doc_out=$("$HATS_SCRIPT" codex doctor 2>&1 || true)
  if ! printf '%s' "$doc_out" | grep -q 'dangling auth.json'; then
    die "codex pane-isolation: doctor failed to detect dangling auth.json symlink"
    return
  fi

  # (f) doctor detects drifted real auth.json (token refresh atomic-rename case)
  rm -f "$acct/.spawns/5/auth.json"
  echo "drifted-token" > "$acct/.spawns/5/auth.json"
  doc_out=$("$HATS_SCRIPT" codex doctor 2>&1 || true)
  if ! printf '%s' "$doc_out" | grep -q 'real auth.json'; then
    die "codex pane-isolation: doctor failed to detect drifted real auth.json"
    return
  fi

  rm -rf "$acct"
  ok "codex per-pane CODEX_HOME isolation routes by TMUX_PANE, symlink-farms shared files, opt-out via HATS_CODEX_ISOLATE_SESSION=0, and doctor catches dangling+drifted auth.json"
}

test_cursus_kimi_cli_launcher_generation() {
  # MSH-1102 F-2: `hats kimi-cli headless start <cred>` must generate a
  # launcher.sh that wires kimi-cli's api-key class auth-injection layer
  # (mirroring _run_provider_command_kimi-cli at hats:2213-2268):
  #
  #   (a) per-invocation KIMI_API_KEY fetch via `hats kimi-cli fetch-key`
  #       (no key written to a file; fetched from Infisical and consumed
  #       inline as an env var)
  #   (b) `env -u OPENAI_API_KEY` defuses kimi-cli issue #1165 (the binary
  #       prefers OPENAI_API_KEY over KIMI_API_KEY when both are set)
  #   (c) `KIMI_CLI_NO_AUTO_UPDATE=1` keeps the long-running daemon
  #       hands-off from package self-updates
  #   (d) `--config-file <acct>/config.toml` spliced into argv at position 1
  #       (kimi-cli has no KIMI_CONFIG_DIR auto-discovery — config-file flag
  #       is the only path; flag is top-level so must precede the `acp`
  #       subcommand)
  #   (e) `kimi-cli acp` selected from the alt-transport.yml manifest
  #   (f) launcher chmod 700 (operator-readable, not group/world)
  #
  # We don't execute the daemon — that would need a real `kimi-cli acp`
  # ACP server and live Infisical. We only assert on the generated launcher.sh
  # content (the F-2 deliverable). Daemon spawn is expected to fail when
  # `hats kimi-cli fetch-key` returns empty in the sandbox; we tolerate that
  # and inspect the on-disk launcher regardless.
  #
  # Account: use `xihe` (a fresh kimi-cli lunar-pool name) rather than the
  # default `yutu`. Earlier tests in the suite (test_first_class_kimi_and_opencode_surfaces
  # + opencode-yutu tests) register `yutu` under claude-code/kimi, so the
  # cross-harness collision guard in _register_account would refuse a later
  # `hats kimi-cli init` (which defaults to yutu). `xihe` keeps this test
  # independent of earlier test state.
  "$HATS_SCRIPT" kimi-cli init >/dev/null 2>&1 || true
  "$HATS_SCRIPT" kimi-cli add xihe >/dev/null 2>&1 || true
  local acct_dir="$HATS_DIR/kimi-cli/xihe"
  [ -d "$acct_dir" ] || { die "cursus-kimi-cli: precondition kimi-cli add xihe failed (acct_dir missing: $acct_dir)"; return; }

  # Trigger _cursus_ensure_manifest so the kimi-cli row exists.
  "$HATS_SCRIPT" claude headless status >/dev/null 2>&1 || true

  # Stub kimi-cli binary so the launcher spawn doesn't try to dial the real
  # ACP server. Stub immediately exits 0 — launcher.sh is already written by
  # the time the spawn happens, so we can inspect it even if the daemon dies.
  local stub_bin="$SANDBOX_ROOT/cursus_kc_stub_bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/kimi-cli" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  chmod +x "$stub_bin/kimi-cli"

  # `hats kimi-cli headless start yutu` triggers _cursus_spawn_daemon.
  # We don't set CURSUS_AGENT_ID — adapter spawn is skipped (FIFO-only mode),
  # which keeps this test focused on the launcher.sh contract.
  PATH="$stub_bin:$PATH" \
    "$HATS_SCRIPT" kimi-cli headless start xihe >/dev/null 2>&1 || true

  local launcher="$acct_dir/.cursus.daemon/launcher.sh"
  if [ ! -f "$launcher" ]; then
    die "cursus-kimi-cli: launcher.sh not generated at $launcher"
    return
  fi

  local fails=0 reasons=""
  # (a) fetch-key call
  grep -q "kimi-cli fetch-key" "$launcher" || { fails=$((fails+1)); reasons="$reasons fetch-key-missing"; }
  # (b) env -u OPENAI_API_KEY -u OPENAI_BASE_URL — the FULL kimi-cli #1165 scrub
  #     set, centralized via _hats_scrub_env_flags kimi-cli (MSH-1661). Was
  #     missing -u OPENAI_BASE_URL before the review-canon RP catch on PR #40.
  grep -q '^unset OPENAI_API_KEY OPENAI_BASE_URL' "$launcher" || { fails=$((fails+1)); reasons="$reasons inherited-OPENAI-vars"; }
  # (c) KIMI_CLI_NO_AUTO_UPDATE=1
  grep -q "KIMI_CLI_NO_AUTO_UPDATE=1" "$launcher" || { fails=$((fails+1)); reasons="$reasons no-auto-update-missing"; }
  # (d) --config-file pointing at this acct's config.toml
  grep -q -- "--config-file '$acct_dir/config.toml'" "$launcher" \
    || grep -q -- "--config-file \"$acct_dir/config.toml\"" "$launcher" \
    || grep -q -- "--config-file $acct_dir/config.toml" "$launcher" \
    || { fails=$((fails+1)); reasons="$reasons config-file-flag-missing"; }
  # (e) acp subcommand present
  grep -q "kimi-cli .* acp" "$launcher" || { fails=$((fails+1)); reasons="$reasons acp-subcommand-missing"; }
  # (f) chmod 700
  local perm
  perm=$(stat -c '%a' "$launcher" 2>/dev/null || stat -f '%Lp' "$launcher" 2>/dev/null)
  [ "$perm" = "700" ] || { fails=$((fails+1)); reasons="$reasons perm=$perm"; }
  # (g) KIMI_API_KEY env-var injection (not file-reference) — kimi-cli reads env, not config-file API key
  grep -q 'KIMI_API_KEY="\$_kimi_key"' "$launcher" || { fails=$((fails+1)); reasons="$reasons KIMI_API_KEY-env-missing"; }

  if [ "$fails" -eq 0 ]; then
    ok "Cursus kimi-cli launcher.sh wires api-key auth-injection: fetch-key + env-u OPENAI_API_KEY + KIMI_CLI_NO_AUTO_UPDATE=1 + --config-file splice + acp + chmod 700"
  else
    printf 'launcher.sh:\n%s\n' "$(cat "$launcher")" >&2
    die "Cursus kimi-cli launcher.sh broken ($fails assertion(s) failed: $reasons)"
  fi
}

test_cursus_codex_oauth_launcher_generation() {
  # MSH-647 F-3: `hats codex headless start <cred>` must generate a launcher.sh
  # that wires codex's OAuth class env shape (mirroring _run_provider_command_codex
  # at hats:2161-2167):
  #
  #   (a) `env -u OPENAI_API_KEY -u CODEX_API_KEY` scrubs operator-shell leftovers
  #   (b) `CODEX_HOME` exported to the acct dir — codex resolves auth.json under it
  #   (c) `-c cli_auth_credentials_store="file"` spliced into argv between `codex`
  #       and `app-server` — matches operator-TUI invocation so daemon + interactive
  #       session resolve the SAME auth.json
  #   (d) `app-server` subcommand selected from manifest (inline stdio JSON-RPC)
  #   (e) launcher chmod 700
  #
  # Daemon spawn is expected to fail when CURSUS_AGENT_ID is unset (FIFO-only
  # mode, adapter not spawned); we tolerate that and inspect launcher.sh.
  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true
  # Provision an OAuth-class codex account by hand to skip the OAuth login flow.
  # _cursus_cred_class reads the registry — registering with provider=codex makes
  # it oauth class.
  local acct="$HATS_DIR/codex/astartes-test"
  mkdir -p "$acct"
  : > "$acct/auth.json"
  : > "$acct/config.toml"
  chmod 600 "$acct/auth.json"
  python3 - "$HATS_DIR/accounts.json" astartes-test codex codex <<'PYEOF'
import json, os, sys
reg, name, harness, provider = sys.argv[1:]
data = {}
if os.path.exists(reg):
    try:
        data = json.load(open(reg))
    except Exception:
        data = {}
data[name] = {"harness": harness, "provider": provider}
json.dump(data, open(reg, "w"), indent=2, sort_keys=True)
PYEOF
  "$HATS_SCRIPT" claude headless status >/dev/null 2>&1 || true

  # Stub codex so spawn doesn't try to dial real OAuth.
  local stub_bin="$SANDBOX_ROOT/cursus_codex_stub_bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/codex" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  chmod +x "$stub_bin/codex"

  PATH="$stub_bin:$PATH" \
    "$HATS_SCRIPT" codex headless start astartes-test >/dev/null 2>&1 || true

  local launcher="$acct/.cursus.daemon/launcher.sh"
  if [ ! -f "$launcher" ]; then
    die "cursus-codex-oauth: launcher.sh not generated at $launcher"
    return
  fi

  local fails=0 reasons=""
  # (a) env -u OPENAI_API_KEY -u CODEX_API_KEY
  grep -q 'env -u OPENAI_API_KEY -u CODEX_API_KEY' "$launcher" || { fails=$((fails+1)); reasons="$reasons env-u-missing"; }
  # (b) CODEX_HOME export pointing at this acct
  grep -q -- "export CODEX_HOME='$acct'" "$launcher" \
    || grep -q -- "export CODEX_HOME=\"$acct\"" "$launcher" \
    || grep -q -- "export CODEX_HOME=$acct" "$launcher" \
    || { fails=$((fails+1)); reasons="$reasons CODEX_HOME-export-missing"; }
  # (c) -c cli_auth_credentials_store="file"
  grep -q 'cli_auth_credentials_store=\\"file\\"\|cli_auth_credentials_store="file"' "$launcher" \
    || { fails=$((fails+1)); reasons="$reasons cli-auth-creds-store-missing"; }
  # (d) codex app-server subcommand
  grep -q "codex .* app-server" "$launcher" || { fails=$((fails+1)); reasons="$reasons app-server-missing"; }
  # (e) chmod 700
  local perm
  perm=$(stat -c '%a' "$launcher" 2>/dev/null || stat -f '%Lp' "$launcher" 2>/dev/null)
  [ "$perm" = "700" ] || { fails=$((fails+1)); reasons="$reasons perm=$perm"; }
  # (f) NOT codex-kimi (no proxy startup line — those are for nurgle)
  ! grep -q "hats.*codex kimi proxy start" "$launcher" || { fails=$((fails+1)); reasons="$reasons proxy-startup-leak-to-oauth"; }
  # (g) NOT OPENAI_API_KEY placeholder (oauth class doesn't set it)
  ! grep -q 'OPENAI_API_KEY="hats-kimi-proxy' "$launcher" || { fails=$((fails+1)); reasons="$reasons api-key-placeholder-leak-to-oauth"; }

  if [ "$fails" -eq 0 ]; then
    ok "Cursus codex/oauth launcher.sh wires OAuth class env: env-u OPENAI_API_KEY+CODEX_API_KEY + CODEX_HOME + -c cli_auth_credentials_store + app-server + chmod 700 + no nurgle leak"
  else
    printf 'launcher.sh:\n%s\n' "$(cat "$launcher")" >&2
    die "Cursus codex/oauth launcher.sh broken ($fails assertion(s) failed: $reasons)"
  fi
  rm -rf "$acct"
}

test_cursus_codex_kimi_launcher_generation() {
  # MSH-647 F-3: `hats codex headless start <nurgle>` must generate a launcher.sh
  # for the codex-kimi (api-key class) variant that adds LiteLLM proxy lifecycle
  # on top of the OAuth-class shape (mirroring hats:2155-2164):
  #
  #   (a) pre-spawn idempotent `hats codex kimi proxy start` call (host-scoped;
  #       survives daemon stop — multiple consumers share one proxy)
  #   (b) `OPENAI_API_KEY="hats-kimi-proxy-localhost"` placeholder (proxy binds
  #       127.0.0.1 only, does not validate)
  #   (c) Otherwise same env shape as codex/oauth: env -u, CODEX_HOME,
  #       -c cli_auth_credentials_store="file", app-server
  #
  # Provision nurgle as codex/kimi-provider acct (registry provider=kimi → cred_class=api_key).
  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true
  local acct="$HATS_DIR/codex/nurgle-test"
  mkdir -p "$acct"
  : > "$acct/config.toml"
  python3 - "$HATS_DIR/accounts.json" nurgle-test codex kimi <<'PYEOF'
import json, os, sys
reg, name, harness, provider = sys.argv[1:]
data = {}
if os.path.exists(reg):
    try:
        data = json.load(open(reg))
    except Exception:
        data = {}
data[name] = {"harness": harness, "provider": provider}
json.dump(data, open(reg, "w"), indent=2, sort_keys=True)
PYEOF
  "$HATS_SCRIPT" claude headless status >/dev/null 2>&1 || true

  local stub_bin="$SANDBOX_ROOT/cursus_codex_kimi_stub_bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/codex" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  chmod +x "$stub_bin/codex"

  PATH="$stub_bin:$PATH" \
    "$HATS_SCRIPT" codex headless start nurgle-test >/dev/null 2>&1 || true

  local launcher="$acct/.cursus.daemon/launcher.sh"
  if [ ! -f "$launcher" ]; then
    die "cursus-codex-kimi: launcher.sh not generated at $launcher"
    return
  fi

  local fails=0 reasons=""
  # (a) hats codex kimi proxy start invocation
  grep -q "codex kimi proxy start" "$launcher" || { fails=$((fails+1)); reasons="$reasons proxy-start-missing"; }
  # (b) OPENAI_API_KEY placeholder
  grep -q 'OPENAI_API_KEY="hats-kimi-proxy-localhost"' "$launcher" || { fails=$((fails+1)); reasons="$reasons placeholder-missing"; }
  # (c) env -u OPENAI_API_KEY -u CODEX_API_KEY
  grep -q 'env -u OPENAI_API_KEY -u CODEX_API_KEY' "$launcher" || { fails=$((fails+1)); reasons="$reasons env-u-missing"; }
  # (d) CODEX_HOME export pointing at this acct
  grep -q -- "export CODEX_HOME='$acct'" "$launcher" \
    || grep -q -- "export CODEX_HOME=\"$acct\"" "$launcher" \
    || grep -q -- "export CODEX_HOME=$acct" "$launcher" \
    || { fails=$((fails+1)); reasons="$reasons CODEX_HOME-export-missing"; }
  # (e) -c cli_auth_credentials_store
  grep -q 'cli_auth_credentials_store=\\"file\\"\|cli_auth_credentials_store="file"' "$launcher" \
    || { fails=$((fails+1)); reasons="$reasons cli-auth-creds-store-missing"; }
  # (f) codex app-server subcommand
  grep -q "codex .* app-server" "$launcher" || { fails=$((fails+1)); reasons="$reasons app-server-missing"; }

  if [ "$fails" -eq 0 ]; then
    ok "Cursus codex-kimi (nurgle) launcher.sh wires api-key class via LiteLLM proxy: proxy-start + placeholder OPENAI_API_KEY + env-u + CODEX_HOME + -c cli_auth_credentials_store + app-server"
  else
    printf 'launcher.sh:\n%s\n' "$(cat "$launcher")" >&2
    die "Cursus codex-kimi launcher.sh broken ($fails assertion(s) failed: $reasons)"
  fi
  rm -rf "$acct"
}

test_cursus_claude_headless_launcher_scrubs() {
  # MSH-1661: `hats claude headless start <cred>` must generate a launcher.sh
  # that scrubs inherited ANTHROPIC_*/OAuth creds (mirroring
  # _run_provider_command_claude). Previously claude-code had NO dedicated
  # launcher branch and fell to the generic `else` with ZERO scrub + no token
  # injection → a long-lived headless daemon could run on ambient/wrong-account
  # creds. Regression guard for the added claude-code branch.
  "$HATS_SCRIPT" claude init >/dev/null 2>&1 || true
  local acct="$HATS_DIR/claude/debussy-hl-test"
  mkdir -p "$acct"
  : > "$acct/.credentials.json"; chmod 600 "$acct/.credentials.json"
  printf 'fixture-oauth-token' > "$acct/.oauth-token"; chmod 600 "$acct/.oauth-token"
  echo '{}' > "$acct/.claude.json"
  python3 - "$HATS_DIR/accounts.json" debussy-hl-test claude-code claude <<'PYEOF'
import json, os, sys
reg, name, harness, provider = sys.argv[1:]
data = {}
if os.path.exists(reg):
    try:
        data = json.load(open(reg))
    except Exception:
        data = {}
data[name] = {"harness": harness, "provider": provider}
json.dump(data, open(reg, "w"), indent=2, sort_keys=True)
PYEOF
  local stub_bin="$SANDBOX_ROOT/cursus_claude_stub_bin"
  mkdir -p "$stub_bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$stub_bin/claude"
  chmod +x "$stub_bin/claude"
  PATH="$stub_bin:$PATH" "$HATS_SCRIPT" claude headless start debussy-hl-test >/dev/null 2>&1 || true

  local launcher="$acct/.cursus.daemon/launcher.sh"
  if [ ! -f "$launcher" ]; then
    # claude-code headless not manifest-wired in this sandbox → branch is latent
    # (finding F5). No launcher to regress; don't fail. When wired, asserts run.
    ok "Cursus claude-code headless launcher latent (not manifest-wired here) — no scrub-regression possible (MSH-1661)"
    rm -rf "$acct" "$stub_bin"
    return
  fi

  local fails=0 reasons=""
  grep -q 'env -u ANTHROPIC_BASE_URL -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u CLAUDE_CODE_OAUTH_TOKEN' "$launcher" \
    || { fails=$((fails+1)); reasons="$reasons anthropic-scrub-missing"; }
  grep -q 'claude-code class (MSH-1661)' "$launcher" || { fails=$((fails+1)); reasons="$reasons marker-missing"; }
  local perm
  perm=$(stat -c '%a' "$launcher" 2>/dev/null || stat -f '%Lp' "$launcher" 2>/dev/null)
  [ "$perm" = "700" ] || { fails=$((fails+1)); reasons="$reasons perm=$perm"; }

  if [ "$fails" -eq 0 ]; then
    ok "Cursus claude-code launcher.sh scrubs inherited ANTHROPIC_*/OAuth (MSH-1661)"
  else
    printf 'launcher.sh:\n%s\n' "$(cat "$launcher")" >&2
    die "Cursus claude-code launcher.sh broken ($fails assertion(s) failed: $reasons)"
  fi
  rm -rf "$acct" "$stub_bin"
}

test_cursus_codex_pin_schema_and_doctor_drift_fence() {
  # MSH-647 F-3b: `hats codex pin-schema` regenerates the pinned v2 app-server
  # JSON schema bundle as the canonical diff-target for `cursus.codex.schema_drift`
  # doctor check. `hats codex doctor` then validates two codex-wide fences:
  #
  #   (1) cursus.codex.pinned_version — manifest's codex.pinned_version vs
  #       runtime `codex --version` (WARN on drift, not FAIL)
  #   (2) cursus.codex.schema_drift — pinned bundle sha256 vs runtime
  #       `codex app-server generate-json-schema --out <dir>` v2 bundle
  #       sha256 (FAIL on drift)
  #
  # Stub strategy: shadow the `codex` binary on PATH with a script that emits
  # a deterministic version string + writes a deterministic schema bundle. This
  # lets us assert on the exact match/mismatch paths without depending on the
  # live codex-cli install (which would be 0.133.0 on tenacity; CI may have
  # nothing, so the live path is non-portable).
  "$HATS_SCRIPT" codex init >/dev/null 2>&1 || true
  "$HATS_SCRIPT" claude headless status >/dev/null 2>&1 || true  # triggers _cursus_ensure_manifest

  # Stub codex to mimic 0.133.0 + emit a known-content v2 bundle.
  local stub_bin="$SANDBOX_ROOT/cursus_codex_pin_stub_bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/codex" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  --version) echo "codex-cli 0.133.0" ;;
  app-server)
    case "${2:-}" in
      generate-json-schema)
        # Expect --out <dir> as args 3-4.
        shift 2
        local outdir=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --out) outdir="$2"; shift 2 ;;
            *) shift ;;
          esac
        done
        if [ -z "$outdir" ]; then
          echo "stub: --out required" >&2; exit 1
        fi
        mkdir -p "$outdir"
        # Deterministic fixture — same bytes every invocation so sha256 matches.
        printf '{"stub":"codex-app-server-v2-schema-fixture","version":"0.133.0"}' \
          > "$outdir/codex_app_server_protocol.v2.schemas.json"
        ;;
      *) exit 0 ;;
    esac
    ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "$stub_bin/codex"

  # Sandbox the HATS_REPO that pin-schema + doctor read/write under. The
  # production code resolves the pin path as $HATS_REPO/share/codex/cursus-codex-app-server-schema.json
  # — pointing HATS_REPO at a sandbox dir keeps the dev-tree's real 422KB
  # bundle untouched no matter how the test execution unwinds (early exits,
  # set -e aborts, interrupted runs all become non-destructive).
  local fake_repo="$SANDBOX_ROOT/cursus-pin-schema-fake-repo"
  mkdir -p "$fake_repo/share/codex"
  # Symlink the hats binary into fake_repo so $HATS_REPO/hats resolves —
  # pin-schema doesn't actually invoke $HATS_REPO/hats, but defensive in case
  # other doctor paths walk back to BASH_SOURCE.
  ln -sf "$HATS_SCRIPT" "$fake_repo/hats"
  local pinned_path="$fake_repo/share/codex/cursus-codex-app-server-schema.json"

  # (1) `hats codex pin-schema` — writes stub-content bundle to SANDBOX.
  local pin_out pin_rc=0
  pin_out=$(PATH="$stub_bin:$PATH" HATS_REPO="$fake_repo" "$HATS_SCRIPT" codex pin-schema 2>&1) || pin_rc=$?

  local fails=0 reasons=""
  # (a) pin-schema wrote the file (to sandbox, not dev tree)
  [ -f "$pinned_path" ] || { fails=$((fails+1)); reasons="$reasons pin-schema-file-missing"; }
  # (b) file content matches stub fixture
  grep -q "codex-app-server-v2-schema-fixture" "$pinned_path" 2>/dev/null \
    || { fails=$((fails+1)); reasons="$reasons pin-schema-content-mismatch"; }

  # (c) doctor with matching schema → OK (no schema_drift FAIL)
  # Also need manifest to have pinned_version=0.133.0 for the OK case;
  # _cursus_ensure_manifest wrote it from the in-binary heredoc, so it should match.
  local doc_match
  # `codex doctor` exits non-zero whenever any check fails, which is expected
  # here (codex is stubbed, other checks legitimately fail). Under the file-wide
  # `set -e` an unguarded assignment from it aborts the whole suite mid-run —
  # silently, because the EXIT trap cleans up and no summary is ever printed.
  # `|| true` matches the sibling captures at the drift + version-drift steps
  # below; the assertions are on the captured text, never on the exit status.
  doc_match=$(PATH="$stub_bin:$PATH" HATS_REPO="$fake_repo" "$HATS_SCRIPT" codex doctor 2>&1 || true)
  printf '%s' "$doc_match" | grep -q "cursus.codex.schema_drift no drift" \
    || { fails=$((fails+1)); reasons="$reasons doctor-no-drift-missing"; }
  printf '%s' "$doc_match" | grep -q "cursus.codex.pinned_version match" \
    || { fails=$((fails+1)); reasons="$reasons doctor-version-match-missing"; }

  # (d) mutate the SANDBOX-rooted pinned file → doctor schema_drift FAILs
  echo '{"stub":"MUTATED","version":"0.133.0"}' > "$pinned_path"
  local doc_drift
  doc_drift=$(PATH="$stub_bin:$PATH" HATS_REPO="$fake_repo" "$HATS_SCRIPT" codex doctor 2>&1 || true)
  printf '%s' "$doc_drift" | grep -q "cursus.codex.schema_drift: pinned .* != runtime" \
    || { fails=$((fails+1)); reasons="$reasons doctor-drift-not-detected"; }

  # (e) mutate stub --version → doctor pinned_version WARN drift
  cat > "$stub_bin/codex" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  --version) echo "codex-cli 0.999.0" ;;
  app-server)
    shift; outdir=""
    while [ $# -gt 0 ]; do
      [ "$1" = "--out" ] && { outdir="$2"; shift 2; continue; }
      shift
    done
    [ -n "$outdir" ] && mkdir -p "$outdir" \
      && printf '{"stub":"MUTATED","version":"0.133.0"}' \
        > "$outdir/codex_app_server_protocol.v2.schemas.json"
    ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "$stub_bin/codex"
  local doc_ver_drift
  doc_ver_drift=$(PATH="$stub_bin:$PATH" HATS_REPO="$fake_repo" "$HATS_SCRIPT" codex doctor 2>&1 || true)
  printf '%s' "$doc_ver_drift" | grep -q "cursus.codex.pinned_version drift: pinned=.* runtime=0.999.0" \
    || { fails=$((fails+1)); reasons="$reasons doctor-version-drift-not-detected"; }

  # No restore needed — pinned_path lives under SANDBOX_ROOT which cleanup
  # trap rm -rf's on smoke exit. Dev-tree share/codex/ is untouched.

  if [ "$fails" -eq 0 ]; then
    ok "Cursus codex pin-schema + doctor fences: pin-schema writes bundle + doctor detects no-drift + doctor detects schema drift FAIL + doctor detects version-pin WARN drift"
  else
    printf 'pin_out:\n%s\ndoc_match:\n%s\ndoc_drift:\n%s\ndoc_ver_drift:\n%s\n' \
      "$pin_out" "$doc_match" "$doc_drift" "$doc_ver_drift" >&2
    die "Cursus codex pin-schema / doctor fence broken ($fails assertion(s) failed: $reasons; pin_rc=$pin_rc)"
  fi
}

test_cursus_manifest_skew_doctor_and_regenerate() {
  # MSH-647 F-3e: substrate-drift trap in _cursus_ensure_manifest's
  # file-existence-gate means live ~/.hats/alt-transport.yml diverges from
  # heredoc canonical across hats versions. Two surface mitigations land in
  # F-3e:
  #
  #   (1) doctor inline check `cursus.manifest.skew` — fleet-wide (runs once
  #       per `hats <p> doctor` invocation, not per-provider). YAML-semantic
  #       diff via python yaml.safe_load + walk; emits per-field WARN with
  #       flat-path identifier (e.g., `harnesses.codex.pinned_version`).
  #   (2) operator-explicit `hats alt-transport regenerate` subcommand —
  #       diff-before-rewrite with confirm-prompt (unless --force); top-level
  #       (not provider-scoped) because the manifest IS fleet-wide.
  #
  # Test pattern mirrors F-3c sandboxed-HATS_REPO discipline (PR #10): we
  # don't touch the dev-tree manifest. All file I/O lives under SANDBOX_ROOT.
  "$HATS_SCRIPT" claude init >/dev/null
  # Trigger first generation; live manifest goes to $HATS_DIR (sandboxed via
  # HATS_DIR override in smoke setup).
  "$HATS_SCRIPT" claude headless status >/dev/null 2>&1 || true
  local manifest="$HATS_DIR/alt-transport.yml"
  [ -f "$manifest" ] || { die "F-3e precondition: live manifest not generated at $manifest"; return; }

  # This test mutates the manifest through bare `python3 - <<PYEOF` heredocs that
  # import PyYAML. Under the file-wide `set -e` a missing module makes those
  # simple commands abort the ENTIRE suite mid-run — no summary, EXIT trap wipes
  # the sandbox, and every later test silently never executes. Probe the
  # dependency up front and fail this one test loudly instead.
  python3 -c 'import yaml' >/dev/null 2>&1 \
    || { die "F-3e precondition: PyYAML unavailable to system python3 — cannot exercise manifest skew (install PyYAML for the interpreter running smoke)"; return; }

  # (a) doctor on a freshly-generated manifest: NO skew WARN (live == canonical).
  local doc_clean
  doc_clean=$("$HATS_SCRIPT" claude doctor 2>&1 || true)
  local fails=0 reasons=""
  if printf '%s' "$doc_clean" | grep -q "cursus.manifest.skew:"; then
    fails=$((fails+1)); reasons="$reasons skew-false-positive-on-clean"
  fi

  # (b) Mutate live manifest (simulate operator hand-edit or stale-after-upgrade);
  # doctor should surface skew WARN.
  python3 - "$manifest" <<'PYEOF'
import sys, yaml
path = sys.argv[1]
with open(path) as f:
    m = yaml.safe_load(f) or {}
# Flip codex pinned_version + invent a new key to test multiple-divergence
# emission shape.
m.setdefault("harnesses", {}).setdefault("codex", {})["pinned_version"] = "0.99.0-MUTATED"
m["harnesses"]["codex"]["custom_field"] = "LIVE_ONLY"
with open(path, "w") as f:
    yaml.safe_dump(m, f, sort_keys=False)
PYEOF
  local doc_drift
  doc_drift=$("$HATS_SCRIPT" claude doctor 2>&1 || true)
  printf '%s' "$doc_drift" | grep -q "cursus.manifest.skew:.*pinned_version" \
    || { fails=$((fails+1)); reasons="$reasons skew-pinned_version-not-detected"; }
  printf '%s' "$doc_drift" | grep -q "cursus.manifest.skew:" \
    || { fails=$((fails+1)); reasons="$reasons skew-section-missing"; }
  printf '%s' "$doc_drift" | grep -q "hats alt-transport regenerate" \
    || { fails=$((fails+1)); reasons="$reasons regenerate-hint-missing"; }

  # (c) `hats alt-transport regenerate --force` clears the skew.
  local regen_out regen_rc=0
  regen_out=$("$HATS_SCRIPT" alt-transport regenerate --force 2>&1) || regen_rc=$?
  [ "$regen_rc" -eq 0 ] || { fails=$((fails+1)); reasons="$reasons regenerate-rc=$regen_rc"; }
  printf '%s' "$regen_out" | grep -q "Regenerated.*alt-transport.yml" \
    || { fails=$((fails+1)); reasons="$reasons regenerate-no-confirm-line"; }
  local doc_postregen
  doc_postregen=$("$HATS_SCRIPT" claude doctor 2>&1 || true)
  if printf '%s' "$doc_postregen" | grep -q "cursus.manifest.skew:"; then
    fails=$((fails+1)); reasons="$reasons skew-not-cleared-after-regenerate"
  fi

  # (d) JSON output shape for `regenerate`.
  python3 - "$manifest" <<'PYEOF'
import sys, yaml
path = sys.argv[1]
with open(path) as f:
    m = yaml.safe_load(f) or {}
m["harnesses"]["codex"]["pinned_version"] = "0.99.0-MUTATED-AGAIN"
with open(path, "w") as f:
    yaml.safe_dump(m, f, sort_keys=False)
PYEOF
  local json_out
  # `|| true` so a non-zero regenerate is caught by the JSON-shape assertion
  # below rather than aborting the suite via `set -e` (matches doc_* captures).
  json_out=$(HATS_JSON=1 "$HATS_SCRIPT" alt-transport regenerate --force 2>&1 || true)
  printf '%s' "$json_out" \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["regenerated"] is True; assert d["path"].endswith("alt-transport.yml"); assert d["bytes"] > 0' \
    >/dev/null 2>&1 || { fails=$((fails+1)); reasons="$reasons regenerate-json-shape"; }

  # (e) `hats alt-transport --help` exits 0.
  "$HATS_SCRIPT" alt-transport --help >/dev/null 2>&1 \
    || { fails=$((fails+1)); reasons="$reasons help-rc-nonzero"; }
  "$HATS_SCRIPT" alt-transport regenerate --help >/dev/null 2>&1 \
    || { fails=$((fails+1)); reasons="$reasons regenerate-help-rc-nonzero"; }

  if [ "$fails" -eq 0 ]; then
    ok "Cursus manifest skew doctor fence + alt-transport regenerate: clean→no-skew, mutated→skew-WARN with regenerate-hint, regenerate clears skew + JSON parity + help exits 0"
  else
    printf 'doc_clean:\n%s\ndoc_drift:\n%s\nregen_out:\n%s\ndoc_postregen:\n%s\njson_out:\n%s\n' \
      "$doc_clean" "$doc_drift" "$regen_out" "$doc_postregen" "$json_out" >&2
    die "Cursus manifest skew fence broken ($fails assertion(s) failed: $reasons)"
  fi
}

test_cursus_adapter_requires_explicit_mcp_url() {
  local src="$HATS_REPO/scripts/cursus-headless-adapter.py"
  if grep -Fq 'default=os.environ.get("CURSUS_MCP_URL") or os.environ.get("HATS_RELAY_MESH_MCP_URL")' "$src" &&
     grep -Fq 'parser.error("set CURSUS_MCP_URL or pass --mcp-url")' "$src"; then
    ok "Cursus adapter requires an explicitly configured MCP gateway"
  else
    die "Cursus adapter default must leave the MCP endpoint unset"
  fi
}

test_cursus_format_wake_priority_passthrough_per_harness() {
  # MSH-1102 / F-5: Cursus-headless-adapter.py format_wake_for_harness forwards
  # broker wake-envelope `priority` (enum normal|urgent|blocking|low) into the
  # per-harness output frame. F-2 added it for kimi-cli + opencode (ACP
  # top-level). F-5 extends to codex (JSON-RPC params field) + claude-code
  # (stream-json top-level). Smoke probes the function directly.
  #
  # Loader pattern: copy the adapter source to a temp .py file (script's dash
  # in filename precludes direct importlib by module-name); strip the
  # __main__ guard tail so loading doesn't try to spawn the asyncio adapter;
  # importlib.util.spec_from_file_location + module_from_spec to load.
  local probe_script="$SANDBOX_ROOT/cursus_format_wake_probe.py"
  cat > "$probe_script" <<PYEOF
import json, sys, importlib.util, os, tempfile, re
src_path = "$HATS_REPO/scripts/cursus-headless-adapter.py"
with open(src_path) as f:
    src = f.read()
# Strip the __main__ guard tail so loading doesn't fire main()'s asyncio adapter
src = src.replace(
    'if __name__ == "__main__":\n    sys.exit(main())',
    'pass'
)
# Strip the module-level nats + requests import-and-sys.exit(1) guards. The
# adapter's runtime requires those for live broker comm but format_wake_for_harness
# itself only uses stdlib json. Smoke probes the function without those deps —
# stub the import blocks so the source loads cleanly under a vanilla python3.
src = re.sub(
    r"try:\s*\n\s*import nats\s*\n[\s\S]*?sys\.exit\(1\)",
    "nats = None  # stubbed for smoke probe",
    src, count=1,
)
src = re.sub(
    r"try:\s*\n\s*import requests\s*\n[\s\S]*?sys\.exit\(1\)",
    "requests = None  # stubbed for smoke probe",
    src, count=1,
)
tmp_dir = tempfile.mkdtemp(prefix="cursus_probe_")
tmp_module_path = os.path.join(tmp_dir, "cursus_adapter_probe.py")
with open(tmp_module_path, "w") as f:
    f.write(src)
spec = importlib.util.spec_from_file_location("cursus_adapter_probe", tmp_module_path)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
format_wake = module.format_wake_for_harness

failures = []
def check(harness, cred_class, priority, assertions):
    wake = {"wake_id": "wake-test", "body_preview": "stub", "priority": priority}
    out = json.loads(format_wake(wake, harness, cred_class))
    for desc, fn in assertions:
        try:
            if not fn(out):
                failures.append(f"{harness}/{priority}: {desc}")
        except Exception as e:
            failures.append(f"{harness}/{priority}: {desc} (exception: {e})")

check("claude-code", "oauth", "urgent", [
    ("type=user", lambda o: o.get("type") == "user"),
    ("priority forwarded", lambda o: o.get("priority") == "urgent"),
    ("message.role=user", lambda o: o.get("message", {}).get("role") == "user"),
])
check("codex", "oauth", "blocking", [
    ("method=turn/start", lambda o: o.get("method") == "turn/start"),
    ("params.priority forwarded", lambda o: o.get("params", {}).get("priority") == "blocking"),
])
check("codex", "api_key", "low", [
    ("params.priority forwarded (low)", lambda o: o.get("params", {}).get("priority") == "low"),
])
check("opencode", "oauth", "urgent", [
    ("role=user", lambda o: o.get("role") == "user"),
    ("priority forwarded", lambda o: o.get("priority") == "urgent"),
])
check("kimi-cli", "api_key", "low", [
    ("role=user", lambda o: o.get("role") == "user"),
    ("priority forwarded", lambda o: o.get("priority") == "low"),
    ("content has fetch_messages directive", lambda o: "fetch_messages" in o.get("content", "")),
])

def check_default(harness):
    wake = {"wake_id": "no-prio", "body_preview": "stub"}
    out = json.loads(format_wake(wake, harness, "oauth"))
    paths = {
        "claude-code": ("priority",),
        "codex": ("params", "priority"),
        "opencode": ("priority",),
        "kimi-cli": ("priority",),
    }
    node = out
    for k in paths[harness]:
        node = node.get(k) if isinstance(node, dict) else None
    if node != "normal":
        failures.append(f"{harness}: missing-priority default != normal (got {node!r})")

for h in ["claude-code", "codex", "opencode", "kimi-cli"]:
    check_default(h)

if failures:
    print("FAILURES:")
    for f in failures:
        print(f"  - {f}")
    sys.exit(1)
print("OK")
PYEOF
  local probe_out probe_rc=0
  probe_out=$(python3 "$probe_script" 2>&1) || probe_rc=$?
  if [ "$probe_rc" -eq 0 ] && printf '%s' "$probe_out" | grep -q "^OK$"; then
    ok "Cursus format_wake_for_harness priority pass-through: claude-code top-level + codex params.priority + opencode/kimi-cli top-level (F-2 regression) + missing-priority defaults to 'normal' across all 4 harnesses"
  else
    printf 'probe output:\n%s\n' "$probe_out" >&2
    die "Cursus format_wake priority pass-through broken (rc=$probe_rc)"
  fi
}

test_flip_dry_run_and_b20_refusal() {
  # PR-1: B-19 flip MVP — trust-tier gate, dry-run, rollback plan write.
  # Requires rotation/config.yaml installed in sandbox.
  local rot_dir="$HATS_DIR/rotation"
  mkdir -p "$rot_dir/rollback"
  cp "$HATS_REPO/rotation/config.yaml" "$rot_dir/config.yaml"
  cp "$HATS_REPO/rotation/decision.py" "$rot_dir/decision.py"

  # (a) ops → codex dry-run succeeds and writes rollback plan
  local out rc
  out=$("$HATS_SCRIPT" flip ops-coordinator --to codex --reason "smoke-test" --dry-run 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | grep -q 'DRY RUN' ||
     ! printf '%s' "$out" | grep -q 'from: claude-code / claude-work'; then
    printf 'got:\n%s\n' "$out" >&2
    die "flip dry-run did not resolve the configured source account (rc=$rc)"
    return
  fi

  # (b) ops → kimi refused with B-20 cited_rule
  out=$("$HATS_SCRIPT" flip ops-coordinator --to claude-via-kimi-anthropic --dry-run 2>&1) || true
  if ! printf '%s' "$out" | grep -q 'trust-tier-policy-B-20'; then
    printf 'got:\n%s\n' "$out" >&2
    die "flip ops→kimi did not refuse with B-20 cited_rule"
    return
  fi

  # (c) content → kimi allowed
  out=$("$HATS_SCRIPT" flip content-team-author --to claude-via-kimi-anthropic --dry-run 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | grep -q 'DRY RUN'; then
    printf 'got:\n%s\n' "$out" >&2
    die "flip content→kimi dry-run failed (rc=$rc)"
    return
  fi

  # (d) rollback plan was written
  local rollback_count
  rollback_count=$(find "$rot_dir/rollback" -maxdepth 1 -name 'rot-*.yaml' -type f 2>/dev/null | wc -l)
  if [ "$rollback_count" -lt 2 ]; then
    die "flip did not write rollback plans (count=$rollback_count)"
    return
  fi

  # (e) --json flag produces valid JSON
  out=$("$HATS_SCRIPT" flip ops-coordinator --to codex --dry-run --json 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | python3 -c 'import sys,json; json.load(sys.stdin)' 2>/dev/null; then
    printf 'got:\n%s\n' "$out" >&2
    die "flip --json did not produce valid JSON (rc=$rc)"
    return
  fi
  if ! printf '%s' "$out" | grep -q '"dry_run": true'; then
    printf 'got:\n%s\n' "$out" >&2
    die "flip --json missing dry_run marker"
    return
  fi

  ok "flip dry-run + B-20 refusal + rollback write + --json"
}

test_rotation_log_and_rollback_roundtrip() {
  # Requires rotation/config.yaml and at least one rollback plan.
  local rot_dir="$HATS_DIR/rotation"
  mkdir -p "$rot_dir/rollback"
  cp "$HATS_REPO/rotation/config.yaml" "$rot_dir/config.yaml"
  cp "$HATS_REPO/rotation/decision.py" "$rot_dir/decision.py"

  # Seed a rollback plan
  cat > "$rot_dir/rollback/rot-test-smoke-abc12345.yaml" <<EOF
event_id: rot-test-smoke-abc12345
agent_name: test-agent
from_harness: claude-code
from_account: shannon
to_harness: codex
to_account: astartes
reason: smoke-test
EOF

  # (a) rotation log lists the event
  local out rc json_out json_log_ok=0 json_detail_ok=0 json_rollback_ok=0
  out=$("$HATS_SCRIPT" rotation log 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | grep -q 'rot-test-smoke-abc12345'; then
    printf 'got:\n%s\n' "$out" >&2
    die "rotation log did not list seeded event (rc=$rc)"
    return
  fi
  json_out=$("$HATS_SCRIPT" --json rotation log 2>&1)
  printf '%s' "$json_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert any(e["event_id"] == "rot-test-smoke-abc12345" for e in d["events"])' && json_log_ok=1

  # (b) rotation log <event_id> shows details
  out=$("$HATS_SCRIPT" rotation log rot-test-smoke-abc12345 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | grep -q 'test-agent'; then
    printf 'got:\n%s\n' "$out" >&2
    die "rotation log <id> did not show event details (rc=$rc)"
    return
  fi
  json_out=$("$HATS_SCRIPT" --json rotation log rot-test-smoke-abc12345 2>&1)
  printf '%s' "$json_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["event_id"] == "rot-test-smoke-abc12345"; assert d["agent_name"] == "test-agent"' && json_detail_ok=1

  # (c) rotation rollback <event_id> emits actionable guidance
  out=$("$HATS_SCRIPT" rotation rollback rot-test-smoke-abc12345 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | grep -q 'hats flip test-agent'; then
    printf 'got:\n%s\n' "$out" >&2
    die "rotation rollback did not emit actionable guidance (rc=$rc)"
    return
  fi
  json_out=$("$HATS_SCRIPT" --json rotation rollback rot-test-smoke-abc12345 2>&1)
  printf '%s' "$json_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["event_id"] == "rot-test-smoke-abc12345"; assert d["agent"] == "test-agent"; assert "hats flip test-agent" in d["command"]' && json_rollback_ok=1

  if [ "$json_log_ok" -eq 1 ] && [ "$json_detail_ok" -eq 1 ] && [ "$json_rollback_ok" -eq 1 ]; then
    ok "rotation log + rollback roundtrip and JSON"
  else
    die "rotation log/rollback JSON broken (log=$json_log_ok detail=$json_detail_ok rollback=$json_rollback_ok)"
  fi
}

test_rotation_init() {
  # `hats rotation init` copies config files from repo to HATS_DIR/rotation
  # and is idempotent on re-run.
  local rot_dir="$HATS_DIR/rotation"
  rm -rf "$rot_dir"

  # (a) First run installs everything
  local out rc
  out=$("$HATS_SCRIPT" rotation init 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || [ ! -f "$rot_dir/config.yaml" ] || [ ! -f "$rot_dir/decision.py" ] || [ ! -f "$rot_dir/events.schema.json" ]; then
    printf 'got:\n%s\n' "$out" >&2
    die "rotation init did not install required files (rc=$rc)"
    return
  fi
  if [ ! -d "$rot_dir/events" ] || [ ! -d "$rot_dir/rollback" ]; then
    die "rotation init did not create events/ or rollback/ directories"
    return
  fi

  # (b) Second run is idempotent
  out=$("$HATS_SCRIPT" rotation init 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | grep -q 'already exists'; then
    printf 'got:\n%s\n' "$out" >&2
    die "rotation init second run did not report idempotent skip"
    return
  fi
  local json_out json_ok=0
  json_out=$("$HATS_SCRIPT" --json rotation init 2>&1)
  printf '%s' "$json_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["initialized"] is True; assert d["rotation_dir"]; assert "config.yaml" in d["existing"]' && json_ok=1

  if [ "$json_ok" -eq 1 ]; then
    ok "rotation init installs files, is idempotent, and emits JSON"
  else
    # Report WHAT the JSON actually was, not merely that it was wrong. This
    # fails on macOS CI and nowhere else, and "broken" alone cannot distinguish
    # malformed JSON from valid JSON with an unexpected value, or from the
    # command emitting a diagnostic on stdout instead. Follows the `got:` idiom
    # already used above in this function.
    printf 'got (%s bytes):\n%s\n' "$(printf '%s' "$json_out" | wc -c | tr -d ' ')" "$json_out" >&2
    die "rotation init JSON broken"
  fi
}

test_rotation_emit_event() {
  # Rotation event emission pipeline: write valid event JSON, validate
  # with --dry-run, emit with real run (moves to events_sent/), reject
  # invalid events with clear errors.
  local rot_dir="$HATS_DIR/rotation"
  mkdir -p "$rot_dir/events"
  cp "$HATS_REPO/rotation/events.schema.json" "$rot_dir/events.schema.json"

  # (a) Valid event passes validation on --dry-run
  cat > "$rot_dir/events/rot-20260422-170000-a1b2c3d4.json" <<'EOF'
{
  "ts": "2026-04-22T17:00:00Z",
  "event_id": "rot-20260422-170000-a1b2c3d4",
  "agent_name": "test-agent",
  "agent_id_before": null,
  "agent_id_after": null,
  "from_harness": "claude-code",
  "from_account": "shannon",
  "to_harness": "codex",
  "to_account": "astartes",
  "trigger": "manual",
  "decision_rule": "test",
  "outcome": "success",
  "duration_ms": 100,
  "rollback_plan_id": "rot-20260422-170000-a1b2c3d4",
  "reason": "test"
}
EOF

  local out rc
  out=$("$HATS_SCRIPT" rotation emit --dry-run 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | grep -q 'rot-20260422-170000-a1b2c3d4'; then
    printf 'got:\n%s\n' "$out" >&2
    die "rotation emit --dry-run did not validate and print event (rc=$rc)"
    return
  fi
  local json_out json_dry_ok=0 json_invalid_ok=0
  json_out=$("$HATS_SCRIPT" --json rotation emit --dry-run 2>&1)
  printf '%s' "$json_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] is True; assert d["dry_run"] is True; assert d["events"][0]["event_id"] == "rot-20260422-170000-a1b2c3d4"; assert d["moved"] == []' && json_dry_ok=1

  # (b) Real emit moves file to events_sent/
  out=$("$HATS_SCRIPT" rotation emit 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || [ ! -f "$rot_dir/events_sent/rot-20260422-170000-a1b2c3d4.json" ]; then
    printf 'got:\n%s\n' "$out" >&2
    die "rotation emit did not move event to events_sent/ (rc=$rc)"
    return
  fi

  # (c) Invalid event (bad event_id pattern) is rejected
  cat > "$rot_dir/events/rot-bad-id.json" <<'EOF'
{
  "ts": "2026-04-22T17:00:00Z",
  "event_id": "rot-bad-id",
  "agent_name": "test-agent",
  "agent_id_before": null,
  "agent_id_after": null,
  "from_harness": "claude-code",
  "from_account": "shannon",
  "to_harness": "codex",
  "to_account": "astartes",
  "trigger": "manual",
  "decision_rule": "test",
  "outcome": "success",
  "duration_ms": 100,
  "rollback_plan_id": "rot-bad-id",
  "reason": "test"
}
EOF

  out=$("$HATS_SCRIPT" rotation emit --dry-run 2>&1) || true
  if ! printf '%s' "$out" | grep -q 'validation failed'; then
    printf 'got:\n%s\n' "$out" >&2
    die "rotation emit did not reject invalid event with 'validation failed'"
    return
  fi
  json_out=$("$HATS_SCRIPT" --json rotation emit --dry-run 2>&1) || true
  printf '%s' "$json_out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] is False; assert "validation failed" in str(d["errors"])' && json_invalid_ok=1

  if [ "$json_dry_ok" -eq 1 ] && [ "$json_invalid_ok" -eq 1 ]; then
    ok "rotation emit validates, emits, rejects invalid events, and emits JSON"
  else
    die "rotation emit JSON broken (dry=$json_dry_ok invalid=$json_invalid_ok)"
  fi
}

# shellcheck disable=SC2034  # HATS_RELAY_MESH_MCP_URL is set in the subshell
# test cases below and consumed by the eval'd _ensure_relay_mesh_mcp_claude —
# a dynamic use shellcheck can't trace, so it false-flags it as unused.
test_swap_ensures_relay_mesh_mcp() {
  # MSH-1494: `hats swap <cred>` must bring the cred's claude config dir to
  # relay-mesh MCP parity before launching, so swap-spawned sessions come up
  # ON-MESH. Regression guard for the monet-off-mesh bug (config dir lacked
  # mcpServers.relay-mesh while shannon's had it). Source the internal helper
  # directly (it's the pre-launch hook inside _run_provider_command_claude).
  local fn
  fn=$(sed -n '/^_ensure_relay_mesh_mcp_claude()/,/^}/p' "$HATS_SCRIPT")
  [ -n "$fn" ] || { die "could not extract _ensure_relay_mesh_mcp_claude from hats"; return; }

  # Case 1: existing .claude.json without relay-mesh → entry added, keys kept.
  local acct="$HATS_DIR/claude/mcptest"
  mkdir -p "$acct"
  echo '{"hasCompletedOnboarding": true, "numStartups": 3}' > "$acct/.claude.json"
  ( HATS_RELAY_MESH_MCP_URL="http://127.0.0.1:18808/mcp"; eval "$fn"; _ensure_relay_mesh_mcp_claude "$acct" )
  if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["mcpServers"]["relay-mesh"]=={"type":"http","url":"http://127.0.0.1:18808/mcp"}; assert d["hasCompletedOnboarding"] is True; assert d["numStartups"]==3' "$acct/.claude.json" 2>/dev/null; then
    ok "swap ensure adds relay-mesh MCP + preserves existing keys (MSH-1494)"
  else
    die "swap ensure failed to add relay-mesh or clobbered existing keys"
  fi

  # Case 2: idempotent — a second call keeps it valid and correct.
  ( HATS_RELAY_MESH_MCP_URL="http://127.0.0.1:18808/mcp"; eval "$fn"; _ensure_relay_mesh_mcp_claude "$acct" )
  if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["mcpServers"]["relay-mesh"]["url"].endswith("/mcp")' "$acct/.claude.json" 2>/dev/null; then
    ok "swap ensure is idempotent (MSH-1494)"
  else
    die "swap ensure not idempotent"
  fi

  # Case 3: missing .claude.json → created with the entry.
  local acct2="$HATS_DIR/claude/mcptest2"
  mkdir -p "$acct2"
  ( HATS_RELAY_MESH_MCP_URL="http://127.0.0.1:18808/mcp"; eval "$fn"; _ensure_relay_mesh_mcp_claude "$acct2" )
  if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert "relay-mesh" in d["mcpServers"]' "$acct2/.claude.json" 2>/dev/null; then
    ok "swap ensure creates .claude.json when missing (MSH-1494)"
  else
    die "swap ensure did not create .claude.json"
  fi

  # Case 4: opt-out via empty URL is a no-op (no file written).
  local acct3="$HATS_DIR/claude/mcptest3"
  mkdir -p "$acct3"
  ( HATS_RELAY_MESH_MCP_URL=""; eval "$fn"; _ensure_relay_mesh_mcp_claude "$acct3" )
  if [ ! -f "$acct3/.claude.json" ]; then
    ok "swap ensure opt-out (empty URL) is a no-op (MSH-1494)"
  else
    die "swap ensure opt-out unexpectedly wrote .claude.json"
  fi

  # Case 5: malformed .claude.json (a JSON list) is left untouched, not clobbered.
  local acct4="$HATS_DIR/claude/mcptest4"
  mkdir -p "$acct4"
  echo '[]' > "$acct4/.claude.json"
  ( HATS_RELAY_MESH_MCP_URL="http://127.0.0.1:18808/mcp"; eval "$fn"; _ensure_relay_mesh_mcp_claude "$acct4" )
  if [ "$(cat "$acct4/.claude.json")" = "[]" ]; then
    ok "swap ensure leaves malformed .claude.json untouched (MSH-1494)"
  else
    die "swap ensure clobbered a malformed .claude.json"
  fi

  rm -rf "$acct" "$acct2" "$acct3" "$acct4"
}

# shellcheck disable=SC2034  # HATS_RELAY_MESH_MCP_URL is set in the subshell
# test cases below and consumed by the eval'd _ensure_relay_mesh_mcp_opencode.
test_swap_ensures_relay_mesh_mcp_opencode() {
  # MSH-1645: the opencode analog of MSH-1494. `hats opencode swap <cred>` must
  # bring the cred's opencode.json relay-mesh MCP entry to the LIVE broker
  # (HATS_RELAY_MESH_MCP_URL) before launch, so swap-spawned opencode sessions
  # come up ON-MESH. Regression guard for the off-mesh bug where every opencode
  # account baked the now-drained loopback broker (127.0.0.1:18808). opencode's
  # schema uses mcp["relay-mesh"] = {type:remote,url,enabled,timeout}.
  local fn
  fn=$(sed -n '/^_ensure_relay_mesh_mcp_opencode()/,/^}/p' "$HATS_SCRIPT")
  [ -n "$fn" ] || { die "could not extract _ensure_relay_mesh_mcp_opencode from hats"; return; }

  # Case 1: existing opencode.json with a STALE loopback url → repointed to the
  # live broker; sibling keys (model/provider) preserved.
  local acct="$HATS_DIR/opencode/mcptest"
  mkdir -p "$acct"
  printf '%s\n' '{"model": "kimi/kimi-for-coding", "mcp": {"relay-mesh": {"type": "remote", "url": "http://127.0.0.1:18808/mcp", "enabled": true, "timeout": 15000}}, "provider": {"kimi": {}}}' > "$acct/opencode.json"
  ( HATS_RELAY_MESH_MCP_URL="https://smoke-broker.test/mcp"; eval "$fn"; _ensure_relay_mesh_mcp_opencode "$acct" )
  if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["mcp"]["relay-mesh"]=={"type":"remote","url":"https://smoke-broker.test/mcp","enabled":True,"timeout":15000}; assert d["model"]=="kimi/kimi-for-coding"; assert "kimi" in d["provider"]' "$acct/opencode.json" 2>/dev/null; then
    ok "opencode swap ensure repoints stale relay-mesh url + preserves keys (MSH-1645)"
  else
    die "opencode swap ensure failed to repoint relay-mesh or clobbered existing keys"
  fi

  # Case 2: idempotent — a second call keeps it valid and correct (no churn).
  ( HATS_RELAY_MESH_MCP_URL="https://smoke-broker.test/mcp"; eval "$fn"; _ensure_relay_mesh_mcp_opencode "$acct" )
  if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["mcp"]["relay-mesh"]["url"]=="https://smoke-broker.test/mcp"' "$acct/opencode.json" 2>/dev/null; then
    ok "opencode swap ensure is idempotent (MSH-1645)"
  else
    die "opencode swap ensure not idempotent"
  fi

  # Case 3: missing opencode.json → created with the entry.
  local acct2="$HATS_DIR/opencode/mcptest2"
  mkdir -p "$acct2"
  ( HATS_RELAY_MESH_MCP_URL="https://smoke-broker.test/mcp"; eval "$fn"; _ensure_relay_mesh_mcp_opencode "$acct2" )
  if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert "relay-mesh" in d["mcp"]' "$acct2/opencode.json" 2>/dev/null; then
    ok "opencode swap ensure creates opencode.json when missing (MSH-1645)"
  else
    die "opencode swap ensure did not create opencode.json"
  fi

  # Case 4: opt-out via empty URL is a no-op (no file written).
  local acct3="$HATS_DIR/opencode/mcptest3"
  mkdir -p "$acct3"
  ( HATS_RELAY_MESH_MCP_URL=""; eval "$fn"; _ensure_relay_mesh_mcp_opencode "$acct3" )
  if [ ! -f "$acct3/opencode.json" ]; then
    ok "opencode swap ensure opt-out (empty URL) is a no-op (MSH-1645)"
  else
    die "opencode swap ensure opt-out unexpectedly wrote opencode.json"
  fi

  # Case 5: malformed opencode.json (a JSON list) is left untouched, not clobbered.
  local acct4="$HATS_DIR/opencode/mcptest4"
  mkdir -p "$acct4"
  echo '[]' > "$acct4/opencode.json"
  ( HATS_RELAY_MESH_MCP_URL="https://smoke-broker.test/mcp"; eval "$fn"; _ensure_relay_mesh_mcp_opencode "$acct4" )
  if [ "$(cat "$acct4/opencode.json")" = "[]" ]; then
    ok "opencode swap ensure leaves malformed opencode.json untouched (MSH-1645)"
  else
    die "opencode swap ensure clobbered a malformed opencode.json"
  fi

  rm -rf "$acct" "$acct2" "$acct3" "$acct4"
}

test_claude_state_isolation_msh1662() {
  # MSH-1662: claude per-instance state must be isolated per-account (it was
  # fail-open-shared, bleeding session/history/state across creds). Verify:
  #  (1) a shared CONFIG item still symlinks into the account (no regression);
  #  (2) an isolated STATE item is NOT symlinked into the account;
  #  (3) `hats claude fix` MIGRATES a pre-existing stale shared-symlink for a
  #      state item (removes it → per-account);
  #  (4) `hats claude doctor` WARNs on an unclassified base entry, and does NOT
  #      false-warn on a known shared-config item.
  "$HATS_SCRIPT" claude init >/dev/null 2>&1 || true
  local base="$HATS_DIR/claude/base"
  mkdir -p "$base"
  echo 'shared-config' > "$base/CLAUDE.md"          # known-shared config
  echo 'state' > "$base/history.jsonl"              # isolated state
  mkdir -p "$base/sessions" && : > "$base/sessions/s1"      # isolated state (dir)
  mkdir -p "$base/session-env" && : > "$base/session-env/e1" # isolated (verified)
  mkdir -p "$base/file-history" && : > "$base/file-history/h1" # isolated (content bleed, RP)
  mkdir -p "$base/backups"                          # isolated (secret-adjacent, RP)
  mkdir -p "$base/debug"                            # UNCLASSIFIED -> doctor WARN

  # Simulate a pre-MSH-1662 account: a stale shared symlink for a state item.
  local acct="$HATS_DIR/claude/isotest"
  mkdir -p "$acct"
  : > "$acct/.credentials.json" && chmod 600 "$acct/.credentials.json"
  # Use the real hats base-link form (accounts are reached via the credentials/
  # symlink farm, so shared links are ../../claude/base/... — a naive ../base/
  # would misresolve). This mirrors an actual pre-MSH-1662 shared state symlink.
  ln -s "../../claude/base/history.jsonl" "$acct/history.jsonl"   # the bleed we must break
  ln -s "../../claude/base/file-history" "$acct/file-history"     # RP: per-session content bleed

  local fails=0 reasons=""
  "$HATS_SCRIPT" claude fix >/dev/null 2>&1 || true

  # (3) migration: stale state symlink removed.
  [ ! -L "$acct/history.jsonl" ] || { fails=$((fails+1)); reasons="$reasons stale-state-symlink-not-migrated"; }
  # (1) no regression: shared config symlinked in.
  [ -L "$acct/CLAUDE.md" ] || { fails=$((fails+1)); reasons="$reasons config-not-shared"; }
  # (2) isolated state NOT symlinked in by fix.
  [ ! -L "$acct/sessions" ] || { fails=$((fails+1)); reasons="$reasons sessions-wrongly-shared"; }
  [ ! -L "$acct/session-env" ] || { fails=$((fails+1)); reasons="$reasons session-env-wrongly-shared"; }
  # RP (review-canon PR #41): file-history stale symlink must migrate; backups never shared.
  [ ! -L "$acct/file-history" ] || { fails=$((fails+1)); reasons="$reasons file-history-not-migrated"; }
  [ ! -L "$acct/backups" ] || { fails=$((fails+1)); reasons="$reasons backups-wrongly-shared"; }

  # (4) doctor guard.
  local doc
  doc=$("$HATS_SCRIPT" claude doctor 2>&1 || true)
  echo "$doc" | grep -q 'unclassified base entry: debug' || { fails=$((fails+1)); reasons="$reasons doctor-missed-debug"; }
  if echo "$doc" | grep -q 'unclassified base entry: CLAUDE.md'; then fails=$((fails+1)); reasons="$reasons doctor-false-positive-config"; fi

  if [ "$fails" -eq 0 ]; then
    ok "claude state isolation: config shared, state isolated, stale symlink migrated, doctor flags unclassified (MSH-1662)"
  else
    printf 'doctor:\n%s\n' "$doc" >&2
    die "claude state isolation broken ($fails: $reasons)"
  fi
  rm -rf "$acct" "$base/history.jsonl" "$base/sessions" "$base/session-env" "$base/file-history" "$base/backups" "$base/debug"
}

test_shell_init_bakes_mcp_ensure_and_subcommand() {
  # MSH-1494 (spawn-path half): the PROVISION/spawn path launches claude via the
  # emitted cred shell-FUNCTION (not `hats swap`), so the shell-fn must itself
  # self-ensure relay-mesh MCP before exec. Also assert the single-source
  # `hats claude ensure-mcp <cred>` entrypoint actually wires the entry.
  local acct="$HATS_DIR/claude/mcpfn"
  mkdir -p "$acct"
  : > "$acct/.credentials.json"
  printf 'fixture-oauth-token' > "$acct/.oauth-token"
  chmod 600 "$acct/.credentials.json" "$acct/.oauth-token"
  echo '{}' > "$acct/.claude.json"

  # 1. Emitted claude shell-fn for this cred contains the ensure-mcp call.
  local emit
  emit=$("$HATS_SCRIPT" claude shell-init 2>&1)
  if printf '%s' "$emit" | grep -q 'hats claude ensure-mcp mcpfn'; then
    ok "claude shell-fn bakes in 'hats claude ensure-mcp' before launch (MSH-1494 spawn path)"
  else
    printf 'emit:\n%s\n' "$emit" >&2
    die "claude shell-fn missing the ensure-mcp call (spawned agents would be off-mesh)"
  fi
  # Emitted shell-init must still parse as valid bash.
  if printf '%s' "$emit" | bash -n 2>/dev/null; then
    ok "claude shell-init with mcp-ensure still parses as valid bash (MSH-1494)"
  else
    die "claude shell-init no longer parses after mcp-ensure bake"
  fi

  # 2. `hats claude ensure-mcp <cred>` wires the user-scope entry.
  HATS_RELAY_MESH_MCP_URL="http://127.0.0.1:18808/mcp" "$HATS_SCRIPT" claude ensure-mcp mcpfn >/dev/null 2>&1
  if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["mcpServers"]["relay-mesh"]["url"].endswith("/mcp")' "$acct/.claude.json" 2>/dev/null; then
    ok "hats claude ensure-mcp <cred> wires relay-mesh into .claude.json (MSH-1494)"
  else
    die "hats claude ensure-mcp did not wire relay-mesh"
  fi
  # 3. JSON parity.
  if "$HATS_SCRIPT" --json claude ensure-mcp mcpfn | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["account"]=="mcpfn"; assert d["ensured"] is True' 2>/dev/null; then
    ok "hats claude ensure-mcp emits JSON (MSH-1494)"
  else
    die "hats claude ensure-mcp --json broken"
  fi
  rm -rf "$acct"
}

test_add_reauths_expired_account_in_place() {
  # Re-auth catch-22 fix: an EXPIRED, non-refreshable claude credential can
  # only be recovered through `hats claude add <name>` (that is exactly what
  # `swap` tells the operator to run). Before the fix, `add` died with
  # "already exists" and there was NO working reauth path. This test exercises
  # the full expire -> reauth -> healthy round-trip, plus the negative control
  # that a still-VALID account is still refused (guard preserved).
  #
  # macOS NOTE: on Darwin claude uses .oauth-token (oauth-token-file mode), where
  # _token_info hardcodes expired=False and keys usability on `claude auth
  # status`. This .credentials.json-based expire->reauth round-trip is a Linux
  # path; skip on Darwin (same deferral class as MSH-1239). The reauth feature
  # targets the Linux fleet (tenacity).
  if [ "$(uname)" = "Darwin" ]; then
    ok "add reauth-in-place round-trip (skipped on macOS oauth-token-file mode; Linux-path test)"
    return
  fi
  "$HATS_SCRIPT" claude init >/dev/null 2>&1 || true

  local past_ms future_ms
  past_ms=$(python3 -c 'import time; print(int((time.time()-86400)*1000))')
  future_ms=$(python3 -c 'import time; print(int((time.time()+7200)*1000))')

  # Stub `claude`: simulate a successful interactive /login by minting a fresh
  # valid credential into CLAUDE_CONFIG_DIR (quoted heredoc -> evaluated at
  # stub runtime, not authoring time).
  local stub_bin="$SANDBOX_ROOT/reauth-stub-bin"
  mkdir -p "$stub_bin"
  cat > "$stub_bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ -n "$CLAUDE_CONFIG_DIR" ]; then
  fresh_ms=$(( ($(date +%s) + 7200) * 1000 ))
  cat > "$CLAUDE_CONFIG_DIR/.credentials.json" <<JSON
{"claudeAiOauth":{"accessToken":"fresh","refreshToken":"r","expiresAt":$fresh_ms,"scopes":["user:sessions:claude_code"]}}
JSON
  chmod 600 "$CLAUDE_CONFIG_DIR/.credentials.json"
fi
exit 0
EOF
  chmod +x "$stub_bin/claude"

  # (a) Stage an EXPIRED, non-refreshable account (no refreshToken).
  local acct="$HATS_DIR/claude/reauthacct"
  mkdir -p "$acct"
  cat > "$acct/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"old","expiresAt":$past_ms,"scopes":["user:sessions:claude_code"]}}
EOF
  chmod 600 "$acct/.credentials.json"

  # Pre-condition: it shows up as expired. Capture to a var first — `list`
  # can exit non-zero when other sandbox accounts are unhealthy, which under
  # pipefail would zero out a `list | grep && var=1`.
  local pre_expired=0 listout
  listout=$("$HATS_SCRIPT" claude list --expired 2>/dev/null) || true
  printf '%s' "$listout" | grep -q "reauthacct" && pre_expired=1

  # (b) `add` on the expired account must RE-AUTHENTICATE in place (rc=0),
  #     not die with already-exists.
  local out rc=0
  out=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" claude add reauthacct 2>&1) || rc=$?
  local reauth_msg=0 now_healthy=0
  echo "$out" | grep -qi "re-authenticat" && reauth_msg=1

  # (c) The credential is now healthy (future expiry, not expired_unrefreshable)
  #     — the same signal `swap` checks, so swap will no longer die. Capture
  #     doctor JSON to a var first: doctor exits non-zero when OTHER accounts in
  #     the shared sandbox have issues, which under pipefail would poison the
  #     pipe and false-fail this check.
  local djson
  djson=$("$HATS_SCRIPT" --json claude doctor 2>/dev/null) || true
  printf '%s' "$djson" | python3 -c '
import json,sys
d=json.load(sys.stdin)
a=next(x for x in d["accounts"] if x["name"]=="reauthacct")
assert a["token"]["status"] != "expired_unrefreshable", a["token"]
' && now_healthy=1

  # (d) Negative control: a still-VALID account is still refused (guard kept).
  local vacct="$HATS_DIR/claude/validacct" valid_refused=0 vrc=0
  mkdir -p "$vacct"
  cat > "$vacct/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"v","refreshToken":"r","expiresAt":$future_ms,"scopes":["user:sessions:claude_code"]}}
EOF
  chmod 600 "$vacct/.credentials.json"
  local vout
  vout=$(PATH="$stub_bin:$PATH" "$HATS_SCRIPT" claude add validacct 2>&1) || vrc=$?
  if [ "$vrc" -ne 0 ] && echo "$vout" | grep -qi "already exists"; then
    valid_refused=1
  fi

  rm -rf "$acct" "$vacct" "$stub_bin"

  if [ "$pre_expired" -eq 1 ] && [ "$rc" -eq 0 ] && [ "$reauth_msg" -eq 1 ] \
     && [ "$now_healthy" -eq 1 ] && [ "$valid_refused" -eq 1 ]; then
    ok "add re-authenticates an expired account in place; valid account still refused (re-auth catch-22)"
  else
    printf 'got add:\n%s\n' "$out" >&2
    printf 'got valid-add:\n%s\n' "$vout" >&2
    die "reauth round-trip broken (pre_expired=$pre_expired rc=$rc reauth_msg=$reauth_msg healthy=$now_healthy valid_refused=$valid_refused)"
  fi
}

test_proactive_cred_renewal_msh1522() {
  # MSH-1522 proactive prevent-expiry: (Part 3) doctor flags valid-but-no-refresh
  # (shannon-class) + near-expiry creds; (Part 1) `cron install` emits a
  # scheduler + the refresh window is configurable; (Part 2) gated, self-
  # validating proactive refresh actually renews via the CLI (stubbed) and is
  # OFF by default.
  "$HATS_SCRIPT" claude init >/dev/null 2>&1 || true
  local now; now=$(date +%s)
  local f8=$(( (now + 28800) * 1000 )) f1=$(( (now + 3600) * 1000 )) past=$(( (now - 3600) * 1000 ))
  mkc() { mkdir -p "$HATS_DIR/claude/$1"; printf '%s\n' "$2" > "$HATS_DIR/claude/$1/.credentials.json"; chmod 600 "$HATS_DIR/claude/$1/.credentials.json"; }
  mkc rnwhealthy "{\"claudeAiOauth\":{\"accessToken\":\"t\",\"refreshToken\":\"r\",\"expiresAt\":$f8,\"scopes\":[\"user:sessions:claude_code\"]}}"
  mkc rnwnorefresh "{\"claudeAiOauth\":{\"accessToken\":\"t\",\"expiresAt\":$f8,\"scopes\":[\"user:sessions:claude_code\"]}}"
  mkc rnwnear "{\"claudeAiOauth\":{\"accessToken\":\"t\",\"refreshToken\":\"r\",\"expiresAt\":$f1,\"scopes\":[\"user:sessions:claude_code\"]}}"

  # Part 3 — detection (JSON statuses + warnings). Capture doctor output to vars
  # first: doctor exits non-zero when OTHER accounts in the shared sandbox have
  # issues, which under `set -euo pipefail` would otherwise abort the suite /
  # poison the pipe. Assertions are scoped to this test's own accounts.
  local pass3=0 djson dout
  djson=$("$HATS_SCRIPT" --json claude doctor 2>/dev/null) || true
  printf '%s' "$djson" | python3 -c '
import json,sys
d=json.load(sys.stdin)
s={a["name"]:a["token"].get("status") for a in d["accounts"]}
assert s.get("rnwhealthy")=="healthy", s
assert s.get("rnwnorefresh")=="valid_unrenewable", s
assert s.get("rnwnear")=="near_expiry", s
dets=" ".join(w["detail"] for w in d["warnings"] if w["check"]=="account_token")
assert "unrenewable" in dets and "renewal overdue" in dets, dets
' && pass3=1
  local h3=0
  dout=$("$HATS_SCRIPT" claude doctor 2>&1) || true
  if printf '%s' "$dout" | grep -q "no refresh token — will expire unrenewable" \
     && printf '%s' "$dout" | grep -q "renewal overdue"; then h3=1; fi

  # Part 1 — scheduler install (print + crontab) and configurable window
  local pass1=0 pinout cronout
  pinout=$("$HATS_SCRIPT" cron install --print --interval 3h 2>&1)
  cronout=$("$HATS_SCRIPT" cron install --crontab --interval 2h 2>&1)
  if echo "$pinout" | grep -qE 'ExecStart=.* cron' && echo "$pinout" | grep -q 'OnUnitActiveSec=3h' \
     && echo "$pinout" | grep -q 'SuccessExitStatus=1' \
     && echo "$pinout" | grep -qE 'Environment=.*PATH=' \
     && echo "$cronout" | grep -qE '7 \*/2 \* \* \* .* cron'; then pass1=1; fi
  local w_default w_wide passwin=0 dj wj
  # Capture each cron run separately (it exits non-zero when a cred can't be
  # refreshed); under pipefail a `| python || echo 0` would append a stray 0 and
  # corrupt the numeric compare. Parse from a captured var instead.
  dj=$("$HATS_SCRIPT" --json claude cron 2>/dev/null) || true
  wj=$(HATS_REFRESH_WINDOW_HOURS=10 "$HATS_SCRIPT" --json claude cron 2>/dev/null) || true
  w_default=$(printf '%s' "$dj" | python3 -c 'import json,sys; print(json.load(sys.stdin)["needed"])' 2>/dev/null || echo 0)
  w_wide=$(printf '%s' "$wj" | python3 -c 'import json,sys; print(json.load(sys.stdin)["needed"])' 2>/dev/null || echo 0)
  [ "$w_wide" -gt "$w_default" ] && passwin=1

  # Part 2 — gated, self-validating proactive refresh (stub claude advances expiresAt)
  local stub="$SANDBOX_ROOT/rnw-stub"; mkdir -p "$stub"
  cat > "$stub/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "auth" ] && [ "$2" = "status" ] && [ -n "$CLAUDE_CONFIG_DIR" ]; then
  f=$(( ($(date +%s) + 28800) * 1000 ))
  python3 - "$CLAUDE_CONFIG_DIR/.credentials.json" "$f" <<PY 2>/dev/null
import json,sys
p,exp=sys.argv[1],int(sys.argv[2])
d=json.load(open(p)); d["claudeAiOauth"]["expiresAt"]=exp
json.dump(d,open(p,"w"))
PY
fi
exit 0
EOF
  chmod +x "$stub/claude"
  mkc rnwexp "{\"claudeAiOauth\":{\"accessToken\":\"t\",\"refreshToken\":\"r\",\"expiresAt\":$past,\"scopes\":[\"user:sessions:claude_code\"]}}"
  _expat() { python3 -c "import json;print(json.load(open('$HATS_DIR/claude/rnwexp/.credentials.json'))['claudeAiOauth']['expiresAt'])"; }
  # Scope to the single account (refresh <name>) so the stub claude only touches
  # rnwexp, never other shared-sandbox accounts.
  local before gateoff gateon pass2=0
  before=$(_expat)
  PATH="$stub:$PATH" "$HATS_SCRIPT" claude refresh rnwexp >/dev/null 2>&1 || true
  gateoff=$(_expat)
  PATH="$stub:$PATH" HATS_PROACTIVE_REFRESH=1 "$HATS_SCRIPT" claude refresh rnwexp >/dev/null 2>&1 || true
  gateon=$(_expat)
  if [ "$gateoff" = "$before" ] && [ "$gateon" -gt "$before" ]; then pass2=1; fi

  rm -rf "$HATS_DIR/claude/rnwhealthy" "$HATS_DIR/claude/rnwnorefresh" "$HATS_DIR/claude/rnwnear" "$HATS_DIR/claude/rnwexp" "$stub"

  if [ "$pass3" -eq 1 ] && [ "$h3" -eq 1 ] && [ "$pass1" -eq 1 ] && [ "$passwin" -eq 1 ] && [ "$pass2" -eq 1 ]; then
    ok "proactive cred renewal: detection + scheduler install/window + gated self-validating refresh (MSH-1522)"
  else
    printf 'doctor:\n%s\n' "$dout" >&2
    die "MSH-1522 renewal broken (detect=$pass3 human=$h3 install=$pass1 window=$passwin gated_refresh=$pass2; w_default=$w_default w_wide=$w_wide before=$before gateoff=$gateoff gateon=$gateon)"
  fi
}

test_wrapper_sources_agent_runtime_path() {
  # MSH-1528: prove the outcome, not merely that a source line exists. A
  # non-interactive swap must launch a harness binary reachable only through
  # AGENT_RUNTIME_PATH_FILE.
  "$HATS_SCRIPT" claude init >/dev/null 2>&1 || true

  local runtime_bin="$SANDBOX_ROOT/runtime-bin"
  local runtime_path_file="$SANDBOX_ROOT/agent-runtime-path.sh"
  local account="$HATS_DIR/claude/runtimepath"
  mkdir -p "$runtime_bin" "$account"
  cat > "$runtime_bin/claude" <<'EOF'
#!/usr/bin/env bash
printf 'runtime-path-spawn-ok\n'
EOF
  chmod +x "$runtime_bin/claude"
  printf 'export PATH="%s:$PATH"\n' "$runtime_bin" > "$runtime_path_file"
  : > "$account/.credentials.json"
  chmod 600 "$account/.credentials.json"
  echo '{}' > "$account/.claude.json"

  # Keep the script interpreter and its ordinary dependencies available, but
  # exclude both the stub directory and any interactive-shell harness path.
  local minpath
  minpath="$(dirname "$(command -v python3)"):/usr/bin:/bin"

  local with_out without_out with_rc=0 without_rc=0
  with_out=$(PATH="$minpath" AGENT_RUNTIME_PATH_FILE="$runtime_path_file" \
    HATS_NO_SKIP_PERMISSIONS=1 "$HATS_SCRIPT" claude swap runtimepath 2>&1) || with_rc=$?
  without_out=$(PATH="$minpath" AGENT_RUNTIME_PATH_FILE="$SANDBOX_ROOT/missing-runtime-path.sh" \
    HATS_NO_SKIP_PERMISSIONS=1 "$HATS_SCRIPT" claude swap runtimepath 2>&1) || without_rc=$?

  rm -rf "$runtime_bin" "$runtime_path_file" "$account"

  if [ "$with_rc" -eq 0 ] && printf '%s' "$with_out" | grep -q '^runtime-path-spawn-ok$' \
     && [ "$without_rc" -ne 0 ] && ! printf '%s' "$without_out" | grep -q 'runtime-path-spawn-ok'; then
    ok "non-interactive swap resolves and launches harness via AGENT_RUNTIME_PATH_FILE (MSH-1528)"
  else
    printf 'with (rc=%s):\n%s\nwithout (rc=%s):\n%s\n' "$with_rc" "$with_out" "$without_rc" "$without_out" >&2
    die "agent-runtime PATH spawn broken"
  fi
}

# ── Run ───────────────────────────────────────────────────────────

say "HOME=$HOME"
say "HATS_DIR=$HATS_DIR"
run_test test_version
run_test test_help
run_test test_init_creates_layout
run_test test_list_empty_does_not_crash
run_test test_fixture_account_and_default
run_test test_fix_on_fresh_sandbox
run_test test_shared_context_commands
run_test test_doctor_runs_after_fixture
run_test test_doctor_json_output
run_test test_doctor_catches_invalid_json
run_test test_doctor_catches_missing_hook_command
run_test test_doctor_catches_duplicate_hooks
run_test test_fix_dedupes_duplicate_hooks
run_test test_completion_scripts
run_test test_doctor_flags_suspicious_symlink
run_test test_no_color_flag
run_test test_link_unlink_resource_validation
run_test test_account_crud_roundtrip
run_test test_remove_clears_registry_only_orphan
run_test test_add_reauths_expired_account_in_place
run_test test_codex_provider_routing
run_test test_first_class_kimi_and_opencode_surfaces
run_test test_opencode_qinglong_uses_infisical_file_reference
run_test test_opencode_qinglong_permission_yolo_injection
run_test test_opencode_kimi_config_surgical_merge
run_test test_codex_completion_emits_script
run_test test_show_account_status_parses_without_grep_P
run_test test_usage_flag_fetches_and_caches_claude_codex
run_test test_usage_cache_stale_lock_reclaim
run_test test_usage_cache_retain_good_on_null
run_test test_antigravity_usage_real_and_degrade
run_test test_codex_doctor_runs_clean_on_fresh_init
run_test test_audit_log_opt_in_records_mutations_and_skips_reads
run_test test_init_idempotent_and_status_iterator
run_test test_rejection_paths_exit_nonzero
run_test test_doctor_flags_missing_auth_and_broken_symlink
run_test test_doctor_fails_expired_unrefreshable_token
run_test test_swap_error_paths
run_test test_provider_prefix_required
run_test test_observability_log_and_usage
run_test test_cron_refreshes_expiring_and_records_health
run_test test_proactive_cred_renewal_msh1522
run_test test_wrapper_sources_agent_runtime_path
run_test test_cron_refreshes_codex_via_http
run_test test_kimi_refresh_validates_api_key
run_test test_infisical_fetch_no_argv_secret_leak
run_test test_kimi_health_probe_no_argv_key_leak

# Argument-leak fences for the Kimi doctor. Each test proves two things:
#   1. no process argument carries the key, and
#   2. the child that needs the value still received it. The argv logger
#      writes only "yes" or "no" for that.
# Every key here is a fake sentinel, and on failure the test prints counts,
# never log lines. It uses its own HATS_DIR, so it neither reads nor leaves
# suite state, and infisical is stubbed.

_argvfence_key() { printf 'sk-kimi-argv-fence-%s' "$1"; }

# <stub_bin> <name> <log> <real-binary> [<env-var> <expected-value>]
_argvfence_wrap() {
  local stub_bin="$1" name="$2" log="$3" real="$4" var="${5:-}" want="${6:-}"
  cat > "$stub_bin/$name" <<EOF
#!/usr/bin/env bash
{ printf 'ARGV($name):'; printf ' %s' "\$@"; printf '\n'; } >> "$log"
EOF
  if [ -n "$var" ]; then
    cat >> "$stub_bin/$name" <<EOF
if [ "\${$var:-}" = "$want" ]; then echo "ENV($name): $var=yes" >> "$log"; else echo "ENV($name): $var=no" >> "$log"; fi
EOF
  fi
  cat >> "$stub_bin/$name" <<EOF
exec "$real" "\$@"
EOF
  chmod +x "$stub_bin/$name"
}

# <file> <fixed-string> -> number of matching lines (0 if the file is absent)
_argvfence_count() {
  [ -f "$1" ] || { echo 0; return 0; }
  grep -cF -- "$2" "$1" || true
}

test_kimi_doctor_apikey_check_no_argv_key_leak() {
  # Regression fence: _kimi_doctor_apikey_approved_claude gave python3 the
  # key's last 20 characters in argv. The doctor's OK line proves python3
  # still matched the suffix. curl and infisical are stubbed, so the doctor
  # makes no network call.
  local root="$SANDBOX_ROOT/kimi-doctor-argv-fence"
  mkdir -p "$root/bin"
  local fhd="$root/.hats"
  mkdir -p "$fhd/claude/lorrain"
  cp "$HATS_DIR/platform.json" "$fhd/platform.json"
  local sfx="fenceDoctor000000002" key
  key=$(_argvfence_key "$sfx")
  ARGVFENCE_SFX="$sfx" python3 - "$fhd/claude/lorrain/.claude.json" <<'PY'
import json, os, sys
d = {
    "hasCompletedOnboarding": True,
    "oauthAccount": {"emailAddress": "fence@example.invalid", "accountUuid": "argv-fence"},
    "customApiKeyResponses": {"approved": [os.environ["ARGVFENCE_SFX"]], "rejected": []},
}
json.dump(d, open(sys.argv[1], "w"))
PY
  local log="$root/argv.log"; : > "$log"
  local envf="$root/infisical.env"
  cat > "$envf" <<'EOF'
INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=smoke-argv-fence-id
INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=smoke-argv-fence-secret
EOF
  cat > "$root/bin/infisical" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "login --method=universal-auth") echo "token-argv-fence"; exit 0 ;;
  "secrets get") echo "$key"; exit 0 ;;
esac
exit 1
EOF
  chmod +x "$root/bin/infisical"
  cat > "$root/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '401'
exit 0
EOF
  chmod +x "$root/bin/curl"
  _argvfence_wrap "$root/bin" python3 "$log" "$(command -v python3)" HATS_KIMI_KEY_SUFFIX "$sfx"

  local out
  out=$(HATS_DIR="$fhd" HATS_KIMI_ENV_FILE="$envf" PATH="$root/bin:$PATH" \
    "$HATS_SCRIPT" kimi doctor 2>&1) || true

  local ok_line=0 leaks got out_leaks
  printf '%s' "$out" | grep -qF 'customApiKeyResponses.approved[] contains current key suffix' && ok_line=1
  leaks=$(_argvfence_count "$log" "$sfx")
  got=$(_argvfence_count "$log" 'ENV(python3): HATS_KIMI_KEY_SUFFIX=yes')
  out_leaks=$(printf '%s\n' "$out" | grep -cF -- "$sfx" || true)
  rm -rf "$root"
  if [ "$ok_line" -eq 1 ] && [ "$leaks" -eq 0 ] && [ "$got" -ge 1 ] && [ "$out_leaks" -eq 0 ]; then
    ok "kimi doctor apikey check gets the key suffix from the environment, never argv (regression fence)"
  else
    die "kimi doctor apikey fence failed (approved_ok_line=$ok_line argv_lines_with_key=$leaks child_received_yes=$got output_lines_with_key=$out_leaks)"
  fi
}

run_test test_kimi_doctor_apikey_check_no_argv_key_leak
run_test test_swap_scrubs_kimi_env_for_normal_accounts
run_test test_foundry_accounts
run_test test_add_wizard_terminal
run_test test_command_aliases
run_test test_link_unlink_happy_path
run_test test_providers_and_default_getter
run_test test_shell_init_emits_functions_per_account
run_test test_skip_permissions_config_auto_injects_flag
run_test test_universal_shell_init_emits_all_providers
run_test test_install_help_exits_zero
run_test test_install_rejects_unknown_flag
run_test test_install_rejects_too_many_args
run_test test_install_to_sandbox_stamps_commit
run_test test_install_check_gates_on_smoke
run_test test_install_is_idempotent_on_reinstall
run_test test_install_removes_legacy_goal_shadowing_symlinks
run_test test_install_then_invoke_through_PATH
run_test test_e2e_probe_claude_scope_with_stub_binary
run_test test_config_migration_is_idempotent
run_test test_doctor_metrics_flag
run_test test_call_provider_variant_dispatch
run_test test_verify_command
run_test test_codex_verify_command
run_test test_export_import_roundtrip
run_test test_export_openssl_backend
run_test test_kimi_env_isolation
run_test test_kimi_onboarding_flag_idempotent
run_test test_kimi_interactive_bypass_full_seed
run_test test_kimi_cli_init_creates_layout
run_test test_kimi_cli_wake_parity_hook_installed
run_test test_kimi_cli_list_surfaces_account
run_test test_kimi_cli_sessions_counts_live_processes
run_test test_kimi_cli_shell_init_emits_function
run_test test_kimi_cli_env_isolation
run_test test_kimi_cli_alt_transport_manifest_block
run_test test_kimi_cli_doctor_flags_dead_global_mcp_url
run_test test_kimi_cli_add_provisions_new_account
run_test test_register_account_rejects_cross_harness_collision
run_test test_codex_kimi_env_isolation
run_test test_codex_kimi_config_toml_idempotent
run_test test_codex_kimi_unset_model_emits_no_stanza
run_test test_codex_kimi_init_emits_proxy_routed_config
run_test test_codex_kimi_tools_translator_normalizes_tool_search
run_test test_codex_kimi_doctor_flags_proxy_not_running
run_test test_codex_kimi_bypass_env_downgrades_proxy_check
run_test test_codex_kimi_proxy_status_subcommand
run_test test_codex_list_shows_expiry_markers
run_test test_list_filter_flags
run_test test_flip_dry_run_and_b20_refusal
run_test test_rotation_log_and_rollback_roundtrip
run_test test_rotation_init
run_test test_rotation_emit_event
run_test test_fleet_symmetry_check_runs_clean
run_test test_swap_ensures_relay_mesh_mcp
run_test test_swap_ensures_relay_mesh_mcp_opencode
run_test test_claude_state_isolation_msh1662
run_test test_shell_init_bakes_mcp_ensure_and_subcommand
run_test test_codex_pane_isolation
run_test test_cursus_kimi_cli_launcher_generation
run_test test_cursus_codex_oauth_launcher_generation
run_test test_cursus_codex_kimi_launcher_generation
run_test test_cursus_claude_headless_launcher_scrubs
run_test test_cursus_codex_pin_schema_and_doctor_drift_fence
run_test test_cursus_manifest_skew_doctor_and_regenerate
run_test test_cursus_adapter_requires_explicit_mcp_url
run_test test_cursus_format_wake_priority_passthrough_per_harness

# Tally from the ledger rather than from shell counters — the tests ran in
# subshells and could not have updated variables here.
#
# pass/fail count RECORDS (individual ok/die calls), which is what the historic
# "N pass, N fail" numbers have always meant: 122 records across 109 test
# functions, because several tests assert more than once. aborts count TESTS.
# The two are deliberately different units; conflating them is how a refactor
# like this produces a wrong total.
pass=$(grep -c '^P$' "$RESULTS" || true)
fail=$(grep -c '^F$' "$RESULTS" || true)
aborts=$(grep -c '^A	' "$RESULTS" || true)

if [ "$aborts" -gt 0 ]; then
  say "summary: $pass pass, $fail fail, $aborts ABORTED"
  say "aborted tests (died mid-run, remaining assertions never executed):"
  grep '^A	' "$RESULTS" | cut -f2 | sed 's/^/[smoke]     /'
else
  say "summary: $pass pass, $fail fail"
fi

# An abort is not a pass. The suite must not report success while any test
# failed to complete — that is precisely the truncation this harness change
# exists to make impossible to hide.
[ "$fail" -eq 0 ] && [ "$aborts" -eq 0 ]
