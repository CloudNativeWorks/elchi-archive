#!/usr/bin/env bash
# controller.sh — install the elchi-controller singleton on THIS node.
#
# Controller is version-agnostic: every node runs ONE controller
# instance, using `versions[0]`'s backend binary. Control-plane is the
# multi-version layer; controller is not. The registry name backend
# pods use to register themselves is therefore plain
# `<hostname>-controller` — no envoy-version suffix.
#
# Layout:
#   /etc/systemd/system/elchi-controller.service     static unit (no template)
#   /etc/elchi/<versions[0]>/controller.env          per-instance overrides

readonly CONTROLLER_UNIT=/etc/systemd/system/elchi-controller.service

controller::create_instances() {
  log::step "Installing elchi-controller (singleton per node)"

  local first_variant
  first_variant=$(awk '/^  backend_variants:/{f=1; next} f && /^    -/{print $2; exit}' "${ELCHI_ETC}/topology.full.yaml")
  [ -n "$first_variant" ] || die "no backend variants in topology"

  local bin
  bin=$(elchi_backend_binary "$first_variant")
  [ -x "$bin" ] || die "controller binary missing: $bin"

  local host=${ELCHI_NODE_HOST:?ELCHI_NODE_HOST not set}
  dirs::ensure_version "$first_variant"
  controller::_render_env "$first_variant" "$host"

  local home conf
  home=$(elchi_version_home "$first_variant")
  conf="${ELCHI_ETC}/${first_variant}"

  cat > "${CONTROLLER_UNIT}.tmp" <<EOF
[Unit]
Description=Elchi Controller (REST + gRPC API; versions[0] = ${first_variant})
Documentation=https://github.com/CloudNativeWorks/elchi-backend
# Order: network → mongod (when present) → registry → controller.
# After= alone enforces ordering; Wants= keeps the dependency loose so
# the controller still starts if registry is briefly down (its own
# Restart=on-failure / reconnect handles the catch-up). Without these,
# a clean reboot would race controller against registry start-up and
# produce a noisy retry log even though the eventual state converges.
After=network-online.target mongod.service elchi-registry.service
Wants=network-online.target elchi-registry.service
PartOf=elchi-stack.target

[Service]
Type=simple
User=${ELCHI_USER}
Group=${ELCHI_GROUP}
Environment=HOME=${home}
Environment=TZ=${ELCHI_TIMEZONE:-UTC}
EnvironmentFile=${conf}/common.env
EnvironmentFile=${conf}/controller.env
ExecStart=${bin} elchi-controller --config ${conf}/config-prod.yaml
WorkingDirectory=${home}
Restart=on-failure
RestartSec=5s
TimeoutStopSec=30s
LimitNOFILE=65536
LimitNPROC=65536
LimitMEMLOCK=64M
MemoryMax=${ELCHI_CONTROLLER_MEMORY_MAX:-2G}
CPUQuota=${ELCHI_CONTROLLER_CPU_QUOTA:-200%}

# --- Hardening ---
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${ELCHI_LIB} ${ELCHI_LOG}
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
ProtectClock=true
ProtectHostname=true
RestrictSUIDSGID=true
LockPersonality=true
RestrictRealtime=true
RestrictNamespaces=true
SystemCallArchitectures=native
ProtectKernelLogs=true
KeyringMode=private
RemoveIPC=yes
UMask=0077
LimitCORE=0
# Drop ALL capabilities — controller binds 1980/1960 (>1024).
CapabilityBoundingSet=
AmbientCapabilities=

# --- Logging ---
StandardOutput=journal
StandardError=journal
SyslogIdentifier=elchi-controller

[Install]
WantedBy=multi-user.target
EOF
  install -m 0644 -o root -g root "${CONTROLLER_UNIT}.tmp" "$CONTROLLER_UNIT"
  rm -f "${CONTROLLER_UNIT}.tmp"
  log::info "installed controller unit (versions[0]=${first_variant})"

  systemd::reload
  # config-prod.yaml is the controller's --config path-arg; fold it
  # into install_and_apply's fingerprint so a re-render bounces the
  # controller on rerun. Without this, edits to operator config
  # (cors_origins, jwt_*, log_*, etc.) write to disk but the
  # controller never sees them until manual restart.
  # ca.crt is folded in because the controller's Go runtime loads the
  # system cert pool ONCE per process: when the cluster trust anchor
  # changes (cert rotation / CA swap), refreshing the trust store on
  # disk is not enough — the running process keeps validating
  # main_address against the stale pool ("x509: certificate signed by
  # unknown authority"). A ca.crt content change bumps the fingerprint
  # → restart → fresh pool.
  # controller.env: a second node changes where the agents' gRPC listens.
  systemd::install_and_apply elchi-controller.service "${conf}/config-prod.yaml" \
    "${ELCHI_TLS}/ca.crt" "${conf}/controller.env"

  # Healthcheck — controller binds REST on 1980 and gRPC on 1960 by
  # default. Probe REST since it always answers TCP regardless of
  # backend readiness state.
  local rest_p
  rest_p=$(jq -r --arg h "$host" '.controller[$h].rest' "${ELCHI_ETC}/ports.full.json" 2>/dev/null)
  [ -n "$rest_p" ] && [ "$rest_p" != "null" ] || rest_p=$(topology::alloc_controller_port rest)
  # 90s window: controller mints its identity in mongo on first boot,
  # which races with the just-converged RS PRIMARY. Backoff retries
  # inside the binary regularly push first bind past the legacy 30s.
  if ! wait_for_tcp 127.0.0.1 "$rest_p" 90; then
    log::err "elchi-controller did not bind :${rest_p} within 90s — last 40 journal lines:"
    systemctl status elchi-controller.service --no-pager -l 2>&1 \
      | sed 's/^/    /' | tail -20 >&2 || true
    journalctl -u elchi-controller.service --no-pager -n 40 2>&1 \
      | sed 's/^/    /' >&2 || true
    die "elchi-controller startup failed (see journal output above)"
  fi
  log::ok "elchi-controller running (REST :${rest_p})"
}

