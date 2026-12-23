#!/usr/bin/env bash
# backend.sh — shared logic for the three elchi-backend services
# (registry, controller, control-plane). The same Go binary serves all
# three via subcommands; we install one binary per variant and reuse it
# for whichever component is enabled on this node.
#
# Per-variant config layout (operator-visible):
#
#   /etc/elchi/<variant>/config-prod.yaml         backend YAML config (LOGGING / ACME / CA_PROVIDERS)
#   /etc/elchi/<variant>/common.env               cluster + version env (CONTROLLER_PORT, REGISTRY_PORT,
#                                                  CONTROL_PLANE_PORT, MONGODB_*, JWT_*)
#   /etc/elchi/<variant>/controller-<idx>.env     per-replica overrides
#   /etc/elchi/<variant>/control-plane.env       per-variant control-plane overrides
#   /etc/elchi/<variant>/registry.env             only for versions[0]; runs on M1 only
#
# Symlink for backend's `~/.configs/config-prod.yaml` lookup:
#   /var/lib/elchi/<variant>/.configs/config-prod.yaml -> /etc/elchi/<variant>/config-prod.yaml
# The systemd units export Environment=HOME=/var/lib/elchi/<variant> so
# every instance resolves its own version's config.

# backend::install_binaries — fetch every variant listed in topology.
backend::install_binaries() {
  log::step "Installing elchi-backend binaries"

  local -a variants
  mapfile -t variants < <(
    awk '/^  backend_variants:/{f=1; next} f && /^    -/{print $2}
         f && /^[a-zA-Z]/{exit}' "${ELCHI_ETC}/topology.full.yaml"
  )
  [ "${#variants[@]}" -ge 1 ] || die "no backend variants found in topology"

  local v asset release url sha_url dest
  for v in "${variants[@]}"; do
    asset=$(topology::backend_asset_basename "$v")
    release=$(topology::backend_release_from_tag "$v")
    # Mirrored into elchi-archive (this public repo) by
    # .github/workflows/build-elchi-backend.yml so this unauthenticated
    # curl works even though CloudNativeWorks/elchi-backend is private.
    # The release is re-tagged elchi-backend-<release>; the asset keeps
    # its upstream name (the full variant tag), so backend_asset_basename
    # is unchanged.
    url="https://github.com/CloudNativeWorks/elchi-archive/releases/download/elchi-backend-${release}/${asset}"
    sha_url="${url}.sha256"
    dest=$(elchi_backend_binary "$v")
    if [ -x "$dest" ]; then
      log::info "binary already present: ${dest}"
      continue
    fi
    binary::download_and_verify "$url" "$sha_url" "$dest"
  done
  log::ok "all backend binaries installed under ${ELCHI_BIN}"
}

# backend::render_per_version_configs — build a config-prod.yaml +
# common.env in /etc/elchi/<variant>/ for every backend variant. Each
# config file is identical except for the per-version port defaults,
# the variant tag itself, and the symlink at ~/.configs/.
backend::render_per_version_configs() {
  log::step "Rendering per-version backend configs"

  local -a variants
  mapfile -t variants < <(
    awk '/^  backend_variants:/{f=1; next} f && /^    -/{print $2}
         f && /^[a-zA-Z]/{exit}' "${ELCHI_ETC}/topology.full.yaml"
  )

  local var_pos=0 v
  for v in "${variants[@]}"; do
    var_pos=$(( var_pos + 1 ))
    dirs::ensure_version "$v"
    backend::_render_common_env "$v" "$var_pos"
    backend::_render_config_prod_yaml "$v" "$var_pos"
    # Symlink ~/.configs/config-prod.yaml so any binary that uses
    # os.UserHomeDir() lands on the right file. systemd unit overrides
    # HOME per instance to /var/lib/elchi/<variant>.
    local home
    home=$(elchi_version_home "$v")
    ln -sfn "${ELCHI_ETC}/${v}/config-prod.yaml" "${home}/.configs/config-prod.yaml"
    chown -h "$ELCHI_USER":"$ELCHI_GROUP" "${home}/.configs/config-prod.yaml" 2>/dev/null || true
  done
}

