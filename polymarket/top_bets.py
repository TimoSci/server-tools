#!/usr/bin/env python3
"""top_bets.py — biggest Polymarket bets (taker orders) by collateral volume, from the local Bor node.

  python3 top_bets.py [HOURS=24] [TOP=5]

Trades: OrdersMatched events of Polymarket CTF Exchange V2 + NegRisk CTF Exchange V2.
  event OrdersMatched(bytes32 indexed takerOrderHash, address indexed takerOrderMaker,
                      Side side, uint256 tokenId, uint256 makerAmountFilled, uint256 takerAmountFilled)
  BUY  (side=0): taker pays makerAmountFilled collateral, receives takerAmountFilled shares
  SELL (side=1): taker gives makerAmountFilled shares, receives takerAmountFilled collateral
Names: V2 passes the market's conditionId as matchOrders' first argument; conditionId -> question
text comes from markets.db, built by pm_index.py (run it first, and again now and then for new
markets). Everything is on-chain — no Polymarket API (its domains are DNS-blocked on this host).

Notes: the transaction index only covers Bor's last ~2.35M blocks (history.transactions), so
HOURS beyond ~54 days won't resolve names; amounts assume pUSD (6 decimals, checked on-chain).
"""
import json, sqlite3, sys, time, urllib.request, concurrent.futures as cf
from pathlib import Path

RPC = "http://127.0.0.1:8645"
DB = Path(__file__).with_name("markets.db")
EXCHANGES = {"0xe111180000d2663c0091e4f400237545b87b996b": "CTFExchangeV2",
             "0xe2222d279d744050d28e00520010520000310f59": "NegRiskCtfExchangeV2"}
PUSD = "0xC011a7E12a19f7B1f670d46F03B03f3342E82DFB"
CTF = "0x4D97DCd97eC945f40cF65F87097ACe5EA0476045"
HOURS = float(sys.argv[1]) if len(sys.argv) > 1 else 24
TOP = int(sys.argv[2]) if len(sys.argv) > 2 else 5
CHUNK = 500

def rpc(method, params):
    req = urllib.request.Request(RPC, json.dumps({"jsonrpc": "2.0", "id": 1, "method": method,
                                 "params": params}).encode(), {"Content-Type": "application/json"})
    r = json.load(urllib.request.urlopen(req, timeout=120))
    if "error" in r: raise RuntimeError(r["error"])
    return r["result"]

def sha3(text): return rpc("web3_sha3", ["0x" + text.encode().hex()])
def h32(x): return "0x%064x" % x if isinstance(x, int) else "0x" + x[2:].rjust(64, "0")
TOPIC = sha3("OrdersMatched(bytes32,address,uint8,uint256,uint256,uint256)")
SEL_MATCH = "0x3c2b4399"                                   # matchOrders(bytes32 conditionId, ...)
SEL_COLL = sha3("getCollectionId(bytes32,bytes32,uint256)")[:10]
SEL_POS = sha3("getPositionId(address,bytes32)")[:10]
SEL_GETCOL = sha3("getCollateral()")[:10]
SEL_GETCTFCOL = sha3("getCtfCollateral()")[:10]
DEC = int(rpc("eth_call", [{"to": PUSD, "data": "0x313ce567"}, "latest"]), 16)
def block_ts(n): return int(rpc("eth_getBlockByNumber", [hex(n), False])["timestamp"], 16)

# ---- 1. collect bets ----------------------------------------------------------------------
head = int(rpc("eth_blockNumber", []), 16); now = block_ts(head); cutoff = now - HOURS * 3600
lo, hi = max(head - int(HOURS * 3600 / 2) - 50_000, 0), head      # ~2 s blocks; binary-search start
while lo < hi:
    mid = (lo + hi) // 2
    lo, hi = (mid + 1, hi) if block_ts(mid) < cutoff else (lo, mid)
start = lo

def fetch(a):
    return rpc("eth_getLogs", [{"fromBlock": hex(a), "toBlock": hex(min(a + CHUNK - 1, head)),
                                "address": list(EXCHANGES), "topics": [TOPIC]}])

