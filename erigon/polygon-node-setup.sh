#!/usr/bin/env bash
#
# polygon-node-setup.sh
#
# Initial setup for a full Polygon PoS mainnet node on this host:
#   * Execution layer : Erigon  (dedicated ${ERIGON_BIN}, stable v3.5.0 tag;
#                        SEPARATE from the ETH node's /usr/local/bin/erigon)
#   * Consensus layer : Heimdall v2  (0xPolygon/heimdall-v2, installed by this script)
#
# Both run under a dedicated system user 'polygon', as systemd services,
# with all chain data on the big disk at /media/wd/polygon.
#
# Run as root:   sudo ./polygon-node-setup.sh
#
# It is safe to re-run: each step is guarded and will skip work already done.
# ---------------------------------------------------------------------------

set -euo pipefail

# ===========================================================================
#  CONFIGURATION  — review before running
# ===========================================================================

# Heimdall reads L1 checkpoints from an Ethereum *mainnet* RPC. This host
# already runs a mainnet Erigon archive node on 127.0.0.1:8545, so that is the
# default. Override (env or here) to point at a different/provider endpoint.
ETH_RPC_URL="${ETH_RPC_URL:-http://127.0.0.1:8545}"

# Service account + data locations (data lives on the 7.3T /media/wd disk).
POLY_USER="polygon"
BASE_DIR="/media/wd/polygon"
ERIGON_DATA="${BASE_DIR}/erigon"        # Erigon datadir
HEIMDALL_HOME="${BASE_DIR}/heimdall"    # Heimdall home

# Network selection (this script targets mainnet).
ERIGON_CHAIN="bor-mainnet"
# Official Polygon bor-mainnet bootnodes (the build's embedded defaults are stale
# and yield 0 peers). Source: https://docs.polygon.technology/pos/reference/seed-and-bootnodes
BOR_BOOTNODES="${BOR_BOOTNODES:-enode://48e6326841ce106f6b4e229a1be7e98a1d12be57e328b08cb461f6744ae4e78f5ec2340996ce9b40928a1a90137aadea13e25ca34774b52a3600d13a52c5c7bb@34.185.209.56:30303,enode://8ab6905fe76aa9001adb77135250e918db888cac216870c0e95cf26650d83d31d8c2c93d54c3333e0a2196517c41651d174b743ec3e11f44e595f62b77fec7ba@34.185.162.14:30303,enode://02e0b33cf60fb1f88f853c7c04830156151f4acd1c36173cd3fe1f375801fb4f5be5b3a89c98527915d37ed217752933c3faf4c820df740c9dd681294caebcf6@34.179.171.228:30303,enode://079c387b65b09674825462ea63c528ca996af7b03d19b1b2ab6557347434838067db6dd7ae5e0c2e08d5ba164117f3d7faffbf3e890cb91cffbdf45a433ddfce@35.246.166.189:30303,enode://191d06720948ae0119343e5798098f5b1f95a308174c4119d226da91833bc0176009bcc8bf5012e490500562d4d5b5427c307b01f3485b2e8351ac5afd946864@34.142.28.190:30303,enode://30a4651b245e9a0cec674b9ecb5a06ca01553aa727e14a77d0f1ccdb9e48a975f3be631505f417aae438be545ac3b290cd3ed00bef96efd7fb0fb7f916397b3f@34.39.56.114:30303,enode://b950b98b92e118551d79c7280b97ddfcdf3dacb620367ebd45e8382f8e69390df192055386221025ffd3c03912da2aadf668ae6ea7b35f391d82ef87452b3f02@34.147.169.102:30303,enode://92ef18168f6c281a313d0ca76d6122b913a101352b5069af9cea6c8dd0f8b51d669601d59fdf250e972cf9a547d8a10f21ecf5b99ce8511605f328e5f66e845f@34.105.180.11:30303}"
HEIMDALL_CHAIN="mainnet"
HEIMDALL_CHAIN_ID="heimdallv2-137"
MONIKER="${MONIKER:-$(hostname -s)-polygon}"

# Heimdall v2 release to install. Override HEIMDALL_VERSION to pin a different
# tag, or set HEIMDALLD_DEB_URL / HEIMDALL_CONFIG_DEB_URL to bypass discovery.
HEIMDALL_VERSION="${HEIMDALL_VERSION:-v0.9.0}"
HEIMDALL_REPO="0xPolygon/heimdall-v2"
HEIMDALLD_DEB_URL="${HEIMDALLD_DEB_URL:-}"
HEIMDALL_CONFIG_DEB_URL="${HEIMDALL_CONFIG_DEB_URL:-}"

