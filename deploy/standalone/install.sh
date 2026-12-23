#!/usr/bin/env bash
# install.sh — elchi-stack standalone bare-metal installer.
#
# Two execution modes, picked from --skip-orchestration / --bundle:
#
#   1. Orchestrator (default; M1)
#      Operator runs the script once. It computes the cluster topology,
#      mints secrets, builds an encrypted bundle, then SSHes into every
#      remote node, copies the bundle + this installer over, and runs
#      `install.sh --skip-orchestration --bundle=...` on each.
#
#   2. Local installer (--skip-orchestration)
#      Sets up THIS host only. Reads the bundle for shared secrets +
#      cluster-wide artifacts (TLS, mongo keyfile, topology). Used both
#      directly (single-VM mode where the only node IS M1) and as the
#      target of remote SSH from M1.
#
# The same script handles both — the only branch is at the very bottom.

set -Eeuo pipefail

# Headless install: every apt-get / dpkg invocation downstream gets a
# guaranteed-noninteractive frontend AND a sane TERM, so package
# postinst scripts that try to open a TUI prompt (debconf Dialog/
# Readline) — or run `clear` / `tput` — don't hang the install.
# Without these, remote-node installs (where the SSH session has no
# TTY and an empty TERM) hit:
#   debconf: (TERM is not set, so the dialog frontend is not usable.)
#   debconf: (This frontend requires a controlling tty.)
#   dpkg-preconfigure: unable to re-open stdin
# The fallback to Teletype currently masks the symptom, but any
# package that actually needs operator input would deadlock the SSH
# command. Set both up-front so every child process inherits them.
export DEBIAN_FRONTEND=${DEBIAN_FRONTEND:-noninteractive}
export DEBIAN_PRIORITY=${DEBIAN_PRIORITY:-critical}
export TERM=${TERM:-dumb}
export NEEDRESTART_MODE=${NEEDRESTART_MODE:-a}
export NEEDRESTART_SUSPEND=${NEEDRESTART_SUSPEND:-1}

# ----- locate ourselves --------------------------------------------------
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
ELCHI_INSTALLER_ROOT="$SCRIPT_DIR"
export ELCHI_INSTALLER_ROOT

# ----- component version defaults ----------------------------------------
# lib/versions.sh is the single source of truth for every statically
# pinned component version (operator edits ONE file). Sourced here, ahead
# of the defaults block below, so each ELCHI_<x>_VERSION can fall back to
# its ELCHI_DEFAULT_<x> value. log:: / die aren't defined this early —
# use a plain message + exit on a missing file.
if [ -r "${SCRIPT_DIR}/lib/versions.sh" ]; then
  # shellcheck source=lib/versions.sh
  . "${SCRIPT_DIR}/lib/versions.sh"
else
  printf 'fatal: lib/versions.sh not found at %s\n' "${SCRIPT_DIR}/lib/versions.sh" >&2
  exit 1
fi

# ----- settings of the last run ------------------------------------------
# Read before the defaults, so that a re-run which does not repeat a flag keeps
# what the installation has. A remote node (--bundle) is told everything by M1.
SETTINGS_KEPT="ELCHI_NODES ELCHI_MAIN_ADDRESS ELCHI_PORT ELCHI_HOSTNAMES ELCHI_TLS_ENABLED ELCHI_TIMEZONE
  ELCHI_MONGO_MODE ELCHI_MONGO_VERSION ELCHI_MONGO_HOSTS ELCHI_MONGO_USERNAME ELCHI_MONGO_PASSWORD
  ELCHI_MONGO_DATABASE ELCHI_MONGO_SCHEME ELCHI_MONGO_PORT ELCHI_MONGO_REPLICASET ELCHI_MONGO_TLS_ENABLED
  ELCHI_MONGO_AUTH_SOURCE ELCHI_MONGO_AUTH_MECHANISM ELCHI_MONGO_TIMEOUT_MS ELCHI_MONGO_DATA_DIR
  ELCHI_VM_MODE ELCHI_VM_ENDPOINT ELCHI_VM_DATA_DIR ELCHI_VM_RETENTION
  ELCHI_INSTALL_COLLECTOR ELCHI_COLLECTOR_RETENTION_DAYS ELCHI_CLICKHOUSE_MODE ELCHI_CLICKHOUSE_URI
  ELCHI_CLICKHOUSE_VERSION ELCHI_CLICKHOUSE_DATABASE ELCHI_CLICKHOUSE_USERNAME ELCHI_CLICKHOUSE_TABLE
  ELCHI_GRAFANA_ALLOW_PLUGINS
  ELCHI_INSTALL_GSLB ELCHI_GSLB_ZONE ELCHI_GSLB_ADMIN_EMAIL ELCHI_GSLB_NAMESERVERS ELCHI_GSLB_REGIONS
  ELCHI_GSLB_TLS_SKIP_VERIFY ELCHI_GSLB_TTL ELCHI_GSLB_SYNC_INTERVAL ELCHI_GSLB_TIMEOUT
  ELCHI_GSLB_STATIC_RECORDS ELCHI_GSLB_FORWARDERS
  ELCHI_CORS_ALLOWED_ORIGINS ELCHI_JWT_ACCESS_TOKEN_DURATION ELCHI_JWT_REFRESH_TOKEN_DURATION
  ELCHI_ENABLE_DEMO ELCHI_LOG_LEVEL ELCHI_LOG_FORMAT ELCHI_LOG_REPORT_CALLER"
SETTINGS_KEPT=$(printf '%s ' $SETTINGS_KEPT) # one line: settings.sh looks a name up between spaces
SETTINGS_FILE=${ELCHI_SETTINGS_FILE:-/etc/elchi/settings.env}
# shellcheck source=lib/settings.sh
. "${SCRIPT_DIR}/lib/settings.sh"
case " $* " in
  *" --bundle="*|*" --skip-orchestration "*) ;;
  *) settings::load "$SETTINGS_FILE" "$@" ;;
esac

# ----- defaults ----------------------------------------------------------
ELCHI_NODES=${ELCHI_NODES:-}
# Track whether the operator explicitly chose an SSH user (via env var or
# --ssh-user=...). When NOT explicit and we end up in the interactive
# bootstrap path, we prompt for the user — defaulting to 'root' on empty
# input so existing muscle-memory still works.
_ELCHI_SSH_USER_EXPLICIT=${ELCHI_SSH_USER:+1}
_ELCHI_SSH_USER_EXPLICIT=${_ELCHI_SSH_USER_EXPLICIT:-0}
ELCHI_SSH_USER=${ELCHI_SSH_USER:-root}
ELCHI_SSH_PORT=${ELCHI_SSH_PORT:-22}
ELCHI_SSH_KEY=${ELCHI_SSH_KEY:-}
ELCHI_SSH_PASSWORD=${ELCHI_SSH_PASSWORD:-}
# SSH bootstrap mode — when set, M1 generates a fresh key and ssh-copy-id's
# it to every remote node. The installer prompts INTERACTIVELY for each
# remote node's password (one prompt per node; M1 is local and is never
# prompted). After bootstrap, all subsequent SSH goes through the
# generated key and each password is discarded immediately after use.
ELCHI_SSH_BOOTSTRAP=${ELCHI_SSH_BOOTSTRAP:-0}
# Dedicated admin user — default-ON. The bootstrap flow uses the
# operator's high-privilege login (root or whoever) ONCE to create a
# dedicated, key-only, passwordless-sudo user on every node, drops the
# cluster pubkey into its authorized_keys, and then flips the
# orchestrator's SSH user to that one. After this:
#
#   * the original login user (typically root) is no longer needed
#   * the operator can rotate root's password, disable root SSH login,
#     or even delete the root account entirely without breaking
#     subsequent upgrade / uninstall / elchi-stack helper calls
#   * the cluster runs on a single dedicated identity that only the
#     orchestrator's private key (/root/.ssh/elchi_cluster) unlocks
#
# Opt out with --no-admin-user (legacy mode: orchestration stays on
# the original login user). Override the name with --admin-user=NAME.
ELCHI_ADMIN_USER=${ELCHI_ADMIN_USER:-elchi-cluster-admin}
ELCHI_CREATE_ADMIN_USER=${ELCHI_CREATE_ADMIN_USER:-1}

# Backend variants. Each entry is a full asset name, e.g.
#   elchi-v1.9.2-v0.15.0-envoy1.40.2
# The release tag (e.g. v1.2.5) is derived per-variant; a single install
# can mix variants from different elchi-backend releases.
# Component versions — defaults come from lib/versions.sh (sourced
# above). An explicit env var or CLI flag still overrides.
ELCHI_BACKEND_VARIANTS=${ELCHI_BACKEND_VARIANTS:-$ELCHI_DEFAULT_BACKEND_VARIANTS}
ELCHI_UI_VERSION=${ELCHI_UI_VERSION:-$ELCHI_DEFAULT_UI_VERSION}
ELCHI_ENVOY_VERSION=${ELCHI_ENVOY_VERSION:-$ELCHI_DEFAULT_ENVOY_VERSION}
ELCHI_COREDNS_VERSION=${ELCHI_COREDNS_VERSION:-$ELCHI_DEFAULT_COREDNS_VERSION}

# Replicas-per-node is fixed at 1:
#   * Controller is version-agnostic — exactly ONE per node, using
#     versions[0]'s binary. Registry name is `<hostname>` (bare).
#   * Control-plane runs ONE instance per (node, variant). Registry name
#     is `<hostname>-controlplane-<envoy-X.Y.Z>`.
# Two replicas of the SAME variant on the same node would collide on
# the registry name and provide no real benefit (control-plane is
# stateless; capacity scales by adding nodes or by adding more
# variants). Capacity for a different envoy version = a new variant tag.

ELCHI_MAIN_ADDRESS=${ELCHI_MAIN_ADDRESS:-}
ELCHI_PORT=${ELCHI_PORT:-443}
ELCHI_HOSTNAMES=${ELCHI_HOSTNAMES:-}
ELCHI_TLS_MODE=${ELCHI_TLS_MODE:-self-signed}
ELCHI_TLS_CERT_PATH=${ELCHI_TLS_CERT_PATH:-}
ELCHI_TLS_KEY_PATH=${ELCHI_TLS_KEY_PATH:-}
ELCHI_TLS_CA_PATH=${ELCHI_TLS_CA_PATH:-}

ELCHI_MONGO_MODE=${ELCHI_MONGO_MODE:-local}
ELCHI_MONGO_URI=${ELCHI_MONGO_URI:-}
ELCHI_MONGO_VERSION=${ELCHI_MONGO_VERSION:-auto}
# Granular external-mongo fields. Each maps to a Helm values.yaml key
# (`global.mongodb.<field>`) and overrides whatever URI parsing produced.
ELCHI_MONGO_HOSTS=${ELCHI_MONGO_HOSTS:-}
ELCHI_MONGO_USERNAME=${ELCHI_MONGO_USERNAME:-}
ELCHI_MONGO_PASSWORD=${ELCHI_MONGO_PASSWORD:-}
ELCHI_MONGO_DATABASE=${ELCHI_MONGO_DATABASE:-elchi}
ELCHI_MONGO_SCHEME=${ELCHI_MONGO_SCHEME:-mongodb}
ELCHI_MONGO_PORT=${ELCHI_MONGO_PORT:-27017}
ELCHI_MONGO_REPLICASET=${ELCHI_MONGO_REPLICASET:-}
ELCHI_MONGO_TLS_ENABLED=${ELCHI_MONGO_TLS_ENABLED:-false}
ELCHI_MONGO_AUTH_SOURCE=${ELCHI_MONGO_AUTH_SOURCE:-admin}
ELCHI_MONGO_AUTH_MECHANISM=${ELCHI_MONGO_AUTH_MECHANISM:-}
ELCHI_MONGO_TIMEOUT_MS=${ELCHI_MONGO_TIMEOUT_MS:-9000}
ELCHI_MONGO_DATA_DIR=${ELCHI_MONGO_DATA_DIR:-/var/lib/mongodb}
ELCHI_VM_DATA_DIR=${ELCHI_VM_DATA_DIR:-/var/lib/elchi/victoriametrics}
ELCHI_VM_RETENTION=${ELCHI_VM_RETENTION:-15d}
ELCHI_FORCE_REDOWNLOAD=${ELCHI_FORCE_REDOWNLOAD:-0}

ELCHI_VM_MODE=${ELCHI_VM_MODE:-local}
ELCHI_VM_ENDPOINT=${ELCHI_VM_ENDPOINT:-}
# VictoriaMetrics + OpenTelemetry Collector versions — defaults from
# lib/versions.sh. No CLI flag (these are not routinely re-pinned); set
# the env var, or edit lib/versions.sh, to change them.
ELCHI_VM_VERSION=${ELCHI_VM_VERSION:-$ELCHI_DEFAULT_VM_VERSION}
ELCHI_OTEL_VERSION=${ELCHI_OTEL_VERSION:-$ELCHI_DEFAULT_OTEL_VERSION}

# elchi-collector + ClickHouse. Default-ON, mirroring the Helm chart's
# installCollector / installClickhouse defaults. The collector ingests
# the Envoy ALS gRPC stream; ClickHouse is its columnar event store.
# Disable the whole feature with --no-collector.
ELCHI_INSTALL_COLLECTOR=${ELCHI_INSTALL_COLLECTOR:-1}
# ClickHouse deployment: local (installed on the first 3 nodes — like
# mongo) or external (operator-supplied endpoint, nothing installed).
ELCHI_CLICKHOUSE_MODE=${ELCHI_CLICKHOUSE_MODE:-local}
ELCHI_CLICKHOUSE_URI=${ELCHI_CLICKHOUSE_URI:-}        # external: full clickhouse:// URI (creds embedded)
ELCHI_CLICKHOUSE_USERNAME=${ELCHI_CLICKHOUSE_USERNAME:-elchi}
ELCHI_CLICKHOUSE_DATABASE=${ELCHI_CLICKHOUSE_DATABASE:-elchi}
ELCHI_CLICKHOUSE_TABLE=${ELCHI_CLICKHOUSE_TABLE:-api_events_raw}
# ClickHouse version: "stable" installs current stable from the official
# repo; a fully-qualified version (e.g. 24.8.14.39) is pinned exactly.
ELCHI_CLICKHOUSE_VERSION=${ELCHI_CLICKHOUSE_VERSION:-stable}
ELCHI_COLLECTOR_VERSION=${ELCHI_COLLECTOR_VERSION:-$ELCHI_DEFAULT_COLLECTOR_VERSION}
ELCHI_COLLECTOR_RETENTION_DAYS=${ELCHI_COLLECTOR_RETENTION_DAYS:-7}

