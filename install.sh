#!/usr/bin/env bash
# Install hats to ~/.local/bin/
#
# Usage:
#   ./install.sh [install_dir]          # install to <install_dir> (default ~/.local/bin)
#   ./install.sh --check                # run tests/smoke.sh without installing
#   ./install.sh --check [install_dir]  # run smoke first; install only if tests pass
set -euo pipefail

CHECK=0
INSTALL_DIR=""
for arg in "$@"; do
  case "$arg" in
    --check) CHECK=1 ;;
    -h|--help)
      sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*) echo "Unknown flag: $arg" >&2; exit 2 ;;
    *)
      [ -n "$INSTALL_DIR" ] && { echo "Too many arguments" >&2; exit 2; }
      INSTALL_DIR="$arg"
      ;;
  esac
done
INSTALL_DIR="${INSTALL_DIR:-$HOME/.local/bin}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Parse --check etc. already done above. COMMIT comes from `git rev-parse` and
# is interpolated into a sed replacement expression below; constrain it to
# hex-only so that a tampered-git scenario (packed-refs, unusual HEAD) can't
# inject sed metacharacters (`/`, `&`, newline).

# Pre-install smoke check: run the test suite before overwriting the installed
# binary. Useful for CI or operators who want a safety gate on source changes.
if [ "$CHECK" -eq 1 ]; then
  smoke="$SCRIPT_DIR/tests/smoke.sh"
  [ -x "$smoke" ] || { echo "tests/smoke.sh missing or non-executable" >&2; exit 1; }
  echo "Running pre-install smoke check..."
  if ! "$smoke"; then
    echo "Smoke check failed — aborting install." >&2
    exit 1
  fi
  echo "Smoke check passed."
  echo
fi

mkdir -p "$INSTALL_DIR"
INSTALL_DIR="$(cd "$INSTALL_DIR" && pwd -P)"
if [ -d "$INSTALL_DIR/hats" ]; then
  echo "Install target is a directory: $INSTALL_DIR/hats" >&2
  exit 1
fi

# Stamp the commit hash into the installed copy
COMMIT=$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || echo "unknown")
if ! [[ "$COMMIT" =~ ^[0-9a-f]+$|^unknown$ ]]; then
  COMMIT="unknown"
fi

# Stage the executable in the install directory and publish it after its assets.
staged=$(mktemp "$INSTALL_DIR/hats.tmp.XXXXXX")
trap 'rm -f -- "$staged"' EXIT
sed "s/^COMMIT=\"dev\"$/COMMIT=\"$COMMIT\"/" "$SCRIPT_DIR/hats" > "$staged"
chmod 755 "$staged"

HATS_RUNTIME_DIR="${HATS_DIR:-$HOME/.hats}"
INSTALLED_ASSETS="$INSTALL_DIR/share/hats"

install_asset() (
  local source="$1" destination="$2"
  [ -f "$source" ] || return 0
  if [ -d "$destination" ]; then
    echo "Install target is a directory: $destination" >&2
    return 1
  fi
  mkdir -p "$(dirname "$destination")"
  local temporary
  temporary=$(mktemp "$destination.tmp.XXXXXX")
  trap 'rm -f -- "$temporary"' EXIT
  cp -p "$source" "$temporary"
  mv -f -- "$temporary" "$destination"
)

# Keep helpers at the paths the installed CLI resolves. Explicit file copies
# also replace old helper versions correctly when reinstalling.
for asset in config.yaml decision.py emit_event.py events.schema.json pool_status.py; do
  install_asset "$SCRIPT_DIR/rotation/$asset" "$INSTALL_DIR/rotation/$asset"
done
install_asset "$SCRIPT_DIR/scripts/cursus-headless-adapter.py" "$INSTALL_DIR/scripts/cursus-headless-adapter.py"
install_asset "$SCRIPT_DIR/share/codex/cursus-codex-app-server-schema.json" \
  "$INSTALL_DIR/share/codex/cursus-codex-app-server-schema.json"

remove_legacy_managed_symlink() {
  local path="$1"
  local expected_suffix="$2"
  local label="$3"
  if [ ! -L "$path" ]; then
    return
  fi
  local target
  target=$(readlink "$path" || true)
  case "$target" in
    *"$expected_suffix")
      rm -f "$path"
      echo "Removed legacy hats-managed $label: $path"
      ;;
  esac
}