# Canonical mainnet genesis (a ~2.4 GB migrated state dump at height 24404501,
# chain-id heimdallv2-137). This is the official source per docs.polygon.technology;
# the repo's builder/files/genesis-mainnet-v1.json is the pre-migration source and
# is NOT accepted by the v0.9.0 binary.
HEIMDALL_GENESIS_URL="${HEIMDALL_GENESIS_URL:-https://storage.googleapis.com/mainnet-heimdallv2-genesis/migrated_dump-genesis.json}"

# Ports for the NEW Polygon stack. Chosen to avoid the existing mainnet Erigon
# (8545/8546 http+ws, 8551 authrpc, 9091 gRPC, 30974 p2p, 42069 torrent) and
# Prometheus (9090). Change here if any of these are taken on your host.
ERIGON_HTTP_PORT=8645          # Polygon-Erigon JSON-RPC  (Heimdall bor_rpc_url)
ERIGON_AUTHRPC_PORT=8651       # Polygon-Erigon engine/authrpc (unused by Bor, bound anyway)
ERIGON_PRIV_API="127.0.0.1:9191"  # Polygon-Erigon internal gRPC
ERIGON_P2P_PORT=30403          # Polygon-Erigon devp2p (tcp+udp)
ERIGON_TORRENT_PORT=42169      # Polygon-Erigon snapshot bittorrent

# Dedicated Erigon binary for the Polygon/bor stack. Kept SEPARATE from the
# Ethereum mainnet archive node's /usr/local/bin/erigon (an untagged 3.6.0-dev
# main build) so the two nodes can be upgraded independently. This is a stable
# tagged release (v3.5.0) built from source; override ERIGON_BIN to repoint.
ERIGON_BIN="${ERIGON_BIN:-/usr/local/bin/erigon-bor}"
HEIMDALL_API_PORT=1317         # Heimdall REST/LCD (Erigon --bor.heimdall)
HEIMDALL_GRPC_PORT=9290        # Heimdall Cosmos gRPC (moved off 9090/Prometheus)

# ===========================================================================
#  Helpers
# ===========================================================================
log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

WORKDIR="$(mktemp -d)"
trap 'rm -rf "${WORKDIR}"' EXIT

[[ ${EUID} -eq 0 ]] || die "Run as root:  sudo $0"
[[ -n "${ETH_RPC_URL}" ]] || die "ETH_RPC_URL is empty. Set it (defaults to http://127.0.0.1:8545, the existing mainnet node)."
[[ -x "${ERIGON_BIN}" ]] || die "${ERIGON_BIN} not found or not executable (build the bor erigon binary first)."

log "Erigon: ${ERIGON_BIN} -> $("${ERIGON_BIN}" --version 2>/dev/null || echo '??')"
log "Target user=${POLY_USER}  base=${BASE_DIR}  network=${ERIGON_CHAIN}"

# ===========================================================================
#  1. System user
# ===========================================================================
if id "${POLY_USER}" &>/dev/null; then
    log "User '${POLY_USER}' already exists — leaving as is."
else
    log "Creating system user '${POLY_USER}'."
    useradd --system --shell /usr/sbin/nologin \
            --home-dir "${BASE_DIR}" --no-create-home "${POLY_USER}"
fi

# ===========================================================================
#  2. Data directories  (on /media/wd)
# ===========================================================================
[[ -d /media/wd ]] || die "/media/wd is not mounted."
log "Creating data directories under ${BASE_DIR}."
mkdir -p "${ERIGON_DATA}" "${HEIMDALL_HOME}"
chown -R "${POLY_USER}:${POLY_USER}" "${BASE_DIR}"
chmod 750 "${BASE_DIR}"

# ===========================================================================
#  3. Kernel tuning required/recommended by Erigon (MDBX + many peers)
# ===========================================================================
log "Applying sysctl tuning (vm.overcommit_memory, vm.max_map_count)."
cat > /etc/sysctl.d/99-erigon.conf <<'EOF'
# Tuning for Erigon (MDBX large memory-mapped DBs)
vm.overcommit_memory = 1
vm.max_map_count = 16777216
EOF
sysctl -q -p /etc/sysctl.d/99-erigon.conf || warn "sysctl apply failed; values take effect on next boot."

