#!/usr/bin/env bash
# upgrade.sh — topology-aware in-place upgrade of an existing cluster.
#
# Run on M1. Reads the current cluster state, takes the operator's new
# arguments, and applies the diff:
#
#   * NEW backend variant added              → render template units +
#                                              per-instance envs on every
#                                              node, allocate ports,
#                                              enable+start.
#   * EXISTING variant kept                  → systemd::install_and_apply
#                                              fingerprints unit/env/bin
#                                              and restarts only when one
#                                              of those actually changed.
#   * REMOVED variant (--prune-version=tag   → stop+disable every instance,
#     OR --prune-missing)                      remove unit, config dir,
#                                              binary, .prev snapshot, fp
#                                              file, ports.json entry, and
#                                              re-render /etc/hosts (done
#                                              transitively by install.sh
#                                              re-run with the new
#                                              variant set).
#   * UI version changed                     → fresh /opt/elchi/web/elchi-<v>/
#                                              + symlink swap; old
#                                              versions get pruned by
#                                              ui::_prune_old_versions.
#   * Envoy version changed                  → binary swap + restart via
#                                              install_and_apply.
#   * Mongo / CoreDNS / Grafana versions     → forwarded to install.sh; the
#                                              corresponding setup
#                                              modules detect the change
#                                              and re-apply.
#   * NEW node                               → use elchi-stack add-node.
#
# Concurrency: a single advisory flock at /run/elchi-upgrade.lock
# prevents two upgrades from racing each other on the same M1.
#
# Idempotent: rerun with the same args is a no-op (every reconcile path
# uses fingerprint+state to decide whether to act).

set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
ELCHI_INSTALLER_ROOT="$SCRIPT_DIR"
export ELCHI_INSTALLER_ROOT

# shellcheck source=lib/common.sh
. "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/preflight.sh
. "${SCRIPT_DIR}/lib/preflight.sh"
# shellcheck source=lib/ssh.sh
. "${SCRIPT_DIR}/lib/ssh.sh"
# shellcheck source=lib/topology.sh
. "${SCRIPT_DIR}/lib/topology.sh"
# shellcheck source=lib/secrets.sh
. "${SCRIPT_DIR}/lib/secrets.sh"
# shellcheck source=lib/binary.sh
. "${SCRIPT_DIR}/lib/binary.sh"
# shellcheck source=lib/systemd.sh
. "${SCRIPT_DIR}/lib/systemd.sh"
# shellcheck source=lib/verify.sh
. "${SCRIPT_DIR}/lib/verify.sh"

# Capture upgrade start so the final summary can show how long this run
# took end-to-end (from "acquired upgrade lock" to "upgrade complete").
_UPGRADE_START_TS=$(date +%s)

NEW_BACKEND_VARIANTS=""
ADD_BACKEND_VARIANTS=""   # additive: appended to current set (UX shortcut)
NEW_UI_VERSION=""
NEW_ENVOY_VERSION=""
NEW_COREDNS_VERSION=""
NEW_COLLECTOR_VERSION=""
NEW_MONGO_VERSION=""
NEW_GRAFANA_USER=""
NEW_GRAFANA_PASSWORD=""
NEW_CLUSTER_SOURCES=""
NEW_NO_DIRECT_AGENTS=
AUTH_FLAGS=()
FIREWALL_FLAG=""
PRUNE_VERSIONS=""
PRUNE_MISSING=0
SKIP_HEALTH_GATE=0
# OS security-patch step. Default OFF for upgrade.sh — operators who
# rerun upgrade frequently don't want every iteration to also apt-get
# their kernel/libc/dpkg. Opt in with --upgrade-os when they want it.
UPGRADE_OS=0

print_usage() {
  cat <<EOF
elchi-stack upgrade — apply version diffs against a running cluster

Usage:
  sudo $0 [options]

Version flags (omit to keep current):
  --backend-version=<csv>           full variant tags, e.g.
                                     elchi-v1.10.4-v0.15.0-envoy1.39.4,...
                                     Replaces the active variant set.
  --add-backend-version=<csv>       additive shortcut: appends to the
                                     current variant set without making
                                     you re-list everything that's
                                     already there. Mutually exclusive
                                     with --prune-version / --prune-missing.
  --ui-version=<vX.Y.Z>
  --envoy-version=<vX.Y.Z>
  --coredns-version=<vX.Y.Z>
  --collector-version=<vX.Y.Z>      elchi-collector binary
  --mongo-version=<X.Y>             default: 8.0
  --grafana-user=<user>
  --grafana-password=<pwd>

Pruning (declares which OLD variants to drop):
  --prune-version=<tag>             remove this specific variant
                                     (repeatable / csv).
  --prune-missing                   remove every current variant that
                                     isn't in the new --backend-version
                                     list. Mutually exclusive with
                                     --prune-version.

SSH (only needed if /etc/elchi/orchestrator.env is incomplete):
  --ssh-user=<user>
  --ssh-key=<path>
  --ssh-port=<port>

Op-mode:
  --skip-health-gate                bypass post-upgrade verify (faster but
                                     unsafer; only use when verify itself
                                     is the problem).
  --upgrade-os                      apply OS security patches during this
                                     upgrade (default: skipped — most
                                     reruns just refresh elchi-stack code,
                                     not the host OS). Security-only:
                                       debian → unattended-upgrade
                                       rhel   → dnf upgrade-minimal --security
  --no-upgrade-os                   explicit opt-out (matches default)
  --firewall | --no-firewall        who manages the hosts' firewall from now
                                     on (see install.sh --help)
  --no-direct-agents                close the controller's gRPC port (1960) to
                                     agents that dial it past the front door
                                     (see install.sh --help)
  --cluster-sources=<csv>           extra IPs / CIDRs allowed to the cluster
                                     ports (see install.sh --help)
  --service-auth= --agent-auth= --proxy-auth=observe|warn|enforce
                                    who may talk to the backend without
                                     identifying itself (default: as it is)
  -h | --help

Examples:
  # Add a new variant alongside an existing one
  sudo $0 --backend-version=elchi-v1.10.4-v0.15.0-envoy1.39.4,elchi-v1.9.2-v0.15.0-envoy1.40.2

  # Replace the existing variant with a new one
  sudo $0 --backend-version=elchi-v1.10.4-v0.15.0-envoy1.39.4 \\
          --prune-version=elchi-v1.9.2-v0.15.0-envoy1.40.2

  # Replace + add in one step (declarative — new list is the truth)
  sudo $0 --backend-version=elchi-v1.10.4-v0.15.0-envoy1.39.4,elchi-v1.9.2-v0.15.0-envoy1.40.2 \\
          --prune-missing

EOF
}

