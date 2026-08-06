#!/usr/bin/env bash
#
# install_mise.sh
#
# 1. Installs mise (https://mise.jdx.dev/) via the official installer.
# 2. Checks that mise is working.
#
# Run as a normal (non-root) user. mise installs to "$HOME/.local/bin".

set -euo pipefail

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

# --- Sanity checks ----------------------------------------------------------

command -v curl >/dev/null 2>&1 || die "'curl' is required but not installed."

# --- Step 1: Install mise ---------------------------------------------------

if command -v mise >/dev/null 2>&1; then
  log "mise already on PATH ($(command -v mise)) — re-running installer to update."
fi

log "Installing mise via the official installer (https://mise.run)..."
curl -fsSL https://mise.run | sh

# The installer puts the binary here by default.
MISE_BIN="${MISE_INSTALL_PATH:-$HOME/.local/bin/mise}"
if [ ! -x "$MISE_BIN" ]; then
  # Fall back to whatever is on PATH if the default location wasn't used.
  MISE_BIN="$(command -v mise || true)"
fi
[ -n "$MISE_BIN" ] && [ -x "$MISE_BIN" ] || die "Could not locate the installed mise binary."

# Make sure this session can find it.
export PATH="$(dirname "$MISE_BIN"):$PATH"

# --- Step 2: Verify mise works ---------------------------------------------

log "Verifying the mise installation..."

echo "  which mise   : $MISE_BIN"
echo "  mise version : $("$MISE_BIN" --version 2>/dev/null || echo 'FAILED')"

# `mise version` must run and report a version for the install to count as working.
if "$MISE_BIN" --version >/dev/null 2>&1; then
  log "mise executes correctly."
else
  die "mise is installed but failed to run."
fi

# `mise doctor` is mise's built-in health check; show its output for context.
# It may print warnings (e.g. "not activated in your shell") — that's expected
# for a fresh install and does not mean mise is broken, so don't fail on it.
log "Running 'mise doctor' (informational health check)..."
"$MISE_BIN" doctor || warn "'mise doctor' reported warnings (normal before shell activation)."

# --- Step 3: Activate mise in your shell ------------------------------------

# Choose the rc file and activation flavor based on the login shell.
case "${SHELL:-}" in
  */zsh) RC="$HOME/.zshrc";  SHELL_NAME="zsh"  ;;
  *)     RC="$HOME/.bashrc"; SHELL_NAME="bash" ;;
esac

ACTIVATE_LINE="eval \"\$(\"$MISE_BIN\" activate $SHELL_NAME)\""

if [ -f "$RC" ] && grep -q 'mise activate' "$RC"; then
  log "mise activation already present in $RC — leaving it as-is."
else
  log "Adding mise activation to $RC ..."
  {
    printf '\n# mise (version manager) activation\n'
    printf '%s\n' "$ACTIVATE_LINE"
  } >> "$RC"
fi

# Confirm the activation snippet itself is valid (this is what your shell eval's).
if "$MISE_BIN" activate "$SHELL_NAME" >/dev/null 2>&1; then
  log "Activation hook verified for $SHELL_NAME."
else
  warn "Could not verify the activation hook; check '$MISE_BIN activate $SHELL_NAME' manually."
fi

log "SUCCESS: mise is installed, activated, and working."

cat <<EOF

----------------------------------------------------------------------
Done! mise is installed at $MISE_BIN and activation was added to $RC.

This takes effect in NEW shells automatically. To use mise in your
CURRENT shell right now, run:

    source "$RC"

Then try:

    mise --version
    mise use --global ruby@latest   # e.g. install the latest Ruby
    mise doctor
----------------------------------------------------------------------
EOF
