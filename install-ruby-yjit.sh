#!/usr/bin/env bash
#
# install-ruby-yjit.sh — user-level Ruby install with YJIT.
#
# Installs the latest Ruby FOR THE CURRENT USER (via mise), built from source
# with the Rust-based YJIT compiler enabled.
#
# Only the build-dependency step needs root, so it uses `sudo` for apt-get
# only; mise and Ruby are installed entirely under your own $HOME. Run this as
# your normal user (NOT as root / not the whole thing under sudo), so mise and
# Ruby land in your account rather than root's.
#
# Safe to run repeatedly (idempotent).

set -euo pipefail

# --- 0. Refuse to run as root --------------------------------------------
# Running the whole script as root would install mise+Ruby for root, which is
# the opposite of what this script is for.
if [ "$(id -u)" -eq 0 ]; then
  echo "ERROR: don't run this as root -- it installs Ruby for your user." >&2
  echo "       Run it as your normal user; it will call sudo only for the" >&2
  echo "       apt-get build-dependency step." >&2
  exit 1
fi

# --- 1. Install Ruby build dependencies (incl. rustc) via sudo -----------
# These are system packages, so this is the one part that needs root.
# It is skipped automatically when everything is already installed, and can
# be force-skipped with SKIP_DEPS=1 (e.g. if you installed them by hand).
DEPS=(
  build-essential
  curl
  libssl-dev
  libyaml-dev
  zlib1g-dev
  libffi-dev
  libreadline-dev
  libgmp-dev
  autoconf
  rustc
)

deps_missing() {
  # Echoes the packages that are NOT currently installed.
  local pkg missing=()
  for pkg in "${DEPS[@]}"; do
    if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed"; then
      missing+=("$pkg")
    fi
  done
  echo "${missing[*]}"
}

if [ "${SKIP_DEPS:-0}" = "1" ]; then
  echo "==> SKIP_DEPS=1 set; skipping build-dependency install."
elif ! command -v apt-get >/dev/null 2>&1; then
  echo "ERROR: apt-get not found. This script targets Debian/Ubuntu." >&2
  echo "       Install build-essential, the Ruby -dev headers, and rustc" >&2
  echo "       manually, then re-run with SKIP_DEPS=1." >&2
  exit 1
else
  MISSING="$(deps_missing)"
  if [ -z "$MISSING" ]; then
    echo "==> All build dependencies already installed; no sudo needed."
  else
    echo "==> Installing missing build dependencies (sudo required): $MISSING"
    if ! sudo -v; then
      echo "ERROR: could not obtain sudo privileges to install build deps." >&2
      echo "       Install them yourself in a real terminal, then re-run" >&2
      echo "       this script (it will then skip the sudo step):" >&2
      echo "         sudo apt-get install -y ${DEPS[*]}" >&2
      exit 1
    fi
    sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
    # shellcheck disable=SC2086
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $MISSING
  fi
fi

# Confirm rustc is available -- YJIT needs it at build time.
if ! command -v rustc >/dev/null 2>&1; then
  echo "ERROR: rustc was requested but is not on PATH after install." >&2
  exit 1
fi
echo "==> Using $(rustc --version)"

# --- 2. Install mise for this user (if not already installed) -------------
export PATH="${MISE_INSTALL_PATH:-$HOME/.local/bin}:$PATH"
if command -v mise >/dev/null 2>&1; then
  echo "==> mise is already installed: $(mise --version)"
else
  echo "==> Installing mise (user-level)..."
  curl -fsSL https://mise.run | sh
fi

if ! command -v mise >/dev/null 2>&1; then
  echo "ERROR: mise was installed but is not on PATH (expected \$HOME/.local/bin/mise)." >&2
  exit 1
fi

eval "$(mise activate bash)"
echo "==> Using $(mise --version)"

# --- 3. Add mise activation to ~/.bashrc (only once) ---------------------
BASHRC="$HOME/.bashrc"
if [ -f "$BASHRC" ] && grep -qF 'mise activate bash' "$BASHRC"; then
  echo "==> mise activation already present in $BASHRC"
else
  echo "==> Adding mise activation to $BASHRC"
  {
    echo ""
    echo "# Activate mise (added by install-ruby-yjit.sh)"
    echo 'eval "$(mise activate bash)"'
  } >> "$BASHRC"
fi

# --- 4. Build & install the latest Ruby from source, with YJIT -----------
echo "==> Building the latest Ruby from source with YJIT (this can take a while)..."
export RUBY_CONFIGURE_OPTS="--enable-yjit ${RUBY_CONFIGURE_OPTS:-}"
mise use --global ruby@latest

eval "$(mise activate bash)"
mise reshim 2>/dev/null || true

# --- 5. Check that Ruby works and that YJIT is built in ------------------
echo "==> Verifying Ruby..."
if ! mise exec ruby@latest -- ruby --version; then
  echo "ERROR: Ruby does not appear to be working." >&2
  exit 1
fi
mise exec ruby@latest -- ruby -e 'puts "Ruby is working! 1 + 1 = #{1 + 1}"'

echo "==> Verifying YJIT is available..."
if mise exec ruby@latest -- ruby --yjit -e 'puts RubyVM::YJIT.enabled? ? "YJIT enabled: yes" : "YJIT enabled: no"' 2>/dev/null; then
  echo "==> Success (with YJIT)."
else
  echo "WARNING: Ruby works, but YJIT does not appear to be available." >&2
  echo "         The build may have lacked rustc at compile time." >&2
fi

cat <<'EOF'

Done. Ruby is installed under your own $HOME via mise, and mise activation has
been added to ~/.bashrc. To use it right now in this shell:

    eval "$(mise activate bash)"
    ruby --yjit --version
EOF
