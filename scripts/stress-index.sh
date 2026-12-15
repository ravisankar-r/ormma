#!/bin/bash
# Core ML stress run (release build). Usage: scripts/stress-index.sh [passes] [index-runs] [files] [queries]
#   1. indexes a generated mixed folder (default 60 files) <index-runs> times (default 20) in fresh databases;
#   2. builds a shared database and sends <queries> (default 500) distinct search_passages calls to ormma-mcp.
# Exits non-zero on any crash, missing reply, or error reply. Output goes to $TMPDIR/ormma-stress-*.log.
set -u
cd "$(dirname "$0")/.."
PASSES=${1:-1}; RUNS=${2:-20}; FILES=${3:-60}; QUERIES=${4:-500}
LOG="${TMPDIR:-/tmp}/ormma-stress-$(date +%H%M%S).log"
swift build -c release --product ormma-stress --product ormma-mcp >"$LOG.build" 2>&1 || { echo "build failed, see $LOG.build"; exit 1; }
BIN=.build/release
for p in $(seq 1 "$PASSES"); do
  echo "pass $p: index x$RUNS ($FILES files)"
  "$BIN/ormma-stress" index "$RUNS" --files "$FILES" >>"$LOG" 2>&1 || { echo "FAIL pass $p index (exit $?), log $LOG"; exit 1; }
  "$BIN/ormma-stress" queries "$QUERIES" >>"$LOG" 2>&1 || { echo "FAIL pass $p in-process queries (exit $?), log $LOG"; exit 1; }
  D=$(mktemp -d); DB="$D/stress.sqlite"
  "$BIN/ormma-stress" mkdb "$DB" --files "$FILES" >>"$LOG" 2>&1 || { echo "FAIL pass $p mkdb (exit $?), log $LOG"; exit 1; }
  python3 - "$BIN/ormma-mcp" "$DB" "$QUERIES" <<'PY' || { echo "FAIL pass $p ormma-mcp (log $LOG)"; exit 1; }
import json, random, subprocess, sys
exe, db, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
words = "monthly fee contract invoice Gebühr Kündigung tarif 契約 refund delivery report budget server backup holiday".split()
rnd = random.Random(7)
msgs = [{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"stress","version":"1"}}}]
for i in range(1, n + 1):
    q = f"q{i} " + " ".join(rnd.choice(words) for _ in range(rnd.randint(1, 250 if i % 9 == 0 else 25)))
    msgs.append({"jsonrpc":"2.0","id":i,"method":"tools/call","params":{"name":"search_passages","arguments":{"query":q}}})
p = subprocess.run([exe, "--db", db], input="\n".join(json.dumps(m) for m in msgs) + "\n", capture_output=True, text=True)
replies = []
for l in p.stdout.splitlines():
    try: replies.append(json.loads(l))
    except ValueError: pass  # Core ML prints stray diagnostics on stdout
ok = sum(1 for r in replies if r.get("id", 0) and "result" in r and not r["result"].get("isError"))
print(f"ormma-mcp exit={p.returncode} replies={len(replies)} ok={ok}/{n}")
if p.returncode != 0 or ok != n:
    print(p.stderr[-500:]); sys.exit(1)
PY
  rm -rf "$D"
done
echo "STRESS PASSED ($PASSES pass(es))"
