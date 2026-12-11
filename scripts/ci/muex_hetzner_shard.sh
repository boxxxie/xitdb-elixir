#!/usr/bin/env bash
set -euo pipefail

# Runs one sharded `mix muex` job on an ephemeral Hetzner cx43 VM baked from
# snapshot `463609822` (`xitdb-muex-cx43`), converts the JSON report to ZSTD
# Parquet, deletes the raw JSON, and copies only the Parquet + TSV summary back
# to the CI job.

: "${HCLOUD_TOKEN:?HCLOUD_TOKEN must be set in GitLab CI variables}"
: "${CI_JOB_ID:?CI_JOB_ID must be set}"
: "${SHARD_NAME:?SHARD_NAME must be set}"

if [ -z "${SHARD_FILES:-}" ]; then
  case "${SHARD_NAME}" in
    mutator)      SHARD_FILES="lib/xitdb/ash/mutator.ex" ;;
    query)        SHARD_FILES="lib/xitdb/ash/query.ex" ;;
    query_helpers)
      SHARD_FILES="lib/xitdb/ash/query/planner.ex,lib/xitdb/ash/query/aggregates.ex,lib/xitdb/ash/query/relations.ex,lib/xitdb/ash/query/expressions.ex,lib/xitdb/ash/query/post_process.ex"
      : "${MUEX_TEST_PATHS:=test/xitdb/ash/query/*_test.exs}"
      ;;
    cursor)       SHARD_FILES="lib/xitdb/cursor.ex,lib/xitdb/cursor/access_analyzer.ex" ;;
    search)       SHARD_FILES="lib/xitdb/ash/search.ex" ;;
    indexer)      SHARD_FILES="lib/xitdb/ash/indexer.ex" ;;
    core_xitdb)        SHARD_FILES="lib/xitdb.ex,lib/xitdb/ash/codec.ex" ;;
    ash_store)        SHARD_FILES="lib/xitdb/ash/store.ex" ;;
    ash_data_layer)   SHARD_FILES="lib/xitdb/ash/data_layer.ex" ;;
    ash_test_sandbox) SHARD_FILES="lib/xitdb/ash/test_sandbox.ex" ;;
    ash_runtime)      SHARD_FILES="lib/xitdb/ash/data_layer.ex,lib/xitdb/ash/store.ex,lib/xitdb/ash/test_sandbox.ex" ;;
    concurrency_lock)
      SHARD_FILES="lib/xitdb/process_lock.ex"
      : "${MUEX_TEST_PATHS:=test/xitdb/process_lock_test.exs}"
      ;;
    concurrency_ash)
      SHARD_FILES="lib/xitdb/ash/reconcile_serializer.ex,lib/xitdb/ash/projection_cursor.ex"
      : "${MUEX_TEST_PATHS:=test/xitdb/ash/reconcile_serializer_test.exs,test/xitdb/ash/projection_cursor_test.exs}"
      ;;
    concurrency_cas_cli)
      SHARD_FILES="lib/xitdb/cas.ex,lib/xitdb/shutdown_flusher.ex,lib/xitdb/cli/write_access.ex"
      : "${MUEX_TEST_PATHS:=test/xitdb/cas_test.exs,test/xitdb/shutdown_flusher_test.exs,test/xitdb/cli/write_access_test.exs}"
      ;;
    concurrency)
      SHARD_FILES="lib/xitdb/cas.ex,lib/xitdb/shutdown_flusher.ex,lib/xitdb/process_lock.ex,lib/xitdb/cli/write_access.ex,lib/xitdb/ash/reconcile_serializer.ex,lib/xitdb/ash/projection_cursor.ex"
      : "${MUEX_TEST_PATHS:=test/xitdb/cas_test.exs,test/xitdb/shutdown_flusher_test.exs,test/xitdb/process_lock_test.exs,test/xitdb/cli/write_access_test.exs,test/xitdb/ash/reconcile_serializer_test.exs,test/xitdb/ash/projection_cursor_test.exs}"
      ;;
    core_and_ash)      SHARD_FILES="lib/xitdb.ex,lib/xitdb/ash/data_layer.ex,lib/xitdb/ash/codec.ex,lib/xitdb/ash/store.ex,lib/xitdb/ash/test_sandbox.ex" ;;
    remaining_storage) SHARD_FILES="lib/xitdb/columnar.ex,lib/xitdb/columnar/page.ex,lib/xitdb/compression.ex,lib/xitdb/cache_owner.ex,lib/xitdb/ash/store/snapshot.ex,lib/xitdb/ash/store/lease_queue.ex" ;;
    remaining_dsl)     SHARD_FILES="lib/xitdb/pull.ex,lib/xitdb/selector.ex,lib/xitdb/dsl.ex,lib/xitdb/dsl/path_compiler.ex,lib/xitdb/tx_compiler.ex,lib/xitdb/ash/types/ranged_unit.ex" ;;
    remaining)         SHARD_FILES="lib/xitdb/ash/store/snapshot.ex,lib/xitdb/ash/store/lease_queue.ex,lib/xitdb/cache_owner.ex,lib/xitdb/pull.ex,lib/xitdb/selector.ex,lib/xitdb/dsl.ex,lib/xitdb/dsl/path_compiler.ex,lib/xitdb/tx_compiler.ex,lib/xitdb/columnar.ex,lib/xitdb/columnar/page.ex,lib/xitdb/compression.ex,lib/xitdb/ash/types/ranged_unit.ex" ;;
    *)
      echo "ERROR: Unknown SHARD_NAME '${SHARD_NAME}' and SHARD_FILES is not set" >&2
      exit 1
      ;;
  esac
