#!/bin/sh

# Tests for reth/node-status.sh (the healthcheck status report) and for the snapshot download
# marker written by reth/entrypoint.sh.
# Run from anywhere with any POSIX sh: sh test/node_status_test.sh
# Needs jq and the helper library of dappnode/staker-package-scripts, by default checked out next
# to this repository (override with NODE_STATUS_TOOLS=<path to node_status_tools.sh>).
# The network is stubbed by a curl function.

cd "$(dirname "$0")/.." || exit 1
NODE_STATUS_TOOLS=${NODE_STATUS_TOOLS:-../staker-package-scripts/scripts/node_status_tools.sh}
if [ ! -f "$NODE_STATUS_TOOLS" ]; then
    echo "Helper library not found: $NODE_STATUS_TOOLS (set NODE_STATUS_TOOLS)" >&2
    exit 1
fi
SCRIPT=./reth/node-status.sh
ENTRYPOINT=./reth/entrypoint.sh

PASS=0
FAIL=0
TMP=$(mktemp -d) || exit 1
NODE_STATUS_DIR="$TMP/status"
mkdir -p "$NODE_STATUS_DIR"
HELPER_PIDS=""
# shellcheck disable=SC2329 # called by the EXIT trap
cleanup() {
    for pid in $HELPER_PIDS; do kill "$pid" 2>/dev/null; done
    rm -rf "$TMP"
}
trap cleanup EXIT

# check <name> <expected> <actual>
check() {
    if [ "$2" = "$3" ]; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"
    fi
}

# Stubbed node. STUB_RPC: up (default) or down (connection refused). STUB_SYNCING, STUB_BLOCK and
# STUB_PEERS: JSON results of eth_syncing, eth_getBlockByNumber and net_peerCount. STUB_METRICS:
# body of the metrics endpoint, which refuses connections when unset. Each call is logged to
# $TMP/calls as "<url> <method> max-time=<seconds>".
# shellcheck disable=SC2329 # called by the library under test
curl() {
    _url=""
    _data=""
    _max_time=""
    while [ $# -gt 0 ]; do
        case $1 in
        --data) _data=$2 && shift ;;
        --max-time) _max_time=$2 && shift ;;
        http://*) _url=$1 ;;
        esac
        shift
    done
    _method=""
    [ -n "$_data" ] && _method=$(printf '%s' "$_data" | jq -r .method)
    echo "$_url $_method max-time=$_max_time" >>"$TMP/calls"
    case $_url in
    */metrics)
        [ -n "${STUB_METRICS+set}" ] || return 7
        printf '%s' "$STUB_METRICS"
        return 0
        ;;
    esac
    [ "${STUB_RPC:-up}" = up ] || return 7
    case $_method in
    eth_syncing) _result=$STUB_SYNCING ;;
    eth_getBlockByNumber) _result=$STUB_BLOCK ;;
    net_peerCount) _result=$STUB_PEERS ;;
    *) _result=null ;;
    esac
    printf '{"jsonrpc":"2.0","id":1,"result":%s}' "$_result"
}

# Runs the healthcheck script with the stubbed curl: sets OUT (stdout), RC, LINES and CALLS
run_status() {
    : >"$TMP/calls"
    # shellcheck disable=SC1090
    OUT=$(. "$SCRIPT" 2>"$TMP/stderr")
    RC=$?
    LINES=$(printf '%s\n' "$OUT" | grep -c .)
    CALLS=$(cat "$TMP/calls")
}

