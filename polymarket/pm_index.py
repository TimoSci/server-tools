#!/usr/bin/env python3
"""pm_index.py — build a local Polymarket market-name index from the local Bor node.

One resumable pass over Polygon history collects the events that link an outcome token to its
question text, into SQLite (markets.db next to this file):

  TokenRegistered(uint256 indexed token0, uint256 indexed token1, bytes32 indexed conditionId)
      legacy CTF exchanges — still the token registry used by V2 trading
  ConditionPreparation(bytes32 indexed conditionId, address indexed oracle, bytes32 indexed questionId, uint256)
      Conditional Tokens contract
  QuestionInitialized(bytes32 indexed questionID, uint256 indexed ts, address indexed creator, bytes ancillaryData, ...)
      UMA CTF adapters (binary markets) — ancillaryData holds "q: title: ..., description: ..."
  MarketPrepared(bytes32 indexed marketId, address indexed oracle, uint256 feeBips, bytes data)
  QuestionPrepared(bytes32 indexed marketId, bytes32 indexed questionId, uint256 index, bytes data)
      NegRisk adapter (multi-outcome markets)

Bor only log-indexes the last ~2.35M blocks; older ranges are scanned unindexed and Bor aborts any
eth_getLogs after 30 s, so chunks shrink automatically on timeout. Safe to stop and re-run: finished
chunks are recorded in the db. Re-run later to pick up new markets (only new blocks are scanned).

  python3 pm_index.py              # scan from START_BLOCK (or where it left off) to head
  python3 pm_index.py --status     # progress + row counts
"""
import json, sqlite3, sys, threading, time, urllib.request, concurrent.futures as cf
from pathlib import Path

RPC = "http://127.0.0.1:8645"
DB = Path(__file__).with_name("markets.db")
START_BLOCK = 30_000_000          # mid-2022; Polymarket's CTF exchange launched later that year
WORKERS = 8
CHUNK_UNINDEXED, MIN_CHUNK = 20_000, 250   # grid size; halves on timeout down to MIN_CHUNK

CTF = "0x4D97DCd97eC945f40cF65F87097ACe5EA0476045"
LEGACY_EXCHANGES = ["0x4bFb41d5B3570DeFd03C39a9A4D8dE6Bd8B8982E", "0xC5d563A36AE78145C45a50134d48A1215220f80a"]
NEGRISK_ADAPTER = "0xd91E80cF2E7be2e162c6513ceD06f1dD0dA35296"

def rpc(method, params):
    req = urllib.request.Request(RPC, json.dumps({"jsonrpc": "2.0", "id": 1, "method": method,
                                 "params": params}).encode(), {"Content-Type": "application/json"})
    r = json.load(urllib.request.urlopen(req, timeout=120))
    if "error" in r: raise RuntimeError(r["error"].get("message", r["error"]))
    return r["result"]

def sha3(sig): return rpc("web3_sha3", ["0x" + sig.encode().hex()])
T_REG  = sha3("TokenRegistered(uint256,uint256,bytes32)")
T_PREP = sha3("ConditionPreparation(bytes32,address,bytes32,uint256)")
T_UMA  = sha3("QuestionInitialized(bytes32,uint256,address,bytes,address,uint256,uint256)")
T_NRM  = sha3("MarketPrepared(bytes32,address,uint256,bytes)")
T_NRQ  = sha3("QuestionPrepared(bytes32,bytes32,uint256,bytes)")
TOPICS = [T_REG, T_PREP, T_UMA, T_NRM, T_NRQ]

def abi_bytes(data_hex, word):
    d = data_hex[2:]; off = int(d[word*64:(word+1)*64], 16) * 2
    n = int(d[off:off+64], 16) * 2
    return bytes.fromhex(d[off+64:off+64+n]).decode("utf-8", "replace")

def open_db():
    db = sqlite3.connect(DB, timeout=60, check_same_thread=False)
    db.executescript("""
      PRAGMA journal_mode=WAL;
      CREATE TABLE IF NOT EXISTS tokens(token TEXT PRIMARY KEY, complement TEXT, condition_id TEXT, block INT);
      CREATE TABLE IF NOT EXISTS conditions(condition_id TEXT PRIMARY KEY, oracle TEXT, question_id TEXT, outcomes INT, block INT);
      CREATE TABLE IF NOT EXISTS questions(question_id TEXT PRIMARY KEY, source TEXT, market_id TEXT, text TEXT, block INT);
      CREATE TABLE IF NOT EXISTS negrisk_markets(market_id TEXT PRIMARY KEY, text TEXT, block INT);
      CREATE TABLE IF NOT EXISTS done(start INT PRIMARY KEY, stop INT);
      CREATE INDEX IF NOT EXISTS tokens_cond ON tokens(condition_id);
    """)
    return db

LOCK = threading.Lock()

