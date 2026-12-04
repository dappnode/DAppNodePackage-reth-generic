#!/bin/sh

# shellcheck disable=SC1091
. /etc/profile

JWT_SECRET=$(get_jwt_secret_by_network "${NETWORK}")
echo "${JWT_SECRET}" >"${JWT_PATH}"

post_jwt_to_dappmanager "${JWT_PATH}"

DOWNLOAD_SNAPSHOT="${DOWNLOAD_SNAPSHOT:-true}"
ARCHIVE_NODE="${ARCHIVE_NODE:-false}"
STORAGE_MODE="${STORAGE_MODE:-full}"

case "${DOWNLOAD_SNAPSHOT}" in
true | false) ;;
*)
  echo "[ERROR - entrypoint] DOWNLOAD_SNAPSHOT must be 'true' or 'false'"
  exit 1
  ;;
esac

if [ "${ARCHIVE_NODE}" = true ]; then
  echo "[INFO - entrypoint] ARCHIVE_NODE=true detected; using STORAGE_MODE=archive"
  STORAGE_MODE="archive"
fi

case "${STORAGE_MODE}" in
full)
  STORAGE_MODE_FLAG="--full"
  SNAPSHOT_MODE_FLAG="--full"
  ;;
minimal)
  STORAGE_MODE_FLAG="--minimal"
  SNAPSHOT_MODE_FLAG="--minimal"
  ;;
archive)
  STORAGE_MODE_FLAG=""
  SNAPSHOT_MODE_FLAG="--archive"
  ;;
custom)
  STORAGE_MODE_FLAG="--block-interval 5 --prune.senderrecovery.full --prune.receipts.before 0 --prune.accounthistory.distance 10064 --prune.storagehistory.distance 10064"
  SNAPSHOT_MODE_FLAG=""
  ;;
*)
  echo "[ERROR - entrypoint] STORAGE_MODE must be 'full', 'minimal', 'archive', or 'custom'"
  exit 1
  ;;
esac

is_data_dir_initialized() {
  for path in \
    "${DATA_DIR}/${NETWORK}/db" \
    "${DATA_DIR}/${NETWORK}/reth.toml" \
    "${DATA_DIR}/${NETWORK}/static_files" \
    "${DATA_DIR}/${NETWORK}/rocksdb" \
    "${DATA_DIR}/db" \
    "${DATA_DIR}/reth.toml" \
    "${DATA_DIR}/static_files" \
    "${DATA_DIR}/rocksdb"; do
    if [ -e "${path}" ]; then
      return 0
    fi
  done

  return 1
}

# Read by the healthcheck (node-status) to report the snapshot download before Reth serves RPC
NODE_STATUS_DIR=/tmp/node-status
SNAPSHOT_MARKER="${NODE_STATUS_DIR}/snapshot-download"

# A marker left by a container that was killed mid-download must not outlive that run
rm -f "${SNAPSHOT_MARKER}"

# Writes the snapshot download marker atomically
# Arguments: PID of reth download, phase, progress in percent (may be empty)
write_snapshot_marker() {
  printf 'pid=%s\nphase=%s\nprogress=%s\n' "$1" "$2" "$3" >"${SNAPSHOT_MARKER}.tmp" &&
    mv -f "${SNAPSHOT_MARKER}.tmp" "${SNAPSHOT_MARKER}"
}

# Copies the output of reth download (stdin) to stdout and records the phase and progress of its
# periodic progress lines, e.g. "Downloading snapshot archives archives=3/40 progress=12.3% ..."
# Arguments: PID of reth download
follow_snapshot_download() {
  esc=$(printf '\033')
  while IFS= read -r line; do
    printf '%s\n' "${line}"
    case "${line}" in
    *"Downloading snapshot archives"*) phase="Downloading snapshot" ;;
    *"Extracting snapshot archives"*) phase="Extracting snapshot" ;;
    *"Verifying snapshot archives"*) phase="Verifying snapshot" ;;
    *) continue ;;
    esac
    # Field names carry color codes unless the output is plain
    progress=$(printf '%s\n' "${line}" | sed -e "s/${esc}\[[0-9;]*m//g" -n -e 's/.*[[:space:]]progress=\([0-9][0-9.]*\)%.*/\1/p')
    write_snapshot_marker "$1" "${phase}" "${progress}"
  done
}

# Runs reth download in the background, so its PID can vouch for the marker, and follows its output.
# Returns the exit status of reth download.
download_snapshot() {
  fifo="${NODE_STATUS_DIR}/snapshot-download.fifo"
  rm -f "${fifo}"
  if ! mkdir -p "${NODE_STATUS_DIR}" || ! mkfifo "${fifo}"; then
    # shellcheck disable=SC2086
    reth download -y ${SNAPSHOT_MODE_FLAG} --chain "${NETWORK}" --datadir "${DATA_DIR}"
    return $?
  fi
  # shellcheck disable=SC2086
  reth download -y ${SNAPSHOT_MODE_FLAG} --chain "${NETWORK}" --datadir "${DATA_DIR}" >"${fifo}" 2>&1 &
  download_pid=$!
  write_snapshot_marker "${download_pid}" "Downloading snapshot" ""
  follow_snapshot_download "${download_pid}" <"${fifo}"
  wait "${download_pid}"
  download_status=$?
  rm -f "${fifo}" "${SNAPSHOT_MARKER}" "${SNAPSHOT_MARKER}.tmp"
  return "${download_status}"
}

echo "[INFO - entrypoint] Running Reth client for network: ${NETWORK}"

if [ "${STORAGE_MODE}" = custom ]; then
  echo "[INFO - entrypoint] STORAGE_MODE=custom selected; skipping snapshot download"
elif [ "${DOWNLOAD_SNAPSHOT}" = true ]; then
  if is_data_dir_initialized; then
    echo "[INFO - entrypoint] Reth data directory already initialized; skipping snapshot download"
  elif [ "${NETWORK}" != mainnet ]; then
    # reth download only auto-discovers snapshots for Ethereum mainnet
    echo "[INFO - entrypoint] No Reth snapshot available for ${NETWORK}; syncing from genesis"
  else
    echo "[INFO - entrypoint] Downloading ${NETWORK} ${SNAPSHOT_MODE_FLAG#--} snapshot before starting Reth"
    if ! download_snapshot; then
      echo "[WARN - entrypoint] Snapshot download failed; falling back to syncing ${NETWORK} from genesis"
    fi
  fi
fi

# shellcheck disable=SC2086
exec reth \
  node \
  ${STORAGE_MODE_FLAG} \
  --chain "${NETWORK}" \
  --metrics 0.0.0.0:6060 \
  --datadir "${DATA_DIR}" \
  --addr 0.0.0.0 \
  --port "${P2P_PORT}" \
  --http \
  --http.addr 0.0.0.0 \
  --http.port 8545 \
  --http.corsdomain "*" \
  --ws \
  --ws.addr 0.0.0.0 \
  --ws.port 8546 \
  --ws.origins "*" \
  --rpc.max-blocks-per-filter="${RPC_MAX_BLOCKS_PER_FILTER}" \
  --authrpc.addr 0.0.0.0 \
  --authrpc.port 8551 \
  --authrpc.jwtsecret "${JWT_PATH}" ${EXTRA_OPTS}
