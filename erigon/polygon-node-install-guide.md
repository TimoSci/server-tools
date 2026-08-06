# Polygon PoS Full Node — Heimdall v2 + Bor (Erigon) Install Guide

A practical, battle-tested guide to installing a **Polygon PoS mainnet full node**:
**Heimdall v2** (consensus) + **Bor/Erigon** (execution). Written from a real
deployment on host `urubu`, where this node coexists with a separate Ethereum
mainnet archive node.

> **The single most important rule:** build Bor's Erigon from
> **`github.com/0xPolygon/erigon`**, *never* from upstream `erigontech/erigon`.
> Upstream dropped active Polygon support after v3.1; its bor code is stale and
> the live network **will not peer with it** (you get 0 good peers and never
> sync, even with perfect networking). This cost a full debugging session.

---

## 1. Architecture & key facts

| Component | What it is | Binary | Source |
|---|---|---|---|
| **Heimdall v2** | Consensus (CometBFT-based) | `/usr/local/bin/heimdalld` | `0xPolygon/heimdall-v2` |
| **Bor** | Execution (Erigon, `--chain=bor-mainnet`) | `/usr/local/bin/erigon-bor` | **`0xPolygon/erigon`** |

- Heimdall needs an **L1 (Ethereum mainnet) RPC** endpoint (`eth_rpc_url`) to read
  Polygon's staking/checkpoint contracts.
- Bor talks to Heimdall over its REST API (`--bor.heimdall`).
- Heimdall talks to Bor over Bor's JSON-RPC (`bor_rpc_url`).
- They sync in lockstep: **Heimdall first, then Bor.**

### Ports (deconflicted so they can coexist with an ETH node)

| Service | Purpose | Port |
|---|---|---|
| Bor/Erigon | JSON-RPC (HTTP) | 8645 |
| Bor/Erigon | Engine/authrpc | 8651 |
| Bor/Erigon | private gRPC | 9191 |
| Bor/Erigon | **P2P (TCP+UDP)** | **30403** |
| Bor/Erigon | torrent | 42169 |
| Heimdall | REST API | 1317 |
| Heimdall | gRPC | 9290 |
| Heimdall | CometBFT RPC | 26657 |
| Heimdall | CometBFT P2P | 26656 |

> Defaults collide with common services (Erigon's private gRPC defaults to 9090,
> which Prometheus often holds; Heimdall gRPC default also 9090). The ports above
> are chosen to avoid that. Adjust if your host differs, but keep them consistent
> across both configs.

---

## 2. Prerequisites