# Preserved verbatim for invocation::record after the lock is acquired —
# the loop below shifts through the positional args.
_ELCHI_UPGRADE_ARGV=(${1+"$@"})

while [ "$#" -gt 0 ]; do
  case "$1" in
    --backend-version=*)                  NEW_BACKEND_VARIANTS=${1#*=} ;;
    --backend-variants=*)                 NEW_BACKEND_VARIANTS=${1#*=} ;;
    # Additive shortcut: append to current variants instead of replacing.
    # Use case: cluster running v1.39.4 → operator wants to ALSO offer
    # v1.40.2 to UI users without listing v1.39.4 again. Resolved against
    # the current backend_variants set after argparse so dedup is honest.
    --add-backend-version=*)              ADD_BACKEND_VARIANTS=${1#*=} ;;
    --add-backend-variants=*)             ADD_BACKEND_VARIANTS=${1#*=} ;;
    --backend-release=*)                  : "${1#*=}" ;;   # deprecated; release is per-variant now
    --ui-version=*)                       NEW_UI_VERSION=${1#*=} ;;
    --envoy-version=*)                    NEW_ENVOY_VERSION=${1#*=} ;;
    --coredns-version=*)                  NEW_COREDNS_VERSION=${1#*=} ;;
    --collector-version=*)                NEW_COLLECTOR_VERSION=${1#*=} ;;
    --mongo-version=*)                    NEW_MONGO_VERSION=${1#*=} ;;
    --grafana-user=*)                     NEW_GRAFANA_USER=${1#*=} ;;
    --grafana-password=*)                 NEW_GRAFANA_PASSWORD=${1#*=} ;;
    --prune-version=*)                    PRUNE_VERSIONS="${PRUNE_VERSIONS}${PRUNE_VERSIONS:+,}${1#*=}" ;;
    --prune-missing)                      PRUNE_MISSING=1 ;;
    --ssh-user=*)                         ELCHI_SSH_USER=${1#*=}; _ELCHI_SSH_USER_EXPLICIT=1 ;;
    --ssh-key=*)                          ELCHI_SSH_KEY=${1#*=};  _ELCHI_SSH_KEY_EXPLICIT=1  ;;
    --ssh-port=*)                         ELCHI_SSH_PORT=${1#*=}; _ELCHI_SSH_PORT_EXPLICIT=1 ;;
    --skip-health-gate)                   SKIP_HEALTH_GATE=1 ;;
    # Accepted and ignored: an upgrade never prompts (this script always
    # passes --non-interactive down to install.sh itself), but install.sh
    # takes the flag, so anyone scripting both reached for it here too and
    # got a hard `unknown flag` + exit 2.
    --non-interactive)                    : ;;
    --cluster-sources=*)                  NEW_CLUSTER_SOURCES=${1#*=} ;;
    --no-direct-agents)                   NEW_NO_DIRECT_AGENTS=1 ;;
    --firewall|--no-firewall)             FIREWALL_FLAG=$1 ;;
    --service-auth=*|--agent-auth=*|--proxy-auth=*) AUTH_FLAGS+=("$1") ;;
    --upgrade-os)                         UPGRADE_OS=1 ;;
    --no-upgrade-os)                      UPGRADE_OS=0 ;;
    -h|--help)                            print_usage; exit 0 ;;
    *) printf 'unknown flag: %s\n' "$1" >&2; print_usage; exit 2 ;;
  esac
  shift
done

require_root

# Pull persisted SSH credentials from /etc/elchi/orchestrator.env when the
# operator hasn't overridden them. Lets the curl one-liner upgrade work
# without re-supplying --ssh-user / --ssh-key — install.sh already
# distributed the cluster key and persisted the path.
ssh::load_persisted_creds

if [ -n "$PRUNE_VERSIONS" ] && [ "$PRUNE_MISSING" = "1" ]; then
  die "--prune-version and --prune-missing are mutually exclusive"
fi

# ----- single-flight lock ------------------------------------------------
# A second upgrade running concurrently against the same cluster would
# fight over /etc/elchi/topology.full.yaml + ports.full.json + binary
# downloads. flock guards the whole script body. Lock file lives under
# /run so it disappears on reboot (no stale lock across crashes).
LOCK_FD=9
LOCK_FILE=/run/elchi-upgrade.lock
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  die "another upgrade is in progress (flock on ${LOCK_FILE} held)"
fi
log::info "acquired upgrade lock at ${LOCK_FILE}"

# ----- read current state ------------------------------------------------
[ -f /etc/elchi/topology.full.yaml ] \
  || die "no existing install detected — run install.sh instead"

# Record the operator's upgrade command line (secrets redacted) at
# /etc/elchi/install-command — AFTER the existing-install gate above,
# so running upgrade.sh on a wrong/virgin machine doesn't create
# /etc/elchi just to log a run that immediately died. The install.sh
# this script composes and execs below records ITSELF too — that second
# line carries the fully resolved flag set reconstructed from
# topology.full.yaml, the complete answer to "how is this cluster
# configured".
invocation::record "upgrade.sh" ${_ELCHI_UPGRADE_ARGV[@]+"${_ELCHI_UPGRADE_ARGV[@]}"}

