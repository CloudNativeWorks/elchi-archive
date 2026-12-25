#!/usr/bin/env bash
# install.sh — bring up the elchi stack on Docker Swarm.
#
# Flow: preflight (docker + swarm) → mint secrets → self-signed TLS →
# render config → generate stack file → docker stack deploy → health wait →
# summary. Single-node by default; designed to scale to multi-node Swarm.
#
# Mirrors the operator UX of deploy/standalone/install.sh where it makes
# sense, but drops every host-level concern (SSH, systemd, firewall, sysctl)
# — Docker handles those. See deploy/docker/README.md.

set -Eeuo pipefail

ELCHI_DOCKER_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
export ELCHI_DOCKER_DIR
# Stable STATE dir holds generated config, secrets, TLS and copied dashboard
# assets. It must survive the curl|bash bootstrap (which runs install.sh from
# an ephemeral tmpdir) and host reboots, because grafana bind-mounts dashboard
# files from here. Defaults to ~/.elchi-docker (root's HOME under sudo).
ELCHI_STATE_DIR=${ELCHI_STATE_DIR:-${HOME:-/root}/.elchi-docker}
export ELCHI_STATE_DIR
GEN_DIR="${ELCHI_STATE_DIR}/gen"
# The config/secret/TLS tree is BIND-MOUNTED into the containers (not shipped as
# immutable Swarm configs), so it lives in a stable, conventional, operator-
# editable location — /etc/elchi, mirroring the standalone installer. Operators
# edit a file here and apply with `docker service update --force <svc>`; a re-run
# of the installer still rolling-updates changed services (per-service cfghash
# label in stackgen). GEN_DIR keeps only the generated stack.yml.
ELCHI_ETC=${ELCHI_ETC:-/etc/elchi}
CONFIG_DIR="${ELCHI_ETC}/config"
SECRETS_DIR="${ELCHI_ETC}/secrets"
TLS_DIR="${ELCHI_ETC}/tls"
ELCHI_DASHBOARDS_DIR="${ELCHI_ETC}/grafana-dashboards"
export ELCHI_ETC GEN_DIR CONFIG_DIR SECRETS_DIR TLS_DIR ELCHI_DASHBOARDS_DIR

# shellcheck source=/dev/null
. "${ELCHI_DOCKER_DIR}/versions.env"
# shellcheck source=/dev/null
. "${ELCHI_DOCKER_DIR}/lib/common.sh"
# shellcheck source=/dev/null
. "${ELCHI_DOCKER_DIR}/lib/versions_parse.sh"
# shellcheck source=/dev/null
. "${ELCHI_DOCKER_DIR}/lib/ssh.sh"
# shellcheck source=/dev/null
. "${ELCHI_DOCKER_DIR}/lib/secrets.sh"
# shellcheck source=/dev/null
. "${ELCHI_DOCKER_DIR}/lib/render.sh"
# shellcheck source=/dev/null
. "${ELCHI_DOCKER_DIR}/lib/stackgen.sh"
# shellcheck source=lib/settings.sh
. "${ELCHI_DOCKER_DIR}/lib/settings.sh"
# shellcheck source=lib/installed.sh
. "${ELCHI_DOCKER_DIR}/lib/installed.sh"
# What a run without the flag keeps from the one before (lib/settings.sh). The
# modes of --service-auth & co. and the credentials have files of their own.
SETTINGS_KEPT="ELCHI_STACK_NAME ELCHI_NODES ELCHI_MAIN_ADDRESS ELCHI_PORT ELCHI_TLS_ENABLED ELCHI_TLS_SAN ELCHI_IMAGE_REPO
  ELCHI_NO_SSH ELCHI_SSH_USER ELCHI_SSH_PORT ELCHI_SSH_KEY ELCHI_TUNE_HOST ELCHI_OVERLAY_MTU ELCHI_PLACEMENT_M1
  ELCHI_MONGO_MODE ELCHI_MONGO_URI ELCHI_MONGO_HOSTS ELCHI_MONGO_USERNAME ELCHI_MONGO_PASSWORD
  ELCHI_MONGO_DATABASE ELCHI_MONGO_SCHEME ELCHI_MONGO_PORT ELCHI_MONGO_REPLICASET ELCHI_MONGO_TLS_ENABLED
  ELCHI_MONGO_AUTH_SOURCE ELCHI_MONGO_AUTH_MECHANISM ELCHI_MONGO_TIMEOUT_MS
  ELCHI_INSTALL_COLLECTOR ELCHI_COLLECTOR_RETENTION_DAYS ELCHI_CLICKHOUSE_MODE ELCHI_CLICKHOUSE_URI
  ELCHI_CLICKHOUSE_DATABASE ELCHI_CLICKHOUSE_TABLE ELCHI_VM_MODE ELCHI_VM_ENDPOINT ELCHI_VM_RETENTION
  ELCHI_INSTALL_GSLB ELCHI_GSLB_ZONE ELCHI_GSLB_PUBLISH ELCHI_GSLB_ADMIN_EMAIL ELCHI_GSLB_FORWARDERS
  ELCHI_GSLB_REGIONS ELCHI_GSLB_TLS_SKIP_VERIFY ELCHI_GSLB_TTL ELCHI_GSLB_SYNC_INTERVAL ELCHI_GSLB_TIMEOUT
  ELCHI_CORS_ALLOWED_ORIGINS ELCHI_JWT_ACCESS_TOKEN_DURATION ELCHI_JWT_REFRESH_TOKEN_DURATION
  ELCHI_OUTBOUND_LOOPBACK_PORTS ELCHI_TRUSTED_PROXIES ELCHI_ENABLE_DEMO ELCHI_LOG_LEVEL ELCHI_LOG_FORMAT ELCHI_UI_PORT ELCHI_UI_API_URL
  ELCHI_GSLB_AUTH_MODE ELCHI_GSLB_NODE_IP
  ELCHI_ENVOY_IMAGE ELCHI_MONGO_IMAGE ELCHI_CLICKHOUSE_IMAGE ELCHI_GRAFANA_IMAGE ELCHI_VM_IMAGE ELCHI_OTEL_IMAGE"
SETTINGS_KEPT=$(printf '%s ' $SETTINGS_KEPT) # one line: settings.sh looks a name up between spaces
SETTINGS_NO_FLAG="ELCHI_TLS_ENABLED ELCHI_VM_RETENTION ELCHI_COLLECTOR_RETENTION_DAYS ELCHI_CLICKHOUSE_DATABASE ELCHI_CLICKHOUSE_TABLE
  ELCHI_GSLB_ADMIN_EMAIL ELCHI_GSLB_TLS_SKIP_VERIFY ELCHI_GSLB_TTL ELCHI_GSLB_SYNC_INTERVAL ELCHI_GSLB_TIMEOUT ELCHI_GSLB_PUBLISH
  ELCHI_CORS_ALLOWED_ORIGINS ELCHI_JWT_ACCESS_TOKEN_DURATION ELCHI_JWT_REFRESH_TOKEN_DURATION ELCHI_LOG_FORMAT ELCHI_UI_API_URL ELCHI_GSLB_NODE_IP
  ELCHI_ENVOY_IMAGE ELCHI_MONGO_IMAGE ELCHI_CLICKHOUSE_IMAGE ELCHI_GRAFANA_IMAGE ELCHI_VM_IMAGE ELCHI_OTEL_IMAGE"
SETTINGS_NO_FLAG=$(printf '%s ' $SETTINGS_NO_FLAG)
SETTINGS_TLS_BY_PORT=1 # TLS follows --port when nobody chose

OFFLINE_BUNDLE=""
ELCHI_DRY_RUN=0

usage() {
  cat <<'USAGE'
elchi Docker Swarm installer

Usage: install.sh --main-address=<dns|ip> [options]

Required (the first time):
  --main-address=<dns|ip>     Public address (TLS SAN + UI API_URL).

A re-run and an upgrade keep every setting they do not repeat
(<etc-dir>/secrets/settings.env, root only; without that file they are read from
the installation, and what cannot be read is asked for). A flag given empty (--tls-san=)
goes back to the default; --gslb, --collector, --tune-host, --ssh, --no-demo and
--no-gslb-publish undo their opposites. Versions are not kept: without a
--*-version flag this installer's own (versions.env) are installed.

Common:
  --port=<n>                  Public Envoy port (default: 443).
  --backend-version=<csv>     Backend image variant tag(s), comma-separated
                              (default from versions.env). Embedded envoy
                              version must be unique per variant.
  --ui-version=<tag>          UI image tag (default from versions.env).
  --coredns-version=<tag>     CoreDNS GSLB image tag.
  --collector-version=<tag>   elchi-collector image tag.
  --image-repo=<repo>         Docker Hub namespace / registry for elchi
                              images (default: jhonbrownn).

TLS:
  --tls=self-signed|provided  (default: self-signed, 10-year ECDSA-P256)
  --cert=<path> --key=<path>  For --tls=provided. Rerunning install.sh with
                              these flags ROTATES the cert on a live stack:
                              files are validated, re-distributed to every
                              node, and envoy rolls automatically (cfghash).
  --ca=<path>                 With --tls=provided: the CA that signed --cert.
                              Agents and proxies can then check it; that is
                              turned on per client in the UI, never here.
  --tls-san=<csv>             Extra SAN names/IPs for the self-signed cert
                              (--main-address + all --nodes are included auto).

Who may talk to the backend (kept for the next runs):
  --service-auth=, --agent-auth=, --proxy-auth=observe|warn|enforce
                              observe (default) only counts who does not
                              identify itself; the UI shows them. enforce is set
                              last, once every service runs this version.
  --rotate-jwt                New JWT secret: re-encrypts what the old one
                              seals, then rolls the backend. The old one is
                              accepted between the services until, with every
                              service up again, --rotate-jwt-finish.

Features / external services:
  --no-gslb                   Disable the CoreDNS GSLB service.
  --gslb-zone=<domain>        GSLB authoritative zone (default: elchi.local).
  --gslb-publish              Publish CoreDNS :53 on the host (ingress).
  --gslb-auth=observe|enforce enforce: the DNS nodes never send the zone's secret
                              itself and accept only signed calls. Last step of an
                              update: every controller and CoreDNS new first
                              (default: observe, both are accepted).
  --no-collector              Disable elchi-collector + ClickHouse.
  --no-tune-host              Don't apply kernel sysctl tuning to the host(s)
                              (default: tune). Use on a shared / externally-
                              managed Docker host.
  --mongo=local|external      (default: local) ; --mongo-uri=<uri> for external,
                              or --mongo-hosts= -username= -password= -database=
                              -replicaset= -scheme= -port= -tls= -auth-source=
                              -auth-mechanism= -timeout-ms= (each comes before
                              the same part of the address). A new address takes
                              nothing of the one before.
  --clickhouse=local|external ; --clickhouse-uri=<uri> for external.
  --vm=local|external         ; --vm-endpoint=<url|host:port> for external.
  --grafana-user=<u> --grafana-password=<p>
  --enable-demo               Enable UI demo mode.
  --log-level=<level>         (default: info)
  --outbound-loopback-ports=<csv>
                              Ports of the controller's own host it may connect
                              to for a configured address (default: none)
  --trusted-proxies=<csv>     addresses or networks of the proxies before the front
                              door (a load balancer): the client's address in the
                              audit log and the sign-in delays is the one they
                              name (default: auto, the front door alone)

Multi-node (standalone parity — run ONCE on M1; it fans out over SSH):
  --nodes=<csv>               Node IPs or hostnames (the FIRST is M1, where you
                              run this). M1 SSHes into the others, installs
                              Docker + joins them to the Swarm, then deploys.
                              Every node runs 1 controller + one control-plane
                              PER variant + UI (addressable as node<i>-* in the
                              Envoy config). Default: single node (this host).
  --ssh-user=<user>           SSH user for the other nodes (default: root).
  --ssh-port=<port>           (default: 22)
  --ssh-key=<path>            Use this existing private key (skips key bootstrap).
  --ssh-password=<pwd>        Password for the one-time key copy (else prompted
                              interactively, once per node).
  --no-ssh                    Don't auto-join; join the workers yourself first.

  With NO --ssh-key, M1 mints an ed25519 key, prompts once for each node's SSH
  password, distributes the key (ssh-copy-id), then uses the key for
  everything after — exactly like the standalone --ssh-bootstrap.

  MongoDB / ClickHouse clustering is FULLY AUTOMATIC from the --nodes count —
  there are NO storage flags, exactly like the standalone installer:
    1-2 nodes → single mongo/clickhouse on the first node
    3+  nodes → a 3-member replica set + ClickHouse Keeper cluster on the
                FIRST 3 nodes only (extra nodes connect over the network)
  The first --nodes host is always M1 (VictoriaMetrics + Grafana).

Operational:
  --offline=<tarball>         docker load images from a save-images.sh bundle
                              before deploy (air-gapped install).
  --overlay-mtu=<n>           Set the elchi-net overlay MTU (e.g. 1400) for
                              cross-DC / tunnelled links where path MTU < 1500.
                              Symptom of needing it: large HTTP responses hang
                              while small ones load. Recreate the stack to apply.
  --stack-name=<name>         Swarm stack name (default: elchi). Kept.
  --placement-m1="<expr>"     Placement constraint for stateful services
                              (default: "node.role == manager").
  --dry-run                   Render config + stack file only; no deploy.
  --non-interactive           Never prompt.
  -h, --help                  This help.
USAGE
}