# ===========================================================================
#  4. Install Heimdall v2 (consensus client)
# ===========================================================================
install_heimdall() {
    if [[ -x /usr/local/bin/heimdalld ]]; then
        local have
        have="$(/usr/local/bin/heimdalld version 2>/dev/null || true)"
        log "heimdalld already installed (${have:-unknown}); skipping download."
        return 0
    fi

    command -v curl >/dev/null || die "curl is required."
    local work="${WORKDIR}"

    # --- discover .deb asset URLs ---------------------------------------
    # Use the release HTML page, NOT api.github.com: the unauthenticated API is
    # capped at 60 req/hr and returns 403 once exhausted. The expanded_assets
    # page has no such limit. Asset names (v0.9.0): the daemon package is
    # 'heimdall-<ver>-<arch>.deb' (NOT 'heimdalld_..'); config is
    # 'heimdall-mainnet-sentry-config_<ver>-all.deb'.
    if [[ -z "${HEIMDALLD_DEB_URL}" || -z "${HEIMDALL_CONFIG_DEB_URL}" ]]; then
        log "Discovering Heimdall ${HEIMDALL_VERSION} release assets from GitHub."
        local arch; arch="$(dpkg --print-architecture 2>/dev/null || echo amd64)"
        local page="https://github.com/${HEIMDALL_REPO}/releases/expanded_assets/${HEIMDALL_VERSION}"
        local hrefs; hrefs="$(curl -fsSL "${page}" \
            | grep -oE "/${HEIMDALL_REPO}/releases/download/[^\"]+\.deb" | sort -u)" \
            || die "Could not read the release page for ${HEIMDALL_VERSION}. Set HEIMDALLD_DEB_URL and HEIMDALL_CONFIG_DEB_URL manually."
        [[ -n "${HEIMDALLD_DEB_URL}" ]] || \
            HEIMDALLD_DEB_URL="$(printf '%s\n' "${hrefs}" | grep -E "heimdall-v[^/]*-${arch}\.deb$" | head -1)"
        [[ -n "${HEIMDALL_CONFIG_DEB_URL}" ]] || \
            HEIMDALL_CONFIG_DEB_URL="$(printf '%s\n' "${hrefs}" | grep -E 'heimdall-mainnet-sentry-config[^/]*-all\.deb$' | head -1)"
        # hrefs are site-relative; prepend the host (only if we matched something)
        [[ -z "${HEIMDALLD_DEB_URL}"       || "${HEIMDALLD_DEB_URL}" == http* ]]       || HEIMDALLD_DEB_URL="https://github.com${HEIMDALLD_DEB_URL}"
        [[ -z "${HEIMDALL_CONFIG_DEB_URL}" || "${HEIMDALL_CONFIG_DEB_URL}" == http* ]] || HEIMDALL_CONFIG_DEB_URL="https://github.com${HEIMDALL_CONFIG_DEB_URL}"
    fi
    [[ -n "${HEIMDALLD_DEB_URL}" ]]       || die "Could not find the heimdalld .deb asset. Set HEIMDALLD_DEB_URL manually."
    [[ -n "${HEIMDALL_CONFIG_DEB_URL}" ]] || die "Could not find the mainnet config .deb asset. Set HEIMDALL_CONFIG_DEB_URL manually."

    log "Downloading: ${HEIMDALLD_DEB_URL##*/}"
    curl -fSL -o "${work}/heimdalld.deb" "${HEIMDALLD_DEB_URL}"
    log "Downloading: ${HEIMDALL_CONFIG_DEB_URL##*/}"
    curl -fSL -o "${work}/config.deb" "${HEIMDALL_CONFIG_DEB_URL}"

    # --- extract (do NOT dpkg -i: avoids the deb's own user/paths/units) -
    log "Extracting Heimdall binary and mainnet config templates."
    mkdir -p "${work}/bin" "${work}/cfg"
    dpkg-deb -x "${work}/heimdalld.deb" "${work}/bin"
    dpkg-deb -x "${work}/config.deb"   "${work}/cfg"

    local hd; hd="$(find "${work}/bin" -type f -name heimdalld | head -1)"
    [[ -n "${hd}" ]] || die "heimdalld binary not found inside the .deb."
    install -m 0755 "${hd}" /usr/local/bin/heimdalld
    log "Installed /usr/local/bin/heimdalld ($(/usr/local/bin/heimdalld version 2>/dev/null || echo '?'))."

    # stash the extracted official mainnet config for step 5
    HEIMDALL_PKG_CFG="${work}/cfg"
}