CUR_UI=$(awk '/^  ui:/{print $2; exit}' /etc/elchi/topology.full.yaml)
CUR_ENVOY=$(awk '/^  envoy:/{print $2; exit}' /etc/elchi/topology.full.yaml)
CUR_COREDNS=$(awk '/^  coredns:/{print $2; exit}' /etc/elchi/topology.full.yaml)
CUR_COLLECTOR=$(awk '/^  collector:/{print $2; exit}' /etc/elchi/topology.full.yaml)
# Cluster-block fields persisted by topology::compute. These cover every
# operator-tunable knob that affects rendered configs — without
# re-supplying them on upgrade, install.sh's defaults would silently
# overwrite the operator's intent (external mode → local, custom CORS →
# *, custom JWT TTL → defaults, etc).
_cluster_get() {
  awk -v k="$1" '/^cluster:/{f=1; next} f && $1 == k":"{print $2; exit}' \
    /etc/elchi/topology.full.yaml
}
CUR_INSTALL_COLLECTOR=$(_cluster_get install_collector)
CUR_CLICKHOUSE_MODE=$(  _cluster_get clickhouse_mode)
CUR_MONGO_MODE=$(       _cluster_get mongo_mode)
CUR_VM_MODE=$(          _cluster_get vm_mode)
CUR_VM_ENDPOINT=$(      _cluster_get vm_endpoint)
CUR_INTERNAL_COMM=$(    _cluster_get internal_communication)
CUR_CORS_ORIGINS=$(     _cluster_get cors_origins)
CUR_JWT_ACCESS=$(       _cluster_get jwt_access_duration)
CUR_JWT_REFRESH=$(      _cluster_get jwt_refresh_duration)
CUR_LOG_LEVEL=$(        _cluster_get log_level)
CUR_LOG_FORMAT=$(       _cluster_get log_format)
CUR_ENABLE_DEMO=$(      _cluster_get enable_demo)
CUR_HOSTNAMES=$(        _cluster_get hostnames)
CUR_GSLB_FORWARDERS=$(  _cluster_get gslb_forwarders)
CUR_GSLB_STATIC=$(      _cluster_get gslb_static_records)
CUR_GSLB_TTL=$(         _cluster_get gslb_ttl)
CUR_GSLB_SYNC=$(        _cluster_get gslb_sync_interval)
CUR_GSLB_TIMEOUT=$(     _cluster_get gslb_timeout)
CUR_GSLB_TLS_SKIP=$(    _cluster_get gslb_tls_skip_verify)
mapfile -t CUR_VARIANTS < <(awk '/^  backend_variants:/{f=1; next} f && /^    -/{print $2}
                                 f && /^[a-zA-Z]/{exit}' /etc/elchi/topology.full.yaml)

NEW_UI_VERSION=${NEW_UI_VERSION:-$CUR_UI}
NEW_ENVOY_VERSION=${NEW_ENVOY_VERSION:-$CUR_ENVOY}
NEW_COREDNS_VERSION=${NEW_COREDNS_VERSION:-$CUR_COREDNS}
NEW_COLLECTOR_VERSION=${NEW_COLLECTOR_VERSION:-$CUR_COLLECTOR}

if [ -z "$NEW_BACKEND_VARIANTS" ]; then
  NEW_BACKEND_VARIANTS=$(IFS=,; printf '%s' "${CUR_VARIANTS[*]}")
fi

# --add-backend-version: append to current set without making the
# operator hand-write the union. install.sh duplicate-variants would
# reject "v1,v1" via topology compute, so dedup before passing.
if [ -n "$ADD_BACKEND_VARIANTS" ]; then
  if [ -n "$PRUNE_VERSIONS" ] || [ "$PRUNE_MISSING" = "1" ]; then
    die "--add-backend-version cannot combine with --prune-version / --prune-missing (use --backend-version=<full-set> instead)"
  fi
  log::info "extending current variant set with: ${ADD_BACKEND_VARIANTS}"
  # Build a deduplicated CSV: NEW_BACKEND_VARIANTS first (covers both
  # the cur-only default above and an explicit --backend-version override),
  # then any added variants the operator listed.
  declare -A _seen
  _merged=()
  while IFS= read -r v; do
    [ -z "$v" ] && continue
    if [ -z "${_seen[$v]:-}" ]; then
      _seen[$v]=1
      _merged+=("$v")
    fi
  done < <(csv_split "$NEW_BACKEND_VARIANTS"; csv_split "$ADD_BACKEND_VARIANTS")
  NEW_BACKEND_VARIANTS=$(IFS=,; printf '%s' "${_merged[*]}")
  unset _seen _merged
fi

mapfile -t NEW_VARIANTS < <(csv_split "$NEW_BACKEND_VARIANTS")
[ "${#NEW_VARIANTS[@]}" -ge 1 ] || die "--backend-version produced an empty variant list"

# ----- compute diff ------------------------------------------------------
contains() { local needle=$1; shift; local x; for x in "$@"; do [ "$x" = "$needle" ] && return 0; done; return 1; }

ADDED_VARIANTS=()
KEPT_VARIANTS=()
for v in "${NEW_VARIANTS[@]}"; do
  if contains "$v" "${CUR_VARIANTS[@]}"; then
    KEPT_VARIANTS+=("$v")
  else
    ADDED_VARIANTS+=("$v")
  fi
done

REMOVED_VARIANTS=()
if [ "$PRUNE_MISSING" = "1" ]; then
  for v in "${CUR_VARIANTS[@]}"; do
    if ! contains "$v" "${NEW_VARIANTS[@]}"; then
      REMOVED_VARIANTS+=("$v")
    fi
  done
elif [ -n "$PRUNE_VERSIONS" ]; then
  while IFS= read -r v; do
    [ -z "$v" ] && continue
    if contains "$v" "${CUR_VARIANTS[@]}"; then
      REMOVED_VARIANTS+=("$v")
    else
      log::warn "--prune-version=${v} not present in current variant set — skipping"
    fi
  done < <(csv_split "$PRUNE_VERSIONS")
fi

# Sanity guard: refuse to wipe out every variant — at least one must
# remain to satisfy versions[0] (controller binary lookup).
union_count=$(( ${#KEPT_VARIANTS[@]} + ${#ADDED_VARIANTS[@]} ))
if [ "$union_count" -lt 1 ]; then
  die "refusing to apply: post-upgrade variant set is empty"
fi

# Sanity guard 2: surface variants that exist in the current cluster
# but were dropped from --backend-version. Even without --prune-missing
# / --prune-version, install.sh's prune::stale_variants pass
# (lib/prune.sh:139, invoked unconditionally before
# control_plane::create_instances) will remove them — the new topology
# no longer lists them, so they're "stale on disk" by definition.
# Surface this as auto-prune so the operator isn't surprised.
ORPHAN_VARIANTS=()
if [ "$PRUNE_MISSING" = "0" ] && [ -z "$PRUNE_VERSIONS" ]; then
  for v in "${CUR_VARIANTS[@]}"; do
    if ! contains "$v" "${NEW_VARIANTS[@]}"; then
      ORPHAN_VARIANTS+=("$v")
    fi
  done
  if [ "${#ORPHAN_VARIANTS[@]}" -gt 0 ]; then
    log::info "${#ORPHAN_VARIANTS[@]} variant(s) dropped from --backend-version — will be auto-pruned by install.sh's stale-variants pass:"
    for v in "${ORPHAN_VARIANTS[@]}"; do
      printf '    - %s\n' "$v" >&2
    done
  fi
fi

# ----- per-component diff banner ----------------------------------------
# Surface what's actually changing component-by-component so the operator
# sees at a glance whether their --ui-version-only command will accidentally
# bump envoy too (it won't), or whether a --backend-version replacement
# is going to drop the variant they thought they were keeping.
#
# A line marked "= kept" means install.sh's fingerprint reconcile will
# treat that component as a no-op; a "→ change" line means the matching
# binary/config will be re-fetched + the systemd unit restarted on every
# node where it runs.
_diff_line() {
  local label=$1 cur=$2 new=$3
  if [ "$cur" = "$new" ] || [ -z "$new" ]; then
    printf '  %-10s %s   = kept\n' "${label}:" "${cur:-<unset>}"
  else
    printf '  %-10s %s → %s   ← change\n' "${label}:" "${cur:-<unset>}" "$new"
  fi
}

printf '\n%selchi-stack upgrade plan%s\n' "$C_BOLD" "$C_RESET"
_diff_line "UI"        "$CUR_UI"        "$NEW_UI_VERSION"
_diff_line "Envoy"     "$CUR_ENVOY"     "$NEW_ENVOY_VERSION"
_diff_line "CoreDNS"   "$CUR_COREDNS"   "$NEW_COREDNS_VERSION"
[ -n "$CUR_COLLECTOR$NEW_COLLECTOR_VERSION" ] \
  && _diff_line "Collector" "${CUR_COLLECTOR:-<unset>}" "$NEW_COLLECTOR_VERSION"
[ -n "$NEW_MONGO_VERSION" ] && \
  printf '  %-10s %s   ← change requested\n' "Mongo:" "$NEW_MONGO_VERSION"

printf '\n  %sBackend variants%s\n' "$C_BOLD" "$C_RESET"
printf '    current : %s\n' "${CUR_VARIANTS[*]}"
printf '    new     : %s\n' "${NEW_VARIANTS[*]}"
printf '    added   : %s\n' "${ADDED_VARIANTS[*]:-<none>}"
printf '    kept    : %s\n' "${KEPT_VARIANTS[*]:-<none>}"
# Show explicit removals AND the auto-prune set together — both end up
# gone after this run, so the operator should see one consolidated list.
if [ "${#REMOVED_VARIANTS[@]}" -gt 0 ] || [ "${#ORPHAN_VARIANTS[@]}" -gt 0 ]; then
  _all_removed=("${REMOVED_VARIANTS[@]}" "${ORPHAN_VARIANTS[@]}")
  if [ "${#ORPHAN_VARIANTS[@]}" -gt 0 ] && [ "${#REMOVED_VARIANTS[@]}" -eq 0 ]; then
    printf '    removed : %s   (auto-prune)\n\n' "${_all_removed[*]}"
  else
    printf '    removed : %s\n\n' "${_all_removed[*]}"
  fi
else
  printf '    removed : <none>\n\n'
fi

# ----- compose the install.sh re-run -------------------------------------
# install.sh is the source of truth for "make this cluster look like X".
# We hand it the union of (kept + added) variants and let its
# orchestrator + per-node install do the work. Every setup module now
# uses systemd::install_and_apply, so a binary or config change is
# automatically followed by a restart.

NODES=$(cat /etc/elchi/nodes.list 2>/dev/null | paste -sd, -)
[ -n "$NODES" ] || die "no /etc/elchi/nodes.list — install state is missing"

MAIN_ADDR=$(awk '/^cluster:/{f=1; next} f && /^[[:space:]]+main_address:/{print $2; exit}' /etc/elchi/topology.full.yaml)
PORT=$(awk     '/^cluster:/{f=1; next} f && /^[[:space:]]+port:/{print $2; exit}' /etc/elchi/topology.full.yaml)
INSTALL_GSLB=$(awk '/^cluster:/{f=1; next} f && /^[[:space:]]+install_gslb:/{print $2; exit}' /etc/elchi/topology.full.yaml)
GSLB_ZONE=$(awk '/^cluster:/{f=1; next} f && /^[[:space:]]+gslb_zone:/{print $2; exit}' /etc/elchi/topology.full.yaml)
GSLB_ADMIN_EMAIL=$(awk '/^cluster:/{f=1; next} f && /^[[:space:]]+gslb_admin_email:/{print $2; exit}' /etc/elchi/topology.full.yaml)
GSLB_NAMESERVERS=$(awk '/^cluster:/{f=1; next} f && /^[[:space:]]+gslb_nameservers:/{print $2; exit}' /etc/elchi/topology.full.yaml)
GSLB_REGIONS=$(awk '/^cluster:/{f=1; next} f && /^[[:space:]]+gslb_regions:/{print $2; exit}' /etc/elchi/topology.full.yaml)

# Compose the union explicitly so order is deterministic: kept first
# (preserves existing port allocations), then added. Build via array
# concatenation so we never produce a leading/trailing comma when one
# half is empty (older `${KEPT[*]}${ADDED[*]:+,${ADDED[*]}}` form
# emitted ",elchi-..." when KEPT was empty — ugly in logs and a sign
# of accidental empty-element passthrough).
_union=("${KEPT_VARIANTS[@]}" "${ADDED_VARIANTS[@]}")
UNION_VARIANTS=$(IFS=,; printf '%s' "${_union[*]}")

cmd=(bash "${SCRIPT_DIR}/install.sh"
  --nodes="$NODES"
  --backend-version="$UNION_VARIANTS"
  --ui-version="$NEW_UI_VERSION"
  --envoy-version="$NEW_ENVOY_VERSION"
  --main-address="$MAIN_ADDR"
  --port="$PORT"
  --non-interactive
  --upgrade-mode
)
[ -n "$NEW_COREDNS_VERSION" ]    && cmd+=(--coredns-version="$NEW_COREDNS_VERSION")
# elchi-collector / ClickHouse — preserve the feature state captured at
# install time so an upgrade rerun doesn't silently flip it.
[ -n "$NEW_COLLECTOR_VERSION" ]  && cmd+=(--collector-version="$NEW_COLLECTOR_VERSION")
[ "$CUR_INSTALL_COLLECTOR" = "0" ] && cmd+=(--no-collector)
[ -n "$CUR_CLICKHOUSE_MODE" ]    && cmd+=(--clickhouse="$CUR_CLICKHOUSE_MODE")
# External ClickHouse: re-supply the operator's URI so the upgrade rerun
# of install.sh doesn't abort ("external ClickHouse requires
# --clickhouse-uri"). It was never persisted to topology.full.yaml
# (which is world-readable + bundled) because it carries credentials —
# read it back from the collector's env file instead (mode 0640 root).
if [ "$CUR_CLICKHOUSE_MODE" = "external" ] && [ -f /etc/elchi/collector.env ]; then
  CUR_CLICKHOUSE_URI=$(grep -E '^CLICKHOUSE_URI=' /etc/elchi/collector.env 2>/dev/null | head -n1 | cut -d= -f2-)
  [ -n "$CUR_CLICKHOUSE_URI" ] && cmd+=(--clickhouse-uri="$CUR_CLICKHOUSE_URI")
fi

# Mongo mode + external URI / password. mongo_mode lives in topology;
# the secret-bearing URI / password do NOT (topology is world-readable)
# and are recovered from the running config-prod.yaml instead.
[ -n "$CUR_MONGO_MODE" ]         && cmd+=(--mongo="$CUR_MONGO_MODE")
if [ "$CUR_MONGO_MODE" = "external" ]; then
  # Pull the operator's external mongo URI from a config-prod.yaml on
  # disk. Any backend variant's copy works — they all render the same
  # MONGODB_HOSTS line. We use HOSTS as the canonical signal and let
  # install.sh's parse_mongo_uri / _resolve_mongo_hosts derive the rest.
  _cur_mongo_hosts=$(awk -F'"' '/^MONGODB_HOSTS:/{print $2; exit}' \
    /etc/elchi/*/config-prod.yaml 2>/dev/null | head -n1)
  _cur_mongo_user=$( awk -F'"' '/^MONGODB_USERNAME:/{print $2; exit}' \
    /etc/elchi/*/config-prod.yaml 2>/dev/null | head -n1)
  _cur_mongo_pwd=$(  awk -F'"' '/^MONGODB_PASSWORD:/{print $2; exit}' \
    /etc/elchi/*/config-prod.yaml 2>/dev/null | head -n1)
  [ -n "$_cur_mongo_hosts" ] && cmd+=(--mongo-hosts="$_cur_mongo_hosts")
  [ -n "$_cur_mongo_user" ]  && cmd+=(--mongo-username="$_cur_mongo_user")
  [ -n "$_cur_mongo_pwd" ]   && cmd+=(--mongo-password="$_cur_mongo_pwd")
fi

# VictoriaMetrics mode + endpoint. Endpoint is plain (no creds) — safe
# to persist in topology, so we forward it verbatim here.
[ -n "$CUR_VM_MODE" ]            && cmd+=(--vm="$CUR_VM_MODE")
[ -n "$CUR_VM_ENDPOINT" ]        && cmd+=(--vm-endpoint="$CUR_VM_ENDPOINT")

# Backend behaviour — every node renders identical config-prod.yaml.
[ -n "$CUR_INTERNAL_COMM" ]      && cmd+=(--internal-communication="$CUR_INTERNAL_COMM")
[ -n "$CUR_CORS_ORIGINS" ]       && cmd+=(--cors-origins="$CUR_CORS_ORIGINS")
[ -n "$CUR_JWT_ACCESS" ]         && cmd+=(--jwt-access-duration="$CUR_JWT_ACCESS")
[ -n "$CUR_JWT_REFRESH" ]        && cmd+=(--jwt-refresh-duration="$CUR_JWT_REFRESH")
[ -n "$CUR_LOG_LEVEL" ]          && cmd+=(--log-level="$CUR_LOG_LEVEL")
[ -n "$CUR_LOG_FORMAT" ]         && cmd+=(--log-format="$CUR_LOG_FORMAT")
[ "$CUR_ENABLE_DEMO" = "true" ]  && cmd+=(--enable-demo)
[ -n "$CUR_HOSTNAMES" ]          && cmd+=(--hostnames="$CUR_HOSTNAMES")

# GSLB extras beyond zone/admin-email (those were already forwarded below).
[ -n "$CUR_GSLB_FORWARDERS" ]    && cmd+=(--gslb-forwarders="$CUR_GSLB_FORWARDERS")
[ -n "$CUR_GSLB_STATIC" ]        && cmd+=(--gslb-static-records="$CUR_GSLB_STATIC")
[ -n "$CUR_GSLB_TTL" ]           && cmd+=(--gslb-ttl="$CUR_GSLB_TTL")
[ -n "$CUR_GSLB_SYNC" ]          && cmd+=(--gslb-sync-interval="$CUR_GSLB_SYNC")
[ -n "$CUR_GSLB_TIMEOUT" ]       && cmd+=(--gslb-timeout="$CUR_GSLB_TIMEOUT")
[ "$CUR_GSLB_TLS_SKIP" = "1" ]   && cmd+=(--gslb-tls-skip-verify)

[ -n "$NEW_MONGO_VERSION" ]      && cmd+=(--mongo-version="$NEW_MONGO_VERSION")
[ -n "$NEW_GRAFANA_USER" ]       && cmd+=(--grafana-user="$NEW_GRAFANA_USER")
[ -n "$NEW_GRAFANA_PASSWORD" ]   && cmd+=(--grafana-password="$NEW_GRAFANA_PASSWORD")
case "$INSTALL_GSLB" in
  1) cmd+=(--gslb) ;;
  0) cmd+=(--no-gslb) ;; # install.sh's default is on
esac
[ -n "$GSLB_ZONE" ]              && cmd+=(--gslb-zone="$GSLB_ZONE")
[ -n "$GSLB_ADMIN_EMAIL" ]       && cmd+=(--gslb-admin-email="$GSLB_ADMIN_EMAIL")
[ -n "$GSLB_NAMESERVERS" ]       && cmd+=(--gslb-nameservers="$GSLB_NAMESERVERS")
[ -n "$GSLB_REGIONS" ]           && cmd+=(--gslb-regions="$GSLB_REGIONS")
# OS patch flag: install.sh defaults to --no-upgrade-os, so we only
# need to forward when the operator opted in via --upgrade-os here.
[ "$UPGRADE_OS" = "1" ]          && cmd+=(--upgrade-os)
[ -n "$FIREWALL_FLAG" ]          && cmd+=("$FIREWALL_FLAG")
[ -n "$NEW_CLUSTER_SOURCES" ]    && cmd+=(--cluster-sources="$NEW_CLUSTER_SOURCES")
[ -n "$NEW_NO_DIRECT_AGENTS" ]   && cmd+=(--no-direct-agents)
cmd+=(${AUTH_FLAGS[@]+"${AUTH_FLAGS[@]}"})
[ -n "${ELCHI_SSH_USER:-}" ]     && cmd+=(--ssh-user="$ELCHI_SSH_USER")
[ -n "${ELCHI_SSH_KEY:-}" ]      && cmd+=(--ssh-key="$ELCHI_SSH_KEY")
[ -n "${ELCHI_SSH_PORT:-}" ]     && cmd+=(--ssh-port="$ELCHI_SSH_PORT")

# recover_settings — an installation from before settings.env: what the flags
# above do not carry is read from the files it was rendered into, and handed to
# install.sh in the environment. That run writes settings.env.
recover_settings() {
  local conf unit=/etc/systemd/system name
  # take <setting> <file> <pattern, its first group the value>
  take() {
    local v
    [ -f "$2" ] && [ -z "${!1+x}" ] || return 0
    v=$(sed -nE "s~${3}.*~\\1~p" "$2" | sed -n 1p)
    [ -z "$v" ] || export "$1=$v"
  }
  conf=$(printf '%s\n' /etc/elchi/*/config-prod.yaml | sed -n 1p)
  take ELCHI_TLS_ENABLED "$conf" '^ELCHI_TLS_ENABLED: *"([^"]*)"'
  if [ "$CUR_MONGO_MODE" = "external" ]; then
    for name in DATABASE SCHEME PORT REPLICASET TLS_ENABLED AUTH_SOURCE AUTH_MECHANISM; do
      take "ELCHI_MONGO_${name}" "$conf" "^MONGODB_${name}: *\"([^\"]*)\""
    done
    take ELCHI_MONGO_TIMEOUT_MS "$conf" '^MONGODB_TIMEOUTMS: *"([^"]*)"'
  fi
  take ELCHI_TIMEZONE "${unit}/elchi-controller.service" '^Environment=TZ=([^ ]*)'
  take ELCHI_VM_RETENTION "${unit}/elchi-victoriametrics.service" '.*-retentionPeriod=([^ ]+)'
  take ELCHI_VM_DATA_DIR "${unit}/elchi-victoriametrics.service" '.*-storageDataPath=([^ ]+)'
  take ELCHI_COLLECTOR_RETENTION_DAYS /etc/elchi/collector.env '^RETENTION_DAYS=(.*)'
  take ELCHI_CLICKHOUSE_DATABASE /etc/elchi/collector.env '^CLICKHOUSE_DATABASE=(.*)'
  take ELCHI_GRAFANA_ALLOW_PLUGINS "${ELCHI_CONFIG}/grafana/grafana.ini" '^allow_loading_unsigned_plugins *= *(.*)'
}
[ -f "${ELCHI_SETTINGS_FILE:-/etc/elchi/settings.env}" ] || recover_settings

log::step "Re-running install.sh with merged version set"
log::info "executing: ${cmd[*]}"
install_rc=0
complete_file=$(mktemp)
ELCHI_COMPLETE_FILE=$complete_file "${cmd[@]}" || install_rc=$?
complete=$(cat "$complete_file"); rm -f "$complete_file"
# 3 with the file written: complete, but a firewall rule was refused. The gate
# and the summary below still have to run; this script ends with the same code.
if [ "$install_rc" != 0 ] && [ "$install_rc/$complete" != 3/complete ]; then
  die "install.sh re-run failed — investigate above output, no pruning attempted"
fi

# ----- pruning -----------------------------------------------------------
# install.sh's per-node setup now invokes prune::stale_variants
# (lib/prune.sh:139) before control_plane::create_instances. That pass
# already drops any variant that exists on disk but isn't in the new
# topology, so a separate fanout from upgrade.sh would just repeat
# the same work — and partial-failure interleaving across two prune
# passes made operator log diagnostics harder, not easier.
#
# REMOVED_VARIANTS is still computed above so the diff banner +
# "removed:" line in the post-upgrade summary remain meaningful.

# ----- post-upgrade health gate -----------------------------------------
# Fan out verify::deep_health to every node. It checks systemd state +
# registration logs + envoy listener bindings — far stricter than the
# old `systemctl --failed` heuristic. A failure here triggers per-binary
# rollback for the involved node only (other nodes stay on the new
# version since they passed verify; the operator can retry against the
# bad node manually).
if [ "$SKIP_HEALTH_GATE" = "1" ]; then
  log::warn "--skip-health-gate set; bypassing post-upgrade verification"
else
  log::step "Post-upgrade health gate"
  ssh::configure "${ELCHI_SSH_USER:-root}" "${ELCHI_SSH_PORT:-22}" "${ELCHI_SSH_KEY:-}" ""

  unhealthy_nodes=()
  while IFS= read -r host; do
    [ -z "$host" ] && continue
    log::node "$host" "running verify::deep_health"
    if ! ssh::run_sudo "$host" bash -c "
      cd /opt/elchi-installer
      . lib/common.sh
      . lib/topology.sh
      . lib/verify.sh
      verify::deep_health
    "; then
      unhealthy_nodes+=("$host")
    fi
  done < /etc/elchi/nodes.list

  if [ "${#unhealthy_nodes[@]}" -gt 0 ]; then
    log::err "health gate FAILED on ${#unhealthy_nodes[@]} node(s): ${unhealthy_nodes[*]}"
    log::err "rolling back binaries from .prev snapshots on failed nodes"
    for host in "${unhealthy_nodes[@]}"; do
      log::node "$host" "rollback"
      ssh::run_sudo "$host" bash -c '
        set +e
        failed_units=$(systemctl --no-legend --failed | awk "{print \$1}" | grep "^elchi-" || true)
        for failed in $failed_units; do
          unit_file="/etc/systemd/system/${failed}"
          if [[ "$failed" == elchi-control-plane-*@*.service ]]; then
            base=${failed%@*}
            unit_file="/etc/systemd/system/${base}@.service"
          fi
          # First ExecStart= line, drop the prefix, take the leading token (the binary path).
          line=$(grep "^ExecStart=" "$unit_file" 2>/dev/null | head -n1)
          bin=${line#ExecStart=}
          bin=${bin%% *}
          if [ -n "$bin" ] && [ -f "${bin}.prev" ]; then
            echo "rollback: ${bin} <- ${bin}.prev"
            install -m 0755 -o root -g root "${bin}.prev" "${bin}.new"
            mv -f "${bin}.new" "$bin"
            systemctl restart "$failed" || true
          fi
        done
      ' || true
    done
    die "upgrade health gate failed — rollback attempted on listed nodes; verify with: elchi-stack verify"
  fi
  log::ok "every node passed deep health check"
fi

log::ok "upgrade complete"

# ─── Detailed result banner ──────────────────────────────────────────────
# Pull each node's per-run action ledger (written by systemd::install_and_apply
# / reconcile_external in lib/systemd.sh) and produce a cluster-wide
# "what actually changed" summary. Without this, a successful upgrade is
# a wall of [ OK ] lines with no quick way to answer "did anything
# restart?". We surface actions per-node + group services by action so
# the operator can read the outcome at a glance.
upgrade::_node_actions() {
  # Read the action ledger for one host. Local read for M1, ssh for the
  # rest. Each line is "<iso-ts>|<unit>|<action>". Empty stdout = no
  # actions (clean noop run, or the node never ran install.sh — both
  # treated as "nothing to report").
  #
  # IMPORTANT: pass the command as separate argv tokens (not a single
  # shell-snippet string). ssh::run_sudo uses `printf %q` on each arg
  # to defend against quoting issues, which means a snippet like
  # `cat /path 2>/dev/null || true` would arrive at the remote with
  # `2>/dev/null` and `||` literal-escaped — cat would treat them as
  # filenames, fail, and stdout would be empty. By splitting argv we
  # let cat receive a clean single-file argument; we do the error
  # suppression at the local layer with `2>/dev/null || true`.
  local host=$1 idx=$2
  local path=/var/lib/elchi/.last-run-actions.log
  if [ "$idx" = "1" ]; then
    [ -f "$path" ] && cat "$path"
    return 0
  fi
  ssh::run_sudo "$host" cat "$path" 2>/dev/null || true
}

upgrade::_classify_action() {
  # Map raw action string → one-word bucket. Keep noop quiet, surface
  # every form of state change.
  case "$1" in
    noop)                                  printf 'noop' ;;
    'start (was inactive)')                printf 'recovered' ;;
    'restart (fingerprint changed)')       printf 'restarted' ;;
    'start (fingerprint changed)')         printf 'started' ;;
    *)                                     printf 'other' ;;
  esac
}