# ----- argument parsing ----------------------------------------------------
for arg in "$@"; do
  case "$arg" in
    --main-address=*)      export ELCHI_MAIN_ADDRESS=${arg#*=} ;;
    --port=*)              export ELCHI_PORT=${arg#*=} ;;
    --backend-version=*)   export ELCHI_BACKEND_VARIANTS=${arg#*=} ;;
    --ui-version=*)        export ELCHI_UI_VERSION=${arg#*=} ;;
    --coredns-version=*)   export ELCHI_COREDNS_VERSION=${arg#*=} ;;
    --collector-version=*) export ELCHI_COLLECTOR_VERSION=${arg#*=} ;;
    --image-repo=*)        export ELCHI_IMAGE_REPO=${arg#*=} ;;
    --tls=*)               export ELCHI_TLS_MODE=${arg#*=} ;;
    --cert=*)              export ELCHI_TLS_CERT=${arg#*=} ;;
    --key=*)               export ELCHI_TLS_KEY=${arg#*=} ;;
    --tls-san=*)           export ELCHI_TLS_SAN=${arg#*=} ;;
    --ca=*)                export ELCHI_TLS_CA_FILE=${arg#*=} ;;
    --service-auth=*)      export ELCHI_SERVICE_AUTH=${arg#*=} ;;
    --agent-auth=*)        export ELCHI_AGENT_AUTH=${arg#*=} ;;
    --proxy-auth=*)        export ELCHI_XDS_AUTH=${arg#*=} ;;
    --rotate-jwt)          export ELCHI_ROTATE_JWT=start ;;
    --rotate-jwt-finish)   export ELCHI_ROTATE_JWT=finish ;;
    --no-gslb)             export ELCHI_INSTALL_GSLB=0 ;;
    --gslb)                export ELCHI_INSTALL_GSLB=1 ;;
    --gslb-zone=*)         export ELCHI_GSLB_ZONE=${arg#*=} ;;
    --gslb-publish)        export ELCHI_GSLB_PUBLISH=1 ;;
    --no-gslb-publish)     export ELCHI_GSLB_PUBLISH=0 ;;
    --gslb-auth=*)         export ELCHI_GSLB_AUTH_MODE=${arg#*=} ;;
    --gslb-forwarders=*)   export ELCHI_GSLB_FORWARDERS=${arg#*=} ;;
    --gslb-regions=*)      export ELCHI_GSLB_REGIONS=${arg#*=} ;;
    --no-collector)        export ELCHI_INSTALL_COLLECTOR=0 ;;
    --collector)           export ELCHI_INSTALL_COLLECTOR=1 ;;
    --no-tune-host)        export ELCHI_TUNE_HOST=0 ;;
    --tune-host)           export ELCHI_TUNE_HOST=1 ;;
    --overlay-mtu=*)       export ELCHI_OVERLAY_MTU=${arg#*=} ;;
    --nodes=*)             export ELCHI_NODES=${arg#*=} ;;
    --ssh-user=*)          export ELCHI_SSH_USER=${arg#*=}; _SSH_USER_GIVEN=1 ;;
    --ssh-port=*)          export ELCHI_SSH_PORT=${arg#*=} ;;
    --ssh-key=*)           export ELCHI_SSH_KEY=${arg#*=}; _SSH_KEY_GIVEN=1 ;;
    --ssh-password=*)      export ELCHI_SSH_PASSWORD=${arg#*=} ;;
    --no-ssh)              export ELCHI_NO_SSH=1 ;;
    --ssh)                 export ELCHI_NO_SSH=0 ;;
    --mongo=*)             export ELCHI_MONGO_MODE=${arg#*=} ;;
    --mongo-uri=*)         export ELCHI_MONGO_URI=${arg#*=} ;;
    --mongo-hosts=*)       export ELCHI_MONGO_HOSTS=${arg#*=} ;;
    --mongo-username=*)    export ELCHI_MONGO_USERNAME=${arg#*=} ;;
    --mongo-password=*)    export ELCHI_MONGO_PASSWORD=${arg#*=} ;;
    --mongo-database=*)    export ELCHI_MONGO_DATABASE=${arg#*=} ;;
    --mongo-replicaset=*)  export ELCHI_MONGO_REPLICASET=${arg#*=} ;;
    --mongo-scheme=*)      export ELCHI_MONGO_SCHEME=${arg#*=} ;;
    --mongo-port=*)        export ELCHI_MONGO_PORT=${arg#*=} ;;
    --mongo-tls=*)         export ELCHI_MONGO_TLS_ENABLED=${arg#*=} ;;
    --mongo-auth-source=*) export ELCHI_MONGO_AUTH_SOURCE=${arg#*=} ;;
    --mongo-auth-mechanism=*) export ELCHI_MONGO_AUTH_MECHANISM=${arg#*=} ;;
    --mongo-timeout-ms=*)  export ELCHI_MONGO_TIMEOUT_MS=${arg#*=} ;;
    --clickhouse=*)        export ELCHI_CLICKHOUSE_MODE=${arg#*=} ;;
    --clickhouse-uri=*)    export ELCHI_CLICKHOUSE_URI=${arg#*=} ;;
    --vm=*)                export ELCHI_VM_MODE=${arg#*=} ;;
    --vm-endpoint=*)       export ELCHI_VM_ENDPOINT=${arg#*=} ;;
    --grafana-user=*)      export ELCHI_GRAFANA_USER=${arg#*=} ;;
    --grafana-password=*)  export ELCHI_GRAFANA_PASSWORD=${arg#*=} ;;
    --enable-demo)         export ELCHI_ENABLE_DEMO=true ;;
    --no-demo)             export ELCHI_ENABLE_DEMO=false ;;
    --log-level=*)         export ELCHI_LOG_LEVEL=${arg#*=} ;;
    --outbound-loopback-ports=*) export ELCHI_OUTBOUND_LOOPBACK_PORTS=${arg#*=} ;;
    --trusted-proxies=*)   export ELCHI_TRUSTED_PROXIES=${arg#*=} ;;
    --ui-port=*)           export ELCHI_UI_PORT=${arg#*=} ;;
    --offline=*)           OFFLINE_BUNDLE=${arg#*=} ;;
    --stack-name=*)        export ELCHI_STACK_NAME=${arg#*=} ;;
    --state-dir=*)         ELCHI_STATE_DIR=${arg#*=}; export ELCHI_STATE_DIR
                           # Only the generated stack.yml lives under STATE; the
                           # editable config tree stays at ELCHI_ETC (--etc-dir).
                           GEN_DIR="${ELCHI_STATE_DIR}/gen"; export GEN_DIR ;;
    --etc-dir=*)           ELCHI_ETC=${arg#*=}; export ELCHI_ETC
                           CONFIG_DIR="${ELCHI_ETC}/config"; SECRETS_DIR="${ELCHI_ETC}/secrets"
                           TLS_DIR="${ELCHI_ETC}/tls"; ELCHI_DASHBOARDS_DIR="${ELCHI_ETC}/grafana-dashboards"
                           export CONFIG_DIR SECRETS_DIR TLS_DIR ELCHI_DASHBOARDS_DIR ;;
    --placement-m1=*)      export ELCHI_PLACEMENT_M1=${arg#*=} ;;
    --dry-run)             ELCHI_DRY_RUN=1 ;;
    --non-interactive)     export ELCHI_NON_INTERACTIVE=1 ;;
    -h|--help)             usage; exit 0 ;;
    *) die "unknown argument: $arg (see --help)" ;;
  esac
done

# ----- settings of the last run, for what this one does not say ------------
SETTINGS_FILE="${SECRETS_DIR}/settings.env"
installed::read || true
settings::load "$SETTINGS_FILE" || exit 1
settings::mongo || exit 1
# With --ssh-key on record a new node is given that key: every node has to
# accept the one that is used.
[ -z "${ELCHI_SSH_KEY:-}" ] || _SSH_BOOTSTRAP_KEY=$ELCHI_SSH_KEY
[ -z "${ELCHI_SSH_USER:-}" ] || _SSH_USER_GIVEN=1