# backend::sync_from_secrets — write the values that change after the install
# (the JWT secret, who may talk to the backend) from secrets.env into every
# variant's config-prod.yaml, which the backend reads, and common.env. Every
# other line stays as the installer rendered it.
backend::sync_from_secrets() {
  local f key value sep quote text
  for f in "${ELCHI_ETC}"/*/config-prod.yaml "${ELCHI_ETC}"/*/common.env; do
    [ -f "$f" ] || continue
    text=$(cat "$f") && [ -n "$text" ] || die "${f} cannot be read"
    for key in ELCHI_JWT_SECRET ELCHI_JWT_SECRET_PREVIOUS ELCHI_SERVICE_AUTH ELCHI_AGENT_AUTH ELCHI_XDS_AUTH; do
      value=$(secrets::value "$key" || true)
      case "$f" in *.yaml) sep=': ' quote='"' ;; *) sep='=' quote='' ;; esac
      # The secret itself is never emptied: without one there is nothing to run.
      if [ "$key" = ELCHI_JWT_SECRET ] && [ -z "$value" ]; then die "ELCHI_JWT_SECRET is not in ${ELCHI_ETC}/secrets.env"; fi
      # A file rendered by an older installer has no such line yet.
      if ! grep -q "^${key}${sep}" <<<"$text"; then
        case "$f" in *.yaml) [ -n "$value" ] || continue ;; *) continue ;; esac
        text+=$'\n'"${key}${sep}"
      fi
      # Through the environment, not awk's arguments: those are in the process list.
      text=$(K="${key}${sep}" V="${quote}${value}${quote}" awk '
        index($0, ENVIRON["K"]) == 1 { print ENVIRON["K"] ENVIRON["V"]; next } { print }
      ' <<<"$text")
    done
    settings::put "$f" "${text}"$'\n' || die "the backend's configuration is as it was"
    chown "root:${ELCHI_GROUP}" "$f"; chmod 0640 "$f"
  done
}

backend::_resolve_mongo_hosts() {
  # Returns "<csv-of-host:port>|<replicaSet>" so callers can split.
  #
  # Address selection per topology:
  #   * external mode               → operator-supplied --mongo-hosts (verbatim)
  #   * local + cluster_size>=3     → RS member list "n1:27017,n2:27017,n3:27017"
  #                                   (every node connects to all three, driver
  #                                   picks the primary)
  #   * local + cluster_size in {1,2}, this node is M1 (idx=1)
  #                                 → "127.0.0.1" — mongod is on this same
  #                                   box. In single-VM mode mongod binds
  #                                   loopback-only, so the public IP isn't
  #                                   reachable; in 2-VM mode mongod binds
  #                                   0.0.0.0 but loopback is faster + safer
  #                                   (no IP tables traversal).
  #   * local + cluster_size==2, this node is M2 (idx>=2)
  #                                 → M1's host (the LAN/public address;
  #                                   mongod binds 0.0.0.0 in this mode).
  local cluster_size m1_host hosts replset=''
  cluster_size=$(awk '/^cluster:/{f=1; next} f && /^[[:space:]]+size:/{print $2; exit}' "${ELCHI_ETC}/topology.full.yaml")
  m1_host=$(topology::registry_host)

  if [ "${ELCHI_MONGO_MODE:-local}" = "external" ]; then
    hosts=${ELCHI_MONGO_HOSTS:?external mongo requires --mongo-hosts or --mongo-uri}
    replset=${ELCHI_MONGO_REPLICASET:-}
  elif [ "$cluster_size" -ge 3 ] 2>/dev/null; then
    local n1 n2 n3
    n1=$(awk '/^  - index: 1/{f=1; next} f && /^    host:/{print $2; exit}' "${ELCHI_ETC}/topology.full.yaml")
    n2=$(awk '/^  - index: 2/{f=1; next} f && /^    host:/{print $2; exit}' "${ELCHI_ETC}/topology.full.yaml")
    n3=$(awk '/^  - index: 3/{f=1; next} f && /^    host:/{print $2; exit}' "${ELCHI_ETC}/topology.full.yaml")
    hosts="${n1}:27017,${n2}:27017,${n3}:27017"
    replset="elchi-rs"
  elif [ "${ELCHI_NODE_INDEX:-1}" = "1" ]; then
    # M1 (this node) hosts mongo locally — use loopback.
    hosts="127.0.0.1"
  else
    # M2 reaches M1's mongod via the LAN/public address.
    hosts="$m1_host"
  fi
  printf '%s|%s' "$hosts" "$replset"
}

