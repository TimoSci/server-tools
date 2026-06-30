#!/usr/bin/env bash
#
# install-ruby.sh — install mise, install build dependencies, then use mise
# to install the latest Ruby and verify it works.
#
# Safe to run repeatedly: every step checks before acting (idempotent).

set -euo pipefail

# --- 0. Install Ruby build dependencies (Debian/Ubuntu) -------------------
# Building Ruby from source needs a C toolchain and a few -dev headers.
install_deps() {
  if ! command -v apt-get >/dev/null 2>&1; then
    echo "==> apt-get not found; skipping automatic dependency install."
    echo "    Make sure a C toolchain and Ruby build headers are present."
    return 0
  fi

  # Decide how (or whether) we can run apt-get non-interactively.
  local SUDO=""
  if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
  elif sudo -n true 2>/dev/null; then
    SUDO="sudo -n"
  else
    echo "==> WARNING: not root and no passwordless sudo available." >&2
    echo "    Skipping build-dependency install. If the Ruby build fails," >&2
    echo "    install these manually, then re-run:" >&2
    echo "      sudo apt-get install -y build-essential libssl-dev libyaml-dev \\" >&2
    echo "        zlib1g-dev libffi-dev libreadline-dev libgmp-dev autoconf" >&2
    return 0
  fi

  echo "==> Ensuring Ruby build dependencies are installed..."
  $SUDO apt-get update -qq
  $SUDO apt-get install -y --no-install-recommends \
    build-essential \
    curl \
    libssl-dev \
    libyaml-dev \
    zlib1g-dev \
    libffi-dev \
    libreadline-dev \
    libgmp-dev \
    autoconf
}

install_deps

# --- 1. Install mise (if not already installed) ---------------------------
if command -v mise >/dev/null 2>&1; then
  echo "==> mise is already installed: $(mise --version)"
else
  echo "==> Installing mise..."
  curl -fsSL https://mise.run | sh
fi

# Make mise available in THIS script's shell session.
export PATH="${MISE_INSTALL_PATH:-$HOME/.local/bin}:$PATH"

if ! command -v mise >/dev/null 2>&1; then
  echo "ERROR: mise was installed but is not on PATH." >&2
  echo "       Expected it at \$HOME/.local/bin/mise" >&2
  exit 1
fi

# Activate mise so the shims/PATH are set up for this session.
eval "$(mise activate bash)"
echo "==> Using $(mise --version)"

# --- 2. Add mise activation to ~/.bashrc (only once) ---------------------
BASHRC="$HOME/.bashrc"
ACTIVATE_LINE='eval "$(mise activate bash)"'
if [ -f "$BASHRC" ] && grep -qF 'mise activate bash' "$BASHRC"; then
  echo "==> mise activation already present in $BASHRC"
else
  echo "==> Adding mise activation to $BASHRC"
  {
    echo ""
    echo "# Activate mise (added by install-ruby.sh)"
    echo "$ACTIVATE_LINE"
  } >> "$BASHRC"
fi

# --- 3. Install the latest Ruby ------------------------------------------
echo "==> Installing the latest version of Ruby (this can take a while)..."
mise use --global ruby@latest

# Refresh shims/PATH for the check below.
eval "$(mise activate bash)"
mise reshim 2>/dev/null || true

# --- 4. Check that Ruby works --------------------------------------------
echo "==> Verifying Ruby..."
if mise exec ruby@latest -- ruby --version; then
  mise exec ruby@latest -- ruby -e 'puts "Ruby is working! 1 + 1 = #{1 + 1}"'
  echo "==> Success."
else
  echo "ERROR: Ruby does not appear to be working." >&2
  exit 1
fi

cat <<'EOF'

Done. mise activation has been added to ~/.bashrc, so Ruby will be available
in new terminals automatically. To use it right now in this shell, run:

    eval "$(mise activate bash)"
    ruby --version
EOF
