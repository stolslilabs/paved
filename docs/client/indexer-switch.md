# The switch to the Rust indexer: shadow run, measures, switch, rollback

Dated 2026-12-03. #1227 (I5) of the services plan #1216. This is the owner's procedure on the Sepolia VPS of
`indexer-hosting.md` ("Runbook: this VPS (Sepolia)"), whose TypeScript indexer keeps serving the API until step 6. **Nothing here is
done or running**: the agents prepared it and ran no root act. Deploying and switching are the owner's.

Files: `deploy/indexer/` (`paved-services-indexer.service`, `paved-services-indexer-watch.{service,timer}`,
`paved-indexer-shadow.{service,timer}`, and `watch.sh`, shared with the TypeScript watch); the comparison
`scripts/services/shadow-compare.mts`.

**Before step 1**: a Sepolia RPC that answers. Cartridge's public endpoint, which both units name, answered HTTP 410 "starknet
sepolia is discontinued and no longer served" on 2026-12-03; the check of `indexer-hosting.md`, section 2, tells. The Rust unit
reads its URL from step 2's file. The TypeScript unit names its URL inline (`Environment=INDEXER_RPC_URL=...`), so a provider's
URL reaches it through a drop-in that adds a root-only file (a variable set by an `EnvironmentFile=` wins over the same one set by
`Environment=`):

```bash
install -d -o root -g root -m 0700 /etc/paved-indexer
install -m 0600 /dev/null /etc/paved-indexer/env
echo 'INDEXER_RPC_URL=<the provider URL>' > /etc/paved-indexer/env       # in an editor, not in the shell's history, if it holds a key
install -d -m 0755 /etc/systemd/system/paved-indexer.service.d
printf '[Service]\nEnvironmentFile=/etc/paved-indexer/env\n' > /etc/systemd/system/paved-indexer.service.d/rpc.conf
systemctl daemon-reload && systemctl restart paved-indexer
```

Verify: `systemctl show -p EnvironmentFiles paved-indexer` names `/etc/paved-indexer/env`; `journalctl -u paved-indexer -n 5`
no longer says `waiting for the node`; `curl -s http://127.0.0.1:8787/v1/head | jq .status` says `loading` or `ok`.

## What runs where

| What | Unit | User | Port | Database | Code |
|---|---|---|---|---|---|
| TypeScript indexer (served until step 6) | `paved-indexer.service` | `paved-indexer` | 8787 | `/var/lib/paved-indexer/sepolia.db` | `/opt/paved-indexer/current` (a checkout) |
| Rust indexer | `paved-services-indexer.service` | `paved-services` | 8789 | `/var/lib/paved-services/indexer.db` | `/opt/paved-services/current` (a release: the binary, `sepolia.json`, `watch.sh`, `shadow-compare.mts`) |
| Its watch | `paved-services-indexer-watch.timer` | root | | | `watch.sh` with the Rust unit's port and name |
| Comparison, hourly | `paved-indexer-shadow.timer` | dynamic | | `/var/lib/paved-indexer-shadow/report.jsonl` | `shadow-compare.mts` |

Both indexers read the same RPC (`https://api.cartridge.gg/x/starknet/sepolia/rpc/v0_10`, no key): during the shadow run its load
doubles (`indexer-hosting.md`, section 1: under one call a second each when idle).

## 1. Build the release (root, a build user)

The build runs as an unprivileged user with its own toolchain; root only copies the result. `<commit>` is a full 40-character
commit of `main` that contains this file.