backend::_envoy_versions_list() {
  # Helm formula: ELCHI_VERSIONS = ['v1.39.4', 'v1.40.2', ...]
  local -a items
  while IFS= read -r v; do
    [ -z "$v" ] && continue
    items+=("'$(topology::extract_envoy_version "$v")'")
  done < <(awk '/^  backend_variants:/{f=1; next} f && /^    -/{print $2}
                 f && /^[a-zA-Z]/{exit}' "${ELCHI_ETC}/topology.full.yaml")
  IFS=, ; printf '%s' "${items[*]}"
}

backend::_render_common_env() {
  local variant=$1 var_pos=$2
  local out="${ELCHI_ETC}/${variant}/common.env"

  local main=${ELCHI_MAIN_ADDRESS:-}
  local port=${ELCHI_PORT:-443}
  local tls_enabled=${ELCHI_TLS_ENABLED:-true}
  local proto=https
  case "$tls_enabled" in true|True|TRUE|1|yes) proto=https ;; *) proto=http ;; esac

  local versions_list
  versions_list=$(backend::_envoy_versions_list)

  local m1_host
  m1_host=$(topology::registry_host)

  local mongo_pair mongo_hosts mongo_replset mongo_user mongo_pwd
  mongo_pair=$(backend::_resolve_mongo_hosts)
  mongo_hosts=${mongo_pair%|*}
  mongo_replset=${mongo_pair#*|}
  # External mode: the operator may have supplied user/pass directly via
  # --mongo-username / --mongo-password (or parsed from URI). Local mode:
  # mint our own and store in secrets.env. Granular env wins over secret store.
  if [ "${ELCHI_MONGO_MODE:-local}" = "external" ]; then
    mongo_user=${ELCHI_MONGO_USERNAME:-}
    mongo_pwd=${ELCHI_MONGO_PASSWORD:-}
  else
    mongo_user=$(secrets::value ELCHI_MONGO_USERNAME)
    mongo_pwd=$(secrets::value ELCHI_MONGO_PASSWORD)
  fi
  local jwt_secret
  jwt_secret=$(secrets::value ELCHI_JWT_SECRET)

  # Auth mechanism default differs between local and external mode —
  # mirrors Helm: external = "" (driver auto-negotiates, required for
  # Atlas / Cosmos); local = SCRAM-SHA-1 (the mongod we install supports it).
  local mongo_auth_mech
  if [ "${ELCHI_MONGO_MODE:-local}" = "external" ]; then
    mongo_auth_mech=${ELCHI_MONGO_AUTH_MECHANISM:-}
  else
    mongo_auth_mech=${ELCHI_MONGO_AUTH_MECHANISM:-SCRAM-SHA-1}
  fi

  # Default port values for THIS variant. Controller is a singleton
  # (fixed REST/gRPC ports) and each variant gets exactly one
  # control-plane instance per node, so the variant's position in the
  # list directly maps to its control-plane port slot.
  local controller_port_default
  local controller_grpc_default
  local control_plane_port_default
  controller_port_default=$(topology::alloc_controller_port rest)
  controller_grpc_default=$(topology::alloc_controller_port grpc)
  control_plane_port_default=$(topology::alloc_control_plane_port "$(( var_pos - 1 ))")

  cat > "${out}.tmp" <<EOF
# Managed by elchi-stack installer. DO NOT EDIT BY HAND.
# Sourced by every backend systemd unit for variant: ${variant}

# --- Public-facing (UI / API entry) ---
ELCHI_ADDRESS=${main}
ELCHI_PORT=${port}
ELCHI_TLS_ENABLED=${tls_enabled}
ELCHI_PROTO=${proto}
ELCHI_VERSIONS=[${versions_list}]
ELCHI_INTERNAL_COMMUNICATION=true
ELCHI_INTERNAL_ADDRESS_PORT=127.0.0.1:${ELCHI_PORT_ENVOY_INTERNAL}
ELCHI_NAMESPACE=elchi-stack
ELCHI_JWT_SECRET=${jwt_secret}
ELCHI_JWT_ACCESS_TOKEN_DURATION=${ELCHI_JWT_ACCESS_TOKEN_DURATION:-1h}
ELCHI_JWT_REFRESH_TOKEN_DURATION=${ELCHI_JWT_REFRESH_TOKEN_DURATION:-5h}
ELCHI_CORS_ALLOWED_ORIGINS=${ELCHI_CORS_ALLOWED_ORIGINS:-*}
ELCHI_OUTBOUND_LOOPBACK_PORTS=${ELCHI_OUTBOUND_LOOPBACK_PORTS:-}

# --- Backend listen ports (per-variant defaults — replica overrides override these) ---
# Controller HTTP / REST API port (Helm chart default: 8099).
CONTROLLER_PORT=${controller_port_default}
# Controller gRPC port (Helm default: 50051).
CONTROLLER_GRPC_PORT=${controller_grpc_default}
# Registry gRPC port — controller / control-plane CLIENT default. Points
# at this node's loopback Envoy listener, which routes /bridge.* to
# registry-cluster (every node + grpc_health_check, so only the active
# leader receives traffic). The registry BINARY binds
# ${ELCHI_PORT_REGISTRY_GRPC} through its --port flag.
REGISTRY_PORT=${ELCHI_PORT_ENVOY_INTERNAL}
# Control-plane gRPC xDS port (Helm default: 18000).
CONTROL_PLANE_PORT=${control_plane_port_default}

# --- Service discovery ---
# Controller / control-plane gRPC clients dial this node's own Envoy, which
# leader-pins on registry-cluster. Helm uses a headless k8s service (single
# registry pod); bare-metal needs the envoy proxy because backend's
# pkg/registry/connection.go does pick_first with no client-side
# leader-aware HC. Loopback, not mainAddress: the public listener refuses
# /bridge.*, and behind a load balancer or NAT it could not tell a node
# from anybody else.
REGISTRY_ADDRESS=127.0.0.1
REGISTRY_TLS_ENABLED=false

# --- Mongo ---
MONGODB_HOSTS=${mongo_hosts}
MONGODB_USERNAME=${mongo_user}
MONGODB_PASSWORD=${mongo_pwd}
MONGODB_DATABASE=${ELCHI_MONGO_DATABASE:-elchi}
MONGODB_SCHEME=${ELCHI_MONGO_SCHEME:-mongodb}
MONGODB_PORT=${ELCHI_MONGO_PORT:-27017}
MONGODB_REPLICASET=${mongo_replset}
MONGODB_TIMEOUTMS=${ELCHI_MONGO_TIMEOUT_MS:-9000}
MONGODB_TLS_ENABLED=${ELCHI_MONGO_TLS_ENABLED:-false}
MONGODB_AUTH_SOURCE=${ELCHI_MONGO_AUTH_SOURCE:-admin}
MONGODB_AUTH_MECHANISM=${mongo_auth_mech}

# --- Variant identity ---
ELCHI_VERSION_TAG=${variant}
EOF
  install -m 0640 -o root -g "$ELCHI_GROUP" "${out}.tmp" "$out"
  rm -f "${out}.tmp"
}