install_heimdall

# ===========================================================================
#  5. Initialise Heimdall home (node keys + official mainnet config/genesis)
# ===========================================================================
if [[ -f "${HEIMDALL_HOME}/config/node_key.json" ]]; then
    log "Heimdall home already initialised — preserving keys and config."
else
    log "Initialising Heimdall home at ${HEIMDALL_HOME} (moniker: ${MONIKER})."
    sudo -u "${POLY_USER}" /usr/local/bin/heimdalld init "${MONIKER}" \
        --chain mainnet --chain-id "${HEIMDALL_CHAIN_ID}" --home "${HEIMDALL_HOME}"

    # 'init' writes node keys + a throwaway genesis + default config (no seeds).
    # Overlay the official mainnet config.toml (mainnet seeds) and app.toml from
    # the config .deb extracted in step 4. NOT genesis — that's downloaded below.
    if [[ -n "${HEIMDALL_PKG_CFG:-}" ]]; then
        for f in config.toml app.toml; do
            src="$(find "${HEIMDALL_PKG_CFG}" -type f -path "*/config/${f}" | head -1)"
            if [[ -n "${src}" ]]; then
                log "  applying official mainnet ${f} (seeds/defaults)"
                install -m 0644 -o "${POLY_USER}" -g "${POLY_USER}" \
                    "${src}" "${HEIMDALL_HOME}/config/${f}"
            else
                warn "  ${f} not found in config package — keeping 'init' default."
            fi
        done
    else
        warn "Config package unavailable; seeds may be empty. Check config.toml 'seeds='."
    fi
fi

# --- mainnet genesis: download the official migrated dump (~2.4 GB) ----------
# IMPORTANT: 'init' already wrote a small placeholder genesis.json. We must NOT
# resume a download onto it (curl -C - would append to the placeholder and
# corrupt the file). So we download to a .part file and atomically move it into
# place, and we treat genesis as "present" only when verify-genesis passes.
GENESIS_FILE="${HEIMDALL_HOME}/config/genesis.json"
GENESIS_PART="${GENESIS_FILE}.part"
GENESIS_MARK="${HEIMDALL_HOME}/config/.genesis-verified"

verify_genesis() {
    sudo -u "${POLY_USER}" /usr/local/bin/heimdalld verify-genesis \
        --home "${HEIMDALL_HOME}" --chain mainnet >/dev/null 2>&1
}

if [[ -f "${GENESIS_MARK}" && -f "${GENESIS_FILE}" && "${GENESIS_FILE}" -ot "${GENESIS_MARK}" ]]; then
    log "Mainnet genesis already downloaded & verified — skipping."
else
    genesis_size=$( [[ -f "${GENESIS_FILE}" ]] && stat -c%s "${GENESIS_FILE}" || echo 0 )
    if (( genesis_size > 2000000000 )) && verify_genesis; then
        log "Existing mainnet genesis verified ($(( genesis_size/1024/1024 )) MB)."
    else
        [[ "${genesis_size}" -gt 0 ]] && \
            warn "Existing genesis.json is the init placeholder or invalid — (re)downloading."
        rm -f "${GENESIS_FILE}"   # drop init's placeholder so the move replaces it cleanly
        log "Downloading mainnet genesis (~2.4 GB) — this takes a while:"
        log "  ${HEIMDALL_GENESIS_URL}"
        # -C - resumes an interrupted *.part download (only ever real genesis bytes).
        sudo -u "${POLY_USER}" curl -fL --retry 5 --retry-delay 5 -C - \
            -o "${GENESIS_PART}" "${HEIMDALL_GENESIS_URL}" \
            || die "Genesis download failed. Re-run the script to resume, or set HEIMDALL_GENESIS_URL."
        mv -f "${GENESIS_PART}" "${GENESIS_FILE}"
        chown "${POLY_USER}:${POLY_USER}" "${GENESIS_FILE}"
        verify_genesis || die "Downloaded genesis failed verify-genesis. Check HEIMDALL_GENESIS_URL."
        log "  genesis verified OK (${HEIMDALL_CHAIN_ID})."
    fi
    sudo -u "${POLY_USER}" touch "${GENESIS_MARK}"
