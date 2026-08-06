#!/usr/bin/env bash
#
# install-erigon-bor.sh — install the dedicated Erigon binary for the Polygon/bor
# stack and (re)write its systemd unit so it runs SEPARATELY from the Ethereum
# mainnet archive node (/usr/local/bin/erigon).
#
# Run as root:  sudo ./install-erigon-bor.sh [SRC_BINARY]
#
#   SRC_BINARY  optional path to the freshly built erigon binary.
#               Default: /home/tfj/build/erigon-3.5.0/build/bin/erigon
#
# Idempotent: safe to re-run. Installs the binary, writes the unit, reloads
# systemd, restarts polygon-erigon, and prints version + peer count.
set -euo pipefail

# --- config (keep in sync with polygon-node-setup.sh) ----------------------
SRC_BIN="${1:-/home/tfj/build/erigon-3.5.0/build/bin/erigon}"
ERIGON_BIN="/usr/local/bin/erigon-bor"
SERVICE="polygon-erigon"
UNIT="/etc/systemd/system/${SERVICE}.service"

POLY_USER="polygon"
ERIGON_DATA="/media/wd/polygon/erigon"
ERIGON_CHAIN="bor-mainnet"
HEIMDALL_API_PORT=1317
ERIGON_HTTP_PORT=8645
ERIGON_AUTHRPC_PORT=8651
ERIGON_PRIV_API="127.0.0.1:9191"
ERIGON_P2P_PORT=30403
ERIGON_TORRENT_PORT=42169

# Official Polygon bor-mainnet bootnodes (the build's embedded defaults are
# stale → 0 peers). Source: docs.polygon.technology/pos/reference/seed-and-bootnodes
BOR_BOOTNODES="enode://48e6326841ce106f6b4e229a1be7e98a1d12be57e328b08cb461f6744ae4e78f5ec2340996ce9b40928a1a90137aadea13e25ca34774b52a3600d13a52c5c7bb@34.185.209.56:30303,enode://8ab6905fe76aa9001adb77135250e918db888cac216870c0e95cf26650d83d31d8c2c93d54c3333e0a2196517c41651d174b743ec3e11f44e595f62b77fec7ba@34.185.162.14:30303,enode://02e0b33cf60fb1f88f853c7c04830156151f4acd1c36173cd3fe1f375801fb4f5be5b3a89c98527915d37ed217752933c3faf4c820df740c9dd681294caebcf6@34.179.171.228:30303,enode://079c387b65b09674825462ea63c528ca996af7b03d19b1b2ab6557347434838067db6dd7ae5e0c2e08d5ba164117f3d7faffbf3e890cb91cffbdf45a433ddfce@35.246.166.189:30303,enode://191d06720948ae0119343e5798098f5b1f95a308174c4119d226da91833bc0176009bcc8bf5012e490500562d4d5b5427c307b01f3485b2e8351ac5afd946864@34.142.28.190:30303,enode://30a4651b245e9a0cec674b9ecb5a06ca01553aa727e14a77d0f1ccdb9e48a975f3be631505f417aae438be545ac3b290cd3ed00bef96efd7fb0fb7f916397b3f@34.39.56.114:30303,enode://b950b98b92e118551d79c7280b97ddfcdf3dacb620367ebd45e8382f8e69390df192055386221025ffd3c03912da2aadf668ae6ea7b35f391d82ef87452b3f02@34.147.169.102:30303,enode://92ef18168f6c281a313d0ca76d6122b913a101352b5069af9cea6c8dd0f8b51d669601d59fdf250e972cf9a547d8a10f21ecf5b99ce8511605f328e5f66e845f@34.105.180.11:30303"

# ---------------------------------------------------------------------------
log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

[[ ${EUID} -eq 0 ]] || die "Run as root:  sudo $0 [SRC_BINARY]"
[[ -f "${SRC_BIN}" ]] || die "source binary not found: ${SRC_BIN}"
[[ -x "${SRC_BIN}" ]] || die "source binary not executable: ${SRC_BIN}"

# Sanity: refuse to clobber the ETH node's shared binary.
[[ "${ERIGON_BIN}" != "/usr/local/bin/erigon" ]] || die "ERIGON_BIN must differ from the ETH node binary."

log "Source binary: ${SRC_BIN}"
log "Reported version: $("${SRC_BIN}" --version 2>/dev/null || echo '??')"

# 1. Install the binary atomically (install(1) handles temp+rename+mode).
log "Installing -> ${ERIGON_BIN}"
install -m 0755 "${SRC_BIN}" "${ERIGON_BIN}"
log "Installed: $("${ERIGON_BIN}" --version 2>/dev/null || echo '??')"

# 2. (Re)write the systemd unit so it uses the dedicated binary + bootnodes.
if [[ -f "${UNIT}" ]]; then
    cp -a "${UNIT}" "${UNIT}.bak.$(date +%s)"
    log "Backed up existing unit."
fi

log "Writing ${UNIT}"
cat > "${UNIT}" <<EOF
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
ExecStart=${ERIGON_BIN} \\
    --chain=${ERIGON_CHAIN} \\
    --datadir=${ERIGON_DATA} \\
    --prune.mode=full \\
    --bor.heimdall=http://127.0.0.1:${HEIMDALL_API_PORT} \\
    --http \\
    --http.addr=127.0.0.1 \\
    --http.port=${ERIGON_HTTP_PORT} \\
    --http.api=eth,net,web3,bor,erigon \\
    --authrpc.addr=127.0.0.1 \\
    --authrpc.port=${ERIGON_AUTHRPC_PORT} \\
    --private.api.addr=${ERIGON_PRIV_API} \\
    --port=${ERIGON_P2P_PORT} \\
    --discovery.v4 \\
    --bootnodes=${BOR_BOOTNODES} \\
    --staticpeers=${BOR_BOOTNODES} \\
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

# 3. Reload + restart.
log "systemctl daemon-reload"
systemctl daemon-reload
log "Restarting ${SERVICE}"
systemctl restart "${SERVICE}"

# 4. Verify.
sleep 8
log "Service state: $(systemctl is-active "${SERVICE}")"
log "Running ExecStart: $(systemctl show "${SERVICE}" -p ExecStart --value | grep -oE '/usr/local/bin/erigon-bor' || echo '??')"
peers="$(curl -s -m5 -X POST "http://127.0.0.1:${ERIGON_HTTP_PORT}" \
    -H 'Content-Type: application/json' \
    --data '{"jsonrpc":"2.0","method":"net_peerCount","params":[],"id":1}' 2>/dev/null || true)"
log "net_peerCount: ${peers:-<rpc not ready yet>}"
log "Done. Watch sync:  journalctl -u ${SERVICE} -f"