- Linux x86-64, **fast SSD/NVMe with multiple TB free** (full-pruned bor-mainnet
  is large and grows; archive is far larger — don't use archive unless you mean it).
- **Go ≥ 1.24** in `PATH` (this build used go1.25.7).
- `git`, `make`, `gcc`, `curl`, `jq`.
- An **Ethereum L1 RPC** endpoint for Heimdall (a local ETH node at
  `http://127.0.0.1:8545`, or any mainnet RPC).
- A router you can configure for **port forwarding** (see §7).

---

## 3. System user, directories, sysctl

Use a dedicated unprivileged user and put data on the big disk.

```bash
sudo useradd --system --shell /usr/sbin/nologin --home-dir /media/wd/polygon --create-home polygon

sudo install -d -o polygon -g polygon /media/wd/polygon/heimdall
sudo install -d -o polygon -g polygon /media/wd/polygon/erigon
```

Erigon needs generous memory-map limits:

```bash
sudo tee /etc/sysctl.d/99-erigon.conf >/dev/null <<'EOF'
vm.overcommit_memory=1
vm.max_map_count=16777216
EOF
sudo sysctl --system
```

---

## 4. Install Heimdall v2

### 4.1 Get the binary + config

Heimdall v2 ships `.deb` assets. **Discover the asset URLs from the release HTML
page, not the GitHub API** — the unauthenticated API is rate-limited to 60/hr and
will 403 you mid-script:

```
https://github.com/0xPolygon/heimdall-v2/releases/expanded_assets/<tag>
```

Two relevant assets (replace `<ver>`/`<arch>`):

- **Daemon:** `heimdall-v<ver>-<arch>.deb` — note the name is `heimdall-...`,
  *not* `heimdalld_...`; the binary lands at `./usr/bin/heimdalld` inside it.
- **Config:** `heimdall-mainnet-sentry-config_v<ver>-all.deb` — ships
  `config.toml` (real mainnet seeds) and `app.toml`, but **no genesis file**.

Install the binary to `/usr/local/bin/heimdalld`. Drop the config debs' `config.toml`
and `app.toml` into the Heimdall home `config/` dir.

### 4.2 Initialize

```bash
sudo -u polygon heimdalld init <moniker> --chain=mainnet --home /media/wd/polygon/heimdall
```

### 4.3 Genesis — the part that bites everyone

The real mainnet genesis is a **~2.36 GB migrated state dump**, not the file in
the repo:

- ✅ Use: `https://storage.googleapis.com/mainnet-heimdallv2-genesis/migrated_dump-genesis.json`
  (chain_id `heimdallv2-137`, `initial_height` 24404501).
- ❌ Do **not** use the repo's `builder/files/genesis-mainnet-v1.json` — that's the
  pre-migration v1 genesis (chain_id `heimdall-137`) and the v2 binary rejects it
  (`evidence.max_age` old format).

**Download gotcha that corrupts genesis:** `heimdalld init` pre-writes a ~5.9 KB
placeholder `genesis.json`. If you `curl -C -` (resume) directly onto that file,
curl resumes *from byte 5880* and appends the real dump → corrupt JSON. Always
download to a temp file and move it into place atomically, then verify:

```bash
cd /media/wd/polygon/heimdall/config
sudo -u polygon curl -fL -o genesis.json.part \
  https://storage.googleapis.com/mainnet-heimdallv2-genesis/migrated_dump-genesis.json
sudo -u polygon mv genesis.json.part genesis.json
sudo -u polygon heimdalld verify-genesis --home /media/wd/polygon/heimdall
```

Treat genesis as "present" only when `verify-genesis` passes.

### 4.4 Patch `app.toml`

In `/media/wd/polygon/heimdall/config/app.toml` set:

- `eth_rpc_url` → your L1 endpoint (e.g. `http://127.0.0.1:8545`)
- `bor_rpc_url` → `http://127.0.0.1:8645`  (Bor's JSON-RPC, §6)
- gRPC address → port **9290** (move off the 9090 default to avoid Prometheus)
- enable the REST server (or pass `--rest-server`), bound to `127.0.0.1:1317`

### 4.5 systemd unit

`/etc/systemd/system/polygon-heimdall.service`:

```ini
[Unit]
Description=Polygon PoS consensus client (Heimdall v2)
After=network-online.target
Wants=network-online.target

[Service]
User=polygon
Group=polygon
Type=simple
ExecStart=/usr/local/bin/heimdalld start --chain=mainnet --rest-server --home /media/wd/polygon/heimdall
Restart=on-failure
RestartSec=10
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now polygon-heimdall
```

Watch it reach the tip before starting Bor:

```bash
curl -s localhost:26657/status | jq '.result.sync_info.catching_up'
# wait until this is  false
```

---

## 5. Build & install Bor (Erigon) — the correct way

### 5.1 Build from the RIGHT repo

```bash
git clone --branch v3.6.1 --depth 1 --single-branch \
  https://github.com/0xPolygon/erigon.git /home/<you>/build/erigon-0xpolygon
cd /home/<you>/build/erigon-0xpolygon
git remote -v        # MUST say github.com/0xPolygon/erigon
make erigon          # produces ./build/bin/erigon
./build/bin/erigon --version   # e.g. erigon version 3.6.1-<sha>
```

> Use the latest `0xPolygon/erigon` **release tag** that matches the current
> network (it must include all activated hard forks — e.g. Lisovo, Giugliano,
> Chicago). Check the Polygon forum announcements / the repo's releases. Being
> even one hard fork behind the live chain breaks peering/sync.

Install it as a **dedicated** binary, separate from any ETH-node `erigon`:

```bash
sudo install -m 0755 ./build/bin/erigon /usr/local/bin/erigon-bor
```

### 5.2 Silkworm shared library

v3.6.x links `libsilkworm_capi.so` dynamically. It lives in your Go module cache:

```
~/go/pkg/mod/github.com/erigontech/silkworm-go@<ver>/lib/linux_x64/libsilkworm_capi.so
```

The service runs as `polygon` with `ProtectHome=true`, so it **cannot read your
home dir**. Copy the lib to a system path and refresh the loader cache:

```bash
sudo install -m 0755 \
  ~/go/pkg/mod/github.com/erigontech/silkworm-go@*/lib/linux_x64/libsilkworm_capi.so \
  /usr/local/lib/
sudo ldconfig
ldconfig -p | grep silkworm   # confirm it's cached
```

(This also decouples the service from your build tree, so you can later clean up
`~/go` and `~/build` without breaking it.)

### 5.3 systemd unit

`/etc/systemd/system/polygon-erigon.service`:

```ini
[Unit]
Description=Polygon PoS execution client (Erigon, bor-mainnet)
After=network-online.target polygon-heimdall.service
Wants=network-online.target polygon-heimdall.service

[Service]
User=polygon
Group=polygon
Type=simple
WorkingDirectory=/media/wd/polygon/erigon
ExecStart=/usr/local/bin/erigon-bor \
    --chain=bor-mainnet \
    --datadir=/media/wd/polygon/erigon \
    --prune.mode=full \
    --bor.heimdall=http://127.0.0.1:1317 \
    --http \
    --http.addr=127.0.0.1 \
    --http.port=8645 \
    --http.api=eth,net,web3,bor,erigon \
    --authrpc.addr=127.0.0.1 \
    --authrpc.port=8651 \
    --private.api.addr=127.0.0.1:9191 \
    --port=30403 \
    --bootnodes=<bor-mainnet bootnodes, comma-separated> \
    --torrent.port=42169 \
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
ReadWritePaths=/media/wd/polygon/erigon

[Install]
WantedBy=multi-user.target
```

**Flag notes specific to `0xPolygon/erigon`:**

- **No `--discovery.v4` flag.** This fork keeps **discv4 as the default** and uses
  geth-style flags (`--v5disc` to opt into v5, `--nodiscover` to disable). Passing
  `--discovery.v4` makes the process exit with "flag provided but not defined".
  (The upstream-erigon style flags do *not* apply here.)
- **Do NOT set `--staticpeers` to the bootnodes.** Bootnodes are discovery-only and
  always answer "too many peers" — pinning them as static peers just wastes dial
  slots. Use `--bootnodes` only.
- `--bootnodes`: the binary embeds a maintained list, so this is optional. If you
  override, use the current bor-mainnet bootnodes (Polygon docs:
  `docs.polygon.technology/pos/reference/seed-and-bootnodes`, or
  `params/bootnodes.go` in `0xPolygon/bor`). Stale bootnodes → slow/no discovery.
- `--prune.mode` is **locked after first init** (see §8).

```bash
sudo systemctl daemon-reload
sudo systemctl enable polygon-erigon   # start it per §6 ordering
```

---

## 6. Bootstrap order (every start)

1. Start **Heimdall**, wait for `catching_up: false` (`curl localhost:26657/status`).
2. Start **Bor/Erigon**.

```bash
sudo systemctl start polygon-heimdall
# ...wait for catching_up:false...
sudo systemctl start polygon-erigon
```

The Erigon unit is ordered `After=polygon-heimdall.service`, but that only controls
*process* start, not consensus readiness — wait for the tip on first bring-up.

---

## 7. Router port-forward (required for healthy peering)

Bor needs inbound reachability or it depends entirely on outbound dials to a
small, often-saturated peer pool. Forward **both protocols**:

- **TCP 30403 → \<host LAN IP\>:30403**
- **UDP 30403 → \<host LAN IP\>:30403**  ← devp2p discovery is UDP; don't skip it.

Verify from outside (no router login needed) with a multi-node TCP probe such as
`check-host.net` against `<your public IP>:30403`. For UDP, stand up a temporary
UDP echo on 30403 and probe that (a silent discovery port can't be tested with a
generic UDP probe). `--nat=stun` lets Erigon learn its public IP automatically.

---

## 8. Verification & monitoring

```bash
# peers (want a healthy non-zero count, e.g. dozens)
curl -s -X POST http://127.0.0.1:8645 -H 'Content-Type: application/json' \
  --data '{"jsonrpc":"2.0","method":"net_peerCount","params":[],"id":1}'

# current block (should climb off 0x0 once syncing)
curl -s -X POST http://127.0.0.1:8645 -H 'Content-Type: application/json' \
  --data '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}'

# live logs
sudo journalctl -u polygon-erigon -f
```

Healthy signs: peer count in the dozens; no recurring `[p2p] No GoodPeers` or
`[sync] can't use any peers to download blocks`; Headers/Bodies stages advancing.

---

## 9. Pitfalls hit during this deployment (and the fix)

| Symptom | Root cause | Fix |
|---|---|---|
| Reachable node, discovers peers, but **0 good peers**, stuck at block 0, `No GoodPeers` | Built from **`erigontech/erigon`** (Polygon support frozen at v3.1; stale bor code, behind on forks) | Rebuild from **`0xPolygon/erigon`** latest release |
| `error while loading shared libraries: libsilkworm_capi.so` | `.so` only in `~/go` module cache; service has `ProtectHome=true` | Copy lib to `/usr/local/lib` + `ldconfig` |
| `flag provided but not defined: -discovery.v4` | 0xPolygon fork uses geth-style discovery flags; discv4 is default | Remove `--discovery.v4` (use `--v5disc` only if you want v5) |
| `changing --prune.* flags is prohibited` | Datadir was initialized in a different prune mode | Pick the mode **before** first init; to change, wipe + re-init the erigon datadir (heimdall untouched) |
| Heimdall genesis rejected (`evidence.max_age`) | Used the repo's pre-migration v1 genesis | Use the ~2.36 GB migrated dump from the GCS bucket |
| Genesis JSON corrupt after download | `curl -C -` resumed onto the `init` placeholder file | Download to `.part`, atomic `mv`, gate on `verify-genesis` |
| Heimdall install script 403s | GitHub API rate-limited to 60/hr | Discover asset URLs from the release `expanded_assets` HTML page |
| Erigon won't start, `bind: address already in use` (9090) | private gRPC default 9090 = Prometheus | Set `--private.api.addr=127.0.0.1:9191` |

---

## 10. Coexisting with an Ethereum mainnet node

This host also runs a standalone ETH mainnet node on upstream `erigon`. Keep them
**fully separate**:

- Separate binaries: `/usr/local/bin/erigon` (ETH) vs `/usr/local/bin/erigon-bor`
  (Polygon). Never share one binary across the two chains.
- Separate datadirs, users, and the deconflicted ports in §1.
- The ETH node can double as Heimdall's L1 `eth_rpc_url` (`http://127.0.0.1:8545`).
```