ELCHI_GRAFANA_USER=${ELCHI_GRAFANA_USER:-elchi}
ELCHI_GRAFANA_PASSWORD=${ELCHI_GRAFANA_PASSWORD:-}
# Optional allow-list for Grafana plugins (CSV plugin IDs). When set,
# the .ini opens plugin_admin + unsigned-plugin loading; otherwise the
# catalog is hidden (default). Example: --grafana-allow-plugin=foo,bar
ELCHI_GRAFANA_ALLOW_PLUGINS=${ELCHI_GRAFANA_ALLOW_PLUGINS:-}

ELCHI_TIMEZONE=${ELCHI_TIMEZONE:-UTC}
# TLS is always enabled — Envoy terminates on ELCHI_PORT (default 443).
# The hidden override (ELCHI_TLS_ENABLED=false in env) still works for
# operators who genuinely want plaintext, but no CLI flag advertises it.
ELCHI_TLS_ENABLED=${ELCHI_TLS_ENABLED:-true}

# GSLB CoreDNS plugin: default ON. The plugin always installs unless
# the operator passes --no-gslb. If they don't supply --gslb-zone, we
# fall back to elchi.local — a non-routable .local-style domain that
# is safe by default (won't collide with anything authoritative on the
# public internet, and the plugin still works for internal cluster DNS
# / ad-hoc testing). Operators with a real authoritative zone pass
# --gslb-zone=<domain> to override.
ELCHI_INSTALL_GSLB=${ELCHI_INSTALL_GSLB:-1}
# Track whether the operator passed --gslb-zone explicitly so we can
# tell apart "operator chose elchi.local" from "fell back to default".
# Same pattern as _ELCHI_SSH_USER_EXPLICIT (see line 51-52).
_ELCHI_GSLB_ZONE_EXPLICIT=${ELCHI_GSLB_ZONE:+1}
_ELCHI_GSLB_ZONE_EXPLICIT=${_ELCHI_GSLB_ZONE_EXPLICIT:-0}
ELCHI_GSLB_ZONE=${ELCHI_GSLB_ZONE:-elchi.local}
ELCHI_GSLB_ADMIN_EMAIL=${ELCHI_GSLB_ADMIN_EMAIL:-}
ELCHI_GSLB_NAMESERVERS=${ELCHI_GSLB_NAMESERVERS:-}
ELCHI_GSLB_REGIONS=${ELCHI_GSLB_REGIONS:-}
ELCHI_GSLB_TLS_SKIP_VERIFY=${ELCHI_GSLB_TLS_SKIP_VERIFY:-0}
ELCHI_GSLB_TTL=${ELCHI_GSLB_TTL:-300}
ELCHI_GSLB_SYNC_INTERVAL=${ELCHI_GSLB_SYNC_INTERVAL:-1m}
ELCHI_GSLB_TIMEOUT=${ELCHI_GSLB_TIMEOUT:-4s}
ELCHI_GSLB_STATIC_RECORDS=${ELCHI_GSLB_STATIC_RECORDS:-}
ELCHI_GSLB_SECRET=${ELCHI_GSLB_SECRET:-}
ELCHI_GSLB_FORWARDERS=${ELCHI_GSLB_FORWARDERS:-8.8.8.8,8.8.4.4}

# Helm-overridable knobs that previously had no CLI flag. Default values
# match Helm's `values.yaml`.
# Accepted for older command lines and recorded, no longer used: the backends
# always call each other through the loopback listener (lib/backend.sh).
ELCHI_INTERNAL_COMMUNICATION=${ELCHI_INTERNAL_COMMUNICATION:-false}
ELCHI_CORS_ALLOWED_ORIGINS=${ELCHI_CORS_ALLOWED_ORIGINS:-*}
ELCHI_JWT_ACCESS_TOKEN_DURATION=${ELCHI_JWT_ACCESS_TOKEN_DURATION:-1h}
ELCHI_JWT_REFRESH_TOKEN_DURATION=${ELCHI_JWT_REFRESH_TOKEN_DURATION:-5h}
ELCHI_ENABLE_DEMO=${ELCHI_ENABLE_DEMO:-false}
ELCHI_LOG_LEVEL=${ELCHI_LOG_LEVEL:-info}
ELCHI_LOG_FORMAT=${ELCHI_LOG_FORMAT:-text}
ELCHI_LOG_REPORT_CALLER=${ELCHI_LOG_REPORT_CALLER:-false}

ELCHI_NON_INTERACTIVE=${ELCHI_NON_INTERACTIVE:-0}
# Upgrade mode flag — set by upgrade.sh when it re-runs install.sh.
# Currently only suppresses verify::print_summary's first-install
# banner (credentials + URLs + operator-helper cheat sheet) since the
# operator already knows the cluster after an upgrade.
ELCHI_UPGRADE_MODE=${ELCHI_UPGRADE_MODE:-0}
# 1 = --no-firewall, 0 = --firewall, empty = as the installation has it.
ELCHI_NO_FIREWALL=${ELCHI_NO_FIREWALL:-}
# 1 = --no-direct-agents: every agent connects through the front door.
ELCHI_NO_DIRECT_AGENTS=${ELCHI_NO_DIRECT_AGENTS:-}
ELCHI_CLUSTER_SOURCES=${ELCHI_CLUSTER_SOURCES:-}
# Default: do NOT touch the OS. Operators run upgrade.sh frequently
# (UI / backend variant churn) and don't expect every rerun to also
# update kernel/libc/dpkg. Opt in with --upgrade-os when you want the
# install loop to apply published OS SECURITY patches —
# `unattended-upgrade` on debian, `dnf upgrade-minimal --security` on
# rhel. Either way it stays SECURITY ONLY (no full dist-upgrade).
ELCHI_UPGRADE_OS=${ELCHI_UPGRADE_OS:-0}
ELCHI_DRY_RUN=${ELCHI_DRY_RUN:-0}
ELCHI_KEEP_BUNDLE=${ELCHI_KEEP_BUNDLE:-0}
ELCHI_BUNDLE_KEY_OUT=${ELCHI_BUNDLE_KEY_OUT:-}
# --quiet-key suppresses the plaintext bundle-key emission at end of
# install; only a sha256 fingerprint is shown. Full key remains
# persisted at /etc/elchi/.bundle-key and is recoverable via
# `elchi-stack show-secret bundle-key`. Default OFF so existing
# operator runbooks that capture the key from stdout keep working.
ELCHI_BUNDLE_KEY_QUIET=${ELCHI_BUNDLE_KEY_QUIET:-0}

# Internal — set by orchestrator when invoking remote nodes.
ELCHI_NODE_INDEX=${ELCHI_NODE_INDEX:-}
ELCHI_NODE_HOST=${ELCHI_NODE_HOST:-}
ELCHI_BUNDLE_PATH=${ELCHI_BUNDLE_PATH:-}
ELCHI_BUNDLE_KEY=${ELCHI_BUNDLE_KEY:-}
# `--secrets-from=<file>` — orchestrator-side credential transport. The
# remote install.sh receives this single path argument (NOT the secrets
# themselves) and sources the file to populate ELCHI_BUNDLE_KEY /
# ELCHI_MONGO_PASSWORD / ELCHI_MONGO_URI / ELCHI_CLICKHOUSE_URI /
# ELCHI_GRAFANA_PASSWORD. Keeps creds out of /proc/<pid>/cmdline.
ELCHI_SECRETS_FROM=${ELCHI_SECRETS_FROM:-}
ELCHI_SKIP_ORCHESTRATION=${ELCHI_SKIP_ORCHESTRATION:-0}
ELCHI_INSTALL_PHASE=${ELCHI_INSTALL_PHASE:-all}

# ----- usage -------------------------------------------------------------
print_usage() {
  cat <<EOF
elchi-stack standalone installer

Usage (single VM, default):
  sudo $0 --main-address=<host-or-ip> [options]
  # --nodes defaults to this machine's first non-loopback IPv4

Usage (multi-node cluster, run on M1):
  sudo $0 --nodes=ip1,ip2,...[,ipN] --main-address=<host-or-ip> [options]

Topology
  --nodes=<csv>                       comma-separated host list (M1 first).
                                       Default: this machine's first
                                       non-loopback IPv4 (single-VM install).
  --ssh-user=<user>                   default: root
  --ssh-port=<port>                   default: 22
  --ssh-key=<path>                    SSH private key (recommended). The
                                       matching <path>.pub must sit next to
                                       it — the installer copies it into the
                                       admin user's authorized_keys on every
                                       node.
  --ssh-password=<pwd>                fallback (uses sshpass)
  --ssh-bootstrap                     mint an ed25519 key on M1 and copy it
                                       to every remote node. The installer
                                       prompts INTERACTIVELY for each
                                       remote node's password (M1 is local
                                       and is never prompted). Subsequent
                                       SSH uses the generated key; each
                                       password is discarded after use.
  --admin-user=<name>                 dedicated admin user provisioned on
                                       every node (default:
                                       'elchi-cluster-admin'). The cluster
                                       does NOT depend on the initial login
                                       user (root) after this — the admin
                                       user gets passwordless sudo + the
                                       cluster key. Operator can later
                                       rotate root's password, disable root
                                       SSH login, or delete root entirely
                                       without breaking upgrade/uninstall.
                                       Idempotent on rerun.
  --no-admin-user                     opt OUT of the default admin-user
                                       flow. Orchestration stays on the
                                       original login user (root). Use only
                                       when your environment forbids
                                       provisioning users (rare).

Versioning
  --backend-version=<csv>             one or more elchi-backend variant tags;
                                       each one is the release-asset basename, e.g.
                                       elchi-v1.9.2-v0.15.0-envoy1.40.2
                                       (release tag derived per-variant)
  --ui-version=<vX.Y.Z>               UI bundle version (default: ${ELCHI_DEFAULT_UI_VERSION})
  --envoy-version=<vX.Y.Z>            envoy proxy version (default: ${ELCHI_DEFAULT_ENVOY_VERSION})
  --coredns-version=<vX.Y.Z>          GSLB plugin version (default: ${ELCHI_DEFAULT_COREDNS_VERSION})