backend::_render_config_prod_yaml() {
  local variant=$1 var_pos=$2
  local out="${ELCHI_ETC}/${variant}/config-prod.yaml"

  local main=${ELCHI_MAIN_ADDRESS:-}
  local port=${ELCHI_PORT:-443}
  local tls_enabled=${ELCHI_TLS_ENABLED:-true}

  local versions_list
  versions_list=$(backend::_envoy_versions_list)

  local m1_host
  m1_host=$(topology::registry_host)

  # Per-variant port slots (deterministic from variant position).
  # Backend reads these from the YAML — env vars from systemd
  # EnvironmentFile= are NOT consumed in non-K8s mode (config.go only
  # binds envs when isKBs is set).
  local controller_rest_port controller_grpc_port control_plane_port
  controller_rest_port=$(topology::alloc_controller_port rest)
  controller_grpc_port=$(topology::alloc_controller_port grpc)
  control_plane_port=$(topology::alloc_control_plane_port "$(( var_pos - 1 ))")

  local mongo_pair mongo_hosts mongo_replset mongo_user mongo_pwd jwt_secret mongo_auth_mech
  mongo_pair=$(backend::_resolve_mongo_hosts)
  mongo_hosts=${mongo_pair%|*}
  mongo_replset=${mongo_pair#*|}
  if [ "${ELCHI_MONGO_MODE:-local}" = "external" ]; then
    mongo_user=${ELCHI_MONGO_USERNAME:-}
    mongo_pwd=${ELCHI_MONGO_PASSWORD:-}
    mongo_auth_mech=${ELCHI_MONGO_AUTH_MECHANISM:-}
  else
    mongo_user=$(secrets::value ELCHI_MONGO_USERNAME)
    mongo_pwd=$(secrets::value ELCHI_MONGO_PASSWORD)
    mongo_auth_mech=${ELCHI_MONGO_AUTH_MECHANISM:-SCRAM-SHA-1}
  fi
  jwt_secret=$(secrets::value ELCHI_JWT_SECRET)
  # Who may talk to the backend (elchi-stack auth-mode), the secret before a
  # rotation, and the CA of the front door. All optional.
  local jwt_previous service_auth agent_auth xds_auth tls_ca
  jwt_previous=$(secrets::value ELCHI_JWT_SECRET_PREVIOUS || true)
  service_auth=$(secrets::value ELCHI_SERVICE_AUTH || true)
  agent_auth=$(secrets::value ELCHI_AGENT_AUTH || true)
  xds_auth=$(secrets::value ELCHI_XDS_AUTH || true)
  tls_ca=$(tls::ca_setting)

  # ClickHouse — the backend opens a READ-ONLY connection to the
  # collector's event tables for its inventory_detail endpoints. An empty
  # CLICKHOUSE_URI disables those endpoints (returns 503) — exactly the
  # Helm behaviour when installClickhouse + an external endpoint are both
  # off. Only resolve a URI when the collector feature is enabled.
  local vm_url
  vm_url=$(victoriametrics::url)
  local clickhouse_uri=""
  if [ "${ELCHI_INSTALL_COLLECTOR:-1}" = "1" ]; then
    clickhouse_uri=$(clickhouse::resolve_uri)
  fi
  # The edges' ClickHouse (the UI's default DSN for shield audit and the AI
  # gateway's usage): the least-privilege elchi_edge user behind the front
  # door's :19000 proxy, which exists only with a local ClickHouse. Unset
  # (external ClickHouse, no collector, no main address): the UI asks.
  local ch_edge_host="" ch_edge_pwd=""
  if [ "${ELCHI_INSTALL_COLLECTOR:-1}" = "1" ] && [ "${ELCHI_CLICKHOUSE_MODE:-local}" != "external" ] && [ -n "${ELCHI_MAIN_ADDRESS:-}" ]; then
    ch_edge_host="${ELCHI_MAIN_ADDRESS}:${ELCHI_PORT_CLICKHOUSE_PROXY:-19000}"
    ch_edge_pwd=$(secrets::value ELCHI_CLICKHOUSE_EDGE_PASSWORD)
  fi

  cat > "${out}.tmp" <<EOF
# Managed by elchi-stack installer. Backend reads this YAML via viper
# (--config flag in the systemd unit's ExecStart). Per-variant copy.
# Variant: ${variant}
ELCHI_ADDRESS: "${main}"
ELCHI_PORT: "${port}"
ELCHI_TLS_ENABLED: "${tls_enabled}"
ELCHI_VERSIONS: [${versions_list}]
# Controller -> control-plane calls (/bridge.*) use this node's loopback
# Envoy listener; the public one refuses them.
ELCHI_INTERNAL_COMMUNICATION: "true"
ELCHI_INTERNAL_ADDRESS_PORT: "127.0.0.1:${ELCHI_PORT_ENVOY_INTERNAL}"
ELCHI_NAMESPACE: "elchi-stack"
ELCHI_JWT_SECRET: "${jwt_secret}"
# Set while a rotation is under way (elchi-stack rotate-secret jwt).
ELCHI_JWT_SECRET_PREVIOUS: "${jwt_previous}"
# observe (default) | warn | enforce: controllers and control planes among
# themselves, the agents, the proxies' streams.
ELCHI_SERVICE_AUTH: "${service_auth:-observe}"
ELCHI_AGENT_AUTH: "${agent_auth:-observe}"
ELCHI_XDS_AUTH: "${xds_auth:-observe}"
# What the front door's certificate is checked against. It turns no check on.
ELCHI_TLS_CA: "${tls_ca}"
ELCHI_JWT_ACCESS_TOKEN_DURATION: "${ELCHI_JWT_ACCESS_TOKEN_DURATION:-1h}"
ELCHI_JWT_REFRESH_TOKEN_DURATION: "${ELCHI_JWT_REFRESH_TOKEN_DURATION:-5h}"
ELCHI_CORS_ALLOWED_ORIGINS: "${ELCHI_CORS_ALLOWED_ORIGINS:-*}"
# Ports of this node's own host the controller may connect to for an address
# from the settings (--outbound-loopback-ports).
ELCHI_OUTBOUND_LOOPBACK_PORTS: "${ELCHI_OUTBOUND_LOOPBACK_PORTS:-}"
# Whose X-Forwarded-For is taken for a client's address (--trusted-proxies).
ELCHI_TRUSTED_PROXIES: "$(proxies::trusted "$(paste -sd, "${ELCHI_ETC}/nodes.list" 2>/dev/null || true)")"

# Backend listen ports — read by:
#   * controller HTTP server   (pkg/httpserver/httpserver.go)        → CONTROLLER_PORT
#   * controller gRPC server   (controller/client/client.go)         → CONTROLLER_GRPC_PORT
#   * registry gRPC server     (cmd/registry.go --port flag fallback)→ REGISTRY_PORT
#   * control-plane xDS server (cmd/control-plane.go --port fallback)→ CONTROL_PLANE_PORT
# Without these the binaries fall back to Helm defaults (8099/50051/9090/18000).
CONTROLLER_PORT: ${controller_rest_port}
CONTROLLER_GRPC_PORT: ${controller_grpc_port}
# Controller / control-plane CLIENT default — this node's loopback Envoy
# listener routes /bridge.* to registry-cluster (leader-pinned via
# grpc_health_check). The registry binary binds ${ELCHI_PORT_REGISTRY_GRPC}
# through its --port flag.
REGISTRY_PORT: ${ELCHI_PORT_ENVOY_INTERNAL}
CONTROL_PLANE_PORT: ${control_plane_port}

# Registry service discovery — controller / control-plane dial this node's
# own Envoy (loopback, plaintext), which fronts registry-cluster's
# leader-aware HA. Helm has a single registry pod behind a headless service
# so it skips the proxy; bare-metal needs envoy because backend's
# pkg/registry/connection.go uses pick_first with no client-side leader HC.
# The public listener refuses /bridge.*.
REGISTRY_ADDRESS: "127.0.0.1"
REGISTRY_TLS_ENABLED: false

# Registry HA tunables (commented = backend defaults: 30s lock TTL,
# 10s renewal, 5m snapshot write, 30s snapshot poll). Uncomment +
# adjust for tighter / looser failover sensitivity.
# REGISTRY_LEADER_LOCK_TTL: "30s"
# REGISTRY_LEADER_RENEWAL_INTERVAL: "10s"
# REGISTRY_SNAPSHOT_INTERVAL: "5m"
# REGISTRY_SNAPSHOT_POLL_INTERVAL: "30s"

# Identity overrides — leave empty so backend's auto-derivation kicks in:
#   controller   → "<hostname>-controller"
#   control-plane → "<hostname>-controlplane-<envoy-X.Y.Z>"
# These match the names lib/hosts.sh writes into /etc/hosts and the
# Envoy cluster names in lib/envoy.sh. Set explicitly only when
# running multiple instances on the same host (which we don't).
# CONTROLLER_ID: ""
# CONTROL_PLANE_ID: ""

# Mongo
MONGODB_HOSTS: "${mongo_hosts}"
MONGODB_USERNAME: "$(settings::yq "$mongo_user")"
MONGODB_PASSWORD: "$(settings::yq "$mongo_pwd")"
MONGODB_DATABASE: "${ELCHI_MONGO_DATABASE:-elchi}"
MONGODB_SCHEME: "${ELCHI_MONGO_SCHEME:-mongodb}"
MONGODB_PORT: "${ELCHI_MONGO_PORT:-27017}"
MONGODB_REPLICASET: "${mongo_replset}"
MONGODB_TIMEOUTMS: "${ELCHI_MONGO_TIMEOUT_MS:-9000}"
MONGODB_TLS_ENABLED: "${ELCHI_MONGO_TLS_ENABLED:-false}"
MONGODB_AUTH_SOURCE: "${ELCHI_MONGO_AUTH_SOURCE:-admin}"
MONGODB_AUTH_MECHANISM: "${mongo_auth_mech}"

# The proxies' stats (VictoriaMetrics): the AI assistant's fault triage
# reads a service's error rate per minute there.
VICTORIAMETRICS_URL: "${vm_url}"

# ClickHouse — read-only access to the elchi-collector event tables.
# An empty CLICKHOUSE_URI disables the inventory_detail endpoints (503).
CLICKHOUSE_URI: "$(settings::yq "$clickhouse_uri")"
CLICKHOUSE_DATABASE: "${ELCHI_CLICKHOUSE_DATABASE:-elchi}"
CLICKHOUSE_TABLE: "${ELCHI_CLICKHOUSE_TABLE:-api_events_raw}"
CLICKHOUSE_ROLLUP_1M: "api_events_1m"
CLICKHOUSE_ROLLUP_1H: "api_events_1h"
CLICKHOUSE_ROLLUP_1D: "api_events_1d"
CLICKHOUSE_CONNECT_TIMEOUT_SEC: 5
CLICKHOUSE_QUERY_TIMEOUT_SEC: 30
CLICKHOUSE_MAX_OPEN_CONNS: 50
# The edges' ClickHouse (UI default DSN for elchi-shield / elchi-ai-gateway).
CLICKHOUSE_EDGE_HOST_PORT: "${ch_edge_host}"
CLICKHOUSE_EDGE_DATABASE: "${ELCHI_CLICKHOUSE_DATABASE:-elchi}"
CLICKHOUSE_EDGE_USER: "${ch_edge_host:+elchi_edge}"
CLICKHOUSE_EDGE_PASSWORD: "${ch_edge_pwd}"
CLICKHOUSE_EDGE_TLS: false
CLICKHOUSE_MAX_IDLE_CONNS: 20
CLICKHOUSE_CONN_MAX_LIFETIME_MIN: 60

LOGGING:
  level: ${ELCHI_LOG_LEVEL:-info}
  format: ${ELCHI_LOG_FORMAT:-text}
  output_path: stdout
# Note: backend's logger.Init() unconditionally calls SetReportCaller(true);
# there is no AppConfig field for it, so we don't render LOG_REPORTCALLER.

# ACME — preserved verbatim from Helm.
ACME:
  enabled: true
  default_environment: "production"
  default_ca_provider: "letsencrypt"

CA_PROVIDERS:
  letsencrypt:
    name: "Let's Encrypt"
    description: "Free, automated, and open Certificate Authority"
    supported: true
    requires_eab: false
    environments:
      staging:
        directory_url: "https://acme-staging-v02.api.letsencrypt.org/directory"
        rate_limits:
          certificates_per_domain: 50
          accounts_per_ip: 50
      production:
        directory_url: "https://acme-v02.api.letsencrypt.org/directory"
        rate_limits:
          certificates_per_domain: 50
          accounts_per_ip: 50
  google:
    name: "Google Trust Services"
    description: "Google Public Certificate Authority"
    supported: true
    requires_eab: true
    eab_instructions_url: "https://cloud.google.com/certificate-manager/docs/public-ca"
    environments:
      staging:
        directory_url: "https://dv.acme-v02.test-api.pki.goog/directory"
        rate_limits:
          certificates_per_account: 10000
      production:
        directory_url: "https://dv.acme-v02.api.pki.goog/directory"
        rate_limits:
          certificates_per_account: 10000
EOF
  install -m 0640 -o root -g "$ELCHI_GROUP" "${out}.tmp" "$out"
  rm -f "${out}.tmp"
}

# ----- every node's backend ------------------------------------------------
# backend::ship_config — bring secrets.env to every node, write its values into
# the backend's configuration there and restart the backend, one node after the
# other. The files are not rendered anew: the options of the install are not
# known to every caller, and a render without them would empty the address and
# the database. Needs ssh to be set up.
backend::ship_config() {
  local host root=${ELCHI_INSTALLER_ROOT:-/opt/elchi-installer}
  while IFS= read -r host <&3; do
    [ -z "$host" ] && continue
    if ssh::is_local "$host"; then
      backend::sync_from_secrets
      systemctl restart 'elchi-registry.service' 'elchi-controller.service' 'elchi-control-plane-*@*.service' 2>/dev/null || true
      continue
    fi
    # ssh::scp streams via `sudo install /dev/stdin` straight to the final
    # destination — no /tmp staging, and no secret on a command line.
    ssh::scp /etc/elchi/secrets.env "$host" /etc/elchi/secrets.env
    # Explicit `bash -c`: ssh::run_sudo's contract is ARGV. A node without a
    # registry has no such unit.
    ssh::run_sudo "$host" bash -c "set -e
chown root:root /etc/elchi/secrets.env
chmod 0600 /etc/elchi/secrets.env
. ${root}/lib/common.sh
. ${root}/lib/secrets.sh
. ${root}/lib/backend.sh
backend::sync_from_secrets
systemctl try-restart elchi-registry.service || true
systemctl restart elchi-controller.service \"elchi-control-plane-*@*.service\""
  done 3< /etc/elchi/nodes.list
}

# backend::node_current — on the node itself: does every backend service run,
# from the binary that is installed (not from the one before it, still in
# memory), and does that binary know ELCHI_XDS_AUTH, that is, identify itself?
# Says what does not. What cannot be read is not.
backend::node_current() {
  local units unit pid exe bad=0 cp=0
  units=$(systemctl list-units --all --plain --no-legend 'elchi-registry.service' 'elchi-controller.service' 'elchi-control-plane-*@*.service' | awk '{print $1}') || units=''
  for unit in $units; do
    [[ "$unit" != elchi-control-plane-* ]] || cp=1
    pid=$(systemctl show -p MainPID --value "$unit" 2>/dev/null) || pid=0
    exe=''
    if systemctl is-active --quiet "$unit" && [ "${pid:-0}" -gt 0 ]; then exe=$(readlink "${ELCHI_PROC:-/proc}/${pid}/exe") || exe=''; fi
    if [ -z "$exe" ]; then log::err "${unit} does not run"; bad=1
    elif [ ! -f "$exe" ]; then log::err "${unit} still runs the version before"; bad=1
    elif ! grep -aq ELCHI_XDS_AUTH "$exe"; then log::err "${unit} runs a version from before these modes (${exe##*/})"; bad=1; fi
  done
  case " $(printf '%s ' $units)" in *" elchi-controller.service "*) ;; *) cp=0 ;; esac
  [ "$cp" = 1 ] || { log::err "no controller or control plane is seen"; bad=1; }
  return "$bad"
}

