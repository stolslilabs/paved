# The switch to the Rust indexer: shadow run, measures, switch, rollback

Dated 2026-12-03, #1227 (I5). The owner's procedure on the Sepolia VPS of `indexer-hosting.md` ("Runbook: this VPS"), whose
TypeScript indexer serves the API until step 5. **Nothing here is done or running**; deploying and switching are the owner's.
Files: `deploy/indexer/paved-services-indexer.service` (user `paved-services`, port 8789, its own database),
`paved-indexer-shadow.{service,timer}` (hourly, `report.jsonl`), `scripts/services/shadow-compare.mts`.

## 0. An RPC that answers (root)

Cartridge's public Sepolia endpoint, which the TypeScript unit names inline, answered HTTP 410 "starknet sepolia is discontinued
and no longer served" on 2026-12-03 (check a URL with `indexer-hosting.md`, section 2). A provider's URL reaches the TypeScript unit
through a drop-in: a variable from `EnvironmentFile=` wins over the same one from `Environment=` (systemd.exec(5)).

```bash
install -d -m 0700 /etc/paved-indexer /etc/paved-services
install -m 0600 /dev/null /etc/paved-indexer/env && install -m 0600 /dev/null /etc/paved-services/indexer.env
# with an editor (a key must not reach the shell's history): INDEXER_RPC_URL=<url> in the first, PAVED_RPC_URL=<url> in the second
install -d -m 0755 /etc/systemd/system/paved-indexer.service.d
printf '[Service]\nEnvironmentFile=/etc/paved-indexer/env\n' > /etc/systemd/system/paved-indexer.service.d/rpc.conf
systemctl daemon-reload && systemctl restart paved-indexer
```

Verify: `systemctl show -p EnvironmentFiles paved-indexer` names the file; `/v1/head` on 8787 says `loading` or `ok`.

## 1. Build the release (root, an unprivileged build user)

`COMMIT` is a full commit of `main` that contains this file.

```bash
COMMIT=<commit>; H=/var/lib/paved-build; B=$H/paved; R=/opt/paved-services/releases/$COMMIT
useradd --system --user-group --create-home --home-dir $H --shell /usr/sbin/nologin paved-build
as_build() { runuser -u paved-build -- env HOME=$H bash -c "cd $H && $1"; }
U=https://static.rust-lang.org/rustup/archive/1.29.1/x86_64-unknown-linux-gnu
as_build "curl -fsSLO $U/rustup-init && [ \"\$(sha256sum rustup-init | cut -d' ' -f1)\" = \"\$(curl -fsSL $U/rustup-init.sha256 | cut -d' ' -f1)\" ] \
  && chmod +x rustup-init && ./rustup-init -y --profile minimal --default-toolchain none && rm rustup-init && echo 'rustup: sum OK'"
as_build "rm -rf paved && git clone -q --no-checkout https://github.com/stolslilabs/paved.git paved && git -C paved checkout -q --detach $COMMIT \
  && cd paved/services && ~/.cargo/bin/rustup toolchain install && nice -n 10 ~/.cargo/bin/cargo build --release --locked -p paved-services"
install -d -m 0755 $R && install -m 0755 $B/services/target/release/paved-services $R/
install -m 0644 $B/contracts/deployments/sepolia.json $B/scripts/services/shadow-compare.mts $R/
ln -sfnT releases/$COMMIT /opt/paved-services/current.new && mv -T /opt/paved-services/current.new /opt/paved-services/current
```

Verify: `rustup: sum OK` was printed; `paved-services --help` lists every flag of the unit's `ExecStart` (else stop: the unit
is fixed in a pull request first). A cold build: 68 s, 1.61 GiB over its processes (`AGENTS.md`, "Services peaks").

## 2. Start the Rust indexer and the comparison (root)

```bash
useradd --system --user-group --no-create-home --home-dir /var/lib/paved-services --shell /usr/sbin/nologin paved-services
install -d -o paved-services -g paved-services -m 0750 /var/lib/paved-services
install -m 0644 $B/deploy/indexer/{paved-services-indexer.service,paved-indexer-shadow.service,paved-indexer-shadow.timer} /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now paved-services-indexer && date      # the start of the Rust catch-up (step 4)
curl -s http://127.0.0.1:8789/v1/head | jq '{status, behind}'                          # again until ok and behind a few blocks
systemctl enable --now paved-indexer-shadow.timer && systemctl start paved-indexer-shadow
```

## 3. The shadow run: 7 days (#1227's default; shorter is the owner's call)

Each hour the comparison asks both about 170 requests (`shadow-compare.mts`'s header) and fails on any difference (`journalctl -u
paved-indexer-shadow`). Over the period:

```bash
F=/var/lib/paved-indexer-shadow/report.jsonl
jq -c 'select(.differences | length > 0) | {at, differences}' $F
jq -s '{runs: length, asked: (map(.asked) | add), different: (map(.differences | length) | add)}' $F
```

Every difference is explained in the switch's pull request: fixed in the Rust indexer (with a golden answer), or a known cause.

## 4. The measures, on this host, against the TypeScript indexer

Catch-up from `deployed_block` to `behind` 0 (the Rust one from step 2; the TypeScript one the same day: a `rebuild` with `--db
/var/lib/paved-indexer/scratch.db --port 8790`, `indexer-hosting.md`'s "Upgrade"); peak memory, `systemctl show -p MemoryPeak
--value paved-indexer paved-services-indexer` after the 7 days (the Rust `MemoryMax` then becomes 1.5x it, rounded up to 64 MB);
latency, each run's `latency` p50 and p99 in `$F`. Each figure goes in the switch's pull request.

## 5. The switch (root)

Caddy serves 8789; the existing watch follows the Rust unit; the TypeScript unit stops and keeps its database.

```bash
cp /etc/caddy/paved.caddy /etc/caddy/paved.caddy.before-rust
sed -i 's#reverse_proxy 127.0.0.1:8787 {#reverse_proxy 127.0.0.1:8789 {#' /etc/caddy/paved.caddy
runuser -u caddy -- caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile && systemctl reload caddy
install -d -m 0755 /etc/systemd/system/paved-indexer-watch.service.d
printf '[Service]\nEnvironment=HEAD_URL=http://127.0.0.1:8789/v1/head INDEXER_UNIT=paved-services-indexer.service\n' \
  > /etc/systemd/system/paved-indexer-watch.service.d/rust.conf
systemctl daemon-reload && systemctl disable --now paved-indexer-shadow.timer paved-indexer
```

Verify: `curl -s https://api.paved.bal7hazar.com/v1/head | jq '{status, behind}'` says `ok`; `curl -s -o /dev/null -D - -H
'Origin: https://paved.bal7hazar.com' https://api.paved.bal7hazar.com/v1/packs` (a GET: the proxy refuses HEAD) shows
`access-control-allow-origin`; the client's leaderboard and a player page load.

## 6. Roll back (root)

```bash
rm /etc/systemd/system/paved-indexer-watch.service.d/rust.conf && systemctl daemon-reload
systemctl enable --now paved-indexer        # it catches up from where it stopped: wait for ok on 127.0.0.1:8787/v1/head
cp /etc/caddy/paved.caddy.before-rust /etc/caddy/paved.caddy
runuser -u caddy -- caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile && systemctl reload caddy
```

After the removal (#1227's part 2), the checkout is the last commit with `packages/indexer` (`indexer-hosting.md`, "Upgrade").
Upgrading the Rust indexer: step 1, then `systemctl restart paved-services-indexer`.