Network / TLS
  --main-address=<dns|ip>             public address — REQUIRED. Cert SAN.
                                       Operator can use a DNS name with A
                                       records pointing at every node IP for
                                       round-robin, or a single VIP.
  --port=<n>                          public HTTPS port (default: 443).
                                       Envoy terminates TLS on this port.
  --hostnames=<csv>                   extra cert SANs (e.g. each node's hostname)
  --tls=self-signed|provided          default: self-signed (10-year ECDSA-P256)
  --cert=<path> --key=<path>          --tls=provided
  --ca=<path>                         optional CA bundle

Mongo
  --mongo=local|external              default: local
  --mongo-uri=<uri>                   --mongo=external
  --mongo-version=<X.Y>               default: 8.0 (single canonical major across cluster)

VictoriaMetrics
  --vm=local|external                 default: local
  --vm-endpoint=<url|host:port>       --vm=external

elchi-collector + ClickHouse (Envoy ALS ingestion — default ON)
  --no-collector                      opt out of the collector + ClickHouse
  --collector-version=<vX.Y.Z>        elchi-collector release (default: ${ELCHI_DEFAULT_COLLECTOR_VERSION})
  --collector-retention-days=<n>      raw-event retention (default: 7)
  --clickhouse=local|external         default: local. local installs
                                       ClickHouse on the first 3 nodes
                                       (standalone for N<3, Keeper +
                                       ReplicatedMergeTree cluster for N>=3)
  --clickhouse-uri=<uri>              --clickhouse=external (full clickhouse:// URI)
  --clickhouse-version=<X.Y.Z|stable> default: stable

Grafana
  --grafana-user=<user>               default: elchi
  --grafana-password=<pwd>            default: random

GSLB (CoreDNS — default ON)
  --no-gslb                           opt out of the CoreDNS GSLB plugin
  --gslb-zone=<domain>                authoritative zone (default: elchi.local)
  --gslb-admin-email=<email>          SOA RNAME (default: hostmaster@<zone>)
  --gslb-nameservers=ns1:ip,ns2:ip    NS records + glue
  --gslb-regions=<csv>                Corefile regions directive
  --gslb-tls-skip-verify              optional (--gslb-tls-verify: back)

Who may talk to the backend (kept until given again; later: elchi-stack auth-mode)
  --service-auth=observe|warn|enforce the controllers, control planes and the
                                       registry among themselves
  --agent-auth=observe|warn|enforce   the edge agents
  --proxy-auth=observe|warn|enforce   the proxies' streams
                                       observe (default) only counts who does
                                       not identify itself; the UI shows them

A re-run keeps every setting it does not repeat (/etc/elchi/settings.env, root
only); a flag given empty (--hostnames=) goes back to the default. Versions are
not kept: use upgrade.sh.

Op-mode
  --non-interactive                   never prompt
  --no-firewall                       never touch firewalld/ufw; kept across
                                       upgrades and add-node
  --firewall                          let the installer manage firewalld/ufw.
                                       On an installation from an older
                                       installer this also removes, once, the
                                       "<port>/tcp from anywhere" rules of the
                                       cluster ports (yours look the same)
  --no-direct-agents                  no agent dials the controller's gRPC port
                                       (1960, no TLS) past the front door: it
                                       answers only the front door from now on.
                                       Without it an upgrade leaves the port
                                       as open as it was, and says so
  --cluster-sources=<csv>             extra IPs / CIDRs the host firewall lets
                                       reach the cluster ports (mongo,
                                       registry, controller, control-plane,
                                       ClickHouse). The nodes' own addresses
                                       are detected; needed only when nodes
                                       reach each other through NAT. Kept
                                       across upgrades; 'none' clears it.
  --upgrade-os                        opt in to the OS security-patch step
                                       (default: OFF). Security-only:
                                         debian → unattended-upgrade
                                         rhel   → dnf upgrade-minimal --security
                                       Full / general upgrades remain the
                                       operator's responsibility.
  --no-upgrade-os                     explicit opt-out (matches the default;
                                       provided for symmetry / scripting)
  --dry-run                           render config; skip SSH/SCP and side-effects
  --keep-bundle                       preserve the bundle artifact (default: deleted)
  --bundle-key-out=<path>             write the bundle decryption key to a file
  --quiet-key                         print bundle-key SHA-256 fingerprint only
                                       (full key is still persisted at
                                        /etc/elchi/.bundle-key; recover via
                                        `elchi-stack show-secret bundle-key`)

Internal (set by orchestrator on remote nodes — don't pass directly):
  --skip-orchestration
  --node-index=N
  --bundle=<path>
  --bundle-key=<key>

EOF
}

# parse_mongo_uri <uri> — decompose mongodb:// URI into granular
# ELCHI_MONGO_* env vars. Skipped for any field the operator already set
# explicitly (granular flag wins).
#
# Form: mongodb[+srv]://[user:pass@]host1[:port1][,host2[:port2]...]/db?key=val&...
# Recognised query keys: replicaSet, authSource, authMechanism, tls.
parse_mongo_uri() {
  local uri=$1
  local scheme="mongodb"
  case "$uri" in
    mongodb://*)     uri=${uri#mongodb://};       scheme=mongodb ;;
    mongodb+srv://*) uri=${uri#mongodb+srv://};   scheme=mongodb+srv ;;
    *) die "invalid --mongo-uri (must start with mongodb:// or mongodb+srv://)" ;;
  esac
  [ -z "$ELCHI_MONGO_SCHEME" ] && ELCHI_MONGO_SCHEME=$scheme

  # Split off ?query
  local query=""
  if [[ "$uri" == *\?* ]]; then
    query=${uri#*\?}
    uri=${uri%%\?*}
  fi
  # Split off /db
  local path=""
  if [[ "$uri" == */* ]]; then
    path=${uri#*/}
    uri=${uri%%/*}
  fi
  # Split off user:pass@
  local creds="" hostlist="$uri"
  if [[ "$uri" == *@* ]]; then
    creds=${uri%%@*}
    hostlist=${uri#*@}
  fi

  if [ -n "$creds" ]; then
    local u=${creds%%:*}
    local p=""
    [[ "$creds" == *:* ]] && p=${creds#*:}
    [ -z "$ELCHI_MONGO_USERNAME" ] && ELCHI_MONGO_USERNAME=$u
    [ -z "$ELCHI_MONGO_PASSWORD" ] && ELCHI_MONGO_PASSWORD=$p
  fi

  [ -z "$ELCHI_MONGO_HOSTS" ] && ELCHI_MONGO_HOSTS=$hostlist

  if [ -n "$path" ]; then
    [ -z "$ELCHI_MONGO_DATABASE" ] && ELCHI_MONGO_DATABASE=$path
  fi

  if [ -n "$query" ]; then
    local kv key val
    local IFS='&'
    for kv in $query; do
      key=${kv%%=*}
      val=${kv#*=}
      case "$key" in
        replicaSet)     [ -z "$ELCHI_MONGO_REPLICASET" ]     && ELCHI_MONGO_REPLICASET=$val ;;
        authSource)     [ -z "$ELCHI_MONGO_AUTH_SOURCE" ]    && ELCHI_MONGO_AUTH_SOURCE=$val ;;
        authMechanism)  [ -z "$ELCHI_MONGO_AUTH_MECHANISM" ] && ELCHI_MONGO_AUTH_MECHANISM=$val ;;
        tls|ssl)        [ -z "$ELCHI_MONGO_TLS_ENABLED" ]    && ELCHI_MONGO_TLS_ENABLED=$val ;;
      esac
    done
  fi
}

# ----- argparse ----------------------------------------------------------
parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --nodes=*)                              ELCHI_NODES=${1#*=} ;;
      --ssh-user=*)                           ELCHI_SSH_USER=${1#*=}; _ELCHI_SSH_USER_EXPLICIT=1 ;;
      --ssh-port=*)                           ELCHI_SSH_PORT=${1#*=}; _ELCHI_SSH_PORT_EXPLICIT=1 ;;
      --ssh-key=*)                            ELCHI_SSH_KEY=${1#*=};  _ELCHI_SSH_KEY_EXPLICIT=1  ;;
      --ssh-password=*)                       ELCHI_SSH_PASSWORD=${1#*=} ;;
      --ssh-bootstrap)                        ELCHI_SSH_BOOTSTRAP=1 ;;
      --admin-user=*)                         ELCHI_ADMIN_USER=${1#*=} ;;
      --no-admin-user)                        ELCHI_CREATE_ADMIN_USER=0; ELCHI_ADMIN_USER='' ;;
      # Kept for backwards compatibility with early-access scripts; the
      # admin user is now created by default. No-op if already on.
      --create-admin-user)                    ELCHI_CREATE_ADMIN_USER=1 ;;
      # New canonical flag — one CSV list of full variant asset names.
      --backend-version=*)                    ELCHI_BACKEND_VARIANTS=${1#*=} ;;
      # Backwards-compatible alias.
      --backend-variants=*)                   ELCHI_BACKEND_VARIANTS=${1#*=} ;;
      # Deprecated: previously used to derive the release tag separately.
      # Ignored now (release is parsed from each variant tag).
      --backend-release=*)                    : "${1#*=}" ;;
      --ui-version=*)                         ELCHI_UI_VERSION=${1#*=} ;;
      --envoy-version=*)                      ELCHI_ENVOY_VERSION=${1#*=} ;;
      --coredns-version=*)                    ELCHI_COREDNS_VERSION=${1#*=} ;;
      --main-address=*)                       ELCHI_MAIN_ADDRESS=${1#*=} ;;
      --port=*)                               ELCHI_PORT=${1#*=} ;;
      --hostnames=*)                          ELCHI_HOSTNAMES=${1#*=} ;;
      --tls=*)                                ELCHI_TLS_MODE=${1#*=} ;;
      --timezone=*)                           ELCHI_TIMEZONE=${1#*=} ;;
      --cert=*)                               ELCHI_TLS_CERT_PATH=${1#*=} ;;
      --key=*)                                ELCHI_TLS_KEY_PATH=${1#*=} ;;
      --ca=*)                                 ELCHI_TLS_CA_PATH=${1#*=} ;;
      --mongo=*)                              ELCHI_MONGO_MODE=${1#*=} ;;
      --mongo-uri=*)                          ELCHI_MONGO_URI=${1#*=} ;;
      --mongo-version=*)                      ELCHI_MONGO_VERSION=${1#*=} ;;
      --mongo-hosts=*)                        ELCHI_MONGO_HOSTS=${1#*=} ;;
      --mongo-username=*)                     ELCHI_MONGO_USERNAME=${1#*=} ;;
      --mongo-password=*)                     ELCHI_MONGO_PASSWORD=${1#*=} ;;
      --mongo-database=*)                     ELCHI_MONGO_DATABASE=${1#*=} ;;
      --mongo-scheme=*)                       ELCHI_MONGO_SCHEME=${1#*=} ;;
      --mongo-port=*)                         ELCHI_MONGO_PORT=${1#*=} ;;
      --mongo-replicaset=*)                   ELCHI_MONGO_REPLICASET=${1#*=} ;;
      --mongo-tls=*)                          ELCHI_MONGO_TLS_ENABLED=${1#*=} ;;
      --mongo-auth-source=*)                  ELCHI_MONGO_AUTH_SOURCE=${1#*=} ;;
      --mongo-auth-mechanism=*)               ELCHI_MONGO_AUTH_MECHANISM=${1#*=} ;;
      --mongo-timeout-ms=*)                   ELCHI_MONGO_TIMEOUT_MS=${1#*=} ;;
      --mongo-data-dir=*)                     ELCHI_MONGO_DATA_DIR=${1#*=} ;;
      --vm=*)                                 ELCHI_VM_MODE=${1#*=} ;;
      --vm-endpoint=*)                        ELCHI_VM_ENDPOINT=${1#*=} ;;
      --collector)                            ELCHI_INSTALL_COLLECTOR=1 ;;
      --no-collector)                         ELCHI_INSTALL_COLLECTOR=0 ;;
      --clickhouse=*)                         ELCHI_CLICKHOUSE_MODE=${1#*=} ;;
      --clickhouse-uri=*)                     ELCHI_CLICKHOUSE_URI=${1#*=} ;;
      --clickhouse-version=*)                 ELCHI_CLICKHOUSE_VERSION=${1#*=} ;;
      --clickhouse-database=*)                ELCHI_CLICKHOUSE_DATABASE=${1#*=} ;;
      --collector-version=*)                  ELCHI_COLLECTOR_VERSION=${1#*=} ;;
      --collector-retention-days=*)           ELCHI_COLLECTOR_RETENTION_DAYS=${1#*=} ;;
      --vm-data-dir=*)                        ELCHI_VM_DATA_DIR=${1#*=} ;;
      --vm-retention=*)                       ELCHI_VM_RETENTION=${1#*=} ;;
      --grafana-user=*)                       ELCHI_GRAFANA_USER=${1#*=} ;;
      --grafana-password=*)                   ELCHI_GRAFANA_PASSWORD=${1#*=} ;;
      --grafana-allow-plugin=*)               ELCHI_GRAFANA_ALLOW_PLUGINS="${ELCHI_GRAFANA_ALLOW_PLUGINS}${ELCHI_GRAFANA_ALLOW_PLUGINS:+,}${1#*=}" ;;
      --gslb)                                 ELCHI_INSTALL_GSLB=1 ;;
      --no-gslb)                              ELCHI_INSTALL_GSLB=0 ;;
      --gslb-zone=*)                          ELCHI_GSLB_ZONE=${1#*=}; _ELCHI_GSLB_ZONE_EXPLICIT=1 ;;
      --gslb-admin-email=*)                   ELCHI_GSLB_ADMIN_EMAIL=${1#*=} ;;
      --gslb-nameservers=*)                   ELCHI_GSLB_NAMESERVERS=${1#*=} ;;
      --gslb-regions=*)                       ELCHI_GSLB_REGIONS=${1#*=} ;;
      --gslb-tls-skip-verify)                 ELCHI_GSLB_TLS_SKIP_VERIFY=1 ;;
      --gslb-tls-verify)                      ELCHI_GSLB_TLS_SKIP_VERIFY=0 ;;
      --gslb-ttl=*)                           ELCHI_GSLB_TTL=${1#*=} ;;
      --gslb-sync-interval=*)                 ELCHI_GSLB_SYNC_INTERVAL=${1#*=} ;;
      --gslb-timeout=*)                       ELCHI_GSLB_TIMEOUT=${1#*=} ;;
      --gslb-static-records=*)                ELCHI_GSLB_STATIC_RECORDS=${1#*=} ;;
      --gslb-secret=*)                        ELCHI_GSLB_SECRET=${1#*=} ;;
      --gslb-forwarders=*)                    ELCHI_GSLB_FORWARDERS=${1#*=} ;;
      --internal-communication=*)             ELCHI_INTERNAL_COMMUNICATION=${1#*=} ;;
      --cors-origins=*)                       ELCHI_CORS_ALLOWED_ORIGINS=${1#*=} ;;
      --jwt-access-duration=*)                ELCHI_JWT_ACCESS_TOKEN_DURATION=${1#*=} ;;
      --jwt-refresh-duration=*)               ELCHI_JWT_REFRESH_TOKEN_DURATION=${1#*=} ;;
      --enable-demo)                          ELCHI_ENABLE_DEMO=true ;;
      --no-demo)                              ELCHI_ENABLE_DEMO=false ;;
      --log-level=*)                          ELCHI_LOG_LEVEL=${1#*=} ;;
      --log-format=*)                         ELCHI_LOG_FORMAT=${1#*=} ;;
      --force-redownload)                     ELCHI_FORCE_REDOWNLOAD=1 ;;
      --non-interactive)                      ELCHI_NON_INTERACTIVE=1 ;;
      --no-firewall)                          ELCHI_NO_FIREWALL=1 ;;
      --firewall)                             ELCHI_NO_FIREWALL=0 ;;
      --service-auth=*)                       ELCHI_SERVICE_AUTH=${1#*=} ;;
      --agent-auth=*)                         ELCHI_AGENT_AUTH=${1#*=} ;;
      --proxy-auth=*)                         ELCHI_XDS_AUTH=${1#*=} ;;
      --no-direct-agents)                     ELCHI_NO_DIRECT_AGENTS=1 ;;
      --cluster-sources=*)                    ELCHI_CLUSTER_SOURCES=${1#*=} ;;
      --upgrade-os)                           ELCHI_UPGRADE_OS=1 ;;
      --no-upgrade-os)                        ELCHI_UPGRADE_OS=0 ;;
      --upgrade-mode)                         ELCHI_UPGRADE_MODE=1 ;;
      --dry-run)                              ELCHI_DRY_RUN=1 ;;
      --keep-bundle)                          ELCHI_KEEP_BUNDLE=1 ;;
      --bundle-key-out=*)                     ELCHI_BUNDLE_KEY_OUT=${1#*=} ;;
      --quiet-key)                            ELCHI_BUNDLE_KEY_QUIET=1 ;;
      --skip-orchestration)                   ELCHI_SKIP_ORCHESTRATION=1 ;;
      --install-phase=*)                      ELCHI_INSTALL_PHASE=${1#*=} ;;
      --node-index=*)                         ELCHI_NODE_INDEX=${1#*=} ;;
      --bundle=*)                             ELCHI_BUNDLE_PATH=${1#*=} ;;
      --bundle-key=*)                         ELCHI_BUNDLE_KEY=${1#*=} ;;
      --secrets-from=*)                       ELCHI_SECRETS_FROM=${1#*=} ;;
      -h|--help)                              print_usage; exit 0 ;;
      *) printf 'unknown flag: %s\n' "$1" >&2; print_usage; exit 2 ;;
    esac
    shift
  done

  # --nodes default: single-VM install on the current host. Operator
  # who runs the curl one-liner without any --nodes flag almost always
  # means "set up everything right here" — make that the path of least
  # surprise. We pick the first non-loopback IPv4 from `hostname -I`,
  # which is the same heuristic ssh::is_local uses, so M1/local match
  # works in the orchestrator. If the host has no usable IP (rare:
  # network-namespaced / unconfigured), fall back to 127.0.0.1.
  if [ -z "$ELCHI_NODES" ]; then
    local _auto_ip
    _auto_ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    [ -n "$_auto_ip" ] || _auto_ip=127.0.0.1
    ELCHI_NODES=$_auto_ip
    # parse_args runs BEFORE source_libs, so log::* is not defined yet
    # (calling it here aborts the install with `command not found` under
    # `set -e`). Emit a plain stderr line; downstream source_libs +
    # logging will pick up from there.
    printf '[INFO] no --nodes supplied — defaulting to single-VM install on %s\n' "$_auto_ip" >&2
  fi

  # main-address is the public DNS / IP the UI's API_URL resolves to,
  # and the cert SAN that any browser hitting any node needs to validate.
  [ -n "$ELCHI_MAIN_ADDRESS" ] || { printf 'error: --main-address is required\n\n' >&2; print_usage; exit 2; }

  # External-mongo URI parsing. If the operator passed --mongo-uri,
  # decompose it into the granular ELCHI_MONGO_* variables so backend.sh
  # can write each field individually (matching Helm's `global.mongodb.*`
  # value flow). Granular flags ALWAYS win — the URI only fills gaps.
  if [ "$ELCHI_MONGO_MODE" = "external" ] && [ -n "$ELCHI_MONGO_URI" ]; then
    parse_mongo_uri "$ELCHI_MONGO_URI"
  fi

  # Grafana password is now persisted in /etc/elchi/secrets.env by
  # secrets::generate (or imported from the bundle). The random-mint
  # fallback that used to live here re-rotated the password on every
  # rerun, breaking idempotency. The operator can still override at
  # install time via --grafana-password=... — that value flows through
  # ELCHI_GRAFANA_PASSWORD into secrets::generate's first-run mint and
  # is then preserved on subsequent runs.

  # Export everything for child shells / lib functions.
  export ELCHI_NODES ELCHI_SSH_USER ELCHI_SSH_PORT ELCHI_SSH_KEY ELCHI_SSH_PASSWORD
  export ELCHI_BACKEND_VARIANTS
  export ELCHI_UI_VERSION ELCHI_ENVOY_VERSION ELCHI_COREDNS_VERSION
  export ELCHI_MAIN_ADDRESS ELCHI_PORT ELCHI_HOSTNAMES
  export ELCHI_TLS_MODE ELCHI_TLS_CERT_PATH ELCHI_TLS_KEY_PATH ELCHI_TLS_CA_PATH
  export ELCHI_TLS_ENABLED ELCHI_TIMEZONE
  export ELCHI_MONGO_MODE ELCHI_MONGO_URI ELCHI_MONGO_VERSION
  export ELCHI_MONGO_HOSTS ELCHI_MONGO_USERNAME ELCHI_MONGO_PASSWORD
  export ELCHI_MONGO_DATABASE ELCHI_MONGO_SCHEME ELCHI_MONGO_PORT
  export ELCHI_MONGO_REPLICASET ELCHI_MONGO_TLS_ENABLED
  export ELCHI_MONGO_AUTH_SOURCE ELCHI_MONGO_AUTH_MECHANISM ELCHI_MONGO_TIMEOUT_MS
  export ELCHI_MONGO_DATA_DIR
  export ELCHI_VM_MODE ELCHI_VM_ENDPOINT ELCHI_VM_DATA_DIR ELCHI_VM_RETENTION
  export ELCHI_VM_VERSION ELCHI_OTEL_VERSION
  export ELCHI_INSTALL_COLLECTOR ELCHI_CLICKHOUSE_MODE ELCHI_CLICKHOUSE_URI
  export ELCHI_CLICKHOUSE_USERNAME ELCHI_CLICKHOUSE_DATABASE
  export ELCHI_CLICKHOUSE_TABLE ELCHI_CLICKHOUSE_VERSION
  export ELCHI_COLLECTOR_VERSION ELCHI_COLLECTOR_RETENTION_DAYS
  export ELCHI_FORCE_REDOWNLOAD
  export ELCHI_INTERNAL_COMMUNICATION ELCHI_CORS_ALLOWED_ORIGINS
  export ELCHI_JWT_ACCESS_TOKEN_DURATION ELCHI_JWT_REFRESH_TOKEN_DURATION
  export ELCHI_ENABLE_DEMO ELCHI_LOG_LEVEL ELCHI_LOG_FORMAT ELCHI_LOG_REPORT_CALLER
  export ELCHI_GRAFANA_USER ELCHI_GRAFANA_PASSWORD
  export ELCHI_INSTALL_GSLB ELCHI_GSLB_ZONE ELCHI_GSLB_ADMIN_EMAIL
  export ELCHI_GSLB_NAMESERVERS ELCHI_GSLB_REGIONS ELCHI_GSLB_TLS_SKIP_VERIFY
  export ELCHI_GSLB_TTL ELCHI_GSLB_SYNC_INTERVAL ELCHI_GSLB_TIMEOUT
  export ELCHI_GSLB_STATIC_RECORDS ELCHI_GSLB_SECRET ELCHI_GSLB_FORWARDERS
  export ELCHI_CLUSTER_SOURCES ELCHI_NO_DIRECT_AGENTS
  export ELCHI_SERVICE_AUTH ELCHI_AGENT_AUTH ELCHI_XDS_AUTH
  export ELCHI_NON_INTERACTIVE ELCHI_NO_FIREWALL ELCHI_UPGRADE_OS ELCHI_UPGRADE_MODE ELCHI_DRY_RUN
  export ELCHI_NODE_INDEX ELCHI_NODE_HOST
  export ELCHI_SKIP_ORCHESTRATION
}

# ----- source library modules -------------------------------------------
source_libs() {
  local lib="${SCRIPT_DIR}/lib"
  [ -d "$lib" ] || { printf 'lib/ not found at %s\n' "$lib" >&2; exit 1; }
  # shellcheck source=lib/common.sh
  . "${lib}/common.sh"
  # shellcheck source=lib/preflight.sh
  . "${lib}/preflight.sh"
  # shellcheck source=lib/ssh.sh
  . "${lib}/ssh.sh"
  # shellcheck source=lib/topology.sh
  . "${lib}/topology.sh"
  # shellcheck source=lib/secrets.sh
  . "${lib}/secrets.sh"
  # shellcheck source=lib/bundle.sh
  . "${lib}/bundle.sh"
  # shellcheck source=lib/user.sh
  . "${lib}/user.sh"
  # shellcheck source=lib/dirs.sh
  . "${lib}/dirs.sh"
  # shellcheck source=lib/binary.sh
  . "${lib}/binary.sh"
  # shellcheck source=lib/tls.sh
  . "${lib}/tls.sh"
  # shellcheck source=lib/systemd.sh
  . "${lib}/systemd.sh"
  # shellcheck source=lib/firewall.sh
  . "${lib}/firewall.sh"
  # shellcheck source=lib/journald.sh
  . "${lib}/journald.sh"
  # shellcheck source=lib/sysctl.sh
  . "${lib}/sysctl.sh"
  # shellcheck source=lib/thp.sh
  . "${lib}/thp.sh"
  # shellcheck source=lib/hosts.sh
  . "${lib}/hosts.sh"
  # shellcheck source=lib/watchdog.sh
  . "${lib}/watchdog.sh"
  # shellcheck source=lib/mongodb.sh
  . "${lib}/mongodb.sh"
  # shellcheck source=lib/clickhouse.sh
  . "${lib}/clickhouse.sh"
  # shellcheck source=lib/victoriametrics.sh
  . "${lib}/victoriametrics.sh"
  # shellcheck source=lib/otel.sh
  . "${lib}/otel.sh"
  # shellcheck source=lib/grafana.sh
  . "${lib}/grafana.sh"
  # shellcheck source=lib/coredns.sh
  . "${lib}/coredns.sh"
  # shellcheck source=lib/registry.sh
  . "${lib}/registry.sh"
  # shellcheck source=lib/backend.sh
  . "${lib}/backend.sh"
  # shellcheck source=lib/controller.sh
  . "${lib}/controller.sh"
  # shellcheck source=lib/control_plane.sh
  . "${lib}/control_plane.sh"
  # shellcheck source=lib/prune.sh
  . "${lib}/prune.sh"
  # shellcheck source=lib/envoy.sh
  . "${lib}/envoy.sh"
  # shellcheck source=lib/ui.sh
  . "${lib}/ui.sh"
  # shellcheck source=lib/nginx.sh
  . "${lib}/nginx.sh"
  # shellcheck source=lib/collector.sh
  . "${lib}/collector.sh"
  # shellcheck source=lib/verify.sh
  . "${lib}/verify.sh"
}

# Copy the installer payload into a stable per-node location and drop
# the operator helper at /usr/local/bin/elchi-stack. Both are needed
# for the helper script + future upgrades to find lib/ + templates/.
install_helpers() {
  log::step "Installing operator helper + installer payload"
  install -d -m 0755 -o root -g root /opt/elchi-installer

  # Self-install guard: on remote nodes M1 scp's the payload to
  # /opt/elchi-installer THEN invokes `bash /opt/elchi-installer/install.sh`,
  # so SCRIPT_DIR equals the destination. The naive
  #   rm -rf /opt/elchi-installer/lib && cp -a SCRIPT_DIR/lib /opt/elchi-installer/lib
  # would self-destruct (the rm wipes the source the cp is about to read).
  # When source == dest, the files are already at the right place; just
  # refresh the operator helper at /usr/local/bin/elchi-stack and exit.
  if [ "$SCRIPT_DIR" = "/opt/elchi-installer" ]; then
    log::info "installer payload already staged at /opt/elchi-installer (remote-node mode)"
  else
    # rsync would be cleaner, but we don't want a tooling dependency. cp -a
    # preserves modes and is idempotent because we wipe the destination
    # subtrees first to drop any stale files.
    rm -rf /opt/elchi-installer/lib /opt/elchi-installer/templates
    cp -a "${SCRIPT_DIR}/lib"        /opt/elchi-installer/lib
    cp -a "${SCRIPT_DIR}/templates"  /opt/elchi-installer/templates
    if [ -f "${SCRIPT_DIR}/install.sh" ]; then
      install -m 0755 "${SCRIPT_DIR}/install.sh"   /opt/elchi-installer/install.sh
    fi
    if [ -f "${SCRIPT_DIR}/upgrade.sh" ]; then
      install -m 0755 "${SCRIPT_DIR}/upgrade.sh"   /opt/elchi-installer/upgrade.sh
    fi
    if [ -f "${SCRIPT_DIR}/uninstall.sh" ]; then
      install -m 0755 "${SCRIPT_DIR}/uninstall.sh" /opt/elchi-installer/uninstall.sh
    fi
  fi

  # The /usr/local/bin/elchi-stack helper is OUTSIDE SCRIPT_DIR and
  # always needs an explicit copy regardless of mode.
  if [ -f "${SCRIPT_DIR}/elchi-stack" ]; then
    install -m 0755 "${SCRIPT_DIR}/elchi-stack" /usr/local/bin/elchi-stack
  fi

  # /etc/elchi/validate.sh — read-only per-node audit. Self-contained
  # (no lib/ source dependency) so it survives partial installs / failed
  # uninstalls. Operator runs `sudo /etc/elchi/validate.sh` on each box
  # to confirm topology, systemd state, ports, singleton health,
  # envoy admin, and stale-variant cleanliness.
  if [ -f "${SCRIPT_DIR}/elchi-stack-validate" ]; then
    install -d -m 0755 -o root -g root "${ELCHI_ETC:-/etc/elchi}"
    install -m 0755 -o root -g root \
      "${SCRIPT_DIR}/elchi-stack-validate" \
      "${ELCHI_ETC:-/etc/elchi}/validate.sh"
  fi

  # elchi-stack.target — umbrella unit that every elchi-* service
  # declares as PartOf=. Has to land BEFORE any service unit gets
  # installed; otherwise systemd's PartOf propagation logs a noisy
  # "Failed to restart elchi-stack.target: Unit not found" on every
  # service restart. The target itself only groups — no ExecStart,
  # no Active state machinery — so just shipping it is enough.
  if [ -f "${SCRIPT_DIR}/templates/elchi-stack.target" ]; then
    install -m 0644 -o root -g root \
      "${SCRIPT_DIR}/templates/elchi-stack.target" \
      /etc/systemd/system/elchi-stack.target
    systemctl daemon-reload 2>/dev/null || true
    systemctl enable elchi-stack.target >/dev/null 2>&1 || true
  fi

  log::ok "operator helper installed at /usr/local/bin/elchi-stack"
}

# ----- local install (per node) -----------------------------------------
## Two-phase install
##
## A 3-node cluster has a chicken-and-egg between mongo RS initiation and
## the services that connect to it: rs.initiate() needs every member's
## mongod to be reachable, but registry/control-plane need a functional
## RS primary the moment they start. The professional MongoDB pattern
## solves this by sequencing the work in two clean phases:
##
##   Phase 1 (RS-independent infrastructure)
##     preflight, bundle/secrets/TLS, mongo (mongod up, NO RS),
##     VictoriaMetrics + Grafana (M1), OTEL, backend binaries + configs,
##     UI bundle, nginx, envoy
##
##   ── orchestrator: rs.initiate(full member list) + wait for converge ──
##
##   Phase 2 (RS-dependent services)
##     registry, controller, control-plane, coredns, firewall, watchdog,
##     verify::wait
##
## `local_install` dispatches to the requested phase via the
## `--install-phase` flag (`ELCHI_INSTALL_PHASE`). `all` runs both
## back-to-back (used by 1- and 2-node clusters where there's no RS to
## initiate, so the gate between phases is a no-op).

local_install() {
  local phase=${ELCHI_INSTALL_PHASE:-all}
  case "$phase" in
    1)   local_install_phase1 ;;
    2)   local_install_phase2 ;;
    all) local_install_phase1; local_install_phase2 ;;
    *)   die "unknown --install-phase: ${phase} (use 1, 2, or all)" ;;
  esac
}

# Shared helper — figure out which node we are, export the index/host
# pair both phases need. Idempotent: safe to call from each phase.
_local_install_resolve_node() {
  local idx=${ELCHI_NODE_INDEX:-1}
  local host=${ELCHI_NODE_HOST:-}
  if [ -z "$host" ]; then
    host=$(awk -v i="$idx" '
      $0 ~ "^  - index: "i"$" {f=1; next}
      f && /^    host:/ {print $2; exit}
    ' "${ELCHI_ETC}/topology.full.yaml")
  fi
  : "${host:?could not determine this nodes host from topology}"
  export ELCHI_NODE_INDEX=$idx ELCHI_NODE_HOST=$host
}

local_install_phase1() {
  preflight::run

  # On M1 (the orchestrator), user::ensure / dirs::ensure / secrets::generate
  # / tls::setup were ALREADY executed by orchestrate() before the bundle
  # was built — they had to be, since bundle::build ships secrets.env +
  # tls/* and chowns paths to elchi:elchi. Re-running them here is a
  # no-op but each fires its own log::step, which produced duplicated
  # "Ensuring system user/group" / "Configuring TLS" banners on M1 and
  # confused operators into thinking work was being repeated.
  # On remote nodes (--skip-orchestration) they're load-bearing.
  if [ "$ELCHI_SKIP_ORCHESTRATION" = "1" ]; then
    user::ensure
    dirs::ensure
  fi

  # Stage the operator helper + uninstall script BEFORE any service
  # actually starts. If a later step (registry / envoy / control-plane)
  # crashes mid-install, the operator can still recover with
  # `/opt/elchi-installer/uninstall.sh` and `/usr/local/bin/elchi-stack`.
  install_helpers

  if [ "$ELCHI_SKIP_ORCHESTRATION" = "1" ]; then
    # Remote node — secrets + cluster state come from the bundle.
    [ -n "$ELCHI_BUNDLE_PATH" ] || die "--bundle is required with --skip-orchestration"
    [ -n "$ELCHI_BUNDLE_KEY"  ] || die "--bundle-key is required with --skip-orchestration"
    local extracted=/tmp/elchi-bundle-extracted
    # Wipe before extract: tar overwrites archive members but leaves
    # EXTRA files from a previous interrupted run in place, and the
    # manifest check only verifies listed files. A stale tls/.provided
    # left behind would be picked up by tls::install_from_bundle's
    # marker propagation and mislabel a self-signed cert as
    # operator-provided.
    rm -rf "$extracted"
    install -d -m 0700 "$extracted"
    bundle::decrypt "$ELCHI_BUNDLE_PATH" "${extracted}/bundle.tar.gz" "$ELCHI_BUNDLE_KEY"
    bundle::extract "${extracted}/bundle.tar.gz" "$extracted"
    local broot="${extracted}/bundle"
    bundle::install_layout "$broot"
    secrets::import_from_bundle "$broot"
    tls::install_from_bundle "$broot"
    rm -rf "$extracted"
  fi
  # Else (M1): secrets::generate + tls::setup already done by orchestrate().

  # Topology is now on disk (either from orchestrator's compute or from
  # the bundle). Run the topology-aware port atlas check before any
  # side-effect happens — catches "this node's controller port is held
  # by another process" cleanly.
  preflight::check_cluster_ports

  # Make sure the system trusts our CA so backend (running as elchi user)
  # can hit https://main_address from this host.
  tls::trust_ca_system_wide

  # System-wide journald retention (independent of cluster topology).
  journald::configure

  # Kernel/network tuning for production. Lands /etc/sysctl.d/99-elchi-stack.conf
  # and runs `sysctl --system` so per-service LimitNOFILE values can actually
  # be honored (fs.file-max ceiling) and mongo gets vm.swappiness=1 +
  # max_map_count=262144 before its first start.
  sysctl::apply

  # /etc/hosts cluster block — every node maps every other node's
  # `<hostname>-<role>-<version>` instance name to its IP, so Envoy's
  # bootstrap can address backend pods by registry-emitted name without
  # a real DNS server.
  hosts::render_managed_block

  _local_install_resolve_node

  local cluster_size
  cluster_size=$(awk '/^cluster:/{f=1; next} f && /^[[:space:]]+size:/{print $2; exit}' "${ELCHI_ETC}/topology.full.yaml")

  # Cluster ports NOW, before any service starts or restarts: the replica
  # set is initiated BETWEEN the phases and ClickHouse's Keeper quorum has to
  # form before phase 2, while firewall::open only runs at its end. With
  # firewalld active (the RHEL default) the members could not reach each
  # other and the whole cluster install died there.
  firewall::open_early

  # elchi-collector binary — fetched FIRST among the component installs.
  # It is just a small GitHub download, so doing it up front fails fast
  # on a bad --collector-version (404) within seconds, before the slow
  # mongo + ClickHouse package installs are wasted. The binary is needed
  # in phase 1 anyway so bundle::build can ship it to the remote nodes;
  # collector::setup itself runs in phase 2.
  if [ "$ELCHI_INSTALL_COLLECTOR" = "1" ]; then
    collector::install_binary
  fi

  # Mongo — bring mongod up with the RS name set, but DO NOT initiate
  # the RS here. The orchestrator does that between phase 1 and phase 2,
  # once every member's mongod is reachable.
  if [ "$ELCHI_MONGO_MODE" = "external" ]; then
    log::info "skipping mongo install (--mongo=external)"
  elif topology::is_mongo_node "$ELCHI_NODE_INDEX" "$cluster_size"; then
    if [ "$cluster_size" -ge 3 ] 2>/dev/null; then
      mongodb::setup_replica_member
    else
      mongodb::setup_local_standalone
    fi
  fi

  # ClickHouse — the elchi-collector's columnar event store. Same
  # first-3-nodes placement as mongo. Cluster members bring up their
  # server + embedded Keeper here; the Replicated `elchi` database is
  # created in phase 2 (once every node's Keeper has joined the quorum).
  if [ "$ELCHI_INSTALL_COLLECTOR" = "1" ]; then
    if [ "$ELCHI_CLICKHOUSE_MODE" = "external" ]; then
      [ "$ELCHI_NODE_INDEX" = "1" ] && log::info "skipping ClickHouse install (--clickhouse=external)"
    elif topology::is_clickhouse_node "$ELCHI_NODE_INDEX" "$cluster_size"; then
      if [ "$cluster_size" -ge 3 ] 2>/dev/null; then
        clickhouse::setup_cluster_member
      else
        clickhouse::setup_local_standalone
      fi
    fi
  fi

  # M1-only storage tier (VictoriaMetrics + Grafana). These are
  # singletons and don't depend on the RS — they read/write their own
  # local stores.
  if [ "$ELCHI_NODE_INDEX" = "1" ]; then
    victoriametrics::setup
    grafana::setup
  fi

  # OTEL collector on EVERY node — local sink for envoy + registry
  # metrics scrape; remote-writes to VM on M1.
  otel::setup

  # Backend binaries + per-version configs. Files only — no service
  # starts here (registry/controller/control-plane all in phase 2).
  backend::install_binaries
  backend::render_common_env
  backend::render_config_prod_yaml

  # Static assets (UI bundle + nginx vhost). nginx will start serving
  # static content but the UI's /api calls won't return 200 until
  # phase 2 brings up envoy's upstreams (controller).
  ui::install
  nginx::setup

  # Envoy on every node — bootstrap is peer-aware (full mesh). Envoy
  # itself doesn't depend on mongo; its upstream clusters
  # (registry/controller) come up in phase 2 and Envoy retries until
  # they're healthy.
  envoy::setup
}

local_install_phase2() {
  # Phase 2 runs as a SEPARATE SSH session for remote nodes — phase 1's
  # exported env (ELCHI_OS_FAMILY, ELCHI_ARCH, ELCHI_OS_CODENAME, …)
  # doesn't survive the gap. Re-detect locally; both calls are
  # idempotent on a host that already has /etc/os-release. Without
  # this, downstream modules under `set -u` (e.g. coredns.sh's binary
  # URL builder reading $ELCHI_ARCH) abort with "unbound variable".
  preflight::detect_os
  preflight::detect_arch

  _local_install_resolve_node

  # Registry runs on every node — connects to the RS for leader
  # election + xDS snapshot storage. By the time we're here the
  # orchestrator has already finished rs.initiate() and waited for
  # convergence, so this connects against a fully formed primary.
  registry::setup

  # Controller + control-plane.
  # Stale-variant prune FIRST: re-installing with a different
  # backend_variants set previously left the old variant's systemd
  # template unit on remote nodes; the new variant's @0 then collided
  # on :1990 and crashlooped.
  controller::create_instances
  prune::stale_variants
  control_plane::create_instances

  # GSLB CoreDNS — its plugin polls the backend's /dns/snapshot
  # endpoint, so it depends on controller (and therefore on the RS).
  coredns::setup

  # elchi-collector + the ClickHouse Replicated database it writes into.
  # By the time ANY node reaches phase 2 the orchestrator has finished
  # phase 1 on EVERY node, so all the ClickHouse servers — and therefore
  # the Keeper Raft quorum — are up: each cluster member can now create
  # its replica of the Replicated `elchi` database. The collector then
  # connects to mongo (RS already initiated by the mid-gate) + ClickHouse.
  if [ "$ELCHI_INSTALL_COLLECTOR" = "1" ]; then
    local cluster_size2
    cluster_size2=$(awk '/^cluster:/{f=1; next} f && /^[[:space:]]+size:/{print $2; exit}' "${ELCHI_ETC}/topology.full.yaml")
    if [ "$ELCHI_CLICKHOUSE_MODE" != "external" ] \
       && [ "${cluster_size2:-1}" -ge 3 ] 2>/dev/null \
       && topology::is_clickhouse_node "$ELCHI_NODE_INDEX" "$cluster_size2"; then
      clickhouse::create_cluster_database
    fi
    collector::setup
  fi

  # firewall + watchdog + final verify gate.
  firewall::open
  watchdog::install
  verify::wait

  # Remote-only secret hygiene: M1 SCPed the AES-256-GCM encrypted
  # bundle to /opt/elchi-installer/.bundle.tar.gz.enc on this node so
  # phase 1 could decrypt secrets.env / TLS / topology out of it. M1
  # already removed its OWN copy at the end of orchestrate(); the
  # remote-side leftover has no further role and would otherwise persist
  # forever as a copy-paste-able blob of every cluster secret (mongo
  # creds, JWT, TLS key, ClickHouse password, GSLB secret). The bundle
  # decryption key alone is enough to fully decrypt it.
  # ELCHI_KEEP_BUNDLE=1 is the explicit opt-out (debug / re-run paths).
  if [ "${ELCHI_SKIP_ORCHESTRATION:-0}" = "1" ] \
     && [ "${ELCHI_KEEP_BUNDLE:-0}" != "1" ]; then
    if [ -f /opt/elchi-installer/.bundle.tar.gz.enc ]; then
      rm -f /opt/elchi-installer/.bundle.tar.gz.enc
      log::info "removed encrypted bundle leftover at /opt/elchi-installer/.bundle.tar.gz.enc"
    fi
  fi
}

# install_bundle_key — return the cluster's bundle decryption key,
# either by reading the persisted copy or by minting + persisting a new
# one. Two storage backends:
#
#   * systemd-creds (preferred): the file at /etc/elchi/.bundle-key
#     contains a CREDENTIAL=... blob that systemd decrypts at runtime.
#     The plaintext key NEVER touches disk after generation.
#   * plain mode-0600 file (fallback): plaintext, for systems without
#     systemd-creds. Strictly worse at-rest but identical operationally.
install_bundle_key() {
  local key_path=/etc/elchi/.bundle-key
  install -d -m 0755 -o root -g root /etc/elchi

  # Reuse if present.
  if [ -r "$key_path" ]; then
    bundle::read_persisted_key "$key_path"
    log::info "reusing persisted bundle key from ${key_path}" >&2
    return 0
  fi

  # Mint a new key.
  local k
  k=$(rand_hex 32)

  if command -v systemd-creds >/dev/null 2>&1; then
    # systemd-creds encrypt seals the secret to either the TPM (if
    # tpm2-tss-engine is installed and a TPM is present) or the host
    # key (/var/lib/systemd/credential.secret). Either way the
    # plaintext is unreadable from a stolen disk image.
    umask 077
    if printf '%s' "$k" | systemd-creds encrypt --name=elchi-bundle-key - "${key_path}.tmp" 2>/dev/null; then
      chmod 0600 "${key_path}.tmp"
      mv -f "${key_path}.tmp" "$key_path"
      log::info "bundle key sealed via systemd-creds" >&2
      printf '%s' "$k"
      return 0
    fi
    # Fall through to plaintext on any encrypt failure
    rm -f "${key_path}.tmp"
    log::warn "systemd-creds encrypt failed — falling back to mode-0600 plaintext"
  fi

  # Plaintext fallback.
  umask 077
  printf '%s\n' "$k" > "${key_path}.tmp"
  chmod 0600 "${key_path}.tmp"
  mv -f "${key_path}.tmp" "$key_path"
  log::info "bundle key persisted as mode-0600 plaintext at ${key_path}" >&2
  printf '%s' "$k"
}

# orchestrate_port_check <host1> <host2> ... — ssh into every node and
# probe the ports it's about to bind. Topology + ports.full.json are
# already on M1's disk; we ship a tiny one-liner that lists the relevant
# ports for each node and `ss -ltn` greps them. Anything bound by
# someone outside the elchi family aborts.
orchestrate_port_check() {
  local -a all_hosts=("$@")
  log::step "Probing remote node port availability"

  local idx=0 host
  for host in "${all_hosts[@]}"; do
    idx=$(( idx + 1 ))
    if ssh::is_local "$host"; then
      continue   # local check happens inside local_install/preflight::run
    fi

    # Build per-node port list on M1 (we have topology + ports.full.json).
    local -a node_ports
    mapfile -t node_ports < <(orchestrate_collect_ports_for "$idx" "$host")
    if [ "${#node_ports[@]}" -eq 0 ]; then
      log::node "$host" "no remote ports to probe"
      continue
    fi

    log::node "$host" "probing ${#node_ports[@]} port(s)"
    # The remote one-liner: for each port, see if anything's listening
    # AND it isn't an elchi/envoy/mongod/nginx process. Fail loudly.
    local probe_cmd='set -e; for spec in "$@"; do
      port=${spec%%:*}
      label=${spec#*:}
      if ! command -v ss >/dev/null 2>&1; then
        echo "[skip] ss not installed; skipping port checks" >&2
        exit 0
      fi
      case "$label" in
        coredns)
          # EXACT label match — coredns-webhook (8053) must NOT get this
          # exemption: it binds 0.0.0.0, where a loopback listener IS a
          # real collision.
          # :53 is shared territory: systemd-resolved binds loopback
          # stub(s) — 127.0.0.53 and, on newer releases, 127.0.0.54 —
          # while CoreDNS binds the node IP. Loopback listeners never
          # collide, so only a NON-loopback listener counts. Mirrors
          # lib/preflight.sh cluster-port check; this remote probe is a
          # separate code path and carried the same false-positive.
          # `|| true`: awk exits early, ss takes SIGPIPE, pipefail would abort.
          holder=$(ss -ltnp 2>/dev/null | awk -v p="$port" "(\$4 ~ \":\"p\"$\" || \$4 ~ \"]:\"p\"$\") && \$4 !~ /^127\\./ && \$4 !~ /^\\[::1\\]/ {print; exit}") || true
          ;;
        *)
          holder=$(ss -ltnp 2>/dev/null | awk -v p="$port" "\$4 ~ \":\"p\"$\" || \$4 ~ \"]:\"p\"$\" {print; exit}") || true
          ;;
      esac
      if [ -n "$holder" ]; then
        case "$holder" in
          *elchi*|*envoy*|*mongod*|*nginx*|*coredns*|*grafana*|*otelcol*|*victoria*|*clickhouse*) ;;
          *)
            echo "[FAIL] port $port ($label) is in use: $holder" >&2
            exit 1
            ;;
        esac
      fi
    done'

    if ! ssh::run_sudo "$host" bash -c "$probe_cmd" _ "${node_ports[@]}"; then
      die "remote port preflight failed on ${host} — see error above"
    fi
    log::node "$host" "ports ok"
  done
}

# orchestrate_collect_ports_for <node-index> <host> — emit one
# `<port>:<label>` line per port this node is about to bind. Read from
# the same topology / ports.full.json the local preflight uses.
orchestrate_collect_ports_for() {
  local idx=$1 host=$2
  local topo=${ELCHI_ETC}/topology.full.yaml
  local ports_json=${ELCHI_ETC}/ports.full.json

  # Always
  printf '%d:envoy-public\n' "${ELCHI_PORT:-443}"
  printf '%d:envoy-internal\n' "${ELCHI_PORT_ENVOY_INTERNAL:-8080}"
  printf '%d:nginx-ui\n' "${ELCHI_PORT_NGINX_UI:-8081}"
  printf '%d:registry-grpc\n' "${ELCHI_PORT_REGISTRY_GRPC:-1870}"
  printf '%d:registry-metrics\n' "${ELCHI_PORT_REGISTRY_METRICS:-9091}"

  # Per-role flags
  local runs_mongo runs_otel runs_vm runs_grafana runs_coredns
  runs_mongo=$(awk -v want="$idx" '
    /^  - index:/ { in_node = (($3+0) == want) }
    in_node && /^    runs_mongo:/ { print $2; exit }
  ' "$topo")
  runs_otel=$(awk -v want="$idx" '
    /^  - index:/ { in_node = (($3+0) == want) }
    in_node && /^    runs_otel:/ { print $2; exit }
  ' "$topo")
  runs_vm=$(awk -v want="$idx" '
    /^  - index:/ { in_node = (($3+0) == want) }
    in_node && /^    runs_victoriametrics:/ { print $2; exit }
  ' "$topo")
  runs_grafana=$(awk -v want="$idx" '
    /^  - index:/ { in_node = (($3+0) == want) }
    in_node && /^    runs_grafana:/ { print $2; exit }
  ' "$topo")
  runs_coredns=$(awk -v want="$idx" '
    /^  - index:/ { in_node = (($3+0) == want) }
    in_node && /^    runs_coredns:/ { print $2; exit }
  ' "$topo")

  [ "$runs_mongo" = "true" ]   && [ "${ELCHI_MONGO_MODE:-local}" != "external" ] && printf '%d:mongod\n' 27017
  if [ "$runs_otel" = "true" ]; then
    printf '%d:otel-grpc\n'  "${ELCHI_PORT_OTEL_GRPC:-4317}"
    printf '%d:otel-http\n'  "${ELCHI_PORT_OTEL_HTTP:-4318}"
    printf '%d:otel-health\n' "${ELCHI_PORT_OTEL_HEALTH:-13133}"
  fi
  [ "$runs_vm" = "true" ]      && [ "${ELCHI_VM_MODE:-local}" != "external" ] && printf '%d:victoriametrics\n' "${ELCHI_PORT_VICTORIAMETRICS:-8428}"
  [ "$runs_grafana" = "true" ] && printf '%d:grafana\n' "${ELCHI_PORT_GRAFANA:-3000}"
  if [ "$runs_coredns" = "true" ]; then
    printf '%d:coredns\n'         "${ELCHI_PORT_COREDNS:-53}"
    printf '%d:coredns-webhook\n' "${ELCHI_PORT_COREDNS_WEBHOOK:-8053}"
  fi

  # ClickHouse + elchi-collector ports.
  local runs_clickhouse runs_collector ch_size
  runs_clickhouse=$(awk -v want="$idx" '
    /^  - index:/ { in_node = (($3+0) == want) }
    in_node && /^    runs_clickhouse:/ { print $2; exit }
  ' "$topo")
  runs_collector=$(awk -v want="$idx" '
    /^  - index:/ { in_node = (($3+0) == want) }
    in_node && /^    runs_collector:/ { print $2; exit }
  ' "$topo")
  ch_size=$(awk '/^cluster:/{f=1; next} f && /^[[:space:]]+size:/{print $2; exit}' "$topo")
  if [ "$runs_clickhouse" = "true" ]; then
    printf '%d:clickhouse-native\n' "${ELCHI_PORT_CLICKHOUSE_NATIVE:-9000}"
    printf '%d:clickhouse-http\n'   "${ELCHI_PORT_CLICKHOUSE_HTTP:-8123}"
    if [ "${ch_size:-1}" -ge 3 ] 2>/dev/null; then
      printf '%d:clickhouse-interserver\n' "${ELCHI_PORT_CLICKHOUSE_INTERSERVER:-9009}"
      printf '%d:clickhouse-keeper\n'      "${ELCHI_PORT_CLICKHOUSE_KEEPER:-9181}"
      printf '%d:clickhouse-keeper-raft\n' "${ELCHI_PORT_CLICKHOUSE_RAFT:-9234}"
    fi
  fi
  if [ "$runs_collector" = "true" ]; then
    printf '%d:elchi-collector-grpc\n' "${ELCHI_PORT_COLLECTOR_GRPC:-18090}"
    printf '%d:elchi-collector-http\n' "${ELCHI_PORT_COLLECTOR_HTTP:-18091}"
  fi

  # Backend ports — controller + every variant's control-plane.
  if [ -f "$ports_json" ] && command -v jq >/dev/null 2>&1; then
    local p
    p=$(jq -r --arg h "$host" '.controller[$h].rest // empty' "$ports_json")
    [ -n "$p" ] && printf '%d:controller-rest\n' "$p"
    p=$(jq -r --arg h "$host" '.controller[$h].grpc // empty' "$ports_json")
    [ -n "$p" ] && printf '%d:controller-grpc\n' "$p"
    # Schema: .control_plane[<variant>][<host>] = <port> (scalar).
    jq -r --arg h "$host" '
      .control_plane | to_entries[]
        | select(.value[$h] != null)
        | "\(.value[$h]):control-plane(\(.key))"
    ' "$ports_json" 2>/dev/null
  fi
}

# ----- orchestrator (M1) ------------------------------------------------
orchestrate() {
  log::step "Orchestrating cluster install"

  # --dry-run: do everything that's PURE COMPUTE (preflight, hostname
  # collection, topology compute, secret generation in a tmpdir, plan
  # printing) but skip every side-effect (no SSH/SCP, no binary
  # download, no /etc/hosts modification, no systemd unit installation,
  # no service start). The render output is dumped to a tmp directory
  # so the operator can inspect what would be installed.
  if [ "${ELCHI_DRY_RUN:-0}" = "1" ] && [ "$ELCHI_ETC" = "/etc/elchi" ]; then
    # ELCHI_ETC is readonly (common.sh) — it CANNOT be reassigned here;
    # the old in-place `export ELCHI_ETC=` died on the readonly under
    # set -e, which silently broke --dry-run entirely. Redirecting it
    # requires re-entering the script with the tmpdir preset in the
    # environment BEFORE common.sh's readonly declaration runs (which
    # now honors a pre-set value). The [ = /etc/elchi ] guard makes the
    # re-exec happen exactly once.
    log::warn "DRY-RUN mode: no side effects; rendered configs go to /tmp/elchi-dryrun-*"
    local dryrun_dir
    dryrun_dir=$(mktemp -d /tmp/elchi-dryrun-XXXXXX)
    log::info "rendered topology + ports go to ${dryrun_dir}/etc-elchi"
    exec env ELCHI_ETC="${dryrun_dir}/etc-elchi" bash "$0" \
      ${_ELCHI_INVOCATION_ARGV[@]+"${_ELCHI_INVOCATION_ARGV[@]}"}
  fi

  # Pre-flight every remote node before committing any local state.
  local -a hosts
  mapfile -t hosts < <(topology::parse_nodes "$ELCHI_NODES")

  # CRITICAL: the first IP in --nodes is "M1" — orchestrator + singleton
  # storage tier (mongo, VictoriaMetrics, Grafana). It MUST equal the
  # local machine where this script is running. If not, install would
  # silently install M1 services on the wrong host:
  #   * coredns binds ${m1_ip} → "cannot assign requested address" on
  #     a host that doesn't own that IP → crashloop
  #   * mongo / grafana / VM data all land on the wrong node and the
  #     topology files claim a different M1 → cluster is unrecoverable
  #     short of a full --purge-all reinstall.
  # We detect "$hosts[0] is local" the same way ssh::is_local does
  # (loopback set + every IP from `hostname -I` + system hostnames),
  # then abort early with a precise hint.
  if ! ssh::is_local "${hosts[0]}"; then
    log::err "first --nodes entry (${hosts[0]}) is NOT this machine"
    log::err "  this machine's IPs: $(hostname -I 2>/dev/null | tr -d '\n')"
    log::err "  this machine's hostname: $(hostname 2>/dev/null) / $(hostname -f 2>/dev/null || true)"
    log::err ""
    log::err "  M1 (the first --nodes entry) is the orchestrator + singleton"
    log::err "  storage tier (mongo, VictoriaMetrics, Grafana, optional coredns"
    log::err "  bind IP). It must equal the host you're running this script on."
    log::err ""
    log::err "  Either:"
    log::err "    1) Re-run with the local IP first, e.g.:"
    log::err "         --nodes=$(hostname -I 2>/dev/null | awk '{print $1}'),<other-ips>"
    log::err "    2) SSH to ${hosts[0]} and run the same command there."
    die "M1/local mismatch — refusing to install the wrong topology"
  fi

  # Auto-enable --ssh-bootstrap when the operator clearly needs it but
  # didn't pass it explicitly: multi-node cluster (≥1 remote host), no
  # --ssh-key, no --ssh-password, interactive TTY available, not under
  # --non-interactive. Without this, the install would fail at the
  # "verifying SSH access" step with a cryptic "publickey denied" because
  # BatchMode=yes blocks the password fallback. Single-VM installs (all
  # hosts local) skip this — no remote SSH happens.
  if [ "$ELCHI_SSH_BOOTSTRAP" != "1" ] \
     && [ -z "$ELCHI_SSH_KEY" ] && [ -z "$ELCHI_SSH_PASSWORD" ] \
     && [ "${ELCHI_NON_INTERACTIVE:-0}" != "1" ]; then
    local _has_remote=0 _h
    for _h in "${hosts[@]}"; do
      ssh::is_local "$_h" || { _has_remote=1; break; }
    done
    if [ "$_has_remote" = "1" ] && { true </dev/tty; } 2>/dev/null; then
      log::info "no --ssh-key / --ssh-password supplied — auto-enabling --ssh-bootstrap (interactive password prompt per remote node)"
      ELCHI_SSH_BOOTSTRAP=1

      # Prompt for SSH user too if the operator never specified one. The
      # default ('root') stays correct for the cloud-image baseline, but
      # silently using it on a hardened host where root login is disabled
      # gives a confusing "permission denied" later. One free prompt
      # avoids that whole failure mode.
      if [ "$_ELCHI_SSH_USER_EXPLICIT" != "1" ]; then
        local _ssh_user_input=''
        printf 'SSH user for remote nodes [%s]: ' "$ELCHI_SSH_USER" >/dev/tty
        IFS= read -r _ssh_user_input </dev/tty || die "failed to read SSH user from /dev/tty"
        if [ -n "$_ssh_user_input" ]; then
          ELCHI_SSH_USER=$_ssh_user_input
          export ELCHI_SSH_USER
        fi
        log::info "using SSH user: ${ELCHI_SSH_USER}"
      fi
    fi
  fi

  # Install SSH-path-specific tooling BEFORE ssh::configure / any prompt:
  #   * sshpass — needed for --ssh-password and for the bootstrap
  #     ssh-copy-id step. Without this preflight, ssh::configure (when
  #     --ssh-password is set) or ssh::_bootstrap_one_host (when
  #     bootstrap runs) would die AFTER the operator typed a password,
  #     forcing a full restart of the install.
  #   * ssh-keygen / ssh-copy-id — fundamentals of bootstrap; almost
  #     always already present (openssh-client) but we ensure-install
  #     defensively for stripped minimal images.
  local _need_sshpass=0 _need_keygen=0
  [ -n "$ELCHI_SSH_PASSWORD" ]     && _need_sshpass=1
  [ "$ELCHI_SSH_BOOTSTRAP" = "1" ] && { _need_sshpass=1; _need_keygen=1; }
  preflight::ensure_ssh_tools "$_need_sshpass" "$_need_keygen"

  ssh::configure "$ELCHI_SSH_USER" "$ELCHI_SSH_PORT" "$ELCHI_SSH_KEY" "$ELCHI_SSH_PASSWORD"

  # Optional one-time SSH bootstrap: M1 mints a fresh ed25519 key, then
  # prompts the operator for EACH remote node's password (M1 itself is
  # local and is never prompted). After ssh-copy-id, all subsequent SSH
  # uses the generated key.
  if [ "$ELCHI_SSH_BOOTSTRAP" = "1" ]; then
    ssh::bootstrap_keys_interactive "$ELCHI_SSH_USER" "$ELCHI_SSH_PORT" "${hosts[@]}"
    # Re-configure SSH driver with the freshly-bootstrapped key.
    ssh::configure "$ELCHI_SSH_USER" "$ELCHI_SSH_PORT" "$ELCHI_SSH_KEY" ""
  fi

  # Default-on admin user provisioning. bootstrap_keys_interactive
  # already handled this when --ssh-bootstrap was active (each host
  # probes-skip on rerun). For --ssh-key / --ssh-password / add-node /
  # --non-interactive paths, this is the OUTSIDE-of-bootstrap entry
  # point — without it the cluster would silently keep depending on
  # the original login user (root). Operator opts out with
  # --no-admin-user (sets ELCHI_CREATE_ADMIN_USER=0).
  #
  # Single-VM short-circuit: when every host in --nodes is local, there
  # is no remote to SSH into and the cluster key is not needed. Skip
  # the provisioning step (it would die on the ELCHI_SSH_KEY assertion
  # in --no-bootstrap / curl-one-liner installs). Operator can still
  # add the admin user manually after install, and any later add-node
  # will trigger provisioning on its own remote-aware path.
  local _remote_count=0 _h
  for _h in "${hosts[@]}"; do
    ssh::is_local "$_h" || _remote_count=$(( _remote_count + 1 ))
  done
  if [ "${ELCHI_CREATE_ADMIN_USER:-1}" = "1" ] && [ -n "${ELCHI_ADMIN_USER:-}" ] \
     && [ "$_remote_count" -gt 0 ]; then
    if [ "$ELCHI_SSH_USER" != "$ELCHI_ADMIN_USER" ]; then
      ssh::ensure_admin_user_everywhere \
        "$ELCHI_SSH_USER" "$ELCHI_ADMIN_USER" "$ELCHI_SSH_PORT" "${hosts[@]}"
    fi
  elif [ "$_remote_count" -eq 0 ]; then
    log::info "single-VM install detected — skipping admin user / cluster key provisioning"
  fi

  log::info "verifying SSH access to ${#hosts[@]} node(s)"
  local idx=0 host
  for host in "${hosts[@]}"; do
    idx=$(( idx + 1 ))
    if [ "$idx" = "1" ] && ssh::is_local "$host"; then
      log::node "$host" "M1 (local) — skipping SSH check"
      continue
    fi
    if ! ssh::test_login "$host"; then
      die "SSH access to ${host} failed (check --ssh-user / --ssh-key / sudo)"
    fi
    log::node "$host" "ssh ok"
  done

  # Cross-node OS uniformity check. Refuses Ubuntu+Oracle, Ubuntu 22+24,
  # amd64+arm64 mixes upfront — these all fail catastrophically mid-
  # install otherwise. Runs BEFORE any side-effect (topology compute,
  # secrets, fanout) so the operator can fix the mistake without having
  # to clean up half-installed nodes.
  preflight::detect_os
  preflight::detect_arch
  preflight::check_node_homogeneity "${hosts[@]}"

  # Collect each node's system hostname. The hostname becomes the
  # prefix of every backend instance's registry name
  # (`<hostname>-<role>-<MM>`) — Envoy cluster names + /etc/hosts
  # entries all derive from it.
  ELCHI_NODE_HOSTNAMES=""
  idx=0
  for host in "${hosts[@]}"; do
    idx=$(( idx + 1 ))
    local hn
    if ssh::is_local "$host"; then
      hn=$(hostname -s)
    else
      hn=$(ssh::run "$host" hostname -s | tr -d '\r\n' | head -c 63)
    fi
    [ -n "$hn" ] || die "could not determine hostname for node ${host}"
    log::node "$host" "system hostname: ${hn}"
    # The controllers' and control planes' names are made of it: two nodes with
    # one name would register as one and take each other's calls.
    case ",${ELCHI_NODE_HOSTNAMES}," in
      *",${hn},"*) die "node ${host} has the hostname '${hn}' of another node; give every node its own (hostnamectl set-hostname) and run again" ;;
    esac
    ELCHI_NODE_HOSTNAMES="${ELCHI_NODE_HOSTNAMES}${ELCHI_NODE_HOSTNAMES:+,}${hn}"
  done
  export ELCHI_NODE_HOSTNAMES
  orchestrate_node_sources "${hosts[@]}"

  # M1 prep — runs BEFORE any of the cluster-wide artifact builders so
  # they have a working tool-belt and an `elchi:elchi` user/group to
  # chown things to. Each step's *direct* dependency:
  #
  #   detect_os         — sets ELCHI_OS_FAMILY (used by install_tools,
  #                       user::ensure, mongodb pkg flow, ...)
  #   install_tools     — installs curl/openssl/tar/jq/envsubst on
  #                       minimal images. secrets::generate (openssl),
  #                       topology::compute (jq + awk), tls::setup
  #                       (openssl req), bundle::build (tar+openssl),
  #                       render_template (envsubst) all hard-depend.
  #   user::ensure      — creates the elchi user + group. Required
  #                       before any `install -g elchi` on /etc/elchi
  #                       subdirs.
  #   dirs::ensure      — lays down /etc/elchi, /opt/elchi/{bin,web},
  #                       /var/lib/elchi, /var/log/elchi with the
  #                       correct ownership.
  #
  # All four are idempotent — local_install calls preflight::run +
  # user::ensure + dirs::ensure again later; second pass is a no-op.
  preflight::detect_os
  preflight::install_tools
  user::ensure
  dirs::ensure

  # Cluster-wide artifacts. Order matters: topology must be written
  # before secrets/tls (tls SAN list reads /etc/elchi/nodes.list);
  # secrets must exist before bundle::build (bundle ships secrets.env);
  # tls before bundle (bundle ships server.{crt,key,ca.crt}).
  topology::compute
  secrets::generate
  tls::setup

  # Pre-flight every remote node's port atlas — fail fast if any node's
  # controller / control-plane / mongo / etc. port is already bound by
  # something the installer doesn't recognize. This catches "node 3 has
  # something on 1990" before we've touched M1 or any binary download.
  orchestrate_port_check "${hosts[@]}"

  # Persist SSH credentials so future operator helpers (elchi-stack
  # reload-envoy / add-node / rotate-secret) can SSH back into the
  # cluster without the operator re-supplying flags. Mode 0600 root —
  # the file leaks the deployment topology + the path to the SSH key.
  install -d -m 0755 -o root -g root /etc/elchi
  umask 077
  cat > /etc/elchi/orchestrator.env.tmp <<EOF
# Persisted at install time so elchi-stack helper subcommands can
# re-authenticate against the cluster without operator re-supply.
ELCHI_SSH_USER=${ELCHI_SSH_USER}
ELCHI_SSH_PORT=${ELCHI_SSH_PORT}
ELCHI_SSH_KEY=${ELCHI_SSH_KEY}
ELCHI_ADMIN_USER=${ELCHI_ADMIN_USER:-}
ELCHI_CREATE_ADMIN_USER=${ELCHI_CREATE_ADMIN_USER:-1}
EOF
  chmod 0600 /etc/elchi/orchestrator.env.tmp
  mv -f /etc/elchi/orchestrator.env.tmp /etc/elchi/orchestrator.env

  # M1's local install — runs the full pipeline against this host.
  local m1_index=1
  ELCHI_NODE_INDEX=$m1_index
  ELCHI_NODE_HOST="${hosts[0]}"
  ELCHI_SKIP_ORCHESTRATION=0
  export ELCHI_NODE_INDEX ELCHI_NODE_HOST ELCHI_SKIP_ORCHESTRATION

  if [ "${ELCHI_DRY_RUN:-0}" = "1" ]; then
    log::warn "DRY-RUN: skipping local_install + remote fan-out"
    log::ok "dry-run complete. Inspect rendered configs at: ${ELCHI_ETC:-/etc/elchi}"
    return 0
  fi

  local cluster_size
  cluster_size=$(awk '/^cluster:/{f=1; next} f && /^[[:space:]]+size:/{print $2; exit}' "${ELCHI_ETC}/topology.full.yaml")

  # ─── Phase 1: bring up infrastructure on every node ────────────────────
  # M1 first (synchronous), then build the bundle + ship/install on each
  # remote with --install-phase=1. After this loop, every cluster
  # member has its mongod up (no RS yet) plus VM/Grafana/OTEL/binaries/
  # nginx/envoy. Phase 2 services (registry/control-plane) intentionally
  # NOT started yet for 3+ node clusters — they'd race against an
  # unformed RS.
  ELCHI_INSTALL_PHASE=1 local_install

  local bundle_enc='' bundle_key='' stage_inst='' orch_secrets_clear=''
  if [ "${#hosts[@]}" -gt 1 ]; then
    local bundle_clear=/tmp/elchi-bundle-$$.tar.gz
    bundle_enc=/tmp/elchi-bundle-$$.tar.gz.enc
    # Storage for the persisted bundle key. We try, in order:
    #
    #   1. systemd-creds encrypt — TPM2-backed if available, else host-key.
    #      The on-disk file is unreadable to anything but PID 1; a stolen
    #      backup tarball gives the attacker nothing.
    #   2. plain mode-0600 file fallback — for operators on older systemd
    #      / no TPM. Same UX, weaker at-rest protection.
    bundle_key=$(install_bundle_key)

    bundle::build "$bundle_clear"
    bundle::encrypt "$bundle_clear" "$bundle_enc" "$bundle_key"
    rm -f "$bundle_clear"

    if [ -n "$ELCHI_BUNDLE_KEY_OUT" ]; then
      umask 077
      printf '%s\n' "$bundle_key" > "$ELCHI_BUNDLE_KEY_OUT"
      log::info "bundle key written to ${ELCHI_BUNDLE_KEY_OUT}"
    elif [ "$ELCHI_BUNDLE_KEY_QUIET" = "1" ]; then
      # --quiet-key: stdout only learns the fingerprint, NOT the secret.
      # Operators capturing install logs (screen recordings, CI artifacts,
      # tmux scrollback) keep enough state to identify which key the
      # cluster ended up with without that key landing in artifact
      # storage. The full key is at /etc/elchi/.bundle-key on M1.
      local _fp
      _fp=$(printf '%s' "$bundle_key" | { sha256sum 2>/dev/null || shasum -a 256; } | awk '{print $1}')
      printf '\n%b[bundle key fingerprint]%b sha256:%s\n' "$C_YELLOW" "$C_RESET" "${_fp:0:16}"
      log::info "(full key persisted at /etc/elchi/.bundle-key; recover via 'elchi-stack show-secret bundle-key')"
    else
      printf '\n%b[bundle key]%b %s\n\n' "$C_YELLOW" "$C_RESET" "$bundle_key"
      log::info "(supply this with --bundle-key=... if you ever rerun --skip-orchestration; suppress with --quiet-key)"
    fi

    # Stage the credential transport file. Every secret that previously
    # travelled via argv to the remote install.sh (--bundle-key,
    # --mongo-password, --mongo-uri, --clickhouse-uri, --grafana-password)
    # now lives in this single 0600 file; the remote install.sh receives
    # ONLY the file path via --secrets-from, then sources + scrubs it.
    # printf %q escapes embedded shell metachars so values with `$` /
    # `"` / spaces round-trip safely through `set -a; . file; set +a`.
    orch_secrets_clear=/tmp/elchi-orch-secrets-$$.env
    umask 077
    {
      printf 'ELCHI_BUNDLE_KEY=%s\n' "$(printf '%q' "$bundle_key")"
      [ -n "${ELCHI_MONGO_PASSWORD:-}" ]   && printf 'ELCHI_MONGO_PASSWORD=%s\n'   "$(printf '%q' "$ELCHI_MONGO_PASSWORD")"
      [ -n "${ELCHI_MONGO_URI:-}" ]        && printf 'ELCHI_MONGO_URI=%s\n'        "$(printf '%q' "$ELCHI_MONGO_URI")"
      [ -n "${ELCHI_CLICKHOUSE_URI:-}" ]   && printf 'ELCHI_CLICKHOUSE_URI=%s\n'   "$(printf '%q' "$ELCHI_CLICKHOUSE_URI")"
      [ -n "${ELCHI_GRAFANA_PASSWORD:-}" ] && printf 'ELCHI_GRAFANA_PASSWORD=%s\n' "$(printf '%q' "$ELCHI_GRAFANA_PASSWORD")"
      true
    } > "$orch_secrets_clear"
    chmod 0600 "$orch_secrets_clear"

    # Compose with common.sh's existing EXIT trap (_elchi_exit_trap) so
    # both run on any termination path. Without this composition, the
    # bare `trap '... EXIT'` would REPLACE the upstream trap and the
    # final "installer exited with rc=N" line would go missing.
    trap "rm -f '$orch_secrets_clear' 2>/dev/null || true; _elchi_exit_trap" EXIT

    # Stage the installer tree under /tmp for ssh::scp_dir.
    stage_inst=$(mktemp -d)
    cp -a "${SCRIPT_DIR}/." "$stage_inst/"

    # Phase 1 fanout — every remote ends up with mongod up.
    idx=1
    for host in "${hosts[@]}"; do
      if [ "$idx" = "1" ]; then
        idx=$(( idx + 1 ))
        continue
      fi
      log::node "$host" "preparing remote install"
      ssh::scp_dir "$stage_inst" "$host" /opt/elchi-installer
      # Land the bundle inside the just-created installer dir instead
      # of /tmp — the path is persistent (survives reboots and
      # systemd-tmpfiles), root-owned (matches the rest of the install
      # state), and goes away when uninstall purges /opt/elchi-installer.
      ssh::scp     "$bundle_enc"          "$host" /opt/elchi-installer/.bundle.tar.gz.enc
      # Same dir for the credential transport file. Phase 2's EXIT trap
      # on the remote wipes both files at install end; phase 1's trap
      # intentionally KEEPs them so phase 2 can still consume them.
      ssh::scp     "$orch_secrets_clear"  "$host" /opt/elchi-installer/.orch-secrets.env

      log::node "$host" "phase 1: infrastructure (this may take several minutes)"
      _orchestrate_remote_phase "$host" "$idx" "$bundle_key" 1 \
        || die "remote install (phase 1) failed on ${host}"
      idx=$(( idx + 1 ))
    done
  fi

  # ─── Mid-orchestration gate: initialize the mongo replica set ──────────
  # Every member's mongod is up at this point. rs.initiate() with the
  # FULL member list, then wait for 1 PRIMARY + 2 SECONDARY before
  # any service that talks to the RS is started.
  if [ "$ELCHI_MONGO_MODE" != "external" ] && [ "$cluster_size" -ge 3 ] 2>/dev/null; then
    mongodb::initiate_replica_set
  fi

  # ─── Phase 2: bring up services that depend on the RS ──────────────────
  # M1 phase 2 first so the registry/controller it'll soon advertise
  # via /etc/hosts to peers is already healthy when M2/M3 phase 2
  # connects in. (Either order works in practice — registry instances
  # are peer-equivalent and self-register — but this gives slightly
  # cleaner logs on the remote side.)
  ELCHI_INSTALL_PHASE=2 local_install

  if [ "${#hosts[@]}" -gt 1 ]; then
    idx=1
    for host in "${hosts[@]}"; do
      if [ "$idx" = "1" ]; then
        idx=$(( idx + 1 ))
        continue
      fi
      log::node "$host" "phase 2: services"
      _orchestrate_remote_phase "$host" "$idx" "$bundle_key" 2 \
        || die "remote install (phase 2) failed on ${host}"
      log::ok "${host}: install complete"
      idx=$(( idx + 1 ))
    done

    # Clean up local artifacts unless --keep-bundle.
    if [ "$ELCHI_KEEP_BUNDLE" != "1" ]; then
      rm -f "$bundle_enc"
    fi
    rm -rf "$stage_inst"
  fi

  orchestrate_close_bridge "${hosts[@]}"
  local fw_rc=0
  firewall::settle "${hosts[@]}" || fw_rc=1

  verify::print_summary
  # Everything runs, but somebody may not reach a node: not a success. Any
  # command that ends with 3 ends this script with 3, so the file is what
  # tells upgrade.sh that the installation itself is complete.
  [ "$fw_rc" = 0 ] || {
    [ -z "${ELCHI_COMPLETE_FILE:-}" ] || echo complete > "$ELCHI_COMPLETE_FILE"
    log::err "not every firewall rule is in place (named above)"
    log::err "  correct it, then run: sudo bash /opt/elchi-installer/upgrade.sh"
    exit 3
  }
}

# orchestrate_node_sources <host>... — the addresses the nodes call each
# other from, as each node's own routing table picks them. Usually the
# --nodes list itself; a node with more than one interface may use another
# one, and the host firewall must let that in too. Best effort: a node that
# cannot answer is covered by its --nodes address.
orchestrate_node_sources() {
  ELCHI_NODE_SOURCES=''
  export ELCHI_NODE_SOURCES
  [ "$#" -gt 1 ] || return 0
  local host out=''
  for host in "$@"; do
    out+=$(ssh::run "$host" bash -c '
      for h in "$@"; do
        for a in $(getent ahosts "$h" | awk "{print \$1}" | sort -u); do
          ip -o route get "$a" 2>/dev/null
        done
      done' _ "$@" | sed -n 's/.* src \([0-9a-fA-F.:]*\).*/\1/p' || true)$'\n'
  done
  ELCHI_NODE_SOURCES=$(printf '%s' "$out" | grep -vxE '|127\..*|::1' | sort -u | paste -sd, - || true)
  log::info "cluster traffic comes from: ${ELCHI_NODE_SOURCES:-the --nodes addresses}"
}

# orchestrate_close_bridge <host>... — last step of an upgrade that closes
# something on the front Envoy: /bridge.* after an installer whose backends
# dialled the public address (every node now calls its own loopback
# listener), the open metric queries after a backend that did not answer
# them itself (every controller now does). Node by node earlier would have
# cut off the nodes still waiting for their turn. One more Envoy restart per
# node, once.
orchestrate_close_bridge() {
  local topo="${ELCHI_ETC}/topology.full.yaml" host key closing=''
  for key in bridge_guard metrics_guard; do
    [ "$(topology::cluster_field $key)" != "pending" ] || closing+=" $key"
  done
  [ -n "$closing" ] || return 0
  log::step "Closing what the front Envoy no longer has to serve"
  for key in $closing; do topology::set_cluster_field "$key" on; done
  envoy::render_bootstrap
  for host in "$@"; do
    # One node at a time, each back on its port before the next goes down.
    log::node "$host" "restarting envoy"
    if ssh::is_local "$host"; then
      envoy::apply && wait_for_tcp 127.0.0.1 "${ELCHI_PORT:-443}" 30
    else
      # The bootstrap is the same on every node; rendering it here keeps
      # this run's flags (port, collector, external VM).
      ssh::scp "$topo" "$host" "$topo" \
        && ssh::scp "$ENVOY_CONFIG" "$host" "$ENVOY_CONFIG" \
        && ssh::run_sudo "$host" bash -c "set -e
        chown root:${ELCHI_GROUP} ${ENVOY_CONFIG}
        chmod 0640 ${ENVOY_CONFIG}
        for m in common topology systemd envoy; do . /opt/elchi-installer/lib/\$m.sh; done
        envoy::apply
        wait_for_tcp 127.0.0.1 ${ELCHI_PORT:-443} 30"
    fi || die "${host}: envoy did not take the new config; re-run the upgrade"
  done
  [[ "$closing" != *bridge_guard* ]] || log::ok "/bridge.* is answered only on each node's loopback listener"
  [[ "$closing" != *metrics_guard* ]] || log::ok "metric queries go to the controller, which asks for a session or an API token"
}

# _orchestrate_remote_phase <host> <node-index> <bundle-key> <phase>
# Helper used by orchestrate() to run install.sh on a remote node for a
# specific phase. Lifted into its own function so the phase 1 and phase 2
# fanouts share one canonical command-line — keeps the two flag lists
# from drifting out of sync on future flag additions.
# Forward EVERY operator-supplied knob the remote install.sh might need
# to render the same configuration as M1 — silent fallbacks to default
# values on remote nodes are the dominant source of "M1 works, M2/M3
# behave subtly differently" bugs. New flags MUST be added here when
# they affect rendered config on more than just M1.
#
# Groups (top-to-bottom):
#   * core: nodes, bundle, versions, main_address, port, timezone, hostnames
#   * mongo: full --mongo-* family (external mode REQUIRES every one)
#   * VictoriaMetrics: full --vm-* family (external endpoint must travel)
#   * collector + ClickHouse: feature toggle + creds-bearing URI
#   * backend behaviour: CORS / JWT TTL / log / demo / internal-comms
#   * grafana: admin login (only used on first install, but consistent)
#   * GSLB: zone, NS, regions, forwarders, static records, timing
#   * op-mode: --no-firewall, --upgrade-os, --upgrade-mode
_orchestrate_remote_phase() {
  # `bundle_key` arg kept for backwards compatibility with any caller
  # that still passes it, but it is no longer used — the bundle key (and
  # every other credential) now travels via the --secrets-from file the
  # orchestrator scped to /opt/elchi-installer/.orch-secrets.env. That
  # file is 0600 root-only and is wiped by the remote's EXIT trap at
  # phase 2's end. Result: NO credential ever appears in /proc/cmdline.
  local host=$1 idx=$2 _legacy_bundle_key=$3 phase=$4
  ssh::run_sudo "$host" bash /opt/elchi-installer/install.sh \
    --skip-orchestration \
    --install-phase="$phase" \
    --node-index="$idx" \
    --nodes="$ELCHI_NODES" \
    --bundle=/opt/elchi-installer/.bundle.tar.gz.enc \
    --secrets-from=/opt/elchi-installer/.orch-secrets.env \
    --backend-version="$ELCHI_BACKEND_VARIANTS" \
    --ui-version="$ELCHI_UI_VERSION" \
    --envoy-version="$ELCHI_ENVOY_VERSION" \
    --coredns-version="$ELCHI_COREDNS_VERSION" \
    --main-address="$ELCHI_MAIN_ADDRESS" \
    --port="$ELCHI_PORT" \
    --timezone="$ELCHI_TIMEZONE" \
    ${ELCHI_HOSTNAMES:+--hostnames="$ELCHI_HOSTNAMES"} \
    --mongo="$ELCHI_MONGO_MODE" \
    --mongo-version="$ELCHI_MONGO_VERSION" \
    --mongo-database="$ELCHI_MONGO_DATABASE" \
    --mongo-scheme="$ELCHI_MONGO_SCHEME" \
    --mongo-port="$ELCHI_MONGO_PORT" \
    --mongo-tls="$ELCHI_MONGO_TLS_ENABLED" \
    --mongo-auth-source="$ELCHI_MONGO_AUTH_SOURCE" \
    --mongo-timeout-ms="$ELCHI_MONGO_TIMEOUT_MS" \
    --mongo-data-dir="$ELCHI_MONGO_DATA_DIR" \
    ${ELCHI_MONGO_HOSTS:+--mongo-hosts="$ELCHI_MONGO_HOSTS"} \
    ${ELCHI_MONGO_USERNAME:+--mongo-username="$ELCHI_MONGO_USERNAME"} \
    ${ELCHI_MONGO_REPLICASET:+--mongo-replicaset="$ELCHI_MONGO_REPLICASET"} \
    ${ELCHI_MONGO_AUTH_MECHANISM:+--mongo-auth-mechanism="$ELCHI_MONGO_AUTH_MECHANISM"} \
    --vm="$ELCHI_VM_MODE" \
    --vm-data-dir="$ELCHI_VM_DATA_DIR" \
    --vm-retention="$ELCHI_VM_RETENTION" \
    ${ELCHI_VM_ENDPOINT:+--vm-endpoint="$ELCHI_VM_ENDPOINT"} \
    $( [ "$ELCHI_INSTALL_COLLECTOR" = "0" ] && echo --no-collector ) \
    --clickhouse="$ELCHI_CLICKHOUSE_MODE" \
    --clickhouse-version="$ELCHI_CLICKHOUSE_VERSION" \
    --clickhouse-database="$ELCHI_CLICKHOUSE_DATABASE" \
    --collector-version="$ELCHI_COLLECTOR_VERSION" \
    --collector-retention-days="$ELCHI_COLLECTOR_RETENTION_DAYS" \
    --internal-communication="$ELCHI_INTERNAL_COMMUNICATION" \
    --cors-origins="$ELCHI_CORS_ALLOWED_ORIGINS" \
    --jwt-access-duration="$ELCHI_JWT_ACCESS_TOKEN_DURATION" \
    --jwt-refresh-duration="$ELCHI_JWT_REFRESH_TOKEN_DURATION" \
    --log-level="$ELCHI_LOG_LEVEL" \
    --log-format="$ELCHI_LOG_FORMAT" \
    $( [ "$ELCHI_ENABLE_DEMO" = "true" ] && echo --enable-demo ) \
    ${ELCHI_GRAFANA_USER:+--grafana-user="$ELCHI_GRAFANA_USER"} \
    "$( [ "$ELCHI_INSTALL_GSLB" = "1" ] && echo --gslb || echo --no-gslb )" \
    ${ELCHI_GSLB_ZONE:+--gslb-zone="$ELCHI_GSLB_ZONE"} \
    ${ELCHI_GSLB_ADMIN_EMAIL:+--gslb-admin-email="$ELCHI_GSLB_ADMIN_EMAIL"} \
    ${ELCHI_GSLB_NAMESERVERS:+--gslb-nameservers="$ELCHI_GSLB_NAMESERVERS"} \
    ${ELCHI_GSLB_REGIONS:+--gslb-regions="$ELCHI_GSLB_REGIONS"} \
    ${ELCHI_GSLB_FORWARDERS:+--gslb-forwarders="$ELCHI_GSLB_FORWARDERS"} \
    ${ELCHI_GSLB_STATIC_RECORDS:+--gslb-static-records="$ELCHI_GSLB_STATIC_RECORDS"} \
    --gslb-ttl="$ELCHI_GSLB_TTL" \
    --gslb-sync-interval="$ELCHI_GSLB_SYNC_INTERVAL" \
    --gslb-timeout="$ELCHI_GSLB_TIMEOUT" \
    $( [ "$ELCHI_GSLB_TLS_SKIP_VERIFY" = "1" ] && echo --gslb-tls-skip-verify ) \
    $( [ "$ELCHI_NO_FIREWALL" = "1" ] && echo --no-firewall ) \
    $( [ "$ELCHI_NO_DIRECT_AGENTS" = "1" ] && echo --no-direct-agents ) \
    $( [ "$ELCHI_UPGRADE_OS" = "1" ] && echo --upgrade-os ) \
    $( [ "$ELCHI_UPGRADE_MODE" = "1" ] && echo --upgrade-mode ) \
    --non-interactive
}

# _load_secrets_from_file — source the orchestrator-staged secrets file
# into the current shell, exporting every KEY=value as an env var. Runs
# BEFORE source_libs / require_root, so any subsequent function reading
# ELCHI_BUNDLE_KEY / ELCHI_MONGO_PASSWORD / ELCHI_MONGO_URI /
# ELCHI_CLICKHOUSE_URI / ELCHI_GRAFANA_PASSWORD sees the values.
#
# The file is the credential transport that replaces argv-passed
# secrets on the orchestrator → remote SSH hop: a plain --bundle-key=...
# / --mongo-password=... etc. lands in /proc/<pid>/cmdline on the
# remote during the install window. A 0600 root-only file does not.
_load_secrets_from_file() {
  [ -n "${ELCHI_SECRETS_FROM:-}" ] || return 0
  if [ ! -r "$ELCHI_SECRETS_FROM" ]; then
    printf 'fatal: --secrets-from file not readable: %s\n' "$ELCHI_SECRETS_FROM" >&2
    exit 1
  fi
  # set -a auto-exports every assignment in the sourced file. The file
  # is built by orchestrate() with printf %q-escaped values, so embedded
  # shell metachars (passwords with `$`, `'`, etc.) round-trip safely.
  set -a
  # shellcheck disable=SC1090
  . "$ELCHI_SECRETS_FROM"
  set +a
}

# _remote_install_cleanup — wipe the credential-bearing files the
# orchestrator left on this remote node. Registered as part of the EXIT
# trap (composed with common.sh's _elchi_exit_trap) so it runs on every
# termination path: clean exit, die, signal, set -e abort. Without
# this, the encrypted bundle + secrets file would persist forever as a
# pair of at-rest copy-paste blobs of every cluster secret.
#
# Phase awareness: a remote install runs as TWO SSH sessions
# (--install-phase=1 then =2). Phase 1 must KEEP the files so phase 2
# can still consume them; only phase 2 (or a single-phase / `all` run)
# performs the wipe.
_remote_install_cleanup() {
  case "${ELCHI_INSTALL_PHASE:-all}" in
    1) return 0 ;;
  esac
  # --keep-bundle is the explicit debug opt-out — when set, BOTH the
  # bundle AND the secrets file are preserved so the operator can
  # inspect / re-decrypt mid-incident. Otherwise both are scrubbed.
  if [ "${ELCHI_KEEP_BUNDLE:-0}" = "1" ]; then
    return 0
  fi
  rm -f /opt/elchi-installer/.bundle.tar.gz.enc 2>/dev/null || true
  if [ -n "${ELCHI_SECRETS_FROM:-}" ] && [ -f "$ELCHI_SECRETS_FROM" ]; then
    rm -f "$ELCHI_SECRETS_FROM" 2>/dev/null || true
  fi
}

# ----- entry point -------------------------------------------------------
main() {
  # Preserved verbatim (GLOBAL: orchestrate's --dry-run re-exec needs it
  # too) — parse_args shifts its way through the positional args.
  _ELCHI_INVOCATION_ARGV=(${1+"$@"})
  parse_args "$@"
  _load_secrets_from_file
  source_libs
  require_root

  # Reset the per-run action ledger before any systemd::install_and_apply
  # / reconcile_external runs. Truncate ONLY at the start of a run, NOT
  # between phases — remote nodes are invoked twice (phase 1 + phase 2)
  # by the orchestrator over separate SSH sessions, each landing in a
  # fresh install.sh main(). Truncating both times would erase phase 1's
  # actions before upgrade.sh could collect them. Rule:
  #   * orchestrator path (no --install-phase set, M1 main flow) → truncate
  #   * --install-phase=1 (remote phase 1)                       → truncate
  #   * --install-phase=2 (remote phase 2)                       → append
  install -d -m 0755 -o root -g root /var/lib/elchi 2>/dev/null || true
  if [ "${ELCHI_INSTALL_PHASE:-}" != "2" ]; then
    : > /var/lib/elchi/.last-run-actions.log 2>/dev/null || true
  fi

  if [ "$ELCHI_SKIP_ORCHESTRATION" = "1" ]; then
    # Compose the EXIT trap to also wipe the orchestrator-staged
    # credential files (encrypted bundle + secrets-from file). Runs on
    # every termination path so a die / kill / set -e abort cleans up
    # too — common.sh's _elchi_exit_trap stays last in the chain to
    # preserve the "installer exited with rc=N" final-line behaviour.
    trap '_remote_install_cleanup; _elchi_exit_trap' EXIT

    # Remote node mode — bundle is the source of truth for shared
    # secrets/TLS/topology; we only run local_install.
    local_install
  else
    # Durable record of what the operator actually ran (secrets
    # redacted) — months later "--gslb-zone neydi?" has an answer at
    # /etc/elchi/install-command. Orchestrator path only: the remote
    # --skip-orchestration recursion above is internal plumbing, and
    # --dry-run must not pollute the real history (nor create
    # /etc/elchi on a virgin box).
    if [ "${ELCHI_DRY_RUN:-0}" != "1" ]; then
      invocation::record "install.sh" ${_ELCHI_INVOCATION_ARGV[@]+"${_ELCHI_INVOCATION_ARGV[@]}"}
      install -d -m 0755 -o root -g root /etc/elchi
      settings::save "$SETTINGS_FILE" || die "the settings could not be written to ${SETTINGS_FILE}"
    fi
    orchestrate
  fi
}

main "$@"