# ----- defaults (fall back to versions.env) --------------------------------
export ELCHI_STACK_NAME=${ELCHI_STACK_NAME:-elchi}
STACK_NAME=$ELCHI_STACK_NAME
export ELCHI_BACKEND_VARIANTS=${ELCHI_BACKEND_VARIANTS:-$ELCHI_DEFAULT_BACKEND_VARIANTS}
export ELCHI_UI_VERSION=${ELCHI_UI_VERSION:-$ELCHI_DEFAULT_UI_VERSION}
export ELCHI_COREDNS_VERSION=${ELCHI_COREDNS_VERSION:-$ELCHI_DEFAULT_COREDNS_VERSION}
export ELCHI_COLLECTOR_VERSION=${ELCHI_COLLECTOR_VERSION:-$ELCHI_DEFAULT_COLLECTOR_VERSION}
export ELCHI_IMAGE_REPO=${ELCHI_IMAGE_REPO:-$ELCHI_DEFAULT_IMAGE_REPO}
export ELCHI_PORT=${ELCHI_PORT:-443}
export ELCHI_TLS_MODE=${ELCHI_TLS_MODE:-self-signed}
export ELCHI_INSTALL_GSLB=${ELCHI_INSTALL_GSLB:-1}
export ELCHI_INSTALL_COLLECTOR=${ELCHI_INSTALL_COLLECTOR:-1}
export ELCHI_GSLB_ZONE=${ELCHI_GSLB_ZONE:-elchi.local}
# As lib/render.sh and lib/stackgen.sh fall back to: written out here, so that a
# setting nobody gave is the same one on record, in the stack and read back.
export ELCHI_CLICKHOUSE_MODE=${ELCHI_CLICKHOUSE_MODE:-local}
export ELCHI_CLICKHOUSE_DATABASE=${ELCHI_CLICKHOUSE_DATABASE:-elchi}
export ELCHI_CLICKHOUSE_TABLE=${ELCHI_CLICKHOUSE_TABLE:-api_events_raw}
export ELCHI_COLLECTOR_RETENTION_DAYS=${ELCHI_COLLECTOR_RETENTION_DAYS:-7}
export ELCHI_VM_MODE=${ELCHI_VM_MODE:-local}
# One spelling on record, in the stack and read back.
if [ "$ELCHI_VM_MODE" = external ]; then ELCHI_VM_ENDPOINT=$(render::_vm_url); export ELCHI_VM_ENDPOINT; fi
export ELCHI_VM_RETENTION=${ELCHI_VM_RETENTION:-15d}
export ELCHI_MONGO_TIMEOUT_MS=${ELCHI_MONGO_TIMEOUT_MS:-9000}
export ELCHI_GSLB_PUBLISH=${ELCHI_GSLB_PUBLISH:-0}
export ELCHI_GSLB_TLS_SKIP_VERIFY=${ELCHI_GSLB_TLS_SKIP_VERIFY:-0}
export ELCHI_GSLB_TTL=${ELCHI_GSLB_TTL:-300}
export ELCHI_GSLB_SYNC_INTERVAL=${ELCHI_GSLB_SYNC_INTERVAL:-1m}
export ELCHI_GSLB_TIMEOUT=${ELCHI_GSLB_TIMEOUT:-4s}
export ELCHI_GSLB_AUTH_MODE=${ELCHI_GSLB_AUTH_MODE:-observe}
gslb::check
export ELCHI_CORS_ALLOWED_ORIGINS=${ELCHI_CORS_ALLOWED_ORIGINS:-*}
export ELCHI_OUTBOUND_LOOPBACK_PORTS=${ELCHI_OUTBOUND_LOOPBACK_PORTS:-}
export ELCHI_TRUSTED_PROXIES=${ELCHI_TRUSTED_PROXIES:-auto}
proxies::check
export ELCHI_JWT_ACCESS_TOKEN_DURATION=${ELCHI_JWT_ACCESS_TOKEN_DURATION:-1h}
export ELCHI_JWT_REFRESH_TOKEN_DURATION=${ELCHI_JWT_REFRESH_TOKEN_DURATION:-5h}
export ELCHI_ENABLE_DEMO=${ELCHI_ENABLE_DEMO:-false}
export ELCHI_LOG_LEVEL=${ELCHI_LOG_LEVEL:-info}
export ELCHI_LOG_FORMAT=${ELCHI_LOG_FORMAT:-text}
export ELCHI_UI_PORT=${ELCHI_UI_PORT:-8080}
export ELCHI_TUNE_HOST=${ELCHI_TUNE_HOST:-1}
# Storage tier (MongoDB / ClickHouse) is FULLY AUTOMATIC from the --nodes
# count — no flags, exactly like the standalone installer:
#   1-2 nodes → single instance on the first node (no quorum possible)
#   3+  nodes → a 3-member replica set + ClickHouse Keeper cluster on the
#               FIRST 3 nodes ONLY. Extra nodes (4th, 5th, …) run the elchi
#               tier and connect to that cluster over the overlay — they do
#               NOT run mongo/clickhouse. The cluster is always exactly 3.
_nc=1; [ -n "${ELCHI_NODES:-}" ] && _nc=$(csv_split "$ELCHI_NODES" | awk 'NF{n++} END{print n+0}')
if [ "${_nc:-1}" -ge 3 ] 2>/dev/null; then export ELCHI_STORAGE_REPLICAS=3
else export ELCHI_STORAGE_REPLICAS=1; fi
# Footgun guard: STORAGE_REPLICAS derives purely from --nodes on EVERY
# run — a rerun of an HA stack that omits --nodes would silently render
# the whole stateful tier single-node (no keeper set, no per-member
# clickhouse services, CLICKHOUSE_REPLICATED=false) and redeploy it
# that way. Detect the mismatch against the LIVE stack and refuse.
if [ "${ELCHI_STORAGE_REPLICAS}" -le 1 ] 2>/dev/null \
   && command -v docker >/dev/null 2>&1 \
   && docker service inspect "${STACK_NAME}_elchi-clickhouse-2" >/dev/null 2>&1; then
  die "stack '${STACK_NAME}' is currently HA (elchi-clickhouse-2 exists) but this rerun would render SINGLE-NODE — you omitted --nodes. Re-pass the full --nodes=<ip1,ip2,ip3,...> list."
fi
# M1 singletons (VictoriaMetrics + Grafana) and storage members are pinned by
# --nodes hostname (the first node = M1; the first 3 nodes = the replica-set /
# Keeper members when there are 3+ nodes), exactly like the standalone
# installer. stackgen derives all placement from --nodes — no node-label flags.
# TLS on unless the operator picked plaintext via --port=80 with no override.
if [ -z "${ELCHI_TLS_ENABLED:-}" ]; then
  SETTINGS_KEPT=${SETTINGS_KEPT/ELCHI_TLS_ENABLED /} # follows the port, next time too
  if [ "$ELCHI_PORT" = "80" ]; then export ELCHI_TLS_ENABLED=false; else export ELCHI_TLS_ENABLED=true; fi
fi
[ "$ELCHI_TLS_MODE" = "provided" ] || [ "$ELCHI_TLS_MODE" = "self-signed" ] || die "--tls must be self-signed or provided"

# An image of one's own is kept with its tag, unlike the installer's.
for _key in ENVOY MONGO CLICKHOUSE GRAFANA VM OTEL; do
  _own=ELCHI_DEFAULT_${_key}_IMAGE; _key=ELCHI_${_key}_IMAGE
  [ -z "${!_key:-}" ] || [ "${!_key##*:}" = "${!_own##*:}" ] \
    || log::warn "${_key}=${!_key} is used; this installer's own is ${!_own}"
done

[ -n "${ELCHI_MAIN_ADDRESS:-}" ] || { usage; echo; die "--main-address is required"; }
settings::changes || exit 1