def store(db, logs):
    rows = {"t": [], "c": [], "q": [], "m": []}
    for l in logs:
        t0, tp, blk, addr = l["topics"][0], l["topics"], int(l["blockNumber"], 16), l["address"].lower()
        try:
            if t0 == T_REG and addr in (a.lower() for a in LEGACY_EXCHANGES):
                a, b, cond = str(int(tp[1], 16)), str(int(tp[2], 16)), tp[3]
                rows["t"] += [(a, b, cond, blk), (b, a, cond, blk)]
            elif t0 == T_PREP and addr == CTF.lower():
                rows["c"].append((tp[1], "0x" + tp[2][-40:], tp[3], int(l["data"][2:66], 16), blk))
            elif t0 == T_UMA:
                rows["q"].append((tp[1], "uma:" + addr, None, abi_bytes(l["data"], 0), blk))
            elif t0 == T_NRQ and addr == NEGRISK_ADAPTER.lower():
                rows["q"].append((tp[2], "negrisk", tp[1], abi_bytes(l["data"], 1), blk))
            elif t0 == T_NRM and addr == NEGRISK_ADAPTER.lower():
                rows["m"].append((tp[1], abi_bytes(l["data"], 1), blk))
        except Exception:
            pass   # malformed / foreign event with a colliding signature
    with LOCK:
        db.executemany("INSERT OR REPLACE INTO tokens VALUES (?,?,?,?)", rows["t"])
        db.executemany("INSERT OR REPLACE INTO conditions VALUES (?,?,?,?,?)", rows["c"])
        db.executemany("INSERT OR REPLACE INTO questions VALUES (?,?,?,?,?)", rows["q"])
        db.executemany("INSERT OR REPLACE INTO negrisk_markets VALUES (?,?,?)", rows["m"])
        db.commit()

def scan(db, a, b):
    """Fetch [a,b]; split in half on Bor's 30 s timeout. Returns events stored."""
    try:
        logs = rpc("eth_getLogs", [{"fromBlock": hex(a), "toBlock": hex(b), "topics": [TOPICS]}])
    except RuntimeError as e:
        if "timed out" in str(e) and b - a + 1 > MIN_CHUNK:
            m = (a + b) // 2
            return scan(db, a, m) + scan(db, m + 1, b)
        raise
    store(db, logs)
    return len(logs)

def run():
    db = open_db()
    head = int(rpc("eth_blockNumber", []), 16)
    done = dict(db.execute("SELECT start, stop FROM done"))
    last = db.execute("SELECT MAX(stop) FROM done").fetchone()[0] or 0
    chunks = []
    for s in range(START_BLOCK, head + 1, CHUNK_UNINDEXED):     # fixed grid => stable across runs
        e = min(s + CHUNK_UNINDEXED - 1, head)
        if s not in done: chunks.append((s, e))
        elif done[s] < e: chunks.append((done[s] + 1, e))       # finish a chunk that ended at an old head
    total = sum(e - s + 1 for s, e in chunks); t0 = time.time(); scanned = 0; events = 0
    print(f"head {head:,}; {len(chunks):,} chunks / {total:,} blocks to scan (frontier was {last:,})", flush=True)

    def work(c):
        s, e = c
        for attempt in range(5):
            try:
                n = scan(db, s, e)
                grid = START_BLOCK + (s - START_BLOCK) // CHUNK_UNINDEXED * CHUNK_UNINDEXED
                with LOCK:
                    db.execute("INSERT OR REPLACE INTO done VALUES (?,?)", (grid, e)); db.commit()
                return e - s + 1, n
            except Exception as ex:
                time.sleep(5 * (attempt + 1)); err = ex
        print(f"  giving up on {s:,}-{e:,} for now: {err}", flush=True)
        return 0, 0

    with cf.ThreadPoolExecutor(WORKERS) as ex:
        for i, (nb, ne) in enumerate(ex.map(work, chunks), 1):
            scanned += nb; events += ne
            if i % 25 == 0 or i == len(chunks):
                el = time.time() - t0; rate = scanned / el if el else 0
                eta = (total - scanned) / rate / 3600 if rate else float("inf")
                print(f"{time.strftime('%H:%M:%S')} {scanned:,}/{total:,} blocks ({100*scanned/total:.1f}%) "
                      f"{events:,} events  {rate:,.0f} blk/s  ETA {eta:.1f} h", flush=True)
    status(db)

def status(db=None):
    db = db or open_db()
    q = lambda s: db.execute(s).fetchone()[0]
    print(f"tokens {q('SELECT COUNT(*) FROM tokens'):,}  conditions {q('SELECT COUNT(*) FROM conditions'):,}  "
          f"questions {q('SELECT COUNT(*) FROM questions'):,}  negrisk markets {q('SELECT COUNT(*) FROM negrisk_markets'):,}")
    print(f"chunks done {q('SELECT COUNT(*) FROM done'):,}, scanned up to block {q('SELECT MAX(stop) FROM done') or 0:,}")

if __name__ == "__main__":
    status() if "--status" in sys.argv else run()
