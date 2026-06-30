#!/usr/bin/env bash
#
# uninstall-ruby-mise.sh — reverse of install-ruby.sh.
#
# Removes Ruby (installed via mise) and mise itself, plus the shell-config
# activation line. Works whether mise was installed by install-ruby.sh or
# was already present on the system before that.
#
# Safe to run repeatedly: every step checks before acting (idempotent), and
# it never fails just because something is already gone.

set -uo pipefail   # NOTE: deliberately no '-e' -- we want to keep cleaning
                   # up even if an individual step finds nothing to do.

# Make a mise installed in the default location reachable for this session.
export PATH="${MISE_INSTALL_PATH:-$HOME/.local/bin}:$PATH"

MISE_BIN="$(command -v mise 2>/dev/null || true)"

# --- 1. Uninstall Ruby via mise (if mise is still available) --------------
if [ -n "$MISE_BIN" ]; then
  echo "==> mise found at $MISE_BIN"

  if mise ls ruby >/dev/null 2>&1 && [ -n "$(mise ls ruby 2>/dev/null)" ]; then
    echo "==> Uninstalling all Ruby versions managed by mise..."
    # --all removes every installed version; fall back for older mise.
    mise uninstall --all ruby 2>/dev/null || mise uninstall ruby 2>/dev/null || true
  else
    echo "==> No mise-managed Ruby versions to uninstall."
  fi

  echo "==> Removing Ruby from mise global config (if present)..."
  # mise renamed 'rm' -> 'unuse' across versions; try both.
  mise unuse --global ruby 2>/dev/null \
    || mise rm --global ruby 2>/dev/null \
    || true
else
  echo "==> mise not on PATH; skipping mise-driven Ruby uninstall."
fi

# --- 2. Remove mise itself ------------------------------------------------
# 'mise implode' is unreliable non-interactively (it waits for a y/n prompt
# that can't be answered without a TTY, then silently does nothing), so we
# delete the well-known locations directly. This covers both an install-script
# install and a pre-existing one, since both use these default paths.
echo "==> Removing mise files..."
MISE_PATHS=(
  "${MISE_INSTALL_PATH:-$HOME/.local/bin}/mise"
  "$HOME/.local/bin/mise"
  "$HOME/.config/mise"
  "$HOME/.local/share/mise"
  "$HOME/.local/state/mise"
  "$HOME/.cache/mise"
)

# De-duplicate paths, then remove each if it exists.
declare -A seen=()
for p in "${MISE_PATHS[@]}"; do
  [ -n "${seen[$p]:-}" ] && continue
  seen[$p]=1
  if [ -e "$p" ]; then
    rm -rf "$p" && echo "    removed: $p"
  else
    echo "    not present: $p"
  fi
done

# Drop any cached lookup of the now-deleted binary in this shell.
hash -r 2>/dev/null || true

# --- 3. Comment out the activation line in shell config files -------------
# install-ruby.sh adds it to ~/.bashrc, but a pre-existing mise (or its own
# installer) may have put it in other rc files, so check the common ones.
echo "==> Disabling mise activation in shell config..."
RC_FILES=(
  "$HOME/.bashrc"
  "$HOME/.bash_profile"
  "$HOME/.profile"
  "$HOME/.zshrc"
)
STAMP="$(date +%Y-%m-%d 2>/dev/null || echo uninstall)"

for rc in "${RC_FILES[@]}"; do
  [ -f "$rc" ] || continue
  # Match any uncommented line that activates mise, e.g.
  #   eval "$(mise activate bash)"
  #   eval "$(~/.local/bin/mise activate zsh)"
  if grep -Eq '^[[:space:]]*[^#].*mise activate' "$rc"; then
    cp -p "$rc" "$rc.bak.$STAMP"
    # Prefix matching active lines with '# ' to disable them.
    sed -i -E 's|^([[:space:]]*)([^#].*mise activate.*)$|\1# \2  # disabled by uninstall-ruby-mise.sh '"$STAMP"'|' "$rc"
    echo "    disabled mise activation in $rc (backup: $rc.bak.$STAMP)"
  else
    echo "    no active mise activation in $rc"
  fi
done

# --- 4. Verify ------------------------------------------------------------
echo "==> Verifying removal..."
hash -r 2>/dev/null || true
if command -v mise >/dev/null 2>&1; then
  echo "WARNING: 'mise' is still resolvable at $(command -v mise)." >&2
  echo "         It may be installed somewhere outside the default paths." >&2
  exit 1
fi
if command -v ruby >/dev/null 2>&1; then
  echo "NOTE: a 'ruby' is still on PATH at $(command -v ruby)" >&2
  echo "      (this is a system/other Ruby, not the mise-managed one)."
fi

echo "==> Done. mise and the mise-managed Ruby have been removed."
echo "    Open a new shell (or 'source' your rc file) for PATH changes to take effect."