# ----- preflight -----------------------------------------------------------
preflight() {
  log::step "Preflight"
  require_cmd docker
  docker info >/dev/null 2>&1 || die "cannot talk to the Docker daemon (is it running? do you have permission?)"
  require_cmd openssl
  # The controllers sign their calls to each other with the time.
  if command -v timedatectl >/dev/null 2>&1 && timedatectl show 2>/dev/null | grep -q '^NTPSynchronized=no'; then
    log::warn "this host's clock is not synchronized (NTP). Every node needs it: controllers whose clocks differ refuse each other's calls, with --service-auth=enforce soon, in every mode beyond 10 minutes"
  fi

  local state
  state=$(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null || echo inactive)
  if [ "$state" != "active" ]; then
    log::info "Swarm not active — initializing"
    # Advertise on the M1 IP (first --nodes host, else --main-address) so the
    # workers can reach this manager on :2377 when they join.
    local m1ip=${ELCHI_MAIN_ADDRESS}
    [ -n "${ELCHI_NODES:-}" ] && m1ip=$(csv_split "$ELCHI_NODES" | sed -n 1p)
    local adv=""
    [[ "$m1ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && adv="--advertise-addr=${m1ip}"
    # shellcheck disable=SC2086
    docker swarm init $adv >/dev/null 2>&1 \
      || docker swarm init >/dev/null 2>&1 \
      || die "docker swarm init failed — initialize Swarm manually and re-run"
    log::ok "Swarm initialized${adv:+ (${adv#--advertise-addr=})}"
  else
    log::ok "Swarm active"
    one_stack
    # Guard against a LEFTOVER swarm from an earlier run that advertises the
    # wrong address. For a multi-node topology the manager must advertise M1's
    # own IP (= first --nodes); if a stale swarm advertises something else
    # (e.g. an earlier single-node run that used --main-address), every worker
    # join dials the wrong host on :2377 → "connection refused". Fail early with
    # a clear fix instead of that confusing downstream error.
    if [ -n "${ELCHI_NODES:-}" ]; then
      local _m1ip _advaddr
      _m1ip=$(csv_split "$ELCHI_NODES" | sed -n 1p)
      _advaddr=$(docker node inspect self --format '{{with .ManagerStatus}}{{.Addr}}{{end}}' 2>/dev/null | sed 's/:[0-9]*$//')
      if [[ "$_advaddr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ "$_m1ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && [ "$_advaddr" != "$_m1ip" ]; then
        log::err "this host's Swarm advertises ${_advaddr}, but M1 (first --nodes) is ${_m1ip}."
        log::err "A leftover Swarm from an earlier run will make workers fail to join (:2377)."
        die "reset it and retry: run 'docker swarm leave --force' on EVERY node, then re-run this installer on ${_m1ip}."
      fi
    fi
  fi
  log::info "stack=${STACK_NAME} main=${ELCHI_MAIN_ADDRESS} port=${ELCHI_PORT} tls=${ELCHI_TLS_ENABLED}"
  log::info "backend variants: ${ELCHI_BACKEND_VARIANTS}"
}

# one_stack — does another stack run from this run's files, or hold its port?
# Deploying under a second name would start an empty installation beside it.
one_stack() {
  local ids list name stack mounts ports
  ids=$(docker service ls -q) || die "the services of this Swarm cannot be listed (is this node a manager?)"
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086 # one word per service
  list=$(docker service inspect --format '{{.Spec.Name}}|{{index .Spec.Labels "com.docker.stack.namespace"}}|{{with .Spec.TaskTemplate.ContainerSpec}}{{range .Mounts}}{{.Source}} {{end}}{{end}}|{{range .Endpoint.Ports}}{{.PublishedPort}} {{end}}' $ids) \
    || die "the services of this Swarm cannot be read; run this again"
  while IFS='|' read -r name stack mounts ports; do
    [ "$stack" != "$STACK_NAME" ] || continue
    case " $mounts" in *" ${CONFIG_DIR}/"*)
      die "the stack '${stack}' runs from ${ELCHI_ETC}, and this run would deploy a second one, '${STACK_NAME}': nothing is changed. Give --stack-name=${stack} (it is kept from then on), or for another installation an --etc-dir, --state-dir and --port of its own" ;;
    esac
    case " $ports" in *" ${ELCHI_PORT} "*)
      die "port ${ELCHI_PORT} is published by the service ${name}, which is not of the stack '${STACK_NAME}': nothing is changed. If that is this installation, give --stack-name=${stack:-its name}, else another --port=" ;;
    esac
  done <<<"$list"
}

# ----- orchestrate: from M1, SSH into the other nodes and join the Swarm ---
# Standalone-style fan-out: run the installer once on M1 (first --nodes host);
# it installs Docker + joins each remaining node to the Swarm over SSH, with
# per-node logging. Idempotent: nodes already in the swarm are skipped. Opt out
# with --no-ssh (then join the workers yourself).
orchestrate_swarm() {
  [ -n "${ELCHI_NODES:-}" ] || return 0
  local -a nodes; mapfile -t nodes < <(csv_split "$ELCHI_NODES")
  [ "${#nodes[@]}" -gt 1 ] || return 0
  [ "${ELCHI_NO_SSH:-0}" = "1" ] && { log::info "--no-ssh: skipping SSH auto-join (join workers manually)"; return 0; }

  # A node that left the Swarm (e.g. `uninstall --leave-swarm`) lingers in the
  # manager's list as 'Down'. Swarm never schedules tasks onto a Down node, but
  # our snapshot below would treat it as "already joined" and skip re-joining —
  # so its services hang Pending forever (the "Keeper quorum forming" symptom).
  # Prune Down nodes first so they get cleanly re-joined.
  for _id in $(docker node ls -q 2>/dev/null); do
    [ "$(docker node inspect "$_id" --format '{{.Status.State}}' 2>/dev/null)" = "down" ] \
      && { docker node rm --force "$_id" >/dev/null 2>&1 && log::info "pruned stale Down node ${_id}"; } || true
  done

  # Snapshot current swarm members (hostname / addr) to skip already-joined.
  local snap; snap=$(
    for id in $(docker node ls -q 2>/dev/null); do
      docker node inspect "$id" --format \
        '{{.Description.Hostname}}	{{with .Status.Addr}}{{.}}{{end}}	{{with .ManagerStatus}}{{.Addr}}{{end}}' 2>/dev/null
    done)
  _in_swarm() {
    printf '%s\n' "$snap" | awk -F'\t' -v e="$1" '
      $1==e{f=1;exit}
      {split($2,a,":"); if(a[1]!=""&&a[1]==e){f=1;exit}}
      {split($3,b,":"); if(b[1]!=""&&b[1]==e){f=1;exit}}
      END{exit !f}'
  }

  local -a todo=(); local i node
  for i in "${!nodes[@]}"; do
    [ "$i" = "0" ] && continue
    node=${nodes[$i]}
    if _in_swarm "$node"; then log::node "$node" "already in the Swarm — skip"; else todo+=("$node"); fi
  done
  unset -f _in_swarm
  [ "${#todo[@]}" -eq 0 ] && { log::ok "all worker nodes already in the Swarm"; return 0; }

  log::step "Joining ${#todo[@]} node(s) to the Swarm over SSH (M1=${nodes[0]})"
  # Ask for the SSH user ONCE (applies to every node); default root. The
  # per-node PASSWORD is prompted separately inside ssh::bootstrap.
  if [ "${_SSH_USER_GIVEN:-0}" != "1" ] && [ "${ELCHI_NON_INTERACTIVE:-0}" != "1" ] && { true </dev/tty; } 2>/dev/null; then
    printf 'SSH user for the other nodes [root]: ' >/dev/tty
    local _u=""; IFS= read -r _u </dev/tty || true
    [ -n "$_u" ] && export ELCHI_SSH_USER="$_u"
  fi
  ssh::configure
  # Generate + distribute an SSH key (prompting for each node's password once,
  # unless --ssh-key / --ssh-password given), then use the key for everything:
  # for the nodes that joined before, too.
  ssh::bootstrap "${ELCHI_SSH_USER:-root}" "${ELCHI_SSH_PORT:-22}" "${nodes[@]:1}"
  local tok mgr
  tok=$(docker swarm join-token -q worker 2>/dev/null) || die "could not read swarm worker join-token (is M1 a manager?)"
  mgr=$(docker node inspect self --format '{{with .ManagerStatus}}{{.Addr}}{{end}}' 2>/dev/null)
  [ -n "$mgr" ] || mgr="${nodes[0]}:2377"

  for node in "${todo[@]}"; do
    log::node "$node" "connecting (ssh ${ELCHI_SSH_USER:-root}@${node})"
    if ! ssh::test "$node"; then
      log::err "cannot SSH to ${node} as ${ELCHI_SSH_USER:-root}."
      log::err "  pass --ssh-key=<path> / --ssh-password=<pwd> / --ssh-user=<user>, or"
      log::err "  join it manually and re-run with --no-ssh:"
      log::err "    docker swarm join --token <docker swarm join-token -q worker, on this node> ${mgr}"
      die "SSH to ${node} failed"
    fi
    log::node "$node" "ensuring Docker Engine"
    ssh::run_root "$node" 'if ! command -v curl >/dev/null 2>&1; then if command -v apt-get >/dev/null 2>&1; then apt-get -o DPkg::Lock::Timeout=600 update -qq && DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y -qq curl; elif command -v dnf >/dev/null 2>&1; then dnf install -y curl; elif command -v yum >/dev/null 2>&1; then yum install -y curl; elif command -v zypper >/dev/null 2>&1; then zypper --non-interactive install curl; fi; fi; if ! command -v docker >/dev/null 2>&1; then curl -fsSL https://get.docker.com | sh; fi; command -v systemctl >/dev/null 2>&1 && systemctl enable --now docker >/dev/null 2>&1 || true; docker version >/dev/null 2>&1' \
      || die "Docker install/start failed on ${node}"
    log::node "$node" "joining Swarm → ${mgr}"
    ssh::run_root "$node" "docker swarm join --token ${tok} ${mgr}" \
      || die "swarm join failed on ${node} — open ports 2377/tcp, 7946/tcp+udp, 4789/udp between the nodes"
    log::node "$node" "joined ✓"
  done
  log::ok "all worker nodes joined the Swarm"
}

# ----- resolve --nodes (IPs or hostnames) to Swarm node IDs ---------------
# Swarm pins by hostname/id, not IP, so we map every --nodes entry to a real
# joined node (by hostname OR advertised address) and pin via node.id. If any
# node hasn't joined the swarm, STOP with the exact join command instead of
# deploying a half-scheduled stack (services for the missing nodes would hang
# Pending — the symptom of "Keeper quorum forming" forever).
resolve_nodes() {
  [ -n "${ELCHI_NODES:-}" ] || return 0
  log::step "Resolving --nodes to Swarm nodes"

  # Snapshot the swarm: "id<TAB>hostname<TAB>statusAddr<TAB>managerAddr" per
  # node. Status.Addr and ManagerStatus.Addr are kept as SEPARATE fields —
  # on a manager BOTH are populated and must not be concatenated.
  # 5th field = node State; only 'ready' nodes are eligible (a stale 'down'
  # entry for a node that left must not be matched — Swarm won't schedule there).
  local snap; snap=$(
    for id in $(docker node ls -q 2>/dev/null); do
      docker node inspect "$id" --format \
        '{{.ID}}	{{.Description.Hostname}}	{{with .Status.Addr}}{{.}}{{end}}	{{with .ManagerStatus}}{{.Addr}}{{end}}	{{.Status.State}}' 2>/dev/null
    done
  )

  local -a ids=() missing=()
  local e nid
  while IFS= read -r e; do
    [ -z "$e" ] && continue
    # match by hostname, or by either address (strip :port) — ready nodes only.
    nid=$(printf '%s\n' "$snap" | awk -F'\t' -v e="$e" '
      $5!="ready" { next }
      $2==e { print $1; exit }
      { split($3,a,":"); if (a[1]!="" && a[1]==e) { print $1; exit } }
      { split($4,b,":"); if (b[1]!="" && b[1]==e) { print $1; exit } }')
    if [ -n "$nid" ]; then ids+=("$nid"); else missing+=("$e"); fi
  done < <(csv_split "$ELCHI_NODES")

  if [ "${#missing[@]}" -gt 0 ]; then
    local mgr
    mgr=$(docker node inspect self --format '{{with .ManagerStatus}}{{.Addr}}{{end}}' 2>/dev/null)
    log::err "these --nodes are NOT part of the Swarm yet: ${missing[*]}"
    log::err "Docker can't auto-join remote machines (no SSH). On EACH missing node, run:"
    log::err ""
    log::err "    docker swarm join --token <docker swarm join-token -q worker, on this node> ${mgr:-<manager-ip:2377>}"
    log::err ""
    log::err "Also open the Swarm ports between nodes: 2377/tcp, 7946/tcp+udp, 4789/udp."
    log::err "Then re-run this installer (it is idempotent)."
    die "swarm join required for ${#missing[@]} node(s)"
  fi

  export ELCHI_NODE_IDS=$(IFS=,; printf '%s' "${ids[*]}")
  log::ok "resolved ${#ids[@]} node(s): ${ELCHI_NODE_IDS}"
}

# ----- offline image load --------------------------------------------------
load_offline() {
  [ -n "$OFFLINE_BUNDLE" ] || return 0
  [ -f "$OFFLINE_BUNDLE" ] || die "offline bundle not found: $OFFLINE_BUNDLE"
  log::step "Loading images from ${OFFLINE_BUNDLE}"
  docker load -i "$OFFLINE_BUNDLE" || die "docker load failed"
  log::ok "images loaded (note: multi-node clusters must load on every node or use a local registry)"
}

# ----- TLS material --------------------------------------------------------
tls_setup() {
  [ "$ELCHI_TLS_ENABLED" = "true" ] || { log::info "TLS disabled — skipping cert generation"; return 0; }
  install -d -m 0700 "$TLS_DIR" 2>/dev/null || { mkdir -p "$TLS_DIR"; chmod 0700 "$TLS_DIR"; }

  if [ "$ELCHI_TLS_MODE" = "provided" ]; then
    [ -f "${ELCHI_TLS_CERT:-}" ] && [ -f "${ELCHI_TLS_KEY:-}" ] || die "--tls=provided needs --cert and --key"
    command -v openssl >/dev/null 2>&1 || die "openssl is required to validate --tls=provided material"
    # Validate BEFORE installing: these files are bind-mounted into the
    # GLOBAL envoy service — a bad pair (mismatched key, truncated PEM)
    # would crashloop the edge on every node at once. This entire block
    # is COPIED from the standalone installer's canonical checker,
    # lib/tls.sh tls::validate_pair (per this layer's copy-not-source
    # policy — see README "Editing configs"); fixes there must be
    # mirrored here. This branch runs on rerun too, so rerunning with
    # --tls=provided --cert --key IS the cert-rotation path: the new
    # files change the envoy service's cfghash label and `docker stack
    # deploy` rolls it.
    openssl x509 -in "$ELCHI_TLS_CERT" -noout 2>/dev/null \
      || die "--cert is not a valid PEM certificate: ${ELCHI_TLS_CERT}"
    local _cpub _kpub
    _cpub=$(openssl x509 -in "$ELCHI_TLS_CERT" -pubkey -noout 2>/dev/null)
    _kpub=$(openssl pkey -in "$ELCHI_TLS_KEY" -pubout 2>/dev/null) \
      || die "cannot read --key (passphrase-protected keys are not supported — decrypt it first)"
    [ "$_cpub" = "$_kpub" ] || die "--cert and --key do NOT match (public keys differ)"
    openssl x509 -in "$ELCHI_TLS_CERT" -noout -checkend 0 >/dev/null 2>&1 \
      || die "--cert is already expired"
    openssl x509 -in "$ELCHI_TLS_CERT" -noout -checkend $(( 30 * 86400 )) >/dev/null 2>&1 \
      || log::warn "--cert expires within 30 days"
    # SAN coverage of --main-address — warn-only, wildcard-aware.
    local _san _covered=0 _wc _esc
    _san=$(openssl x509 -in "$ELCHI_TLS_CERT" -noout -ext subjectAltName 2>/dev/null || true)
    # ERE-escape the address: unescaped dots match any character and a
    # superficially similar SAN could falsely suppress the warning.
    _esc=$(printf '%s' "$ELCHI_MAIN_ADDRESS" | sed -e 's/[][^$.*+?(){}|\\]/\\&/g')
    if printf '%s' "$_san" | grep -qE "(DNS|IP Address):${_esc}(,|\$| )"; then
      _covered=1
    else
      # RFC 6125: a wildcard covers exactly ONE left-most label —
      # *.example.com matches foo.example.com but NOT a.b.example.com.
      # (Copied from standalone lib/tls.sh tls::validate_pair; an
      # earlier glob accepted any depth, silencing the warning in
      # exactly the multi-label case clients reject.)
      local _rest=${ELCHI_MAIN_ADDRESS#*.}
      if [ "$_rest" != "$ELCHI_MAIN_ADDRESS" ]; then
        for _wc in $(printf '%s' "$_san" | grep -oE '\*\.[A-Za-z0-9.-]+' || true); do
          if [ "$_rest" = "${_wc#\*.}" ]; then _covered=1; fi
        done
      fi
    fi
    [ "$_covered" = 1 ] \
      || log::warn "--cert SANs do not cover --main-address=${ELCHI_MAIN_ADDRESS} — clients hitting that name will fail TLS validation"
    install -m 0644 "$ELCHI_TLS_CERT" "${TLS_DIR}/server.crt"
    install -m 0600 "$ELCHI_TLS_KEY"  "${TLS_DIR}/server.key"
    if [ -n "${ELCHI_TLS_CA_FILE:-}" ]; then
      render::_ca_signs "$ELCHI_TLS_CA_FILE" "$ELCHI_TLS_CERT" \
        || die "--ca did not sign --cert"
      install -m 0644 "$ELCHI_TLS_CA_FILE" "${TLS_DIR}/ca.crt"
    elif [ -f "${TLS_DIR}/ca.crt" ] && ! render::_ca_signs "${TLS_DIR}/ca.crt" "$ELCHI_TLS_CERT"; then
      mv -f "${TLS_DIR}/ca.crt" "${TLS_DIR}/ca.crt.bak"
      log::warn "the CA of before did not sign this --cert and is no longer named; clients that check the certificate cannot connect (give --ca, or turn their check off first in the UI)"
    fi
    log::ok "installed operator-provided TLS material"
    return 0
  fi

  # The CA of the certificates made here stays apart from the tree that goes to
  # every node, and is made once: a new address renews the certificate only.
  local ca_dir="${ELCHI_CA_DIR:-${ELCHI_ETC}.ca}" ours=0
  if [ -f "${TLS_DIR}/server.crt" ] && [ -f "${TLS_DIR}/server.key" ]; then
    # An operator's certificate, or one from before there was a CA, is kept.
    if [ -f "${ca_dir}/ca.crt" ] && render::_ca_signs "${ca_dir}/ca.crt" "${TLS_DIR}/server.crt"; then ours=1; fi
    if [ "$ours" = 0 ] || tls_covers "${TLS_DIR}/server.crt"; then
      log::info "TLS material already present — preserving"
      return 0
    fi
    log::info "the certificate does not name every address: renewing it (same CA)"
  fi
  log::step "Generating the TLS certificate (10y, ECDSA-P256, of this installation's CA)"
  # SANs: main-address + EVERY --nodes host (so hitting any node's edge by its
  # own IP/name doesn't trip a name mismatch) + overlay service name + loopback.
  # Extra names via --tls-san=<csv>. IPs get IP:, everything else DNS:.
  local -a _sans=("DNS:elchi-envoy" "DNS:localhost" "IP:127.0.0.1")
  local _seen=" "
  _add_san() {
    local h=$1; [ -n "$h" ] || return 0
    case "$_seen" in *" $h "*) return 0 ;; esac   # dedup
    _seen="${_seen}${h} "
    if [[ "$h" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then _sans+=("IP:$h"); else _sans+=("DNS:$h"); fi
  }
  _add_san "$ELCHI_MAIN_ADDRESS"
  [ -n "${ELCHI_NODES:-}" ]   && while IFS= read -r _n; do _add_san "$_n"; done < <(csv_split "$ELCHI_NODES")
  [ -n "${ELCHI_TLS_SAN:-}" ] && while IFS= read -r _n; do _add_san "$_n"; done < <(csv_split "$ELCHI_TLS_SAN")
  # A rerun need not repeat --tls-san, and a name somebody checks must not
  # vanish with a renewal: the names of our certificate before stay.
  if [ "$ours" = 1 ]; then
    local _kept=''
    while IFS= read -r _n; do
      case "${_n%%:*}" in DNS) _t=DNS ;; 'IP Address') _t=IP ;; *) continue ;; esac
      _n=${_n#*:}
      case " ${_sans[*]#*:} " in *" $_n "*) continue ;; esac
      _sans+=("$_t:$_n"); _kept+=" $_n"
    done < <(openssl x509 -in "${TLS_DIR}/server.crt" -noout -ext subjectAltName 2>/dev/null | tail -n +2 | tr ',' '\n' | sed 's/^ *//')
    [ -z "$_kept" ] || log::info "names of the certificate before are kept:${_kept} (without them: remove ${TLS_DIR}/server.crt, rerun)"
  fi
  local san; san=$(IFS=,; printf '%s' "${_sans[*]}")
  if [ ! -f "${ca_dir}/ca.crt" ] || [ ! -f "${ca_dir}/ca.key" ]; then
    [ ! -f "${ca_dir}/ca.crt" ] || die "the CA's key ${ca_dir}/ca.key is missing: run this on the node that installed the stack"
    install -d -m 0700 "$ca_dir"
    ( umask 077
      openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 7300 \
        -subj "/O=elchi/CN=elchi-stack CA" -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -keyout "${ca_dir}/ca.key.tmp" -out "${ca_dir}/ca.crt.tmp" >/dev/null 2>&1 ) || die "openssl failed to make the CA"
    mv -f "${ca_dir}/ca.key.tmp" "${ca_dir}/ca.key"; mv -f "${ca_dir}/ca.crt.tmp" "${ca_dir}/ca.crt"
  fi
  printf 'subjectAltName=%s\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n' "$san" > "${ca_dir}/leaf.ext"
  ( umask 077
    openssl req -new -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -subj "/CN=elchi-stack" \
      -keyout "${ca_dir}/leaf.key" -out "${ca_dir}/leaf.csr" >/dev/null 2>&1 \
      && openssl x509 -req -in "${ca_dir}/leaf.csr" -CA "${ca_dir}/ca.crt" -CAkey "${ca_dir}/ca.key" \
           -set_serial "0x$(openssl rand -hex 8)" -days 3650 -sha256 -extfile "${ca_dir}/leaf.ext" \
           -out "${ca_dir}/leaf.crt" >/dev/null 2>&1 ) || die "openssl certificate generation failed"
  mv -f "${ca_dir}/leaf.key" "${TLS_DIR}/server.key"; mv -f "${ca_dir}/leaf.crt" "${TLS_DIR}/server.crt"
  install -m 0644 "${ca_dir}/ca.crt" "${TLS_DIR}/ca.crt"
  chmod 0600 "${TLS_DIR}/server.key"; chmod 0644 "${TLS_DIR}/server.crt"
  log::ok "certificate generated (${TLS_DIR})"
}

# tls_covers <cert> — does it name --main-address, every node and --tls-san?
tls_covers() {
  local h names
  names=$(openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null | tr ',' '\n' | sed 's/^ *//; s/^IP Address://; s/^DNS://')
  while IFS= read -r h; do
    [ -z "$h" ] || grep -qxF -- "$h" <<<"$names" || return 1
  done < <(printf '%s\n' "$ELCHI_MAIN_ADDRESS"; csv_split "${ELCHI_NODES:-}"; csv_split "${ELCHI_TLS_SAN:-}")
}

# rotate_jwt — before the render. What the secret seals (the licence, ACME
# credentials, HA keys, the proxies' keys) is re-encrypted first; only when that
# went through does the secret change. The secrets travel in the environment.
# The new one is on the disk before anything is sealed with it, and an attempt
# after a failed one takes the same: what is already re-encrypted stays readable.
rotate_jwt() {
  local prev="${SECRETS_DIR}/ELCHI_JWT_SECRET_PREVIOUS" cur="${SECRETS_DIR}/ELCHI_JWT_SECRET"
  case "${ELCHI_ROTATE_JWT:-}" in
    '') return 0 ;;
    finish)
      [ -s "$prev" ] || die "no rotation of the JWT secret is under way"
      # what a service stored with the old secret until its own restart
      reseal_jwt "$(cat "$prev")" "$(cat "$cur")" "the previous secret is still accepted"
      : > "$prev"; log::ok "the previous JWT secret is no longer accepted"; return 0 ;;
  esac
  [ ! -s "$prev" ] || die "the last rotation is not finished: --rotate-jwt-finish first"
  [ -s "$cur" ] || die "there is no JWT secret to rotate"
  local next="${cur}.next"
  [ -s "$next" ] || settings::put "$next" "$(rand_hex 32)" || die "the secret was NOT rotated"
  reseal_jwt "$(cat "$cur")" "$(cat "$next")" "the secret was NOT rotated"
  { settings::put "$prev" "$(cat "$cur")" && mv -f "$next" "$cur"; } \
    || die "the stores are re-encrypted, but the new secret is not in place: make room on the disk, remove ${prev}, run --rotate-jwt again"
  log::ok "JWT secret rotated; when every service is up again: --rotate-jwt-finish"
}