fi

# --- patch app.toml [custom]: L1 RPC + local Erigon endpoints + bind API ---
APP_TOML="${HEIMDALL_HOME}/config/app.toml"
if [[ -f "${APP_TOML}" ]]; then
    log "Configuring Heimdall app.toml (eth_rpc_url, bor_rpc_url, API/gRPC ports)."
    esc_eth=$(printf '%s' "${ETH_RPC_URL}" | sed -e 's/[\/&|]/\\&/g')
    sed -i \
        -e "s|^[[:space:]]*eth_rpc_url[[:space:]]*=.*|eth_rpc_url = \"${esc_eth}\"|" \
        -e "s|^[[:space:]]*bor_rpc_url[[:space:]]*=.*|bor_rpc_url = \"http://127.0.0.1:${ERIGON_HTTP_PORT}\"|" \
        -e "s|tcp://0.0.0.0:${HEIMDALL_API_PORT}|tcp://127.0.0.1:${HEIMDALL_API_PORT}|" \
        -e "s|\(localhost\|0.0.0.0\|127.0.0.1\):9090|\1:${HEIMDALL_GRPC_PORT}|g" \
        "${APP_TOML}"
    chown "${POLY_USER}:${POLY_USER}" "${APP_TOML}"
    grep -qF "${ETH_RPC_URL}" "${APP_TOML}" \
        || warn "eth_rpc_url may not have been set — check ${APP_TOML} [custom] section."
else
    warn "app.toml missing at ${APP_TOML}; set eth_rpc_url manually before starting Heimdall."
fi

chown -R "${POLY_USER}:${POLY_USER}" "${HEIMDALL_HOME}"

# ===========================================================================
#  6. systemd units
# ===========================================================================
log "Writing systemd unit: polygon-heimdall.service"
cat > /etc/systemd/system/polygon-heimdall.service <<EOF
[Unit]
Description=Polygon PoS consensus client (Heimdall v2, ${HEIMDALL_CHAIN})
Documentation=https://github.com/0xPolygon/heimdall-v2
After=network-online.target
Wants=network-online.target

[Service]
User=${POLY_USER}
Group=${POLY_USER}
Type=simple
WorkingDirectory=${HEIMDALL_HOME}
ExecStart=/usr/local/bin/heimdalld start \\
    --home ${HEIMDALL_HOME} \\
    --chain=${HEIMDALL_CHAIN} \\
    --rest-server
Restart=on-failure
RestartSec=5
LimitNOFILE=65536

# Hardening
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=${HEIMDALL_HOME}

[Install]
WantedBy=multi-user.target
EOF

log "Writing systemd unit: polygon-erigon.service"
cat > /etc/systemd/system/polygon-erigon.service <<EOF
[Unit]
Description=Polygon PoS execution client (Erigon, ${ERIGON_CHAIN})
Documentation=https://docs.erigon.tech
After=network-online.target polygon-heimdall.service
Wants=network-online.target polygon-heimdall.service

[Service]
User=${POLY_USER}
Group=${POLY_USER}
Type=simple
WorkingDirectory=${ERIGON_DATA}
# --no-downloader (added 2026-07-02): the erigon OtterSync webseed for
# bor-mainnet (erigon3x-v1-snapshots-bor-mainnet.erigon.network) was
# decommissioned — NXDOMAIN — and erigontech dropped bor-mainnet from its
# snapshot CDN entirely, with no live first-party replacement. Left enabled, the
# downloader hangs first start forever at "[1/1 OtterSync] ... webseed-download=0B/s
# peer-download=0B/s" (0 bytes moved, time-left=∞). Disabled, bor-mainnet syncs
# from P2P peers from genesis (slow). Drop this flag ONLY after configuring a
# working --webseed or importing erigon-format snapshots out-of-band.
# NOTE: --staticpeers is intentionally NOT set — the bootnodes are discovery-only
# (always "too many peers"), so pinning them just wastes dial slots.
ExecStart=${ERIGON_BIN} \\
    --chain=${ERIGON_CHAIN} \\
    --datadir=${ERIGON_DATA} \\
    --prune.mode=full \\
    --no-downloader \\
    --bor.heimdall=http://127.0.0.1:${HEIMDALL_API_PORT} \\
    --http \\
    --http.addr=127.0.0.1 \\
    --http.port=${ERIGON_HTTP_PORT} \\
    --http.api=eth,net,web3,bor,erigon \\
    --authrpc.addr=127.0.0.1 \\
    --authrpc.port=${ERIGON_AUTHRPC_PORT} \\
    --private.api.addr=${ERIGON_PRIV_API} \\
    --port=${ERIGON_P2P_PORT} \\
    --bootnodes=${BOR_BOOTNODES} \\
    --torrent.port=${ERIGON_TORRENT_PORT} \\
    --nat=stun