# controller::_grpc_listen <host> <port> — sets grpc_listen. The agents' gRPC
# has no TLS of its own, that is the front Envoys': so only they are to reach
# it. On one node that is this node's, over loopback (lib/envoy.sh dials
# 127.0.0.1 there); on several every node's, over this node's address in the
# topology, which --firewall opens to the nodes only.
#
# An address where the installed controller answers already stays: an agent may
# dial it past the front door and be away just now, so nobody can tell from
# here. --no-direct-agents says that there is none.
controller::_grpc_listen() {
  local host=$1 port=$2 own='' addr='' nodes=1 was='' env a who
  local -a want=(127.0.0.1) stays=()
  [ ! -f "${ELCHI_ETC}/nodes.list" ] || nodes=$(grep -c . "${ELCHI_ETC}/nodes.list" || true)
  own=$(ip -o addr show 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i ~ /^inet6?$/) {sub(/\/.*/, "", $(i+1)); print $(i+1)}}') || true
  if [ "$nodes" -gt 1 ]; then
    if topology::looks_like_ip "$host"; then addr=$host
    else addr=$(getent ahosts "$host" 2>/dev/null | awk '$1 !~ /^127\.|^::1$|%/ {print $1; exit}') || true; fi
    # Behind NAT the topology's address is on no interface: listening there
    # would keep the controller from starting.
    if [ -z "$addr" ] || ! grep -qxF -- "$addr" <<<"$own"; then
      grpc_listen="0.0.0.0:${port}"
      log::warn "the agents' gRPC (port ${port}, no TLS of its own) listens on every interface: ${host} is no address of this host"
      log::warn "  let only the cluster nodes reach that port"
      return 0
    fi
    want+=("$addr")
  fi
  if [ "${ELCHI_NO_DIRECT_AGENTS:-}" != 1 ]; then
    # the newest: an upgrade writes the one of another variant
    # shellcheck disable=SC2012 # our own file names
    env=$(ls -t "${ELCHI_ETC}"/*/controller.env 2>/dev/null | head -n1) || true
    if [ -n "$env" ]; then
      was=$(sed -n 's/^CONTROLLER_GRPC_LISTEN=//p' "$env" | tail -n1)
      was=${was:-0.0.0.0:0}
    fi
    for a in ${was//,/ }; do
      a=${a%:*} a=${a#[} a=${a%]}
      case "$a" in
        ''|0.0.0.0|::|'*') stays=('*'); break ;;
      esac
      # one that this host no longer has would keep the controller from starting
      if [[ " ${want[*]} " != *" $a "* ]] && grep -qxF -- "$a" <<<"$own"; then stays+=("$a"); fi
    done
  fi
  if [ "${stays[*]-}" = '*' ]; then
    grpc_listen="0.0.0.0:${port}"
  else
    grpc_listen=''
    for a in "${want[@]}" ${stays[@]+"${stays[@]}"}; do
      case "$a" in *:*) a="[$a]" ;; esac
      grpc_listen+="${grpc_listen:+,}${a}:${port}"
    done
  fi
  [ "${#stays[@]}" -gt 0 ] || return 0
  who=$(controller::_direct_agents "$port" "${want[*]}" "$own")
  log::warn "the agents' gRPC (port ${port}, no TLS of its own) still answers on ${stays[*]/#\*/every interface}, as the installed controller does: an agent that dials it past the front door is not cut off"
  [ -z "$who" ] || log::warn "  connected to it directly now: ${who}"
  log::warn "  point such agents at the front door (port ${ELCHI_PORT:-443}); when there is none left, close it with --no-direct-agents"
}