# reseal_jwt <old> <new> <what did not happen when it fails>
reseal_jwt() {
  local v rc=0
  v=$(csv_split "$ELCHI_BACKEND_VARIANTS" | head -n1)
  [ -f "${CONFIG_DIR}/config-prod-${v}.yaml" ] || die "there is no ${CONFIG_DIR}/config-prod-${v}.yaml: rotate without changing the version"
  log::step "Re-encrypting what the JWT secret seals"
  ELCHI_REENCRYPT_OLD_SECRET=$1 ELCHI_REENCRYPT_NEW_SECRET=$2 \
    docker run --rm --network "${STACK_NAME}_elchi-net" -e ELCHI_REENCRYPT_OLD_SECRET -e ELCHI_REENCRYPT_NEW_SECRET \
      -v "${CONFIG_DIR}/config-prod-${v}.yaml:/config/config-prod.yaml:ro" "$(stackgen::_backend_image "$v")" \
      elchi-reencrypt --config /config/config-prod.yaml || rc=$?
  case "$rc" in
    0) ;;
    2) log::warn "some values open with neither secret (listed above); they were unreadable before and stay as they are" ;;
    *) die "re-encryption failed (exit ${rc}); $3" ;;
  esac
}

# ----- ClickHouse HA: create the Replicated database on each member --------
# Runs right after deploy (before the long health wait) so the Replicated
# 'elchi' DB exists before the collector — which would otherwise create a
# plain Atomic DB — connects. Each member runs the CREATE against its own
# server so its {shard}/{replica} macros register it in Keeper.
clickhouse_ha_init() {
  [ "$ELCHI_STORAGE_REPLICAS" -gt 1 ] 2>/dev/null || return 0
  [ "${ELCHI_INSTALL_COLLECTOR:-1}" = "1" ] || return 0
  [ "${ELCHI_CLICKHOUSE_MODE:-local}" = "external" ] && return 0
  log::step "Creating Replicated ClickHouse database (HA)"
  local img=${ELCHI_CLICKHOUSE_IMAGE:-$ELCHI_DEFAULT_CLICKHOUSE_IMAGE}
  local pwd db net i
  pwd=$(secrets::value ELCHI_CLICKHOUSE_PASSWORD); db=${ELCHI_CLICKHOUSE_DATABASE:-elchi}
  net="${STACK_NAME}_elchi-net"

  # On a fresh multi-node deploy the worker ClickHouse tasks are still PULLING
  # their image while we get here, so Keeper has no quorum yet. Wait for the
  # cluster to actually answer (up to ~4 min) BEFORE issuing the DDL — issuing
  # too early is what produced the "Keeper quorum forming?" warning loop.
  local up=0 a
  for a in $(seq 1 30); do
    if CLICKHOUSE_PASSWORD=$pwd docker run --rm --network "$net" -e CLICKHOUSE_PASSWORD "$img" clickhouse-client \
         --host elchi-clickhouse-1 --user elchi \
         --query "SELECT count() FROM system.clusters WHERE cluster='elchi_cluster'" 2>/dev/null \
         | grep -qx "$ELCHI_STORAGE_REPLICAS"; then up=1; break; fi
    [ "$a" = 1 ] && log::info "waiting for the ClickHouse Keeper cluster to converge (workers may still be pulling)…"
    sleep 8
  done
  if [ "$up" != 1 ]; then
    log::warn "ClickHouse cluster not fully up yet — the Replicated DB will be created on the next install.sh run (safe to re-run)"
    return 0
  fi

  # Cluster is reachable: the Replicated DDL on ONE member propagates to the
  # rest via Keeper, but we issue IF NOT EXISTS on each to confirm convergence.
  for ((i=1;i<=ELCHI_STORAGE_REPLICAS;i++)); do
    local ok=0
    for a in 1 2 3 4 5 6 7 8; do
      if CLICKHOUSE_PASSWORD=$pwd docker run --rm --network "$net" -e CLICKHOUSE_PASSWORD "$img" clickhouse-client \
           --host "elchi-clickhouse-${i}" --user elchi \
           --query "CREATE DATABASE IF NOT EXISTS \`${db}\` ENGINE = Replicated('/clickhouse/databases/${db}', '{shard}', '{replica}')" \
           >/dev/null 2>&1; then ok=1; break; fi
      sleep 6
    done
    [ "$ok" = "1" ] && log::info "Replicated DB ready on elchi-clickhouse-${i}" \
      || log::warn "could not create Replicated DB on elchi-clickhouse-${i} yet — re-run install.sh"
  done
}

