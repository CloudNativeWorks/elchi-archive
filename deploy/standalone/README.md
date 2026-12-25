# elchi-stack — bare-metal standalone installer

Direct-to-Linux installer for the entire elchi stack (UI, backend
controllers, control-plane variants, registry, Envoy, MongoDB,
VictoriaMetrics, OpenTelemetry Collector, Grafana, optional CoreDNS GSLB).
No Docker, no Kubernetes, no Helm. Pure systemd services on 1 / 2 / 3+ VMs.

This complements (does not replace) the existing `install.sh` /
`uninstall.sh` at the repository root, which deploy the same stack via
`kind` + Helm. Use this when you want bare-metal services and the
operational surface area of a Kubernetes cluster is not justified.

> **Status:** initial drop. The implementation mirrors the Helm chart at
> `elchi-helm/charts/elchi-stack` and the certautopilot reference
> installer at `certautopilot/deploy/standalone`. See the
> [open verification points](#open-verification-points) section before
> running in production — a few backend-internal contracts still need to
> be confirmed against `elchi-backend` source.

---

## Topologies

The same `install.sh` covers all three:

| VMs | Mongo | Registry | Backend (controller + control-plane) | UI / nginx | Envoy | OTel / VM / Grafana |
|-----|-------|----------|---------------------------------------|------------|-------|---------------------|
| 1   | standalone (loopback) | local | local | local | local | local |
| 2   | standalone on M1, M2 mongo-less | M1 | every node | every node | every node | M1 only |
| 3+  | replica-set (M1+M2+M3) | M1 | every node | every node | every node | M1 only |
| N≥4 | replica-set (first 3 nodes) | M1 | every node | every node | every node | M1 only |

**Mongo replica set is fixed at 3 members.** For N≥4, the extra nodes
run no mongod; the connection URI still points at the first three.

---

## Single command, run on M1

The operator only ever logs into the first node ("M1"). Everything else
is orchestrated by the script itself over SSH+SCP. Bundle of TLS +
secrets + topology + installer payload is generated on M1, encrypted,
shipped to every other node, and applied via a recursive
`install.sh --skip-orchestration` invocation.

```bash
sudo bash deploy/standalone/install.sh \
  --nodes=10.0.0.10,10.0.0.11,10.0.0.12 \
  --ssh-user=ubuntu --ssh-key=/root/.ssh/cluster_key \
  --backend-version=elchi-v1.10.4-v0.15.0-envoy1.39.4,elchi-v1.9.2-v0.15.0-envoy1.40.2 \
  --ui-version=v1.9.4 \
  --envoy-version=v1.39.4 \
  --main-address=elchi.example.com \
  --hostnames=elchi.example.com,m1,m2,m3
```

The first node in `--nodes` is treated as M1; if it matches a local
hostname/IP, `install.sh` runs the M1 install in-process and SSHes only
to the others.

`--ssh-key` needs its **public half next to it** (`/root/.ssh/cluster_key.pub`
above): the installer copies that key into the admin user's
`authorized_keys` on every node, and aborts immediately if it is missing.
Derive one from the private key with
`ssh-keygen -y -f /root/.ssh/cluster_key > /root/.ssh/cluster_key.pub`.

> **Note on OS patches.** `install.sh` does NOT touch the host OS by
> default. Add `--upgrade-os` if you want it to apply published security
> advisories (`unattended-upgrade` on debian, `dnf upgrade-minimal
> --security` on rhel) before the elchi-stack install. Full
> dist-upgrades stay the operator's responsibility.

### Single-VM example

```bash
sudo bash deploy/standalone/install.sh \
  --nodes=$(hostname -I | awk '{print $1}') \
  --backend-version=elchi-v1.10.4-v0.15.0-envoy1.39.4 \
  --ui-version=v1.9.4 \
  --envoy-version=v1.39.4 \
  --main-address=$(hostname -f)
```

### Bootstrap (curl | bash)

`get.sh` fetches the `elchi-archive` `main` branch as a tarball, extracts
it, and exec's `install.sh` with the args you forwarded. Pin to a
specific revision with `--ref=<sha-or-tag>` if you want reproducible runs.

```bash
curl -fsSL https://raw.githubusercontent.com/CloudNativeWorks/elchi-archive/main/deploy/standalone/get.sh \
  | sudo bash -s -- \
      --nodes=10.0.0.10,10.0.0.11,10.0.0.12 \
      --ssh-user=ubuntu --ssh-key=/root/.ssh/cluster_key \
      --backend-version=elchi-v1.10.4-v0.15.0-envoy1.39.4 \
      --ui-version=v1.9.4 \
      --envoy-version=v1.39.4 \
      --main-address=elchi.example.com
```

For an in-place upgrade the same wrapper takes `--upgrade` and forwards
to `upgrade.sh` (see [Upgrade](#upgrade)).

---

## Supported platforms

- Ubuntu 22.04 + 24.04
- Debian 11 + 12
- RHEL / Rocky / Alma / Oracle 9
- amd64 only (arm64 lands when upstream `elchi-backend` ships arm64
  binaries — the tag-suffix sanitization is already in place)

systemd >= 244 is required (every distro on the matrix ships ≥249).

**Every node's clock must be synchronized** (chrony, systemd-timesyncd or ntpd).
The controllers sign the calls they pass to each other with the time: under
`auth-mode services enforce` one whose clock differs by more than a call's
lifetime is refused, and beyond 10 minutes in every mode. MongoDB's replica set
needs it as well. The preflight warns; `ELCHI_REQUIRE_TIMESYNC=1` makes it stop.

**Every node needs a hostname of its own**: a controller's identity
(`CONTROLLER_ID`) is `<hostname>-controller`. The installer refuses two alike.

### What a re-run and an upgrade keep

`install.sh` writes its settings to `/etc/elchi/settings.env` (root only: an
external database's address is among them). A re-run, `upgrade.sh` and
`elchi-stack add-node` take from there what they are not told; a flag given
empty (`--hostnames=`) goes back to the default. Versions are the one thing a
plain `install.sh` moves: use `upgrade.sh`.

Without that file (an installation of an earlier installer) the settings are
read from what is installed; what cannot be read back stops the run, which names
it and how to give it. A run never changes the database, TLS, GSLB, ClickHouse,
VictoriaMetrics or an auth mode without being asked: it stops and says so.

The database is one address: a new `--mongo-uri=`, `--mongo-hosts=` or
`--mongo=local` replaces every part of the one before (user, database, TLS,
replica set, login database), for the backend and the collector alike. What the
address names (`/database`, `tls=`, `authSource=`, ...) counts unless a flag of
its own is given.

Who may talk to the backend (`--service-auth=`, `--agent-auth=`,
`--proxy-auth=`, `elchi-stack auth-mode`) and a JWT rotation under way are in
`secrets.env` and stay too. `enforce` refuses who does not identify itself, so it is
set as the last step, after every node was seen running this
version; otherwise the run ends with the mode as it was.

`--gslb-auth=enforce` (default `observe`) is the last step of an update of the
DNS nodes: CoreDNS then never sends the zone's secret itself and accepts only
signed calls (`require_signing` in the Corefile). Update every controller and
CoreDNS first, set it, then change the secret: the old one crossed the network.
It needs a CoreDNS newer than v0.1.4; with an older one, which would not start,
the run stops before it changes anything.

---

## Default component versions

Every statically-pinned component version lives in **one file** —
`deploy/standalone/lib/versions.sh`. Edit it to change what installs by
default:

| Component        | Variable                         | Default |
|------------------|----------------------------------|---------|
| elchi-backend    | `ELCHI_DEFAULT_BACKEND_VARIANTS` | `elchi-v1.10.4-v0.15.0-envoy1.39.4` |
| elchi UI         | `ELCHI_DEFAULT_UI_VERSION`       | `v1.9.4` |
| Envoy            | `ELCHI_DEFAULT_ENVOY_VERSION`    | `v1.39.4` |
| CoreDNS (GSLB)   | `ELCHI_DEFAULT_COREDNS_VERSION`  | `v0.1.4` |
| elchi-collector  | `ELCHI_DEFAULT_COLLECTOR_VERSION`| `v0.2.0` |
| VictoriaMetrics  | `ELCHI_DEFAULT_VM_VERSION`       | `v1.93.5` |
| OTel Collector   | `ELCHI_DEFAULT_OTEL_VERSION`     | `0.89.0` |

A CLI flag (`--ui-version=`, `--envoy-version=`, …) or the matching
environment variable still overrides the file — `versions.sh` only sets
the fallback. The remaining components pick their version automatically
and have no knob: **mongodb** (canonical major `8.0`), **clickhouse**
(`stable` channel), **grafana** and **nginx** (latest from their repos).

---

## What gets installed

### On every node

- `/opt/elchi/bin/elchi-backend-<sanitized-version>` (one binary per backend variant)
- `/opt/elchi/bin/envoy`
- `/opt/elchi/web/elchi-<version>/` (UI bundle) + `current` symlink
- `/etc/elchi/topology.full.yaml`, `ports.full.json`, `secrets.env`
- `/etc/elchi/tls/{server.crt,server.key,ca.crt}` — same 10-year ECDSA
  cert on every node so the public DNS round-robin works
- nginx + vhost on `:8081` serving the UI
- Envoy on `0.0.0.0:443` with TLS termination, full peer-aware bootstrap
  (every cluster definition lives on every node so the registry's
  `x-target-cluster` decisions land everywhere)
- systemd template units for controller + control-plane × variants

### On every node

- elchi-registry (HA peer set; the Envoy `registry-cluster` uses gRPC
  health checks against `grpc.health.v1.Health/Check`, with
  `unhealthy_threshold=2` / `healthy_threshold=1` / `interval=5s` /
  `timeout=1s`. The registry binary runs leader/follower coordination
  internally and only one instance reports SERVING at a time. Failover
  happens within ~10s when the leader goes down.)
- elchi-collector (Envoy ALS ingestion → ClickHouse). The central
  Envoy's `/envoy.service.accesslog.v3.AccessLogService/` route forwards
  every data-plane proxy's Access Log Service gRPC stream to that node's
  *local* collector over loopback — no cross-node hop. Default ON;
  disable the whole feature with `--no-collector`.

### On M1 only

- MongoDB (standalone for 1-2 VMs, replica-set primary for 3+)
- VictoriaMetrics
- OTel Collector
- Grafana

### On the first 3 nodes

- ClickHouse — the columnar store the collector writes its raw event
  stream into. Same first-3-nodes placement rule as mongo:
  - **1-2 VMs:** standalone ClickHouse on M1.
  - **3+ VMs:** a replicated cluster on M1+M2+M3. Each member runs an
    embedded ClickHouse Keeper (Raft coordination) and the `elchi`
    database is created with `ENGINE = Replicated`. NOTE the exact
    semantics: a Replicated database replicates **DDL/metadata only**
    ("if the table is not replicated, the data will not be replicated" —
    official docs). Data replication requires the tables themselves to
    be `ReplicatedMergeTree`, which the collector creates when the
    installer sets `CLICKHOUSE_REPLICATED=true` in `collector.env`
    (automatic on 3+ node clusters). With an older collector that
    predates this flag, tables exist on every node but each node's data
    stays LOCAL — `elchi-stack clickhouse-status` flags this state.

  The installer always creates the `elchi` database (as `Replicated` in
  cluster mode) **before** starting any collector, and each ClickHouse
  node's collector writes to its own *local* replica — so a collector
  never races a peer's database creation and never pins a node to a
  plain, non-replicated database. The operator does not have to
  pre-create anything.

  > **Standalone → cluster is not an in-place grow.** A 1-2 VM install
  > creates the `elchi` database with the plain `Atomic` engine.
  > ClickHouse cannot convert an `Atomic` database to `Replicated` in
  > place, so an `elchi-stack add-node` that grows the cluster to 3
  > nodes is **refused** (with a clear message) rather than producing a
  > split-brain. If you intend to run a ClickHouse cluster, install 3+
  > nodes from the start; mongo, by contrast, *does* migrate
  > standalone → replica-set on the 2→3 grow.

  Use `--clickhouse=external --clickhouse-uri=<uri>` to point at an
  operator-managed ClickHouse instead. (An external ClickHouse must
  already have the `elchi` database — created as `Replicated` if that
  external instance is itself a cluster.)

  A 3+ node ClickHouse cluster needs TCP `9000` (native), `9009`
  (interserver replication), `9181` + `9234` (embedded Keeper)
  reachable **between the cluster nodes** — the same intra-cluster
  connectivity the mongo replica set already requires on `27017`. The
  installer opens these on the local host firewall (ufw / firewalld),
  for the cluster's nodes only (see *What the outside can reach*);
  any network-level ACLs / security groups remain the operator's
  responsibility.

  > **elchi-shield audit → ClickHouse (via Envoy `:19000`).** The
  > `elchi-shield` sidecar runs on the **data-plane / edge hosts** (next to
  > the client, never here on the control plane), but when its audit sink is
  > enabled (`elchi-install.sh --shield-audit-dsn=…`) it writes audit events
  > into this same ClickHouse, alongside the collector's `api_events` (this is
  > why the `keep_free_space_bytes` disk guard mentions "shield audit"). Edge
  > hosts are not cluster members, and on a single VM ClickHouse listens on
  > loopback only — so every node's Envoy carries a **plain TCP proxy on
  > `0.0.0.0:19000`** to the ClickHouse native port (127.0.0.1 on a single
  > VM; the ClickHouse node(s) by hostname, round-robin across the 3 replicas,
  > on 2+ VMs). Point the edge at any node:
  >
  > ```
  > --shield-audit-dsn='clickhouse://elchi:<password>@<any-node>:19000/elchi'
  > ```
  >
  > (`elchi-stack show-secret clickhouse` prints the password.) The proxy is
  > not TLS — keep `:19000` on a trusted network. It exists only when
  > ClickHouse is local (off for `--no-collector` / `--clickhouse=external`),
  > and the installer opens `19000` on an active ufw / firewalld regardless of
  > cluster size; network ACLs / security groups between the edges and the
  > nodes remain yours. Re-running `install.sh` (or `elchi-stack
  > reload-envoy`) adds it to an existing install. Shield auto-creates its
  > `elchi_shield_audit` table on first connect, so the DSN's user needs
  > `CREATE TABLE` / `INSERT` (the installer's `elchi` user has them).
  > Shield's metrics push (OTLP) is separate: it targets an OTel Collector
  > endpoint you provide via `--shield-metrics-otlp=`.

### Optional, every node

- CoreDNS with the elchi GSLB plugin (`--gslb`)

---

## What the outside can reach

- **`/bridge.*`** (the gRPC the services speak among themselves; it carries no
  credential) is refused with 403 on the public port. The backends call it
  through their own node's Envoy on `127.0.0.1:8080`, so this holds behind a
  load balancer, NAT, or a DNS name, and there is no address list to keep.
- **Metric queries** (`/api/v1/query`, `/api/v1/query_range`) go to the
  controller, which asks for a session or an API token with `metrics:read` and
  answers with what the caller may see. That needs a backend from
  `ELCHI_METRICS_ROUTE_SINCE` (`lib/versions.sh`) on; with an older one, and
  during the upgrade until the last node is done, VictoriaMetrics answers the
  two paths to everybody who reaches the port, and the installer says so
  (`metrics_guard` in `topology.full.yaml`). Nothing else of VictoriaMetrics
  is served.
- A client's own **`x-target-cluster`** header is dropped; only the registry
  chooses the instance.
- **Cluster ports** (27017, 1870, 1960, 1980, 1990+, 3000, 8081, 8428, 9009,
  9181, 9234, and 8053 with GSLB): with 2+ nodes and an active ufw / firewalld, only the nodes may connect. The
  list follows every install, upgrade and `add-node`; after removing a node,
  rerun with the shorter `--nodes`. If nodes reach each other through NAT, or
  another host needs one of these ports, add it with
  `--cluster-sources=<ip-or-cidr,...>` (kept across upgrades, `none` clears
  it). A source the firewall refuses does not hold up the others; nothing is
  closed, and the run ends with an error naming node and source (exit code 3). A public
  port (443, 9000, 19000, 53) it refuses is reported the same way.
- **ClickHouse `:9000`** (2+ nodes with the collector) and **`:19000`** are open
  to every address: ClickHouse asks for a password, and edges write to it.
- **Without an active ufw / firewalld** only your own network rules protect a
  host. These answer on every interface, on one node too: 1870, 1980,
  1990+ (backends), 3000 (Grafana), 8081 (UI), 8428 (VictoriaMetrics, no
  login), 4317 / 4318 / 13133 (otel), 18090 / 18091 (collector), 9091
  (registry metrics), 8053 (GSLB notify), and on 2+ nodes 27017 and 9000.
- **1960**, the agents' gRPC behind the front door, has no TLS of its own. On one
  node it answers on loopback only, on several also on the node's address in
  `--nodes`. When that is no address of the host (NAT) it answers on every
  interface. An upgrade never closes an address the installed controller answers
  on, because an agent may dial it past the front door and be away just then:
  the run says so and names who is connected directly. Once every agent uses the
  front door, close it for good with `upgrade.sh --no-direct-agents ...`.
- **`--no-firewall`** leaves the firewall to you; upgrades and `add-node` keep
  that choice until `--firewall`.
- **Installations from older installers** have these ports open to every
  address. The upgrade adds the rules for the nodes but keeps the old ones,
  because it cannot tell them from yours. Remove them once with
  `upgrade.sh --firewall ...` (it takes only those ports; a rule you add back
  later stays). A controller (1960) or control-plane (1990+)
  port that another host is connected to at that moment stays open: the
  installer names the address, and the next upgrade tries again. Point that
  host at the front door, or add it to `--cluster-sources`. The run ends by
  naming each node and port that is left (also where the firewall is switched
  off); until none is, every upgrade goes on with it.

---

## Operator helper: `elchi-stack`

After install, `/usr/local/bin/elchi-stack` is on every node. M1 is the
canonical control point.

```
elchi-stack status                  cluster-wide service summary
elchi-stack logs <unit> [-f]        tail journalctl on every node
elchi-stack reload-envoy            re-render bootstrap and restart Envoy on every node
elchi-stack retune                  recompute ClickHouse's host-proportional sizing on
                                    every CH node — run after a VM resize (grow or
                                    shrink); per-node noop when nothing changed
elchi-stack envoy-clusters [ip]     per-node Envoy cluster dump: endpoints, health
                                    state, connection/request counters
elchi-stack set-cert <crt> <key> [ca]
                                    replace the cluster TLS cert (validates, distributes
                                    to every node, rolling envoy restart; .provided marker
                                    keeps reruns/add-node from regenerating over it).
                                    NOTE for clusters installed with --tls=provided BEFORE
                                    the marker existed: rerun install once with
                                    --tls=provided (no --cert/--key needed) to stamp the
                                    marker, or your cert is still exposed to regeneration
elchi-stack add-node <ip>           extend the cluster (M1 only)
elchi-stack init-replica-set        rs.initiate() (M1 only; idempotent)
elchi-stack export-bundle <out>     re-package the encrypted cluster bundle
elchi-stack rotate-secret <name>    rotate JWT/GSLB secret (cluster-wide restart). jwt: the
                                    licence, ACME and HA pair stores it seals are re-encrypted
                                    first (elchi-reencrypt); asks for confirmation. The old
                                    one is accepted between the services until, every node
                                    up again, `elchi-stack rotate-secret jwt-finish`
elchi-stack auth-mode [who mode]    services|agents|proxies observe|warn|enforce: refuse who does
                                    not identify itself (the UI shows who would be); no
                                    arguments: show
elchi-stack drop-old-ca             end the overlap with the certificate from before the
                                    installation had its own CA (`/etc/elchi/tls/elchi-ca.*`,
                                    M1 only; back its key up)
elchi-stack net-test [--mesh]       cross-node connectivity check from this node to
                                    every peer: per-service TCP reachability + connect
                                    latency, ICMP RTT/loss, path-MTU (DF) probe —
                                    catches MTU black holes and lossy links that plain
                                    TCP checks miss. --mesh (M1 + root): every node
                                    probes every other node → full src×dst matrix.
                                    [--timeout=3] [--samples=3] [--icmp-count=10] [--json]
                                    exit 0 clean · 1 FAIL/MTU-black-hole/≥20% loss
```

---

## Upgrade

`upgrade.sh` is topology-aware: it diffs the active `topology.full.yaml`
against the new args, prints a plan banner, and re-runs `install.sh`
with the merged set. SSH credentials persisted at install time
(`/etc/elchi/orchestrator.env`) are reused, so most reruns only need
the version flags.

Forgot which flags the cluster was installed with (`--gslb-zone`,
versions, `--tls` mode, ...)? Every install/upgrade invocation is
recorded — secrets redacted — at **`/etc/elchi/install-command`** on M1;
the settings in force are in `/etc/elchi/settings.env` (root only, with
credentials), the versions in `topology.full.yaml`.

```bash
# Bump the UI only — backend / envoy / coredns are kept as-is.
sudo bash deploy/standalone/upgrade.sh --ui-version=v1.9.4

# Replace the backend variant set (declarative — old variants not in
# this list are AUTO-PRUNED by install.sh's stale-variants pass).
sudo bash deploy/standalone/upgrade.sh \
  --backend-version=elchi-v1.10.4-v0.15.0-envoy1.39.4

# Additive shortcut — append a variant without re-listing existing ones.
# Useful when you want N versions live at once.
sudo bash deploy/standalone/upgrade.sh \
  --add-backend-version=elchi-v1.9.2-v0.15.0-envoy1.40.2

# Explicit prune — same effect as dropping it from --backend-version,
# but more visible in the plan banner.
sudo bash deploy/standalone/upgrade.sh \
  --backend-version=elchi-v1.10.4-v0.15.0-envoy1.39.4 \
  --prune-version=elchi-v1.9.2-v0.15.0-envoy1.40.2

# Apply OS security patches as part of this upgrade (default: skipped).
sudo bash deploy/standalone/upgrade.sh --ui-version=v1.9.4 --upgrade-os
```

### Bootstrap (curl | bash) for upgrade

`get.sh` accepts `--upgrade` and forwards everything to `upgrade.sh`:

```bash
curl -fsSL https://raw.githubusercontent.com/CloudNativeWorks/elchi-archive/main/deploy/standalone/get.sh \
  | sudo bash -s -- --upgrade \
      --ui-version=v1.9.4 \
      --backend-version=elchi-v1.10.4-v0.15.0-envoy1.39.4
```

### Behaviour notes

- **Default = no OS patches.** `upgrade.sh` does NOT run apt/dnf on its
  own anymore. Pass `--upgrade-os` when you want security advisories
  applied alongside the elchi-stack reconcile. Even with the flag the
  scope is security-only (`unattended-upgrade` on debian, `dnf
  upgrade-minimal --security` on rhel) — never a full dist-upgrade.
- **Auto-prune of dropped variants.** Any variant in the current
  cluster but absent from `--backend-version` is removed automatically
  by `install.sh`'s `prune::stale_variants` pass. The plan banner's
  `removed:` line shows both explicit (`--prune-version` /
  `--prune-missing`) and auto-prune sets together. `--prune-missing`
  remains a no-op if you've already dropped variants from
  `--backend-version` — it's there for operators who prefer the intent
  to be explicit.
- **No double-fetch on remote nodes.** Backend binaries and the UI
  tarball are downloaded once on M1 and shipped to remotes via the
  encrypted bundle (`/tmp/elchi-bundle-*.tar.gz.enc`), so a 3-node
  upgrade is one GitHub fetch, not three.
- **First upgrade to the closed `/bridge.*`.** Backends of older installers
  call each other over the public port, so it is closed after the last node
  has the new configuration: each node's Envoy restarts once more at the end.
  An upgrade that stops half-way leaves it open; rerun it to finish.
- **What restarts.** Every service whose binary, unit or configuration changed,
  node by node. For this upgrade: registry, controller, control planes and
  Envoy on every node, and Envoy once more at the end. An Envoy restart drops
  the connections through that node: proxies (xDS) and agents reconnect, and
  proxies keep serving with the configuration they have; a browser request may
  have to be repeated, on a single node for as long as Envoy takes to start.
- **Idempotent.** Rerunning with the same args is a no-op — every
  systemd unit reconcile uses fingerprint+state to decide whether to
  restart.
- **Health gate.** Post-upgrade the orchestrator runs
  `verify::deep_health` on every node and refuses to declare success
  unless every service is `active`. Bypass with `--skip-health-gate`
  only when verify itself is the problem.

### Going back

Go back with this installer and an older `--backend-version`: it leaves the
certificate alone. An installer from before the installation had a CA of its own
(`/etc/elchi/tls/elchi-ca.crt`) replaces the certificate with one that CA did not
sign, and every agent and proxy that checks it loses the connection; an agent in
that state is mended only on its machine (`elchi-client trust reset`). If you
have to run such an installer, do one of these first:

- turn the check off for every client and project in the UI, and wait until they
  have taken it; or
- keep the certificate: `sudo touch /etc/elchi/tls/.provided` on M1. Back on this
  installer remove that file, or a new address no longer renews the certificate.

Keep `/etc/elchi/tls/elchi-ca.*` in either case. An older CoreDNS does not start
with `--gslb-auth=enforce`: set `--gslb-auth=observe` first.

### Removing variants safely

If you want to be explicit about a destructive removal (visible in the
plan banner instead of relying on auto-prune):

```bash
# Replace the entire variant set + prune anything missing
sudo bash deploy/standalone/upgrade.sh \
  --backend-version=elchi-v1.10.4-v0.15.0-envoy1.39.4,elchi-v1.9.2-v0.15.0-envoy1.40.2 \
  --prune-missing
```

`--prune-missing` and `--add-backend-version` are mutually exclusive —
the additive shortcut is for "add without changing existing", the prune
flag is for "drop everything not in this list".

---

## Uninstall

```bash
# Local-only (this node only)
sudo bash deploy/standalone/uninstall.sh

# Whole cluster (run on M1)
sudo bash deploy/standalone/uninstall.sh --all-nodes \
  --ssh-user=ubuntu --ssh-key=/root/.ssh/cluster_key

# Wipe data too:
sudo bash deploy/standalone/uninstall.sh --all-nodes --purge-all --yes-i-mean-it \
  --ssh-user=ubuntu --ssh-key=/root/.ssh/cluster_key
```

`--purge-all` = `--purge --purge-mongo --purge-vm --purge-grafana
--purge-nginx`. Without `--purge` the script preserves
`/etc/elchi`, `/var/lib/elchi`, MongoDB data, VictoriaMetrics data, and
Grafana DB so a re-install picks up where it left off.

---

## Layout

```
deploy/standalone/
├── README.md                          (this file)
├── install.sh                         orchestrator + local installer
├── upgrade.sh                         topology-aware in-place upgrade
├── uninstall.sh                       service removal ± purge flags
├── get.sh                             curl|bash bootstrap (release-pinned)
├── elchi-stack                        operator helper, installed at /usr/local/bin
├── lib/
│   ├── common.sh                      logging, retry, render_template
│   ├── preflight.sh                   OS detect, systemd 244+, port collisions
│   ├── ssh.sh                         SSH/SCP orchestration helpers
│   ├── topology.sh                    cluster shape + port allocator + version sanitization
│   ├── secrets.sh                     JWT/mongo/GSLB secrets + mongo keyfile
│   ├── bundle.sh                      AES-256 encrypted cluster artifact transfer
│   ├── user.sh                        elchi system user/group
│   ├── dirs.sh                        directory layout (idempotent)
│   ├── binary.sh                      download + sha256 verify + atomic swap
│   ├── tls.sh                         10-year ECDSA-P256 self-signed (or provided)
│   ├── systemd.sh                     unit render + verify + atomic swap
│   ├── firewall.sh                    firewalld / ufw
│   ├── journald.sh                    retention drop-in
│   ├── mongodb.sh                     standalone / RS member / external; OS-aware version
│   ├── victoriametrics.sh
│   ├── otel.sh
│   ├── grafana.sh
│   ├── coredns.sh                     optional GSLB
│   ├── registry.sh                    M1 singleton
│   ├── backend.sh                     shared logic + config-prod.yaml render
│   ├── controller.sh                  per-version template + dynamic ports
│   ├── control_plane.sh               per-version template + dynamic ports
│   ├── envoy.sh                       binary + bootstrap rendering (peer-aware, TLS terminator)
│   ├── ui.sh                          static bundle download + symlink swap
│   ├── nginx.sh                       package install + vhost
│   └── verify.sh                      TCP + HTTP healthz, summary
└── templates/
    ├── elchi-controller@.service.tmpl
    ├── elchi-control-plane@.service.tmpl
    ├── elchi-stack.target
    └── grafana-dashboards/             (drop-in dashboard JSONs go here)
```

Configs that aren't pure systemd unit files (envoy.yaml, config-prod.yaml,
otel-config.yaml, Corefile, zone.db, nginx vhost, config.js, common.env)
are rendered directly from the corresponding `lib/*.sh` module — `cat
<<EOF` style with shell variable interpolation. Each render writes
to `<dest>.tmp` then `mv -f` for atomicity.

---

## Architecture in one diagram

```
                        ┌──────────────────────────┐
                        │  Browser / API client    │
                        └────────────┬─────────────┘
                                     │ HTTPS :443 (cert: 10-year self-signed,
                                     │              identical on every node)
                  ┌──────────────────┼──────────────────┐
                  │                  │                  │
        ┌─────────▼────┐    ┌────────▼─────┐    ┌───────▼────┐
        │   M1: Envoy  │    │  M2: Envoy   │    │  M3: Envoy │
        │  (full       │    │  (full       │    │  (full     │
        │   peer-set)  │    │   peer-set)  │    │   peer-set)│
        └──┬───────┬───┘    └──┬───────┬───┘    └──┬───────┬─┘
           │       │           │       │           │       │
           │       └─ ext_proc ─┐      └─ ext_proc ┐       │
           │                    │                  │       │
           │             ┌──────▼──────────────────▼──┐    │
           │             │  elchi-registry (HA peer)  │    │
           │             │  every node; gRPC HC picks │    │
           │             │  leader; sets x-target-... │    │
           │             └─────────────┬──────────────┘    │
           │                           │ Mongo            │
           │                ┌──────────▼──────────┐       │
           │                │ Mongo replica set   │       │
           │                │ (M1+M2+M3 if N≥3)   │       │
           │                └─────────────────────┘       │
           │                                              │
           ▼                                              ▼
    Local nginx (UI),  controller@*, control-plane@v1@*, control-plane@v2@*
    (all 3 nodes serve UI; round-robin via Envoy elchi-cluster)
```

Every Envoy on every node knows about every cluster (UI, registry,
controller-rest, controller-grpc-per-pod, control-plane-per-pod ×
variants, otel, grafana, victoriametrics). Registry decides which
specific control-plane pod a request lands on by setting the
`x-target-cluster` header; Envoy then routes to the matching cluster
definition. Adding/removing a node or variant is a re-render of the
bootstrap on every node — `elchi-stack reload-envoy` handles it.

Requests reach the controller's REST API when they carry the UI's
`from-elchi: yes` header, and on three prefixes that cannot: `/dns/` (the
GSLB snapshot a resolver fetches), **`/api/download/`** (an appliance
support bundle or configuration archive, saved by the browser itself, so
no header can be added) and **`/api/public/`** (the automation API, which
scripts call with a project API token). `/api/download/` is the one path
the edge forwards with no credential at all: what authorizes it is the
single-use, 60-second ticket in the URL, which the control plane issues to
an admin and destroys on first use. `/api/public/` is authorized by the
API token the controller checks on every request (`elchi-stack
endpoint-test` probes both routes). A missing route does not fail loudly — the
request falls through to the UI and returns index.html with HTTP 200 —
so `elchi-stack endpoint-test` probes it with an invented ticket and
expects the controller's 404.

---

## Open verification points

These contracts between the bare-metal layer and the upstream
`elchi-backend` Go code are derived from the Helm chart but should be
confirmed against backend source before a production run:

1. **Backend config-prod.yaml location** — Helm mounts at
   `/root/.configs/config-prod.yaml`; we render at
   `/etc/elchi/config/config-prod.yaml` and assume the binary's default
   search path or a `--config` flag picks it up. Confirm in
   `elchi-backend/cmd/*` how the YAML is loaded.

2. **`x-target-cluster` cluster-name format** — controller registers as
   bare `<hostname>` (per `pkg/registry/controller.go::ResolveControllerID`);
   control-plane registers as `<hostname>-controlplane-<envoy-X.Y.Z>`
   (per `pkg/registry/identity.go`). Envoy cluster names + `/etc/hosts`
   entries use the same strings. There is exactly ONE control-plane per
   (node, variant) — no replica index in the name.

3. **MongoDB driver compatibility 6/7/8** — Helm pins 6.0.12; we pick
   7.0/8.0 OS-aware on newer distros. Confirm `elchi-backend/go.mod`
   pulls a mongo-driver version that handles 8.0 OP_MSG framing.

4. **`internalCommunication`** — always `true` here: the controller calls
   the control planes through the node's loopback Envoy listener. The public
   one refuses `/bridge.*`, so `--internal-communication` is accepted and
   ignored.

5. **MongoDB hostname in 2-VM mode** — we bind 0.0.0.0 on M1 and have
   M2 connect over the LAN IP. If the M2 hostname is reachable but the
   IP isn't (firewalled LAN), the operator must add `--mongo-uri` or
   ensure host firewall opens 27017.

6. **CoreDNS `webhook :8053`** — when the GSLB plugin runs on every
   node, each instance binds `0.0.0.0:8053`. Any controller tells every node
   about a changed record there (`X-Elchi-Secret`), so it is a cluster port,
   not a loopback one. A GSLB node outside the cluster needs it open to the
   controllers; blocked, it learns of a change at its next poll.

---

## Helm parity divergences

This installer mirrors the `elchi-stack` Helm chart's runtime behavior
where it counts (config files, env vars, listen ports, routing rules,
ACME providers, dashboards). The list below is what's intentionally
different and why — read this if you're cross-checking against
`charts/elchi-stack/values.yaml`.

| Helm | Bare-metal | Why |
|------|------------|-----|
| `PodDisruptionBudget` (maxUnavailable=1) | `wait_for_tcp` after each replica's `systemctl enable --now` | systemd has no PDB primitive. Rolling restart with healthcheck achieves the same "≤1 replica down at a time" invariant |
| `securityContext` (`runAsNonRoot`, `fsGroup`, `readOnlyRootFilesystem`) | systemd `User=elchi`, `NoNewPrivileges=true`, `ProtectSystem=strict`, `ProtectHome=true`, `PrivateTmp=true` and a long list of other hardening directives | systemd hardening is ≥ k8s securityContext for these particular processes |
| Liveness / readiness probes | `Restart=on-failure` + post-install `wait_for_tcp` + `verify::_https_handshake` | k8s probes restart on `kubelet` decisions; systemd does the same on exit code |
| `global.envoy.service.adminNodePort` | Envoy admin always loopback (127.0.0.1:9901) | Operator NodePort is a k8s-only knob; bare-metal admin is reachable via `ssh -L 9901:127.0.0.1:9901 <node>` |
| `global.envoy.service.annotations` (cloud LB annotations) | Not applicable | No cloud LB layer; operator's L4 LB / DNS-RR is upstream of every node's :443 |
| Image registries (`jhonbrownn/elchi*` on DockerHub) | Everything served from `CloudNativeWorks/elchi-archive` releases (this public repo): backend variant binaries, UI bundle, envoy, coredns, collector — all mirrored from their private source repos by the `.github/workflows/build-*.yml` mirror jobs. Upstream apt/yum for mongo/grafana/otel/vm | DockerHub images aren't directly usable on bare metal. Source repos (elchi-backend, elchi, elchi-collector, …) are private, so install-time downloads must hit the single public mirror — the installer fetches every elchi binary with an UNAUTHENTICATED curl |
| Backend listen-port defaults: 9090 / 8099 / 50051 / 18000 | 1870 / 1980 / 1985 / 1990 | Operator-defined sequential allocation; replicas + variants on the same node need distinct ports anyway |
| MongoDB image tag pinned `6.0.12` | OS-aware: 7.0 on Ubuntu 22.04/Debian/RHEL9, 8.0 on Ubuntu 24.04 | MongoDB's apt repo dropped 6.0 from Ubuntu 24.04 (noble) — we auto-pick whatever the OS supports |
| `elchi-discovery` chart | **Out of scope** for this installer | Discovery agent runs in tenant Kubernetes clusters that elchi *manages*; not part of the elchi control plane |
| `global.storageClass` (k8s PVC class) | `--mongo-data-dir`, `--vm-data-dir` flags | No PVC layer; operator points data dirs at whatever filesystem they want |
| `pullPolicy: Always` | Re-download triggered when remote sha256 differs from on-disk binary, or `--force-redownload` | Idempotent; same effect, no wasted bandwidth |
| Helm hooks (`pre-install`, `post-upgrade`) | systemd unit lifecycle (`After=`, `Wants=`, `PartOf=`) + ordered install pipeline | Each does what's appropriate for its layer |
| `global.envoy.service.type=NodePort` | Envoy binds 0.0.0.0:443 directly on every node | Removes a layer — operator's external LB or DNS round-robin is what fronts the cluster |
| Registry metrics port hardcoded 9091 | No env override (`cmd/registry.go:129`) | Operator can't change it; OTel scrape config and preflight target 9091 |
| `ToK8sServiceName` is k8s-only | Bare-metal returns `<id>:<port>` directly (`pkg/registry/identity.go:72-80`) | `ELCHI_NAMESPACE` is set but ignored in bare-metal; controller HTTP address resolves via /etc/hosts entries |
| `CONTROL_PLANE_ID` override | Operator-set env (`pkg/config/model.go:55-62`) | Lets operator publish a custom control-plane name for multi-replica-per-host setups |
| Registry leader-election tuning | `REGISTRY_LEADER_LOCK_TTL` (30s default), `REGISTRY_LEADER_RENEWAL_INTERVAL` (10s) | Failover sensitivity adjustable via env |
| Registry snapshot tuning | `REGISTRY_SNAPSHOT_INTERVAL`, `REGISTRY_SNAPSHOT_POLL_INTERVAL` | Leader-writes / standby-reads cadence |
| ClickHouse resources via k8s pod limits | Host-proportional systemd drop-in: `MemoryMax` = 40% RAM (floor 1G), `MemoryHigh` = 90% of that, `CPUQuota` = half the cores (floor 100%). Override: `ELCHI_CLICKHOUSE_MEMORY_MAX` / `ELCHI_CLICKHOUSE_CPU_QUOTA` | ClickHouse defaults assume a dedicated box (90% of RAM, 16 merge threads); an elchi node co-locates it with mongod/Envoy/backend/VM/Grafana. ClickHouse is cgroup-aware, so the systemd cap doubles as its internal memory budget |
| ClickHouse query limits: chart defaults | `users.d` profile for the `elchi` user derived from the same budget: per-query memory = MemoryMax/2 (spill-to-disk at half that), `max_threads` = cores/2, `max_execution_time` = 60s (`ELCHI_CLICKHOUSE_QUERY_TIMEOUT`) | Boxes in ad-hoc analytics queries so they can't starve the collector's inserts; batched collector traffic sits far below every limit |
| ClickHouse system log tables: chart defaults (unbounded) | `metric_log`/`asynchronous_metric_log`/`trace_log`/`query_thread_log`/`text_log`/`processors_profile_log`/`query_views_log` disabled; `query_log`+`part_log` TTL 14d (`ELCHI_CLICKHOUSE_SYSTEM_LOG_TTL_DAYS`); `background_schedule_pool_size` 64, `mark_cache_size` = MemoryMax/8 clamped [128M,512M]. `background_pool_size` intentionally left at default 16 — the 24.8+ startup sanity check aborts (BAD_ARGUMENTS) below 13 (`pool*2 ≥ number_of_free_entries_in_pool_to_execute_optimize_entire_partition=25`) | Per-second self-observability flushes are pure overhead on an ALS-ingest node — VictoriaMetrics/Grafana own the monitoring story; unbounded system tables eventually eat the data disk. `query_views_log` grows at ingest rate (every collector batch cascades through the rollup MVs) |
| Collector `BATCH_FLUSH_INTERVAL` 1s | 10s default (`ELCHI_COLLECTOR_FLUSH_INTERVAL`) | Only matters at low traffic (size/bytes ceilings flush first under load): 10x bigger inserts → fewer parts/merges/rollup-MV runs. Cost: ~10s analytics lag + worst-case crash-loss |
| Collector replication signaling: chart-side TBD | `CLICKHOUSE_REPLICATED=true` auto-set in `collector.env` on 3+ node clusters (override `ELCHI_CLICKHOUSE_REPLICATED`, normalized to `true`/`false`) | A ClickHouse `Replicated` DATABASE replicates DDL/metadata only — data replication needs `ReplicatedMergeTree` tables, which the collector creates when this flag is set. The 3+-node auto-enable is installer-computed; the Helm chart must set the equivalent env for its own HA mode. `verify` + `elchi-stack clickhouse-status` flag plain-MergeTree stragglers |
| UI `config.js` `API_URL`: fixed `https://<main_address>` | `window.location.origin` (JS expression; `ELCHI_UI_API_URL=<url>` pins the old fixed-address form) | Every node's Envoy serves UI + API on the same listener, so same-origin works from ANY entry point. A fixed address funneled all API traffic into one node and made it a UI-wide SPOF; same-origin also removes CORS preflights. `main_address` still drives TLS SANs, Grafana `root_url`, the backend's client-facing address and verify probes |
| TLS rotation: replace the k8s Secret | Operator-provided certs carry a `/etc/elchi/tls/.provided` marker: installed by `--tls=provided` / `elchi-stack set-cert`, shipped in the bundle, and honored by the self-signed regen logic (never overwritten by reruns/`add-node`; revert = rm marker on M1 + rerun). Cert/key content is folded into envoy's unit fingerprint and `ca.crt` into the controller/control-plane fingerprints, so a rotation or CA swap on rerun actually restarts the affected services. The bundle ships the REAL CA chain when one exists (not the leaf) | k8s reloads Secrets and restarts pods for us; systemd has no such linkage — the marker + fingerprint folding recreate it. Envoy loads static `tls_certificates` at startup only, and Go processes load the system cert pool once per process |

If a behavior isn't in this table, it's faithfully replicated.

## Open verification points — RESOLVED

All three contracts between the bare-metal layer and `elchi-backend` have
been verified against the source at
`/Users/spehlivan/Documents/CloudNativeWorks/elchi-backend`.

1. **`config-prod.yaml` lookup** ✓ — the backend uses Cobra+Viper with
   a `--config <path>` flag (`cmd/root.go:39-42`). Every systemd unit's
   `ExecStart=... --config /etc/elchi/<variant>/config-prod.yaml` is the
   supported path. The `HOME=${ELCHI_VARIANT_HOME}` + `~/.configs/`
   symlink that older revisions of this installer relied on is now
   belt-and-suspenders; the `--config` flag is the source of truth.

2. **`x-target-cluster` format** ✓ — controller IDs are bare hostnames
   (`pkg/registry/controller.go:67` uses `os.Hostname()`); control-plane
   IDs are `<hostname>-controlplane-<X.Y.Z>` (`pkg/registry/identity.go:50-59`).
   `cleanVersion()` strips a leading `v`, so the version segment is
   full semver (`1.39.4`, `1.40.2`). K8s detection uses the
   `KUBERNETES_SERVICE_PORT` env; bare-metal path is active when unset.
   Our `lib/envoy.sh` cluster names + `lib/hosts.sh` /etc/hosts entries
   match these literally.

3. **Listen-port env-var names** ✓ — backend reads
   `CONTROLLER_PORT`, `CONTROLLER_GRPC_PORT`, `CONTROL_PLANE_PORT`,
   `REGISTRY_PORT` via viper mapstructure binding (`pkg/config/model.go`).
   Helm defaults (8099 / 50051 / 18000 / 9090) are overridden by our env
   values (1980 / 1960 / 1990 / 1870). The metrics port is HARDCODED at
   9091 in `cmd/registry.go:129` — no env override.

## Backend identity & registration

After install, each backend logs its registration name. Use these to
verify everything wired up correctly:

- Controller: `Controller registered: ID=<hostname>, Version=<v>, Address=...`
- Control-plane: `Successfully registered control-plane: <hostname>-controlplane-<X.Y.Z>`

Tail logs via `elchi-stack logs elchi-controller.service` or
`journalctl -u 'elchi-control-plane-*@*.service' -n 20 | grep registered`.

If you need multiple control-plane binaries on the SAME host (uncommon,
but supported via the `CONTROL_PLANE_ID` env override), set
`CONTROL_PLANE_ID=cp-<unique>` per instance — the registry uses that as
the published name in /etc/hosts and Envoy clusters
(`pkg/config/model.go:55-62`).

## License

Same as the rest of the elchi-archive repository.