# controller::_direct_agents <port> <addresses that go on> <this host's
# addresses> — who is connected to the port at another address. This host's
# own front Envoy may be (an older release dialed the node's address), an agent
# on this host as well: the process tells them apart.
controller::_direct_agents() {
  local port=$1 in out
  in=$(ss -Htn state established "sport = :${port}" 2>/dev/null) || { echo 'unknown (the connections cannot be listed)'; return 0; }
  out=$(ss -Htnp state established "dport = :${port}" 2>/dev/null) || out=''
  awk -v own="${3//$'\n'/ }" -v want="$2" '
    function plain(a) { gsub(/[][]/, "", a); sub(/^::ffff:/, "", a); return a }
    function bare(a) { a = plain(a); sub(/:[0-9]+$/, "", a); return a }
    BEGIN { split(own, o, " "); for (i in o) here[o[i]]; split(want, w, " "); for (i in w) goes_on[w[i]] }
    FNR == NR { if (/"envoy"/) envoy[plain($3)]; next }
    NF > 1 { p = bare($4)
      if (bare($3) in goes_on || plain($4) in envoy) next
      print p ((p in here || p ~ /^127\./) ? " (this host)" : "") }' <(printf '%s\n' "$out") <(printf '%s\n' "$in") | sort -u | paste -sd, - | sed 's/,/, /g'
}

# /etc/elchi/<variant>/controller.env — port overrides for the singleton.
# Helm's controller listens on REST 8099 + gRPC 50051 by default; we
# override to operator-allocated 1980 / 1960.
controller::_render_env() {
  local variant=$1 host=$2
  local rest_port grpc_port

  if command -v jq >/dev/null 2>&1; then
    rest_port=$(jq -r --arg h "$host" '.controller[$h].rest' "${ELCHI_ETC}/ports.full.json")
    grpc_port=$(jq -r --arg h "$host" '.controller[$h].grpc' "${ELCHI_ETC}/ports.full.json")
  fi
  [ -n "$rest_port" ] && [ "$rest_port" != "null" ] || rest_port=$(topology::alloc_controller_port rest)
  [ -n "$grpc_port" ] && [ "$grpc_port" != "null" ] || grpc_port=$(topology::alloc_controller_port grpc)

  local grpc_listen
  controller::_grpc_listen "$host" "$grpc_port"

  local out="${ELCHI_ETC}/${variant}/controller.env"
  cat > "${out}.tmp" <<EOF
# Managed by elchi-stack installer.
# Single-instance controller for variant ${variant} (versions[0]).
# Controller is version-agnostic — only ONE instance per node, so the
# default ResolveControllerID (\${hostname}-controller) is unique without
# any per-replica suffix. Operator can still set CONTROLLER_ID env to
# override (e.g., when running outside the standalone installer).
ELCHI_NODE_HOST=${host}
CONTROLLER_PORT=${rest_port}
CONTROLLER_GRPC_PORT=${grpc_port}
CONTROLLER_REST_LISTEN=0.0.0.0:${rest_port}
CONTROLLER_GRPC_LISTEN=${grpc_listen}
EOF
  install -m 0640 -o root -g "$ELCHI_GROUP" "${out}.tmp" "$out"
  rm -f "${out}.tmp"
}