# ----- metric queries ------------------------------------------------------
# metrics_controllers_old — does a controller of the running stack not answer
# the UI's metric queries? By the image of every task that is up. One that
# cannot be read counts as old; no controller service at all is a new stack.
metrics_controllers_old() {
  local services images img
  services=$(docker service ls --format '{{.Name}}') || return 0
  services=$(grep -E "^${STACK_NAME}_elchi-controller-node[0-9]+\$" <<<"$services") || return 1
  # shellcheck disable=SC2086 # one word per service
  images=$(docker service ps --no-trunc --filter desired-state=running --format '{{.Image}}' $services) || return 0
  [ -n "$images" ] || return 0
  while IFS= read -r img; do
    img=${img%%@*}
    ver::has_metrics_route "${img##*:}" || return 0
  done <<<"$images"
  return 1
}

# metrics_gate — before rendering: the front Envoy and the controllers are
# updated at the same time, so while an old controller is up the metric
# queries stay at VictoriaMetrics.
metrics_gate() {
  local first; first=$(render::_variants | sed -n 1p)
  if ! ver::has_metrics_route "$first"; then
    log::warn "metric queries (/api/v1/query, /api/v1/query_range) stay open to everybody who reaches the published port: ${first} has no signed-in answer for them (ELCHI_METRICS_ROUTE_SINCE='${ELCHI_METRICS_ROUTE_SINCE:-}')"
  elif metrics_controllers_old; then
    ELCHI_METRICS_PENDING=1
    log::info "metric queries move to the controller once every controller is new"
  fi
}

# metrics_close — after the wait: every controller is new, so the front Envoy
# can send the metric queries there. One more roll of the Envoy, once.
metrics_close() {
  [ "${ELCHI_METRICS_PENDING:-0}" = 1 ] || return 0
  if metrics_controllers_old; then
    log::warn "metric queries are still open to everybody who reaches the published port: an older controller is up. Re-run this command when it is gone."
    return 0
  fi
  log::step "Sending the metric queries to the controller"
  ELCHI_METRICS_PENDING=0
  render::envoy
  stackgen::generate
  etc_harden
  verify_bind_sources
  distribute_etc
  deploy
  health_wait
}

# ----- --service-auth= & co. = enforce ---------------------------------------
# enforce_ask — who will be refused, before the stack is changed.
enforce_ask() {
  local mode what='' img v n
  for mode in ELCHI_SERVICE_AUTH ELCHI_AGENT_AUTH ELCHI_XDS_AUTH; do
    [ "${!mode:-}" = enforce ] && [ "$(render::_opt "$mode" observe)" != enforce ] || continue
    case "$mode" in
      ELCHI_SERVICE_AUTH) what+=$'\n'"  services: every controller and control plane has to run a version that signs its calls (checked before it is set)" ;;
      ELCHI_AGENT_AUTH)   what+=$'\n'"  agents: every elchi-client has to be updated and connected once since; the others are cut off" ;;
      ELCHI_XDS_AUTH)     what+=$'\n'"  proxies: every Envoy has to be deployed again since the update (its bootstrap identifies it); the others get no configuration" ;;
    esac
  done
  [ -n "$what" ] || return 0
  log::warn "enforce refuses whoever does not identify itself, in every project. The UI shows how many are not ready. It needs:${what}"
  confirm "Is that so?" || die "aborted; the stack is as it was"
  while IFS= read -r v; do
    img=$(stackgen::_backend_image "$v")
    v=$(docker create "$img") || die "cannot look into ${img}: enforce is not set, the stack is as it was"
    n=$(docker export "$v" | grep -ac ELCHI_XDS_AUTH || true); docker rm "$v" >/dev/null 2>&1 || true
    [ "${n:-0}" -gt 0 ] || die "${img} is from before these modes and would be refused: enforce is not set, the stack is as it was"
  done < <(csv_split "$ELCHI_BACKEND_VARIANTS")
}