```bash
COMMIT=<commit>
useradd --system --user-group --create-home --home-dir /var/lib/paved-build --shell /usr/sbin/nologin paved-build
# rustup 1.29.1, checked against its published sum; the toolchain itself (1.98.1) comes from services/rust-toolchain.toml
runuser -u paved-build -- env HOME=/var/lib/paved-build bash -c 'cd ~ && U=https://static.rust-lang.org/rustup/archive/1.29.1/x86_64-unknown-linux-gnu \
  && curl -fsSLO $U/rustup-init && want=$(curl -fsSL $U/rustup-init.sha256 | cut -d" " -f1) \
  && [ "$(sha256sum rustup-init | cut -d" " -f1)" = "$want" ] && echo "rustup-init: sum OK" \
  && chmod +x rustup-init && ./rustup-init -y --profile minimal --default-toolchain none && rm rustup-init'
runuser -u paved-build -- env HOME=/var/lib/paved-build bash -c "cd ~ && rm -rf paved && git clone --no-checkout https://github.com/stolslilabs/paved.git paved \
  && git -C paved checkout --detach $COMMIT && cd paved/services && ~/.cargo/bin/rustup toolchain install && nice -n 10 ~/.cargo/bin/cargo build --release --locked -p paved-services"
B=/var/lib/paved-build/paved
R=/opt/paved-services/releases/$COMMIT
install -d -o root -g root -m 0755 /opt/paved-services /opt/paved-services/releases $R
install -m 0755 $B/services/target/release/paved-services $B/deploy/indexer/watch.sh $R/
install -m 0644 $B/contracts/deployments/sepolia.json $B/scripts/services/shadow-compare.mts $R/
ln -sfnT releases/$COMMIT /opt/paved-services/current.new && mv -T /opt/paved-services/current.new /opt/paved-services/current
```

