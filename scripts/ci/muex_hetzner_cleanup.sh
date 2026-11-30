#!/usr/bin/env bash
set -euo pipefail

# Idempotent cleanup for ephemeral Hetzner Muex CI servers and SSH keys.
# Used both in GitLab CI `after_script` and in scheduled stale-server sweeps.

if [ -z "${HCLOUD_TOKEN:-}" ]; then
  echo "HCLOUD_TOKEN not set; skipping cleanup"
  exit 0
fi

export PATH="${PWD}/.tmp/bin:${HOME}/.local/bin:/usr/local/bin:${PATH}"
if ! command -v hcloud >/dev/null 2>&1; then
  mkdir -p .tmp/bin
  curl -fsSL "https://github.com/hetznercloud/cli/releases/latest/download/hcloud-linux-amd64.tar.gz" \
    | tar -xz -C .tmp/bin hcloud
fi

if [ "${1:-}" = "--sweep-stale" ]; then
  MAX_AGE_SEC="${2:-7200}"
  NOW_EPOCH="$(date -u +%s)"
  hcloud server list -o json | python3 -c "
import json, sys
from datetime import datetime, timezone
now = ${NOW_EPOCH}
max_age = ${MAX_AGE_SEC}
for s in json.load(sys.stdin):
    name = s.get('name', '')
    if not name.startswith('muex-'):
        continue
    created = datetime.fromisoformat(s['created'].replace('Z', '+00:00')).timestamp()
    age = now - created
    if age > max_age:
        print(f\"{s['id']} {name} {int(age)}s\")
" | while read -r sid sname sage; do
    echo "Deleting stale server ${sname} (id=${sid}, age=${sage})..."
    hcloud server delete "${sid}" || true
    key_name="muex-key-${sname#muex-}"
    hcloud ssh-key delete "${key_name}" >/dev/null 2>&1 || true
  done
  exit 0
fi

if [ -n "${CI_JOB_ID:-}" ]; then
  SERVER_NAME="muex-${CI_JOB_ID}"
  KEY_NAME="muex-key-${CI_JOB_ID}"
  if hcloud server describe "${SERVER_NAME}" >/dev/null 2>&1; then
    hcloud server delete "${SERVER_NAME}" || echo "WARNING: failed to delete server ${SERVER_NAME}" >&2
  fi
  if hcloud ssh-key describe "${KEY_NAME}" >/dev/null 2>&1; then
    hcloud ssh-key delete "${KEY_NAME}" || echo "WARNING: failed to delete ssh-key ${KEY_NAME}" >&2
  fi
  rm -f ".tmp/${KEY_NAME}" ".tmp/${KEY_NAME}.pub" ".tmp/beszel-cloud-init-${CI_JOB_ID}.yaml" || true
  echo "Cleaned up ${SERVER_NAME} and ${KEY_NAME}."
fi