# backends_old — the backend services that are not seen running one of this
# run's images, in every task. What cannot be read is not seen.
backends_old() {
  local services tasks svc task img state want seen
  services=$(docker service ls --format '{{.Name}}' | grep -E "^${STACK_NAME}_elchi-(registry|controller-node[0-9]+|cp-.*-node[0-9]+)\$") \
    || { echo "none can be listed"; return 0; }
  # shellcheck disable=SC2086 # one word per service
  tasks=$(docker service ps --no-trunc --filter desired-state=running --format '{{.Name}} {{.Image}} {{.CurrentState}}' $services) || tasks=''
  want=$(while IFS= read -r img; do stackgen::_backend_image "$img"; echo; done < <(csv_split "$ELCHI_BACKEND_VARIANTS"))
  while IFS= read -r svc; do
    seen=0
    while read -r task img state; do
      [[ "$task" == "$svc".* ]] || continue
      seen=1
      grep -qxF -- "${img%%@*}" <<<"$want" && [ "${state%% *}" = Running ] || { seen=0; break; }
    done <<<"$tasks"
    [ "$seen" = 1 ] || echo "$svc"
  done <<<"$services"
}

# enforce_last — the last step: a service of the version before would be
# refused by the first new one, so the mode waits until all of them are new.
enforce_last() {
  [ -n "${ELCHI_ENFORCE_LATER:-}" ] || return 0
  local mode try
  for try in 1 2 3 4 5 6; do
    ENFORCE_OLD=$(backends_old | paste -sd' ' -)
    [ -n "$ENFORCE_OLD" ] || break
    [ "$try" = 6 ] || sleep 5
  done
  [ -z "$ENFORCE_OLD" ] || return 0 # main says so, after the summary
  log::step "Setting enforce: ${ELCHI_ENFORCE_LATER}"
  for mode in $ELCHI_ENFORCE_LATER; do settings::put "${SECRETS_DIR}/${mode}" enforce || die "${mode} is not saved"; done
  render::all
  stackgen::generate
  etc_harden
  verify_bind_sources
  distribute_etc
  deploy
  health_wait
}

# ----- deploy --------------------------------------------------------------
deploy() {
  log::step "Deploying stack '${STACK_NAME}'"
  local resolve=always
  [ -n "$OFFLINE_BUNDLE" ] && resolve=never
  docker stack deploy \
    --detach=true \
    --resolve-image="$resolve" \
    -c "${GEN_DIR}/stack.yml" "$STACK_NAME" \
    || die "docker stack deploy failed"
  log::ok "stack deployed"
}

# ----- health wait + summary ----------------------------------------------
# tasks_outdated — the services with a task that is still to be replaced. Right
# after a deploy the old tasks are up and REPLICAS says 1/1, so that alone
# called an update finished before it had begun. Compared is what the stack file
# sets (the config's hash is a label): `service inspect` adds defaults to the
# rest that a task's own spec does not have. Swarm watches a new task for some
# seconds more and then writes to the service: a deploy in that time fails with
# "update out of sequence", so a service it still calls updating is not done.
tasks_outdated() {
  local ids specs tasks c
  c='{{json .Image}} {{json .Labels}} {{json .Env}} {{json .Command}} {{json .Args}} {{json .Mounts}}{{end}}'
  ids=$(docker stack services -q "$STACK_NAME") && [ -n "$ids" ] || return 1
  # shellcheck disable=SC2086 # one word per service
  specs=$(docker service inspect --format "S {{.ID}} {{.Spec.Name}} -{{with .UpdateStatus}}{{.State}}{{end}} {{with .Spec.TaskTemplate.ContainerSpec}}$c" $ids) || return 1
  # shellcheck disable=SC2086
  tasks=$(docker service ps -q --no-trunc --filter desired-state=running $ids) || return 1
  [ -n "$tasks" ] || return 0
  # shellcheck disable=SC2086 # one word per task
  tasks=$(docker inspect --type task --format "T {{.ServiceID}} {{with .Spec.ContainerSpec}}$c" $tasks) || return 1
  printf '%s\n%s\n' "$specs" "$tasks" | awk '
    $1 == "S" { id = $2; name[id] = $3; if ($4 == "-updating" && !seen[id]++) print $3
                  sub(/^S [^ ]+ [^ ]+ [^ ]+ /, ""); spec[id] = $0; next }
    { id = $2; sub(/^T [^ ]+ /, ""); if ($0 != spec[id] && !seen[id]++) print name[id] }'
}

health_wait() {
  log::step "Waiting for services to converge"
  # First-time multi-node deploys pull every image on every node — that can
  # take several minutes. Default 10 min; the loop prints live progress so the
  # screen never looks frozen.
  local deadline=$(( SECONDS + ${ELCHI_HEALTH_TIMEOUT:-600} ))
  local last="" lastbeat=0
  while [ $SECONDS -lt $deadline ]; do
    local lines pending total ready
    lines=$(docker stack services --format '{{.Name}} {{.Replicas}}' "$STACK_NAME" 2>/dev/null) || lines=""
    pending=$(printf '%s\n' "$lines" | awk 'NF{split($2,a,"/"); if (a[1]+0 < a[2]+0 || a[2]+0==0) print $1}')
    # A list that cannot be read is not a finished update: look again.
    [ -n "$pending" ] || pending=$(tasks_outdated) || pending="(reading the tasks)"
    # `grep -c .` EXITS 1 when it counts zero, and under `set -e` that killed
    # this loop silently at the exact moment the stack became healthy: pending
    # goes empty on the successful iteration, so the script died one line
    # before it could print "all N services converged" — every successful
    # multi-node deploy ended with a truncated log and a non-zero exit while
    # the stack was, in fact, fully up. awk counts without the exit status.
    total=$(printf '%s\n' "$lines" | awk 'NF{n++} END{print n+0}')
    ready=$(( total - $(printf '%s\n' "$pending" | awk 'NF{n++} END{print n+0}') ))
    if [ -z "$pending" ] && [ "$total" -gt 0 ]; then
      log::ok "all ${total} services converged"
      docker stack services "$STACK_NAME" 2>/dev/null || true
      return 0
    fi
    # Print on change, or at least every 20s (heartbeat) so it's clearly alive.
    if [ "${ready}/${total}" != "$last" ] || [ $(( SECONDS - lastbeat )) -ge 20 ]; then
      local short
      short=$(printf '%s ' $pending | sed "s/${STACK_NAME}_elchi-/ /g")
      log::info "converged ${ready}/${total} — still pulling/starting:${short}"
      last="${ready}/${total}"; lastbeat=$SECONDS
    fi
    sleep 5
  done
  log::warn "convergence timed out — current state:"
  docker stack services "$STACK_NAME" 2>/dev/null || true
  log::warn "first-time multi-node image pulls can exceed the timeout; it may still finish."
  log::warn "watch:   watch docker stack services ${STACK_NAME}"
  log::warn "inspect: docker service ps --no-trunc ${STACK_NAME}_<svc>"
}

summary() {
  local proto=https; [ "$ELCHI_TLS_ENABLED" = "true" ] || proto=http
  local base="${proto}://${ELCHI_MAIN_ADDRESS}"
  [ "$ELCHI_PORT" != "443" ] && [ "$ELCHI_PORT" != "80" ] && base="${base}:${ELCHI_PORT}"
  cat <<EOF

$(printf '%b' "${C_BOLD:-}")┌── elchi (Docker Swarm) ───────────────────────────────$(printf '%b' "${C_RESET:-}")
  Stack:        ${STACK_NAME}
  UI:           ${base}/
  Grafana:      ${base}/grafana/   (user: $(secrets::value ELCHI_GRAFANA_USER), pass: $(secrets::value ELCHI_GRAFANA_PASSWORD))
  Backend API:  ${base}/  (envoy edge :${ELCHI_PORT})
  GSLB zone:    $([ "${ELCHI_INSTALL_GSLB}" = "1" ] && echo "${ELCHI_GSLB_ZONE}" || echo "(disabled)")
  Variants:     ${ELCHI_BACKEND_VARIANTS}
  Manage:       docker stack services ${STACK_NAME}
  Teardown:     deploy/docker/uninstall.sh
└────────────────────────────────────────────────────────
EOF
}

# ----- copy static assets into the stable state dir ------------------------
copy_assets() {
  install -d "$ELCHI_DASHBOARDS_DIR" 2>/dev/null || mkdir -p "$ELCHI_DASHBOARDS_DIR"
  if compgen -G "${ELCHI_DOCKER_DIR}/templates/grafana-dashboards/*.json" >/dev/null 2>&1; then
    cp -f "${ELCHI_DOCKER_DIR}/templates/grafana-dashboards/"*.json "$ELCHI_DASHBOARDS_DIR/"
  fi
}

# ----- /etc/elchi editable tree (bind-mount source on this node) ------------
etc_prepare() {
  install -d -m 0755 "$ELCHI_ETC"            2>/dev/null || mkdir -p "$ELCHI_ETC"
  # config/ is 0750: container reads via bind (resolved by root dockerd, not
  # gated by this mode), so a restrictive dir still works while keeping the
  # secrets embedded in rendered configs unreadable to non-root HOST users.
  install -d -m 0750 "$CONFIG_DIR"           2>/dev/null || mkdir -p "$CONFIG_DIR"
  install -d -m 0700 "$SECRETS_DIR"          2>/dev/null || mkdir -p "$SECRETS_DIR"
  install -d -m 0750 "$TLS_DIR"              2>/dev/null || mkdir -p "$TLS_DIR"
  install -d -m 0755 "$ELCHI_DASHBOARDS_DIR" 2>/dev/null || mkdir -p "$ELCHI_DASHBOARDS_DIR"
  install -d -m 0755 "$GEN_DIR"              2>/dev/null || mkdir -p "$GEN_DIR"
}

# Bind-mounts expose the host file's OWN mode to the container, and the official
# images run their processes as NON-root (mongodb, envoy, clickhouse, grafana,
# coredns, otel, nginx). Swarm configs/secrets were world-readable IN-container
# (mode 0444) — replicate that: every mounted FILE is 0644 so any container uid
# can read it. Host-side exposure of the secrets they contain is contained by
# the restrictive parent DIRS (config 0750, secrets/tls 0700) — bind access is
# resolved by root dockerd, so a tight dir doesn't block the container.
etc_harden() {
  find "$CONFIG_DIR"           -type d -exec chmod 0750 {} + 2>/dev/null || true
  find "$CONFIG_DIR"           -type f -exec chmod 0644 {} + 2>/dev/null || true
  find "$ELCHI_DASHBOARDS_DIR" -type f -exec chmod 0644 {} + 2>/dev/null || true
  if [ -d "$SECRETS_DIR" ]; then
    chmod 0700 "$SECRETS_DIR" 2>/dev/null || true
    # Only what a container mounts; the settings and the other secrets are
    # read by this installer alone.
    find "$SECRETS_DIR" -type f -exec chmod 0600 {} + 2>/dev/null || true
    local f
    while IFS= read -r f; do chmod 0644 "$f"; done < <(stackgen::mounted "$SECRETS_DIR" || true)
  fi
  if [ -d "$TLS_DIR" ]; then
    chmod 0700 "$TLS_DIR" 2>/dev/null || true
    find "$TLS_DIR" -type f -exec chmod 0644 {} + 2>/dev/null || true
  fi
}