fi

SERVER_NAME="muex-${CI_JOB_ID}"
KEY_NAME="muex-key-${CI_JOB_ID}"
SNAPSHOT_REF="${MUEX_SNAPSHOT:-463609822}"
SERVER_TYPES="${MUEX_SERVER_TYPES:-${MUEX_SERVER_TYPE:-cx43} cpx42 cx53 cpx52 cpx62}"
LOCATIONS="${MUEX_LOCATIONS:-fsn1 nbg1 hel1}"
TEST_PATHS="${MUEX_TEST_PATHS:-test/**/*_test.exs,test/**/*_spec.exs}"
DEADLINE_MIN="${MUEX_DEADLINE_MIN:-90}"
CONCURRENCY="${MUEX_CONCURRENCY:-8}"
TIMEOUT_MS="${MUEX_TIMEOUT_MS:-30000}"

mkdir -p .tmp/bin
export PATH="${PWD}/.tmp/bin:${HOME}/.local/bin:/usr/local/bin:${PATH}"
if ! command -v hcloud >/dev/null 2>&1; then
  echo "Installing hcloud CLI into .tmp/bin/hcloud..."
  curl -fsSL "https://github.com/hetznercloud/cli/releases/latest/download/hcloud-linux-amd64.tar.gz" \
    | tar -xz -C .tmp/bin hcloud
fi

# Initialize public GitHub submodules over HTTPS (CI runners may not have GitHub SSH keys)
if [ -f .gitmodules ]; then
  git -c url."https://github.com/".insteadOf="git@github.com:" submodule update --init
fi