t0 = time.time(); bets = []
with cf.ThreadPoolExecutor(8) as ex:
    for logs in ex.map(fetch, range(start, head + 1, CHUNK)):
        for l in logs:
            d = l["data"][2:]; side, token, mk, tk = (int(d[i:i+64], 16) for i in range(0, 256, 64))
            bets.append(dict(usd=(mk if side == 0 else tk) / 10**DEC, shares=(tk if side == 0 else mk) / 10**DEC,
                             side="BUY" if side == 0 else "SELL", token=token, exchange=l["address"].lower(),
                             trader="0x" + l["topics"][2][-40:], tx=l["transactionHash"], block=int(l["blockNumber"], 16)))
total = sum(b["usd"] for b in bets)
print(f"Blocks {start:,}-{head:,} ({HOURS:g} h) scanned in {time.time()-t0:.0f}s: "
      f"{len(bets):,} taker orders, total volume ${total:,.0f}\n")

# ---- 2. resolve market names on-chain ----------------------------------------------------
db = sqlite3.connect(DB) if DB.exists() else None
if db is None: print("(markets.db missing — run pm_index.py to get market names)\n")

def title(text):
    for key in ("title:", "question:", "q:"):    # UMA: "q: title: …"; NegRisk: "question: …"
        if text and key in text:
            t = text.split(key, 1)[1].strip()
            return t.split(", description:")[0].split(" description:")[0].strip()
    return (text or "")[:160]

def condition_of(b):
    tx = rpc("eth_getTransactionByHash", [b["tx"]])
    if tx and (tx.get("to") or "").lower() in EXCHANGES and tx["input"][:10] == SEL_MATCH:
        return "0x" + tx["input"][10:74]
    if db:                                                   # legacy-registered token
        r = db.execute("SELECT condition_id FROM tokens WHERE token=?", (str(b["token"]),)).fetchone()
        if r: return r[0]
    return None

_cols = {}
def collaterals(exchange):
    """CTF positions are keyed by the exchange's CTF collateral: NegRisk uses a wrapped token
    (getCtfCollateral), the plain exchange uses pUSD (getCollateral)."""
    if exchange not in _cols:
        _cols[exchange] = []
        for sel in (SEL_GETCTFCOL, SEL_GETCOL):
            try: _cols[exchange].append("0x" + rpc("eth_call", [{"to": exchange, "data": sel}, "latest"])[-40:])
            except RuntimeError: pass
    return _cols[exchange]

def outcome_of(exchange, token, cond):
    for idx, name in ((1, "YES"), (2, "NO")):        # indexSet 1 = first outcome, 2 = second
        coll = rpc("eth_call", [{"to": CTF, "data": SEL_COLL + h32(0)[2:] + h32(cond)[2:] + h32(idx)[2:]}, "latest"])
        for col in collaterals(exchange):
            pos = rpc("eth_call", [{"to": CTF, "data": SEL_POS + h32(col)[2:] + coll[2:]}, "latest"])
            if int(pos, 16) == token: return name
    return "?"

def describe(b):
    cond = condition_of(b)
    if not cond: return "(market id not found)", "?"
    outcome = outcome_of(b["exchange"], b["token"], cond)
    if not db: return f"(condition {cond})", outcome
    c = db.execute("SELECT question_id FROM conditions WHERE condition_id=?", (cond,)).fetchone()
    if not c: return f"(condition {cond} not in markets.db yet)", outcome
    q = db.execute("SELECT text, market_id FROM questions WHERE question_id=?", (c[0],)).fetchone()
    if not q: return f"(question {c[0]} not in markets.db yet)", outcome
    name = title(q[0])
    if q[1]:                                                 # NegRisk: prefix the parent event's title
        m = db.execute("SELECT text FROM negrisk_markets WHERE market_id=?", (q[1],)).fetchone()
        if m and title(m[0]) and title(m[0]) not in name: name = f"{title(m[0])} — {name}"
    return name, outcome

for i, b in enumerate(sorted(bets, key=lambda b: -b["usd"])[:TOP], 1):
    name, outcome = describe(b)
    ts = time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime(block_ts(b["block"])))
    price = b["usd"] / b["shares"] if b["shares"] else 0
    print(f"{i}. ${b['usd']:,.0f}  {b['side']} {outcome}  {b['shares']:,.0f} shares @ ${price:.3f}")
    print(f"   {name}")
    print(f"   {ts}  trader {b['trader']}  tx {b['tx']}\n")