# tune::on_all_nodes <root-shell-script> — run a root snippet on M1 (local) and
# on every other --nodes host (best-effort over SSH). Used for host tuning that
# must hit each node (sysctl/THP/docker are host-global, not per-container).
tune::on_all_nodes() {
  local script=$1
  bash -c "$script" || log::warn "host-tune step had non-fatal errors on this node"
  [ -n "${ELCHI_NODES:-}" ] || return 0
  local -a nodes; mapfile -t nodes < <(csv_split "$ELCHI_NODES")
  [ "${#nodes[@]}" -gt 1 ] || return 0
  if [ "${ELCHI_NO_SSH:-0}" = "1" ]; then
    log::warn "--no-ssh: host tuning applied to THIS node only; apply it on the others yourself"
    return 0
  fi
  ssh::configure
  local i node
  for i in "${!nodes[@]}"; do
    [ "$i" = "0" ] && continue
    node=${nodes[$i]}
    ssh::is_local "$node" && continue
    log::node "$node" "applying host tuning"
    ssh::run_root "$node" "$script" || log::warn "host tuning failed on ${node} — apply it manually"
  done
}

# ----- host tuning (sysctl + THP + docker log rotation) --------------------
# Default ON; --no-tune-host skips it (shared / externally-managed host). The
# Docker stack sets no resource limits and raises container ulimits, but the
# things the DBs/proxy actually need under load are HOST-global, not settable
# per-container, so they must be applied on every node:
#   * sysctl (mirrors deploy/standalone/lib/sysctl.sh) + nf_conntrack_max
#   * Transparent Huge Pages OFF  — MongoDB + ClickHouse require this
#   * docker daemon log rotation (only if not already configured)
# All best-effort: a tuning failure never aborts the install.
tune_host() {
  if [ "${ELCHI_TUNE_HOST:-1}" != "1" ]; then
    log::info "host tuning skipped (--no-tune-host) — see README for the recommended values"
    return 0
  fi
  log::step "Applying host tuning (sysctl + THP + docker log rotation)"
  local script
  script=$(cat <<'TUNE'
set -u
# ---------- sysctl ----------
modprobe nf_conntrack 2>/dev/null || true
install -d -m 0755 /etc/sysctl.d 2>/dev/null || true
cat > /etc/sysctl.d/99-elchi.conf <<'EOF'
# Managed by the elchi Docker installer. Re-applied each run; --no-tune-host skips.
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 10000
net.ipv4.ip_local_port_range = 10240 65535
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 120
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.tcp_syncookies = 1
net.netfilter.nf_conntrack_max = 1048576
fs.file-max = 2097152
fs.nr_open = 2097152
vm.swappiness = 1
vm.max_map_count = 262144
fs.inotify.max_queued_events = 65536
fs.inotify.max_user_instances = 8192
fs.inotify.max_user_watches = 524288
EOF
sysctl --system >/dev/null 2>&1 || true

# ---------- Transparent Huge Pages OFF (MongoDB/ClickHouse) ----------
# Persistent via a oneshot unit (the /sys knobs reset on reboot). Ordered
# Before=docker.service so the DB containers always start with THP disabled.
if command -v systemctl >/dev/null 2>&1; then
  cat > /etc/systemd/system/elchi-thp.service <<'UNIT'
[Unit]
Description=Disable Transparent Huge Pages (elchi: MongoDB/ClickHouse)
DefaultDependencies=no
After=local-fs.target
Before=docker.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'echo never > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true; echo never > /sys/kernel/mm/transparent_hugepage/defrag 2>/dev/null || true'
[Install]
WantedBy=basic.target
UNIT
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable --now elchi-thp.service >/dev/null 2>&1 || true
fi

# ---------- Docker log rotation ----------
# Unbounded json-file logs are the classic Swarm disk-fill footgun. Only write
# daemon.json if absent (respect an operator's existing config), and restart
# docker only then. Done pre-deploy, so no elchi services are bounced.
# NB: NO "live-restore" — it is incompatible with Swarm mode and makes dockerd
# fail to come back on a swarm node. If our daemon.json ever stops docker from
# restarting (any reason), roll it back so the install can still proceed.
if command -v systemctl >/dev/null 2>&1 && [ ! -e /etc/docker/daemon.json ]; then
  install -d -m 0755 /etc/docker 2>/dev/null || true
  cat > /etc/docker/daemon.json <<'JSON'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "50m", "max-file": "5" }
}
JSON
  systemctl restart docker >/dev/null 2>&1 || true
  _ok=0; for _i in $(seq 1 60); do docker info >/dev/null 2>&1 && { _ok=1; break; }; sleep 1; done
  if [ "$_ok" != "1" ]; then
    rm -f /etc/docker/daemon.json
    systemctl restart docker >/dev/null 2>&1 || true
    for _i in $(seq 1 60); do docker info >/dev/null 2>&1 && break; sleep 1; done
  fi
fi
TUNE
)
  tune::on_all_nodes "$script"
  log::ok "host tuning applied"
}

# ----- multi-node: push the editable /etc/elchi tree to every other node ----
# Swarm no longer distributes these files for us (they are bind-mounts now), so
# each node that can run a task needs them on local disk. Copy the whole tree to
# every non-M1 node before deploy (re-copied each run so edits/re-renders land),
# but of the secrets only those a container mounts.
distribute_etc() {
  [ -n "${ELCHI_NODES:-}" ] || return 0
  local -a nodes; mapfile -t nodes < <(csv_split "$ELCHI_NODES")
  [ "${#nodes[@]}" -gt 1 ] || return 0
  local f; local -a keep=()
  while IFS= read -r f; do keep+=("--exclude=./${f#"${ELCHI_ETC}/"}"); done < <(
    find "$SECRETS_DIR" -type f | grep -vxFf <(stackgen::mounted "$SECRETS_DIR"; echo /) || true)
  # With --no-ssh the installer can't reach the workers, so it can't push the
  # bind-mount tree. Warn loudly — the operator MUST place it on every node, or
  # those nodes' tasks will start against empty (Docker-auto-created) dirs.
  if [ "${ELCHI_NO_SSH:-0}" = "1" ]; then
    log::warn "--no-ssh: NOT distributing ${ELCHI_ETC} to the other nodes."
    log::warn "  Bind-mounts need these files on EVERY node. Copy them yourself, e.g.:"
    log::warn "    tar -C ${ELCHI_ETC} ${keep[*]} -cf - . | ssh root@<node> 'mkdir -p ${ELCHI_ETC} && tar -C ${ELCHI_ETC} -xpf -'"
    return 0
  fi
  ssh::configure
  local i node
  for i in "${!nodes[@]}"; do
    [ "$i" = "0" ] && continue          # M1 already has the files locally
    node=${nodes[$i]}
    ssh::is_local "$node" && continue
    log::node "$node" "syncing ${ELCHI_ETC}"
    ssh::copy_tree "$node" "$ELCHI_ETC" "$ELCHI_ETC" ${keep[@]+"${keep[@]}"} \
      || die "failed to copy ${ELCHI_ETC} to ${node}"
  done
  log::ok "config tree distributed to all nodes"
}

# Guard against Docker's bind-mount footgun: if a `source:` path doesn't exist
# at deploy time, Docker silently creates an empty DIRECTORY there and mounts
# it — the container then sees a dir where it expects a file and fails in
# confusing ways. Verify every bind source the generated stack references
# exists on THIS node before deploying (workers get the same tree via
# distribute_etc). Catches any render/stackgen condition mismatch early.
verify_bind_sources() {
  local st="${GEN_DIR}/stack.yml" missing=0 src
  [ -f "$st" ] || return 0
  while IFS= read -r src; do
    [ -n "$src" ] || continue
    [ -e "$src" ] || { log::err "bind-mount source missing: ${src}"; missing=1; }
  done < <(grep -oE 'source: [^,}]+' "$st" | sed -E 's/^source: +//; s/ +$//' | sort -u)
  [ "$missing" = "0" ] || die "rendered config/secret files are missing — aborting before deploy (Docker would mount empty dirs). Re-run render or report this."
}

# ----- main ----------------------------------------------------------------
main() {
  # Dry-run is a pure render: no docker daemon, no swarm init, no deploy. Keep
  # everything under dry-run/ so it needs no root and doesn't touch /etc/elchi.
  if [ "$ELCHI_DRY_RUN" = "1" ]; then
    require_cmd openssl
    GEN_DIR="${ELCHI_STATE_DIR}/dry-run"; export GEN_DIR # gen/ is the running stack's
    ELCHI_ETC="${GEN_DIR}"; CONFIG_DIR="${GEN_DIR}/config"; SECRETS_DIR="${GEN_DIR}/secrets"
    export ELCHI_CA_DIR="${GEN_DIR}/ca"
    TLS_DIR="${GEN_DIR}/tls"; ELCHI_DASHBOARDS_DIR="${GEN_DIR}/grafana-dashboards"
    export ELCHI_ETC CONFIG_DIR SECRETS_DIR TLS_DIR ELCHI_DASHBOARDS_DIR
    etc_prepare
    copy_assets
    secrets::mint
    tls_setup
    render::all
    stackgen::generate
    etc_harden
    verify_bind_sources
    log::ok "dry-run complete — inspect rendered config + stack at ${GEN_DIR}"
    find "$GEN_DIR" -type f | sort | sed 's/^/    /'
    return 0
  fi

  preflight
  orchestrate_swarm
  resolve_nodes
  tune_host
  load_offline
  enforce_ask
  etc_prepare
  settings::save "$SETTINGS_FILE" || die "the settings could not be written to ${SETTINGS_FILE}"
  copy_assets
  secrets::mint
  rotate_jwt
  tls_setup
  metrics_gate
  render::all
  stackgen::generate
  etc_harden
  verify_bind_sources
  distribute_etc
  deploy
  clickhouse_ha_init
  health_wait
  metrics_close
  enforce_last
  summary
  # As the standalone installer: deployed, but not all that was asked for.
  [ -z "${ENFORCE_OLD:-}" ] || {
    log::err "the stack is deployed, but ${ELCHI_ENFORCE_LATER} is NOT set to enforce and stays as it was. Not seen running this version: ${ENFORCE_OLD}. Give the flag again when they are"
    exit 3
  }
}

main "$@"