Restart=on-failure
RestartSec=10
LimitNOFILE=1048576
TimeoutStopSec=120

# Hardening
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=${ERIGON_DATA}

[Install]
WantedBy=multi-user.target
EOF

log "Reloading systemd."
systemctl daemon-reload

# Enable so they start on boot, but do NOT start now — gives you a chance to
# review app.toml (esp. eth_rpc_url) before Erigon begins its large download.
systemctl enable polygon-heimdall.service polygon-erigon.service >/dev/null

# ===========================================================================
#  Done
# ===========================================================================
cat <<EOF

$(printf '\033[1;32m✔ Polygon node setup complete.\033[0m')

  User        : ${POLY_USER}
  Erigon data : ${ERIGON_DATA}
  Heimdall    : ${HEIMDALL_HOME}   (chain-id ${HEIMDALL_CHAIN_ID})
  L1 RPC      : ${ETH_RPC_URL}

Services are ENABLED (start on boot) but not yet STARTED.

Next steps (ORDER MATTERS on first bootstrap):
  1. Sanity-check the L1 endpoint in:   ${HEIMDALL_HOME}/config/app.toml   ([custom] eth_rpc_url)
  2. Start consensus and let it FULLY sync first:
       sudo systemctl start polygon-heimdall
       journalctl -u polygon-heimdall -f
       # ready when:  curl -s localhost:${HEIMDALL_API_PORT_CHECK:-26657}/status | grep catching_up   ->  false
       #   (CometBFT RPC is on 26657; REST/LCD is on ${HEIMDALL_API_PORT})
  3. Only once Heimdall shows catching_up=false, start execution:
       sudo systemctl start polygon-erigon
       journalctl -u polygon-erigon -f

Notes:
  * Genesis is a ~2.4 GB migrated state dump (mainnet height 24404501);
    Heimdall replays it on first start (slow + RAM-hungry). For a much faster
    bootstrap, use a Heimdall/Bor snapshot instead of network sync — see
    https://docs.polygon.technology/pos/how-to/full-node/full-node-snapshots/
  * Start order matters: starting Bor/Erigon before Heimdall is synced causes
    persistent errors. After the initial bootstrap, reboots are fine — Erigon
    retries until Heimdall is up.
  * Coexists with the existing mainnet erigon.service — the Polygon stack uses
    separate ports: Erigon http ${ERIGON_HTTP_PORT}, authrpc ${ERIGON_AUTHRPC_PORT}, gRPC ${ERIGON_PRIV_API},
    p2p ${ERIGON_P2P_PORT}, torrent ${ERIGON_TORRENT_PORT}; Heimdall REST ${HEIMDALL_API_PORT}, gRPC ${HEIMDALL_GRPC_PORT}, Comet 26657.
  * Heimdall's L1 (eth_rpc_url) points at the existing node: ${ETH_RPC_URL}
    That node's http.api includes 'eth' (it does). If you stop it, Heimdall
    stops advancing checkpoints.
  * Watch-point: Heimdall also has bor_grpc_url (default :3131) which Erigon does
    not serve; bor_rpc_url (http://127.0.0.1:${ERIGON_HTTP_PORT}) is the one that matters for a
    follower node. Check Heimdall logs for any hard bor-gRPC errors on first run.
  * Erigon's snapshot downloader is DISABLED (--no-downloader): the bor-mainnet
    OtterSync webseed was decommissioned in 2026 (NXDOMAIN, no first-party
    replacement), so leaving it on hangs first start at 0 B/s forever. It now
    syncs bor-mainnet from P2P starting at genesis — slow and disk-hungry; watch
    free space on /media/wd. To accelerate, import an erigon-format bor snapshot
    out-of-band and remove --no-downloader.
  * Health/monitoring: run polygon-health.rb as your login user — it inspects the
    journal (not just RPC) and flags a stalled/failed sync, unreachable webseed,
    panics, or a wedged process; exit code 0/1/2 = ok/warn/crit.
EOF