upgrade::_join_csv() {
  # join words on ", " for human-readable lists. Bash's "${arr[*]}" with
  # IFS only uses the FIRST char of IFS, which gives "a,b,c" (no space).
  # We want "a, b, c" so the long unit list wraps better in a terminal.
  local first=1 v
  for v in "$@"; do
    if [ "$first" = "1" ]; then
      printf '%s' "$v"
      first=0
    else
      printf ', %s' "$v"
    fi
  done
}

upgrade::print_summary() {
  local end_ts duration_s mins secs
  end_ts=$(date +%s)
  duration_s=$(( end_ts - _UPGRADE_START_TS ))
  mins=$(( duration_s / 60 ))
  secs=$(( duration_s % 60 ))

  local versions_changed=()
  [ "$CUR_UI" != "$NEW_UI_VERSION" ] && [ -n "$NEW_UI_VERSION" ]   && versions_changed+=("UI: ${CUR_UI} → ${NEW_UI_VERSION}")
  [ "$CUR_ENVOY" != "$NEW_ENVOY_VERSION" ] && [ -n "$NEW_ENVOY_VERSION" ] && versions_changed+=("Envoy: ${CUR_ENVOY} → ${NEW_ENVOY_VERSION}")
  [ "$CUR_COREDNS" != "$NEW_COREDNS_VERSION" ] && [ -n "$NEW_COREDNS_VERSION" ] && versions_changed+=("CoreDNS: ${CUR_COREDNS} → ${NEW_COREDNS_VERSION}")
  [ -n "$NEW_MONGO_VERSION" ] && versions_changed+=("Mongo: ${NEW_MONGO_VERSION} (forwarded)")

  local _all_removed=()
  [ "${#REMOVED_VARIANTS[@]}" -gt 0 ] && _all_removed+=("${REMOVED_VARIANTS[@]}")
  [ "${#ORPHAN_VARIANTS[@]}" -gt 0 ] && _all_removed+=("${ORPHAN_VARIANTS[@]}")

  printf '\n'
  printf '%b═══════════════════════════════════════════════════════════════%b\n' "$C_GREEN" "$C_RESET"
  printf '%b           upgrade summary%b\n' "$C_BOLD" "$C_RESET"
  printf '%b═══════════════════════════════════════════════════════════════%b\n\n' "$C_GREEN" "$C_RESET"

  # ----- Versions ---------------------------------------------------------
  printf '  %bVersions%b\n' "$C_CYAN" "$C_RESET"
  if [ "${#versions_changed[@]}" -gt 0 ]; then
    local v
    for v in "${versions_changed[@]}"; do
      printf '    %b●%b %s   ← change\n' "$C_YELLOW" "$C_RESET" "$v"
    done
  else
    printf '    UI: %s, Envoy: %s, CoreDNS: %s — all kept\n' \
      "${CUR_UI:-<unset>}" "${CUR_ENVOY:-<unset>}" "${CUR_COREDNS:-<unset>}"
  fi

  # ----- Backend variants -------------------------------------------------
  printf '\n  %bBackend variants%b\n' "$C_CYAN" "$C_RESET"
  printf '    added   : %s\n' "${ADDED_VARIANTS[*]:-<none>}"
  printf '    kept    : %s\n' "${KEPT_VARIANTS[*]:-<none>}"
  printf '    removed : %s\n' "${_all_removed[*]:-<none>}"

  # ----- Per-node service actions ----------------------------------------
  printf '\n  %bService actions per node%b\n' "$C_CYAN" "$C_RESET"
  local -a _summary_hosts
  mapfile -t _summary_hosts < <(csv_split "$NODES")
  local idx=0 host
  local total_restarted=0 total_started=0 total_recovered=0 total_noop=0
  for host in "${_summary_hosts[@]}"; do
    idx=$(( idx + 1 ))
    local raw line unit action bucket
    local -a noop_units=() restart_units=() start_units=() recover_units=() other_units=()
    raw=$(upgrade::_node_actions "$host" "$idx")
    if [ -z "$raw" ]; then
      printf '    %bnode %d%b %s — %bno action ledger (skipped or pre-helper install)%b\n' \
        "$C_BOLD" "$idx" "$C_RESET" "$host" "$C_DIM" "$C_RESET"
      continue
    fi
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      unit=$(printf '%s' "$line" | cut -d'|' -f2)
      action=$(printf '%s' "$line" | cut -d'|' -f3-)
      bucket=$(upgrade::_classify_action "$action")
      case "$bucket" in
        noop)      noop_units+=("$unit") ;;
        restarted) restart_units+=("$unit") ;;
        started)   start_units+=("$unit") ;;
        recovered) recover_units+=("$unit") ;;
        *)         other_units+=("${unit} (${action})") ;;
      esac
    done <<< "$raw"
    total_noop=$(( total_noop + ${#noop_units[@]} ))
    total_restarted=$(( total_restarted + ${#restart_units[@]} ))
    total_started=$(( total_started + ${#start_units[@]} ))
    total_recovered=$(( total_recovered + ${#recover_units[@]} ))

    printf '    %bnode %d%b %s\n' "$C_BOLD" "$idx" "$C_RESET" "$host"
    if [ "${#restart_units[@]}" -gt 0 ]; then
      printf '      %brestarted%b   (%d): %s\n' "$C_YELLOW" "$C_RESET" "${#restart_units[@]}" "$(upgrade::_join_csv "${restart_units[@]}")"
    fi
    if [ "${#start_units[@]}" -gt 0 ]; then
      printf '      %bstarted%b     (%d): %s\n' "$C_GREEN"  "$C_RESET" "${#start_units[@]}"   "$(upgrade::_join_csv "${start_units[@]}")"
    fi
    if [ "${#recover_units[@]}" -gt 0 ]; then
      printf '      %brecovered%b   (%d): %s\n' "$C_GREEN"  "$C_RESET" "${#recover_units[@]}" "$(upgrade::_join_csv "${recover_units[@]}")"
    fi
    if [ "${#other_units[@]}" -gt 0 ]; then
      printf '      %bother%b       (%d): %s\n' "$C_MAGENTA" "$C_RESET" "${#other_units[@]}" "$(upgrade::_join_csv "${other_units[@]}")"
    fi
    if [ "${#noop_units[@]}" -gt 0 ] \
       && [ "${#restart_units[@]}" -eq 0 ] \
       && [ "${#start_units[@]}" -eq 0 ] \
       && [ "${#recover_units[@]}" -eq 0 ] \
       && [ "${#other_units[@]}" -eq 0 ]; then
      printf '      %ball %d services unchanged%b\n' "$C_DIM" "${#noop_units[@]}" "$C_RESET"
    elif [ "${#noop_units[@]}" -gt 0 ]; then
      printf '      %bunchanged%b   (%d): %s\n' "$C_DIM" "$C_RESET" "${#noop_units[@]}" "$(upgrade::_join_csv "${noop_units[@]}")"
    fi
  done

  # ----- Cluster totals ---------------------------------------------------
  printf '\n  %bCluster totals%b\n' "$C_CYAN" "$C_RESET"
  printf '    restarted : %d\n' "$total_restarted"
  printf '    started   : %d\n' "$total_started"
  printf '    recovered : %d  (services that were down before this run)\n' "$total_recovered"
  printf '    unchanged : %d\n' "$total_noop"

  # ----- Untouched / preserved -------------------------------------------
  # The user explicitly cares about what we DIDN'T do — knowing the OS
  # wasn't patched / mongo data wasn't reset / secrets stayed put is as
  # important as knowing what changed. Reflects the actual policy of
  # this upgrade run (--upgrade-os flag value).
  printf '\n  %bUntouched / preserved%b\n' "$C_CYAN" "$C_RESET"
  if [ "$UPGRADE_OS" = "1" ]; then
    printf '    OS packages       : %bsecurity patches applied%b\n' "$C_YELLOW" "$C_RESET"
  else
    printf '    OS packages       : not modified (use --upgrade-os to apply security patches)\n'
  fi
  printf '    Secrets / TLS     : preserved (rotate via `elchi-stack rotate-secret <name>`)\n'
  printf '    MongoDB data      : preserved\n'
  printf '    Grafana DB        : preserved\n'
  printf '    VictoriaMetrics   : preserved\n'

  # ----- Health gate ------------------------------------------------------
  printf '\n  %bHealth gate%b\n' "$C_CYAN" "$C_RESET"
  if [ "$SKIP_HEALTH_GATE" = "1" ]; then
    printf '    %bskipped (--skip-health-gate)%b\n' "$C_YELLOW" "$C_RESET"
  else
    printf '    %bdeep health check passed on every node%b\n' "$C_GREEN" "$C_RESET"
  fi

  printf '\n  %bDuration:%b %dm %ds\n' "$C_CYAN" "$C_RESET" "$mins" "$secs"
  printf '  %bUI:%b https://%s\n\n' "$C_CYAN" "$C_RESET" "$MAIN_ADDR"
}

upgrade::print_summary

_final_removed=("${REMOVED_VARIANTS[@]}" "${ORPHAN_VARIANTS[@]}")
log::info "added: ${ADDED_VARIANTS[*]:-<none>} | kept: ${KEPT_VARIANTS[*]:-<none>} | removed: ${_final_removed[*]:-<none>}"
if [ "$install_rc" != 0 ]; then
  log::err "a firewall rule is missing (named by the installer above) — correct it and upgrade again"
  exit "$install_rc"
fi