USER_DATA_ARGS=()
CLOUD_INIT_FILE=""
if [ -n "${BESZEL_TOKEN:-}" ] && [ -n "${BESZEL_HUB_URL:-}" ]; then
  CLOUD_INIT_FILE=".tmp/beszel-cloud-init-${CI_JOB_ID}.yaml"
  (
    umask 077
    cat > "${CLOUD_INIT_FILE}" <<EOF
#cloud-config
runcmd:
  - |
    set -eu
    rm -f /etc/machine-id
    systemd-machine-id-setup
    rm -rf /var/lib/beszel-agent/*
    if ! command -v beszel-agent >/dev/null 2>&1; then
      curl -sL https://get.beszel.dev -o /tmp/install-agent.sh
      chmod +x /tmp/install-agent.sh
      /tmp/install-agent.sh -p 45876 -k "${BESZEL_KEY:-}" -t "${BESZEL_TOKEN}" -url "${BESZEL_HUB_URL}" || true
      rm -f /tmp/install-agent.sh
    fi
    mkdir -p /etc/systemd/system/beszel-agent.service.d
    cat > /etc/systemd/system/beszel-agent.service.d/ephemeral.conf <<'INNER'
    [Service]
    Environment="HUB_URL=${BESZEL_HUB_URL}"
    Environment="TOKEN=${BESZEL_TOKEN}"
    Environment="KEY=${BESZEL_KEY:-}"
    Environment="BESZEL_LIFECYCLE=ephemeral"
    INNER
    systemctl daemon-reload
    systemctl enable beszel-agent || true
    systemctl restart beszel-agent || true
EOF
  )
  USER_DATA_ARGS=(--user-data-from-file "${CLOUD_INIT_FILE}")
fi

KEY_FILE=".tmp/${KEY_NAME}"
rm -f "${KEY_FILE}" "${KEY_FILE}.pub"
ssh-keygen -t ed25519 -N "" -f "${KEY_FILE}" -q

hcloud ssh-key create --name "${KEY_NAME}" --public-key-from-file "${KEY_FILE}.pub" >/dev/null

CREATED=0
for stype in ${SERVER_TYPES}; do
  for loc in ${LOCATIONS}; do
    if err="$(hcloud server create \
      --name "${SERVER_NAME}" \
      --type "${stype}" \
      --location "${loc}" \
      --image "${SNAPSHOT_REF}" \
      --ssh-key "${KEY_NAME}" \
      --label "ephemeral=true" \
      --label "purpose=muex" \
      --label "shard=${SHARD_NAME}" \
      "${USER_DATA_ARGS[@]}" 2>&1 >/dev/null)"; then
      CREATED=1
      echo "Created ${SERVER_NAME} (${stype}) in ${loc}"
      break 2
    fi
    echo "Location ${loc} failed for ${stype}: ${err}"
  done
done

if [ -n "${CLOUD_INIT_FILE}" ]; then
  rm -f "${CLOUD_INIT_FILE}"
fi

if [ "${CREATED}" -ne 1 ]; then
  echo "ERROR: Failed to create ${SERVER_NAME} (${SERVER_TYPES}) in any of: ${LOCATIONS}" >&2
  exit 1
fi

SERVER_IP="$(hcloud server ip "${SERVER_NAME}")"
SSH_OPTS="-i ${KEY_FILE} -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5"

echo "Waiting for SSH on ${SERVER_IP}..."
SSH_READY=0
for _ in $(seq 1 30); do
  if ssh ${SSH_OPTS} "root@${SERVER_IP}" true 2>/dev/null; then
    SSH_READY=1
    break
  fi
  sleep 2
done

if [ "${SSH_READY}" -ne 1 ]; then
  echo "ERROR: Timed out waiting for SSH on ${SERVER_NAME} (${SERVER_IP})" >&2
  exit 1
fi

# Dead-man's switch: auto-poweroff VM after 115 minutes even if CI runner dies.
ssh ${SSH_OPTS} "root@${SERVER_IP}" \
  "systemd-run --on-active=115m --unit=muex-ttl systemctl poweroff >/dev/null 2>&1 || true; mkdir -p /root/xitdb/.tmp"

echo "Syncing repository to ${SERVER_NAME}..."
rsync -az --delete \
  --exclude '.git' \
  --exclude '_build' \
  --exclude 'deps' \
  --exclude 'cover' \
  --exclude '.tmp' \
  --exclude 'priv/xitdb_nif.*' \
  -e "ssh ${SSH_OPTS}" \
  ./ "root@${SERVER_IP}:/root/xitdb/"

echo "Running Muex shard '${SHARD_NAME}' (${SHARD_FILES})..."
ssh ${SSH_OPTS} "root@${SERVER_IP}" "
  set -euo pipefail
  cd /root/xitdb
  export PATH=/opt/elixir/bin:/opt/otp/bin:/opt/odin:\$PATH
  export MIX_ENV=test
  command -v epmd >/dev/null 2>&1 && epmd -daemon || true
  mix deps.get --only test >/dev/null
  mix compile --warnings-as-errors
  mix muex \
    --files '${SHARD_FILES}' \
    --test-paths '${TEST_PATHS}' \
    --mirror native,credo \
    --coverage-guided \
    --preset ash \
    --no-filter \
    --concurrency ${CONCURRENCY} \
    --timeout ${TIMEOUT_MS} \
    --deadline-minutes ${DEADLINE_MIN} \
    --format json \
    --output .tmp/muex_${SHARD_NAME}.json || true
  if [ ! -s .tmp/muex_${SHARD_NAME}.json ]; then
    echo 'ERROR: mix muex produced no JSON output for shard ${SHARD_NAME}' >&2
    exit 1
  fi
  if ! python3 -c 'import duckdb' 2>/dev/null && ! command -v duckdb >/dev/null 2>&1; then
    curl -fsSL https://github.com/duckdb/duckdb/releases/latest/download/duckdb-cli-linux-amd64.tar.gz | tar -xz -C /usr/local/bin duckdb
    chmod +x /usr/local/bin/duckdb
  fi
  python3 scripts/ci/muex_parquet.py to-parquet \
    --input .tmp/muex_${SHARD_NAME}.json \
    --parquet .tmp/muex_${SHARD_NAME}.parquet \
    --summary .tmp/summary_${SHARD_NAME}.tsv
  rm -f .tmp/muex_${SHARD_NAME}.json
"

scp ${SSH_OPTS} \
  "root@${SERVER_IP}:/root/xitdb/.tmp/muex_${SHARD_NAME}.parquet" \
  "root@${SERVER_IP}:/root/xitdb/.tmp/summary_${SHARD_NAME}.tsv" \
  .tmp/

ls -lh ".tmp/muex_${SHARD_NAME}.parquet" ".tmp/summary_${SHARD_NAME}.tsv"
cat ".tmp/summary_${SHARD_NAME}.tsv"