Verify: it printed `rustup-init: sum OK`; `/opt/paved-services/current/paved-services --version` prints `paved-services 0.1.0`;
`/opt/paved-services/current/paved-services --help` lists `--deployment`, `--db`, `--allow-origin`, `--depth`, `--poll`,
`--recheck` and `--recheck-every` (the unit's flags). **If one is missing, stop**: a flag was renamed, and the unit's `ExecStart`
is changed in a pull request first. A cold build took 68 s and 1.61 GiB summed over its processes on
an 8-core VPS (`AGENTS.md`, "Services peaks").

## 2. User, database directory, environment (root)

```bash
useradd --system --user-group --no-create-home --home-dir /var/lib/paved-services --shell /usr/sbin/nologin paved-services
install -d -o paved-services -g paved-services -m 0750 /var/lib/paved-services
install -d -o root -g root -m 0700 /etc/paved-services
install -m 0600 /dev/null /etc/paved-services/indexer.env
echo 'PAVED_RPC_URL=<the same provider URL>' > /etc/paved-services/indexer.env    # the URL the TypeScript indexer reads
```

A provider URL with a key goes in the same file, and nowhere else: the binary never logs it.

## 3. Install and start the Rust indexer and its watch (root)

```bash
D=/opt/paved-services/current
cp /var/lib/paved-build/paved/deploy/indexer/{paved-services-indexer.service,paved-services-indexer-watch.service,paved-services-indexer-watch.timer,paved-indexer-shadow.service,paved-indexer-shadow.timer} /etc/systemd/system/
chmod 0644 /etc/systemd/system/paved-services-indexer* /etc/systemd/system/paved-indexer-shadow.*
systemd-analyze verify /etc/systemd/system/paved-services-indexer.service /etc/systemd/system/paved-indexer-shadow.service
systemctl daemon-reload
systemctl enable --now paved-services-indexer.service
```

It starts from the deployment's `deployed_block` with an empty database. Note the start time, then, until `status ok` and
`behind` a few blocks: `curl -s http://127.0.0.1:8789/v1/head | jq '{status, state, behind, head: .head.number}'`. That time is
the Rust catch-up of step 5. Then `systemctl enable --now paved-services-indexer-watch.timer`.

## 4. The shadow run: at least 7 days (root)

```bash
systemctl enable --now paved-indexer-shadow.timer
systemctl start paved-indexer-shadow.service     # a first run now; then every hour
journalctl -u paved-indexer-shadow -n 20 --no-pager
```

Each run samples up to 8 live players from the two latest days' leaderboards of the TypeScript indexer (the reference), asks both
indexers about 170 requests (the lists, the days, #1226's golden player routes, a game and a name per player) at the same served
block, and compares the status, the headers a client reads and the body's bytes (only `behind`, each process's own, is left out).
A pair served at two heights is asked again (6 times, 5 s apart); one that never meets is a difference. The same height with
another hash, or an error or a 503 on one side only, is a difference at once. A run with a
difference fails the unit and prints each difference.

```bash
# the runs with a difference, and the differences
jq -c 'select(.differences | length > 0) | {at, differences}' /var/lib/paved-indexer-shadow/report.jsonl
# runs, pairs asked, differences, moved
jq -s '{runs: length, asked: (map(.asked) | add), different: (map(.differences | length) | add), moved: (map(.moved | length) | add)}' \
  /var/lib/paved-indexer-shadow/report.jsonl
```

Every difference is explained in the switch's pull request: a bug fixed (in the Rust indexer, with a new golden answer), or a
known cause (a name from the names' lookup that arrived between the two requests). The default period is 7 days (#1227, open
point 1); a shorter one is the owner's call.

## 5. The measures, on this host

| Measure | TypeScript | Rust | How |
|---|---|---|---|
| Catch-up from `deployed_block` to `behind` 0 | | | the Rust one: step 3. The TypeScript one, the same day: a `rebuild` on a scratch database and another port (`indexer-hosting.md`, "Upgrade", with `--db /var/lib/paved-indexer/scratch.db --port 8790`), then `rm` the scratch files |
| Peak resident memory | | | `systemctl show -p MemoryPeak --value paved-indexer.service paved-services-indexer.service` after the 7 days (bytes, since each unit's start) |
| Latency, 50th and 99th percentile (loopback, the comparison's requests) | | | the runs' figures, below |

```bash
# the worst run's 99th percentile, and the median run's 50th, on each side (ms)
jq -s '{ts_p99: (map(.latency.ts.p99) | max), rust_p99: (map(.latency.rust.p99) | max),
        ts_p50: (map(.latency.ts.p50) | sort | .[length / 2 | floor]), rust_p50: (map(.latency.rust.p50) | sort | .[length / 2 | floor])}' \
  /var/lib/paved-indexer-shadow/report.jsonl
```

Each figure goes in the switch's pull request with its date. The Rust unit's `MemoryMax` is then set to 1.5x its peak, rounded
up to 64 MB.

## 6. The switch (root)

Caddy serves port 8789 instead of 8787; the TypeScript indexer and its watch stop, stay installed, and keep their database.

```bash
cp /etc/caddy/paved.caddy /etc/caddy/paved.caddy.before-rust
sed -i 's#reverse_proxy 127.0.0.1:8787 {#reverse_proxy 127.0.0.1:8789 {#' /etc/caddy/paved.caddy
grep -n 'reverse_proxy' /etc/caddy/paved.caddy                 # must show 127.0.0.1:8789, once
runuser -u caddy -- caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
systemctl reload caddy
systemctl disable --now paved-indexer-shadow.timer paved-indexer-watch.timer paved-indexer.service
```

Verify: `curl -s https://api.paved.bal7hazar.com/v1/head | jq '{status, behind}'` says `ok`; `curl -s -o /dev/null -D - -H 'Origin:
https://paved.bal7hazar.com' https://api.paved.bal7hazar.com/v1/packs` (a GET: the proxy answers anything else 405) shows
`access-control-allow-origin: https://paved.bal7hazar.com`; the client's
leaderboard and a player page load.

## 7. Roll back (root)

While `packages/indexer` is in the repository, or after its removal from a release of a commit before it (its checkout under
`/opt/paved-indexer/releases/` stays until the removal is installed):

```bash
systemctl enable --now paved-indexer.service paved-indexer-watch.timer
# until status ok and behind a few blocks (it catches up from where it stopped):
curl -s http://127.0.0.1:8787/v1/head | jq '{status, behind}'
cp /etc/caddy/paved.caddy.before-rust /etc/caddy/paved.caddy
runuser -u caddy -- caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
systemctl reload caddy
```

The Rust indexer may keep running beside it (to be compared again: `systemctl enable --now paved-indexer-shadow.timer`) or be
stopped: `systemctl disable --now paved-services-indexer-watch.timer paved-services-indexer.service`.

If the checkout is gone: `git clone` the last commit with `packages/indexer` (`git log -1 --format=%H -- packages/indexer/src/main.ts`
before the removal's merge) and follow `indexer-hosting.md`'s "Upgrade" with it.

## 8. After the switch

The removal (#1227's second pull request) takes `packages/indexer` out of the workspace, and its units and the comparison out of
`deploy/indexer/`. Once it is installed, the rollback above needs the clone of the last commit with the package.

Upgrading the Rust indexer: step 1 with the new commit, then `systemctl restart paved-services-indexer` (a schema change: stop it,
`rm -f /var/lib/paved-services/indexer.db*`, start it; it answers 503 `loading` until it has caught up).