# backend::nodes_current — backend::node_current on every node.
backend::nodes_current() {
  local host bad=0 root=${ELCHI_INSTALLER_ROOT:-/opt/elchi-installer}
  while IFS= read -r host <&3; do
    [ -z "$host" ] && continue
    if ssh::is_local "$host"; then backend::node_current
    else ssh::run_sudo "$host" bash -c ". ${root}/lib/common.sh; . ${root}/lib/backend.sh; backend::node_current"; fi \
      || { log::err "${host}: not ready for enforce"; bad=1; }
  done 3< /etc/elchi/nodes.list
  return "$bad"
}

# backend::enforce_ask — who will be refused, before anything is changed.
backend::enforce_ask() {
  local var what=''
  for var in ELCHI_SERVICE_AUTH ELCHI_AGENT_AUTH ELCHI_XDS_AUTH; do
    [ "${!var:-}" = enforce ] && [ "$(secrets::value "$var" || true)" != enforce ] || continue
    case "$var" in
      ELCHI_SERVICE_AUTH) what+=$'\n'"  services: every controller and control plane has to run a version that signs its calls (checked before it is set)" ;;
      ELCHI_AGENT_AUTH)   what+=$'\n'"  agents: every elchi-client has to be updated and connected once since; the others are cut off" ;;
      ELCHI_XDS_AUTH)     what+=$'\n'"  proxies: every Envoy has to be deployed again since the update (its bootstrap identifies it); the others get no configuration" ;;
    esac
  done
  [ -n "$what" ] || return 0
  log::warn "enforce refuses whoever does not identify itself, in every project. The UI shows how many are not ready. It needs:${what}"
  confirm "Is that so?" || die "aborted; the installation is as it was"
}

# backend::enforce_ready — may what is left for the end be set to enforce now?
backend::enforce_ready() {
  [ -n "${ELCHI_ENFORCE_LATER:-}" ] || return 0
  backend::nodes_current && return 0
  log::err "the installation is complete, but ${ELCHI_ENFORCE_LATER} is NOT set to enforce and stays as it was: not every node runs this version (named above). Give the flag again when they do"
  return 1
}

# backend::enforce_last — the last step of a run: a node of the version before
# would be refused by the first new one, so the mode waits for all of them.
backend::enforce_last() {
  [ -n "${ELCHI_ENFORCE_LATER:-}" ] || return 0
  local var
  log::step "Setting enforce: ${ELCHI_ENFORCE_LATER}"
  for var in $ELCHI_ENFORCE_LATER; do secrets::set "$var" enforce; done
  backend::ship_config
  log::ok "${ELCHI_ENFORCE_LATER}=enforce on every node"
}

# ----- back-compat aliases (some call sites still call the older names) ---
backend::render_common_env()      { backend::render_per_version_configs; }
backend::render_config_prod_yaml() { :; }   # absorbed into render_per_version_configs