# Claude Code now owns native /goal. Remove only the old hats-managed symlinks
# so runtime command discovery cannot shadow official harness behavior.
remove_legacy_managed_symlink \
  "$HATS_RUNTIME_DIR/shared/skills/goal" \
  "/share/skills/goal" \
  "skill /goal"

# Keep packaged skills and prompts available after the checkout moves.
# Existing local overrides take priority over the packaged copies.
link_installed_asset() {
  local source="$1" destination="$2" legacy_suffix="$3"
  if [ -L "$destination" ]; then
    case "$(readlink "$destination")" in
      "$source"|*"$legacy_suffix") ;;
      *) return 0 ;;
    esac
  elif [ -e "$destination" ]; then
    return 0
  fi
  ln -sfn "$source" "$destination"
}

if [ -d "$SCRIPT_DIR/share/skills" ]; then
  mkdir -p "$HATS_RUNTIME_DIR/shared/skills"
  for skill_dir in "$SCRIPT_DIR/share/skills"/*/; do
    [ -d "$skill_dir" ] || continue
    skill_name=$(basename "$skill_dir")
    installed_skill="$INSTALLED_ASSETS/skills/$skill_name"
    mkdir -p "$installed_skill"
    cp -R "$skill_dir." "$installed_skill"
    link_installed_asset "$installed_skill" \
      "$HATS_RUNTIME_DIR/shared/skills/$skill_name" "/share/skills/$skill_name"
  done
fi

prompts_dir="$HATS_RUNTIME_DIR/codex/base/prompts"
remove_legacy_managed_symlink \
  "$prompts_dir/goal.md" \
  "/share/prompts/goal.md" \
  "codex prompt /goal"
if [ -d "$SCRIPT_DIR/share/prompts" ]; then
  mkdir -p "$prompts_dir"
  for prompt_file in "$SCRIPT_DIR/share/prompts"/*.md; do
    [ -f "$prompt_file" ] || continue
    prompt_name=$(basename "$prompt_file")
    installed_prompt="$INSTALLED_ASSETS/prompts/$prompt_name"
    install_asset "$prompt_file" "$installed_prompt"
    link_installed_asset "$installed_prompt" "$prompts_dir/$prompt_name" "/share/prompts/$prompt_name"
  done
fi

# Optional Codex provider adapter.
if [ -d "$SCRIPT_DIR/share/codex" ]; then
  share_codex_dir="$HATS_RUNTIME_DIR/share/codex"
  for f in "$SCRIPT_DIR/share/codex"/*.py; do
    [ -f "$f" ] || continue
    install_asset "$f" "$share_codex_dir/$(basename "$f")"
  done
fi

# Optional Kimi CLI hooks.
if [ -d "$SCRIPT_DIR/share/kimi-cli" ]; then
  share_kimi_cli_dir="$HATS_RUNTIME_DIR/share/kimi-cli"
  for f in "$SCRIPT_DIR/share/kimi-cli"/*.sh; do
    [ -f "$f" ] || continue
    install_asset "$f" "$share_kimi_cli_dir/$(basename "$f")"
  done
fi

# Repair missing Claude resource links on upgrades.
provider_root="$HATS_RUNTIME_DIR/claude"
if [ -d "$provider_root" ]; then
  for acct_dir in "$provider_root"/*/; do
    [ -d "$acct_dir" ] || continue
    acct_name=$(basename "${acct_dir%/}")
    [ "$acct_name" = "base" ] && continue
    for resource in skills plugins; do
      target="$acct_dir$resource"
      if [ -L "$target" ]; then
        continue   # already symlinked
      elif [ -e "$target" ]; then
        echo "Skipping $acct_name/$resource because it is a local override."
        continue
      fi
      ln -sfn "../base/$resource" "$target"
      echo "Restored $acct_name/$resource → ../base/$resource"
    done
  done
fi

mv -f -- "$staged" "$INSTALL_DIR/hats"
echo "Installed hats to $INSTALL_DIR/hats"

if ! printf '%s\n' "$PATH" | tr ':' '\n' | grep -Fqx -- "$INSTALL_DIR"; then
  echo ""
  echo "Warning: $INSTALL_DIR is not in your PATH."
  echo "Add this to your shell config:"
  echo "  export PATH=\"$INSTALL_DIR:\$PATH\""
fi

echo ""
echo "Get started with hats add."
