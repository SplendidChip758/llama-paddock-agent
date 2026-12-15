#!/usr/bin/env bash
# CI runs this in a private mount namespace. The images and mounts belong to this test.
set -euo pipefail
node=$1
tmp=$(mktemp -d)
pid=
cleanup() {
  if [[ -n $pid ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  for mount in first second pool quota; do
    if mountpoint -q "$tmp/$mount"; then umount "$tmp/$mount" || return; fi
  done
  rm -rf -- "$tmp"
}
trap cleanup EXIT
mkdir "$tmp"/{first,second,pool,quota}
for mount in first second; do mount -t tmpfs -o size=8m tmpfs "$tmp/$mount"; done
ln -s "$tmp/first" "$tmp/alias"

truncate -s 256M "$tmp/btrfs.img"
mkfs.btrfs -q "$tmp/btrfs.img"
mount -o loop "$tmp/btrfs.img" "$tmp/pool"
btrfs subvolume create "$tmp/pool/models"

truncate -s 512M "$tmp/xfs.img"
mkfs.xfs -q "$tmp/xfs.img"
mount -o loop,prjquota "$tmp/xfs.img" "$tmp/quota"
mkdir "$tmp/quota/models"
xfs_quota -x -c "project -s -p $tmp/quota/models 42" -c 'limit -p bhard=16m 42' "$tmp/quota"

# Fill the project while the filesystem outside the project still has space.
dd if=/dev/zero of="$tmp/quota/models/model" bs=1M count=16 conv=fsync status=none

export PADDOCK_AGENT_TOKEN=ci-disks PADDOCK_AGENT_BIND=127.0.0.1 PADDOCK_AGENT_PORT=11439 PADDOCK_DRY_RUN=1
export PADDOCK_AGENT_TLS_KEY="$tmp/key" PADDOCK_AGENT_TLS_CERT="$tmp/cert"
export PADDOCK_DISK_PATHS="$tmp/first,$tmp/alias,$tmp/second,$tmp/pool,$tmp/pool/models,$tmp/quota"
export PADDOCK_OVERRIDE_PATH="$tmp/override.conf"
printf '[Service]\nEnvironment=OLLAMA_MODELS=%s\n' "$tmp/quota/models" > "$PADDOCK_OVERRIDE_PATH"
"$node" linux/paddock-agent.mjs &
pid=$!
curl -fsS --retry 15 --retry-connrefused --retry-delay 1 -H "Authorization: Bearer $PADDOCK_AGENT_TOKEN" \
  "http://127.0.0.1:$PADDOCK_AGENT_PORT/stats" > "$tmp/stats.json"

"$node" - "$tmp" <<'JS'
const assert = require("node:assert/strict");
const fs = require("node:fs");
const tmp = process.argv[2];
const { system: { disks } } = JSON.parse(fs.readFileSync(tmp + "/stats.json"));
assert.deepEqual(disks.map(d => d.path), ["/", ...["first", "second", "pool", "quota", "quota/models"].map(p => tmp + "/" + p)]);
const quota = disks.at(-1);
assert.equal(quota.total, 16 * 1024 * 1024);
assert.equal(quota.free, 0);
assert.ok(disks.at(-2).free > 0);
JS