# Fails unless OUT is one JSON object that follows the status report contract
validate() {
    _errors=$(printf '%s\n' "$OUT" | jq -r '
        def int: type == "number" and . == floor and . >= 0;
        def short($n): type == "string" and length > 0 and length <= $n;
        [
            (if .version != 1 then "version" else empty end),
            (if (.state | IN("starting", "syncing", "synced", "error")) | not then "state" else empty end),
            (keys - ["version", "state", "phase", "progress", "height", "headTime", "position", "target",
                "unit", "peers", "awaitingTarget", "background", "issues", "details"] | .[] | "unknown key \(.)"),
            (if has("phase") and (.phase | short(60) | not) then "phase" else empty end),
            (if has("progress") and ((.progress | type) != "number" or .progress < 0 or .progress > 100
                or (.state != "synced" and .progress > 99.9)) then "progress" else empty end),
            (["height", "headTime", "position", "target", "peers"][] as $k
                | if has($k) and (.[$k] | int | not) then $k else empty end),
            (if has("awaitingTarget") and .awaitingTarget != true then "awaitingTarget" else empty end),
            (if has("background") and (.background | short(60) | not) then "background" else empty end),
            (if has("issues") and ((.issues | type) != "array" or (.issues | length) > 5
                or any(.issues[]; short(120) | not)) then "issues" else empty end),
            (if has("details") and ((.details | type) != "array" or (.details | length) > 8
                or any(.details[]; (.label | short(40) | not) or (.value | short(120) | not))) then "details" else empty end),
            (if has("progress") and (has("position") or has("target")) then "progress with position" else empty end),
            (if (tojson | utf8bytelength) > 2048 then "size" else empty end)
        ] | join(", ")' 2>/dev/null) || _errors="not JSON"
    check "$1: one line" 1 "$LINES"
    check "$1: follows the contract" "" "$_errors"
    check "$1: exit code" 0 "$RC"
}

# field <jq filter>: value from OUT, compact
field() {
    printf '%s\n' "$OUT" | jq -c "$1" 2>/dev/null
}

hex() {
    printf '"0x%x"' "$1"
}

# block <number> <timestamp>
block() {
    printf '{"number":%s,"timestamp":%s,"hash":"0xab"}' "$(hex "$1")" "$(hex "$2")"
}

# syncing <startingBlock> <currentBlock> <name:block>...: eth_syncing object as Reth builds it
syncing() {
    _start=$1
    _current=$2
    shift 2
    _stages=""
    for _stage in "$@"; do
        _stages="$_stages${_stages:+,}{\"name\":\"${_stage%%:*}\",\"block\":$(hex "${_stage#*:}")}"
    done
    printf '{"startingBlock":%s,"currentBlock":%s,"highestBlock":%s,"warpChunksAmount":null,"warpChunksProcessed":null,"stages":[%s]}' \
        "$(hex "$_start")" "$(hex "$_current")" "$(hex "$_current")" "$_stages"
}

# syncing_all <startingBlock> <currentBlock> <block> [name:block...]: every stage of Reth v2.10.1
# (StageId::ALL) at <block>, except the ones given
syncing_all() {
    _start_all=$1
    _current_all=$2
    _block_all=$3
    shift 3
    _overrides=" $* "
    set --
    for _name in Era Headers Bodies SenderRecovery Execution PruneSenderRecovery MerkleUnwind AccountHashing \
        StorageHashing MerkleExecute TransactionLookup IndexStorageHistory IndexAccountHistory Prune Finish; do
        _value=$_block_all
        case $_overrides in
        *" $_name:"*)
            _value=${_overrides#*" $_name:"}
            _value=${_value%% *}
            ;;
        esac
        set -- "$@" "$_name:$_value"
    done
    syncing "$_start_all" "$_current_all" "$@"
}

metrics_in_flight() {
    printf '# TYPE reth_downloaders_headers_in_flight_requests gauge\nreth_downloaders_headers_in_flight_requests %s\nreth_sync_checkpoint{stage="Headers"} 0\n' "$1"
}

# write_marker <pid> <phase> <progress>: marker as the entrypoint writes it
write_marker() {
    printf 'pid=%s\nphase=%s\nprogress=%s\n' "$1" "$2" "$3" >"$NODE_STATUS_DIR/snapshot-download"
}

# Starts a process whose command line names a download, like reth download, and sets DOWNLOAD_PID
start_fake_download() {
    sh -c 'sleep 60; :' reth-download &
    DOWNLOAD_PID=$!
    HELPER_PIDS="$HELPER_PIDS $DOWNLOAD_PID"
}

NOW=1764500000
STUB_BLOCK=$(block 21000000 "$NOW")
STUB_PEERS='"0x19"'

echo "starting"
STUB_RPC=down
run_status
validate "node down"
check "node down: report" '{"version":1,"state":"starting"}' "$OUT"
check "node down: only eth_syncing called" "http://127.0.0.1:8545 eth_syncing max-time=2" "$CALLS"

start_fake_download
write_marker "$DOWNLOAD_PID" "Downloading snapshot" "12.3"
run_status
validate "snapshot download"
check "snapshot download: report" '{"version":1,"state":"starting","phase":"Downloading snapshot","progress":12.3}' "$OUT"

write_marker "$DOWNLOAD_PID" "Extracting snapshot" ""
run_status
validate "snapshot extraction without progress"
check "snapshot extraction without progress: report" '{"version":1,"state":"starting","phase":"Extracting snapshot"}' "$OUT"

write_marker "$DOWNLOAD_PID" "Downloading snapshot" "100"
run_status
check "snapshot download: progress never 100 while running" "99.9" "$(field .progress)"

sleep 60 &
OTHER_PID=$!
HELPER_PIDS="$HELPER_PIDS $OTHER_PID"
write_marker "$OTHER_PID" "Downloading snapshot" "50"
run_status
check "marker naming a process that is not a download is ignored" '{"version":1,"state":"starting"}' "$OUT"

sh -c 'exit 0' &
DEAD_PID=$!
wait "$DEAD_PID"
write_marker "$DEAD_PID" "Downloading snapshot" "50"
run_status
check "marker of a finished download is ignored" '{"version":1,"state":"starting"}' "$OUT"

write_marker "" "Downloading snapshot" "50"
run_status
check "marker without pid is ignored" '{"version":1,"state":"starting"}' "$OUT"

printf 'garbage\n' >"$NODE_STATUS_DIR/snapshot-download"
run_status
validate "garbage marker"
check "garbage marker: plain starting" '{"version":1,"state":"starting"}' "$OUT"

echo "synced"
STUB_RPC=up
STUB_SYNCING=false
write_marker "$DOWNLOAD_PID" "Downloading snapshot" "12.3"
run_status
validate "synced"
check "synced: report" "{\"version\":1,\"state\":\"synced\",\"height\":21000000,\"headTime\":$NOW,\"peers\":25}" "$OUT"
check "synced: a marker is ignored once the RPC answers" "null" "$(field .phase)"
check "synced: no metrics call" "" "$(printf '%s\n' "$CALLS" | grep metrics)"
rm -f "$NODE_STATUS_DIR/snapshot-download"

STUB_PEERS='"0x0"'
run_status
check "synced with no peers: peers 0, no issue" "0 null" "$(field .peers) $(field .issues)"
STUB_PEERS='"0x19"'

echo "pipeline stages"
# Fixture from the dappmanager's previous parser: 20 of the 84 points of the stages present are
# done, plus half of Execution's 60
STUB_SYNCING=$(syncing 0 0 Headers:20000000 Bodies:20000000 SenderRecovery:20000000 Execution:10000000 MerkleExecute:0)
STUB_BLOCK=$(block 0 1438269973)
run_status
validate "executing"
check "executing: phase" '"Executing blocks"' "$(field .phase)"
check "executing: weighted progress" "59.5" "$(field .progress)"
check "executing: head and peers" "0 1438269973 25" "$(field .height) $(field .headTime) $(field .peers)"
check "executing: no target or awaitingTarget" "null null null" "$(field .position) $(field .target) $(field .awaitingTarget)"
check "executing: stage detail" '[{"label":"Pipeline stage","value":"Execution, block 10,000,000 of 20,000,000"}]' "$(field .details)"
check "executing: no metrics call" "" "$(printf '%s\n' "$CALLS" | grep metrics)"

# A genesis sync on Reth v2.10.1: every stage listed in database order, Era never ran (no --era.enable)
# and stays at genesis, bodies at 40 %
STUB_SYNCING=$(syncing 0 0 AccountHashing:0 Bodies:400000 Era:0 Execution:0 Finish:0 Headers:1000000 \
    IndexAccountHistory:0 IndexStorageHistory:0 MerkleExecute:0 MerkleUnwind:0 Prune:0 PruneSenderRecovery:0 \
    SenderRecovery:0 StorageHashing:0 TransactionLookup:0)
run_status
validate "bodies"
check "bodies: phase, Era at genesis is skipped" '"Downloading blocks"' "$(field .phase)"
check "bodies: progress" "9" "$(field .progress)"

STUB_SYNCING=$(syncing 0 0 Era:0 Headers:1000000 Bodies:1000000 SenderRecovery:250000 Execution:0)
run_status
check "sender recovery: phase" '"Recovering transaction senders"' "$(field .phase)"

# Archive mode: PruneSenderRecovery is not in the pipeline and keeps its genesis checkpoint
STUB_SYNCING=$(syncing 0 0 Era:0 Headers:1000000 Bodies:1000000 SenderRecovery:1000000 Execution:1000000 \
    PruneSenderRecovery:0 MerkleUnwind:1000000 AccountHashing:500000 StorageHashing:0 MerkleExecute:0 \
    TransactionLookup:0 IndexStorageHistory:0 IndexAccountHistory:0 Prune:0 Finish:0)
run_status
check "state trie: phase, unused PruneSenderRecovery is skipped" '"Building the state trie"' "$(field .phase)"
check "state trie: progress" "81.5" "$(field .progress)"

# Full mode: PruneSenderRecovery runs right after Execution
STUB_SYNCING=$(syncing 0 0 Headers:1000000 Bodies:1000000 SenderRecovery:1000000 Execution:1000000 \
    PruneSenderRecovery:300000 MerkleUnwind:0 AccountHashing:0)
run_status
check "prune sender recovery: phase" '"Pruning"' "$(field .phase)"

# After a snapshot download: the index stages were reset to 0 and are rebuilt up to the snapshot block
S=24500000
STUB_SYNCING=$(syncing_all "$S" "$S" "$S" Era:0 TransactionLookup:0 IndexStorageHistory:0 IndexAccountHistory:0)
STUB_BLOCK=$(block "$S" "$NOW")
run_status
validate "index rebuild"
check "index rebuild: phase" '"Indexing transactions"' "$(field .phase)"
check "index rebuild: progress" "90" "$(field .progress)"
check "index rebuild: not awaiting" "null" "$(field .awaitingTarget)"

STUB_SYNCING=$(syncing_all "$S" "$S" "$S" Era:0 IndexStorageHistory:12250000 IndexAccountHistory:0)
run_status
check "state history index: phase" '"Indexing state history"' "$(field .phase)"
check "state history index: progress" "95.5" "$(field .progress)"

# Stage names the table does not know, stale checkpoints of removed stages and malformed entries
STUB_SYNCING=$(printf '%s' "$(syncing 0 0 Headers:20000000 Bodies:20000000 SenderRecovery:20000000 Execution:10000000 MerkleExecute:0 \
    MerkleChangeSets:5 StaticFile:30000000 SomeFutureStage:40000000)" |
    jq -c '.stages += [{"name": "Broken", "block": "xyz"}, {"block": "0x1"}, "text", {"stage_name": "Odd", "block_number": "0x10"}]')
run_status
validate "unknown stages"
check "unknown stages are ignored" '"Executing blocks" 59.5' "$(field .phase) $(field .progress)"

STUB_SYNCING=$(syncing 0 0 MerkleChangeSets:5 SomeFutureStage:40000000)
run_status
validate "only unknown stages"
check "only unknown stages: no phase" "null null null" "$(field .phase) $(field .progress) $(field .awaitingTarget)"

# Every stage at the target but the latest block not moved yet: the end of the pipeline
STUB_SYNCING=$(syncing_all 0 1000 2000000 Finish:1000)
run_status
validate "finishing"
check "finishing: phase and capped progress" '"Finishing" 99.9' "$(field .phase) $(field .progress)"

# Era import (--era.enable): Era runs ahead of every other stage and the target is unknown
STUB_SYNCING=$(syncing 0 0 Era:5000000 Headers:0 Bodies:0 Execution:0)
run_status
validate "era import"
check "era import: phase without progress" '"Importing history files" null' "$(field .phase) $(field .progress)"

# Erigon-style keys, as the previous parser accepted them
STUB_SYNCING='{"startingBlock":"0x0","currentBlock":"0x0","highestBlock":"0x0","stages":[{"stage_name":"Headers","block_number":"0x64"},{"stage_name":"Bodies","block_number":"0x0"}]}'
run_status
check "stage_name and block_number keys" '"Downloading blocks"' "$(field .phase)"

echo "nothing to sync towards"
# Fixture from the dappmanager's previous parser: every stage at the latest block
STUB_SYNCING=$(syncing 0 15000000 Headers:15000000 Execution:15000000)
STUB_BLOCK=$(block 15000000 "$NOW")
unset STUB_METRICS
run_status
validate "awaiting target"
check "awaiting target: report" "{\"version\":1,\"state\":\"syncing\",\"height\":15000000,\"headTime\":$NOW,\"peers\":25,\"awaitingTarget\":true}" "$OUT"
check "awaiting target: metrics asked once" "1" "$(printf '%s\n' "$CALLS" | grep -c 'http://127.0.0.1:6060/metrics')"

# Restarted node: every stage of v2.10.1 moved to the latest block by the live sync, Era included
STUB_SYNCING=$(syncing_all 21000000 21000000 21000000)
STUB_METRICS=$(metrics_in_flight 0)
run_status
validate "restarted"
check "restarted: awaiting target, no phase" "true null" "$(field .awaitingTarget) $(field .phase)"

# A fresh database: everything at genesis, Era included
STUB_SYNCING=$(syncing_all 0 0 0)
STUB_BLOCK=$(block 0 1742212800)
run_status
check "genesis: awaiting target" "true" "$(field .awaitingTarget)"

# Pipeline after a snapshot that synced Era only up to the headers: Era behind the head is skipped
STUB_SYNCING=$(syncing_all 21000000 21000000 21000000 Era:0)
STUB_BLOCK=$(block 21000000 "$NOW")
run_status
check "Era at genesis does not hide an idle pipeline" "true" "$(field .awaitingTarget)"

# The Headers stage is downloading: it saves its checkpoint only at the end
STUB_METRICS=$(metrics_in_flight 4)
STUB_SYNCING=$(syncing_all 0 0 0)
run_status
validate "headers"
check "headers: phase, not awaiting" '"Downloading block headers" null null' "$(field .phase) $(field .awaitingTarget) $(field .progress)"

echo "partial answers"
STUB_SYNCING=$(syncing 0 15000000 Headers:15000000 Execution:15000000)
STUB_BLOCK=null
run_status
validate "no latest block"
check "no latest block: no head, no peers, no further calls" \
    '{"version":1,"state":"syncing","awaitingTarget":true}' "$OUT"
check "no latest block: calls" "2" "$(printf '%s\n' "$CALLS" | grep -c .)"

STUB_BLOCK=$(block 15000000 "$NOW")
STUB_SYNCING='{"startingBlock":"0x0","currentBlock":"0x1","highestBlock":"0x1"}'
run_status
validate "no stages"
check "no stages: plain syncing" "{\"version\":1,\"state\":\"syncing\",\"height\":15000000,\"headTime\":$NOW,\"peers\":25}" "$OUT"

STUB_SYNCING='{"startingBlock":"0x0","currentBlock":"0x1","highestBlock":"0x1","stages":[]}'
run_status
check "empty stages: plain syncing" "null null" "$(field .phase) $(field .awaitingTarget)"

STUB_PEERS=null
STUB_SYNCING=false
run_status
validate "no peer count"
check "no peer count: peers left out" "null 15000000" "$(field .peers) $(field .height)"
check "stdout carries nothing else" "1" "$LINES"

echo "entrypoint snapshot marker"
# The marker functions of the entrypoint, without running it
eval "$(sed -n '/^write_snapshot_marker() {/,/^}/p; /^follow_snapshot_download() {/,/^}/p; /^download_snapshot() {/,/^}/p' "$ENTRYPOINT")"
SNAPSHOT_MARKER="$NODE_STATUS_DIR/snapshot-download"
ESC=$(printf '\033')
LINE_COLOR="${ESC}[2m2026-11-30T10:00:00.000000Z${ESC}[0m ${ESC}[32m INFO${ESC}[0m Downloading snapshot archives ${ESC}[3marchives${ESC}[0m${ESC}[2m=${ESC}[0m3/40 ${ESC}[3mprogress${ESC}[0m${ESC}[2m=${ESC}[0m12.3% ${ESC}[3melapsed${ESC}[0m${ESC}[2m=${ESC}[0m1h 2m ${ESC}[3meta${ESC}[0m${ESC}[2m=${ESC}[0m3h 4m ${ESC}[3mbytes${ESC}[0m${ESC}[2m=${ESC}[0m1.00 GB/8.00 GB"
LINE_PLAIN="2026-11-30T12:00:00.000000Z  INFO Extracting snapshot archives archives=39/40 progress=97.5% elapsed=5h 1m eta=2m 3s bytes=1.20 TB/1.23 TB"
printf '%s\n%s\n' "$LINE_COLOR" "other line" >"$TMP/download1.log"
OUT=$(follow_snapshot_download 4242 <"$TMP/download1.log")
check "follow: output passed through unchanged" "$(cat "$TMP/download1.log")" "$OUT"
check "follow: marker from a colored line" "pid=4242 phase=Downloading snapshot progress=12.3" "$(tr '\n' ' ' <"$SNAPSHOT_MARKER" | sed 's/ $//')"
printf '%s\n' "$LINE_PLAIN" | follow_snapshot_download 4242 >/dev/null
check "follow: marker from a plain line" "pid=4242 phase=Extracting snapshot progress=97.5" "$(tr '\n' ' ' <"$SNAPSHOT_MARKER" | sed 's/ $//')"
printf '%s\n' "x INFO Verifying snapshot archives archives=40/40 bytes=1 GB" | follow_snapshot_download 4242 >/dev/null
check "follow: line without progress" "pid=4242 phase=Verifying snapshot progress=" "$(tr '\n' ' ' <"$SNAPSHOT_MARKER" | sed 's/ $//')"

# download_snapshot with a stand-in for reth download that fails after a progress line
# shellcheck disable=SC2329 # called by download_snapshot
reth() {
    printf '%s\n' "$LINE_PLAIN"
    sleep 1
    cp "$SNAPSHOT_MARKER" "$TMP/marker_during_download"
    echo "error: connection reset" >&2
    return 3
}
rm -f "$SNAPSHOT_MARKER"
# shellcheck disable=SC2034 # read by download_snapshot
SNAPSHOT_MODE_FLAG=--full NETWORK=mainnet DATA_DIR="$TMP/data"
OUT=$(download_snapshot)
RC=$?
check "download: exit status of reth download" "3" "$RC"
check "download: output and errors passed through" "$(printf '%s\n%s' "$LINE_PLAIN" "error: connection reset")" "$OUT"
check "download: marker while running" "phase=Extracting snapshot progress=97.5" "$(sed -n '2,3p' "$TMP/marker_during_download" | tr '\n' ' ' | sed 's/ $//')"
check "download: marker and fifo removed at the end" "" "$(ls "$NODE_STATUS_DIR")"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
