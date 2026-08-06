#!/usr/bin/env bash
#
# install_ruby_rvm.sh
#
# 1. Installs RVM (Ruby Version Manager) from https://rvm.io/
# 2. Uses RVM to install the latest stable Ruby
# 3. Verifies that Ruby is working
#
# Run as a normal (non-root) user. RVM will be installed for the current
# user under "$HOME/.rvm".

set -euo pipefail

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

# --- Sanity checks ----------------------------------------------------------

[ "$(id -u)" -ne 0 ] || die "Please run this script as a normal user, not root."

for cmd in curl gpg bash; do
  command -v "$cmd" >/dev/null 2>&1 || die "'$cmd' is required but not installed. Install it and re-run."
done

# --- Step 1: Install RVM ----------------------------------------------------

if [ -s "$HOME/.rvm/scripts/rvm" ]; then
  log "RVM already present at \$HOME/.rvm — skipping install."
else
  log "Importing RVM signing keys (required to verify the installer)..."
  # Official RVM keys. Try several keyservers in case one is unreachable.
  RVM_KEYS="409B6B1796C275462A1703113804BB82D39DC0E3 7D2BAF1CF37B13E2069D6956105BD0E739499BDB"
  imported=0
  for ks in hkp://keyserver.ubuntu.com hkps://keys.openpgp.org hkp://pgp.mit.edu; do
    if gpg --keyserver "$ks" --recv-keys $RVM_KEYS >/dev/null 2>&1; then
      imported=1
      log "Imported RVM keys from $ks"
      break
    fi
    warn "Keyserver $ks failed, trying next..."
  done
  if [ "$imported" -ne 1 ]; then
    # Fallback documented by RVM if keyservers are blocked.
    warn "All keyservers failed; fetching keys directly over HTTPS."
    curl -sSL https://rvm.io/mpapis.asc | gpg --import - || die "Could not import mpapis key."
    curl -sSL https://rvm.io/pkuczynski.asc | gpg --import - || die "Could not import pkuczynski key."
  fi

  log "Downloading and running the RVM installer (stable + latest Ruby)..."
  # The leading backslash bypasses any shell alias on 'curl'.
  \curl -sSL https://get.rvm.io | bash -s stable
fi

# --- Load RVM into this shell session --------------------------------------

log "Loading RVM into the current shell..."
# shellcheck disable=SC1091
source "$HOME/.rvm/scripts/rvm"

# --- Step 2: Install the latest Ruby ---------------------------------------

log "Updating RVM so it knows about the newest Ruby releases..."
rvm get stable >/dev/null 2>&1 || warn "Could not self-update RVM; continuing with the installed version."

log "Installing the latest stable Ruby (this can take a while as it compiles)..."
rvm install ruby --latest --default

# Make sure the freshly installed Ruby is selected.
rvm use ruby --default

# --- Step 3: Verify Ruby works ---------------------------------------------

log "Verifying the Ruby installation..."

command -v ruby >/dev/null 2>&1 || die "ruby command not found after install."

echo "  which ruby : $(command -v ruby)"
echo "  ruby -v    : $(ruby -v)"
echo "  which gem  : $(command -v gem || echo 'not found')"
echo "  gem -v     : $(gem -v 2>/dev/null || echo 'not found')"

# Actually execute a small Ruby program to confirm the interpreter runs.
if ruby -e 'puts "Ruby #{RUBY_VERSION} is working correctly!"'; then
  log "SUCCESS: Ruby is installed and working."
else
  die "Ruby is installed but failed to execute a test program."
fi

cat <<'EOF'

----------------------------------------------------------------------
Done! RVM and Ruby are installed.

To use RVM/Ruby in NEW terminal sessions, either open a new login shell
or run:

    source "$HOME/.rvm/scripts/rvm"

Useful commands:
    rvm list              # show installed Ruby versions
    rvm use ruby --default
    ruby -v
----------------------------------------------------------------------
EOF
