#!/usr/bin/env bash
# firewall.sh — open the cluster's required ports.
#
# Two backends are detected automatically:
#   firewalld (RHEL family default)
#   ufw       (Ubuntu/Debian, when active)
#
# When neither is present/active we WARN — the operator's
# infrastructure-level firewall (iptables/nftables/cloud SG) is then
# assumed to be doing the job, but the warning surfaces that this step
# was a no-op so a "I thought I had a host firewall" mistake doesn't go
# unnoticed.
#
# Public ports (every node):
#   ELCHI_PORT (default 443)        public HTTPS — clients hit envoy here
#
# Cluster ports (multi-VM only — Envoy on node A connects to backend on
# node B; the registry HA peer set + per-host controller / control-plane
# Envoy clusters all need cross-node connectivity to function):
#   27017                           mongo replica-set
#   1870                            registry-grpc
#   1960  + 1980                    controller (gRPC + REST)
#   1990..1990+N-1                  control-plane (one slot per variant)
#   8081, 3000, 8428                UI, Grafana, VictoriaMetrics — every
#                                   node's Envoy (and otel) reaches them
#   8053 (--gslb)                   CoreDNS notify — any controller tells
#                                   every node about a changed record
#   9009, 9181, 9234 (N≥3)          ClickHouse interserver / Keeper
# These services do not authenticate each other, so the ports are open to the
# cluster's own nodes only (firewall::_cluster_sources). Every run writes the
# node list again: a node that joined is added, one that left is dropped.
# Rules an older installer opened to everybody: firewall::_drop_wide.
#
# 9000 (ClickHouse native, multi-VM with the collector) is open to every
# source: it asks for a password, and edges write to it directly.
#
# Conditional:
#   53/tcp + 53/udp                 CoreDNS GSLB (when --gslb)
#   19000                           Envoy ClickHouse proxy — every node, any
#                                   size, when ClickHouse is local (edge hosts
#                                   write elchi-shield audit through it)
#
# The "registry binary publishes 9090" assumption baked into older
# revisions was wrong: the binary binds 1870 (ELCHI_PORT_REGISTRY_GRPC).
# Opening 9090 was a leftover from a pre-refactor port scheme.

# firewall::_manual — does the operator manage this host's firewall?
# topology::compute keeps --no-firewall in the topology.
firewall::_manual() {
  [ "${ELCHI_NO_FIREWALL:-}" = "1" ] || [ "$(topology::cluster_field firewall)" = "manual" ]
}

firewall::detect_backend() {
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
    printf 'firewalld'
  elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    printf 'ufw'
  else
    printf 'none'
  fi
}

# firewall::_variant_count — read backend variant count from topology.
# Returns 1 as a safe default when topology is missing / unreadable, so a
# fresh-install ordering glitch never produces a 0-iteration loop.
firewall::_variant_count() {
  local topo=${ELCHI_ETC:-/etc/elchi}/topology.full.yaml
  [ -f "$topo" ] || { printf '1'; return; }
  local n
  n=$(awk '
    /^  backend_variants:/ { f=1; next }
    f && /^    -/          { c++ }
    f && /^[a-zA-Z]/       { exit }
    END                    { print c+0 }
  ' "$topo")
  [ "$n" -ge 1 ] 2>/dev/null && printf '%d' "$n" || printf '1'
}

# firewall::_cluster_size — read cluster size from topology, default 1.
firewall::_cluster_size() {
  local topo=${ELCHI_ETC:-/etc/elchi}/topology.full.yaml
  [ -f "$topo" ] || { printf '1'; return; }
  local n
  n=$(awk '/^cluster:/{f=1; next} f && /^[[:space:]]+size:/{print $2; exit}' "$topo")
  [ -n "$n" ] && printf '%s' "$n" || printf '1'
}

# firewall::open — entry point. Reads topology + cluster size to decide
# which ports the host firewall should allow.
firewall::open() {
  if firewall::_manual; then
    log::info "--no-firewall (kept from the install); skipping firewall configuration"
    rm -f "$ELCHI_FW_WIDE" "$ELCHI_FW_REFUSED"
    return 0
  fi
  log::step "Opening firewall ports"
  local backend
  backend=$(firewall::detect_backend)
  log::info "firewall backend: ${backend}"
  rm -f "$ELCHI_FW_REFUSED"
  case "$backend" in
    firewalld|ufw) firewall::_open_all "$backend" ;;
    none)
      # Surfacing this as WARN, not INFO: an operator who EXPECTS host
      # firewall management (e.g. on a freshly enabled firewalld that
      # isn't yet active) will otherwise miss that elchi-stack did
      # nothing. ELCHI_NO_FIREWALL=1 is the explicit opt-out.
      log::warn "no managed firewall active on this host (firewalld / ufw both inactive)"
      log::warn "  cluster ports were NOT opened by elchi-stack — verify with your network ACL / cloud SG"
      log::warn "  pass --no-firewall to silence this warning when intentionally hand-managed"
      ;;
  esac
}

# firewall::_allow <backend> <port/proto> — for every address. The edges and
# the browsers depend on these ports: a refusal is reported like a source's.
firewall::_allow() {
  case "$1" in
    firewalld) firewall-cmd --quiet --permanent --zone=public --add-port="$2" ;;
    ufw)       ufw allow "$2" >/dev/null 2>&1 ;;
  esac || firewall::_refuse "$1 refused to open port $2"
}

# firewalld only: until the reload the permanent rules above are not live.
firewall::_reload() {
  [ "$1" != firewalld ] || firewall-cmd --quiet --reload \
    || firewall::_refuse "firewalld did not reload: the new rules are not live"
}

firewall::_open_all() {
  firewall::_allow "$1" "${ELCHI_PORT:-443}/tcp"

  # Reloads too, so the rule above goes live even when the cluster part has
  # nothing to do.
  firewall::_open_cluster "$1"

  # Envoy ClickHouse proxy — edge hosts are outside the cluster, so
  # this is opened regardless of cluster size.
  if [ -n "$(topology::clickhouse_hostnames)" ]; then
    firewall::_allow "$1" "${ELCHI_PORT_CLICKHOUSE_PROXY}/tcp"
  fi

  if [ "${ELCHI_INSTALL_GSLB:-0}" = "1" ]; then
    firewall::_allow "$1" 53/tcp
    firewall::_allow "$1" 53/udp
  fi
  firewall::_reload "$1"
}

# ----- cluster ports ------------------------------------------------------
# The firewalld service / ufw comment that marks the rules as ours; nothing
# without the mark is touched, except the old wide rules by exact port.
readonly ELCHI_FW_MARK=elchi-cluster
# The round (topology firewall_round) and the ports whose old wide rule this
# host still has to drop; the round alone once done.
readonly ELCHI_FW_WIDE=${ELCHI_LIB}/.firewall-wide
# What the last run could not let in, one line each.
readonly ELCHI_FW_REFUSED=${ELCHI_LIB}/.firewall-refused

# firewall::_refuse <what> — one rule did not go in. The run goes on, the
# other rules matter as much; firewall::settle ends it with an error.
firewall::_refuse() {
  ! grep -qsxF -- "$1" "$ELCHI_FW_REFUSED" || return 0
  log::warn "firewall: $1"
  install -d -m 0755 "$ELCHI_LIB"
  printf '%s\n' "$1" >> "$ELCHI_FW_REFUSED"
}

# firewall::_cluster_ports — what the nodes need from each other, one per line.
firewall::_cluster_ports() {
  local size
  size=$(firewall::_cluster_size)
  [ "$size" -ge 2 ] 2>/dev/null || return 0
  # mongo, registry, controller gRPC + REST, one control-plane per variant.
  printf '%s\n' 27017 1870 1960 1980
  local base=${ELCHI_PORT_CONTROL_PLANE_BASE:-1990}
  seq "$base" $(( base + $(firewall::_variant_count) - 1 ))
  # UI and Grafana behind every Envoy; VictoriaMetrics also for otel.
  printf '%s\n' 8081 3000
  [ "${ELCHI_VM_MODE:-local}" = "external" ] || printf '8428\n'
  [ "${ELCHI_INSTALL_GSLB:-0}" != "1" ] || printf '%s\n' "$ELCHI_PORT_COREDNS_WEBHOOK"
  [ "${ELCHI_INSTALL_COLLECTOR:-1}" = "1" ] || return 0
  # ClickHouse interserver + embedded Keeper in cluster mode.
  [ "$size" -lt 3 ] || printf '%s\n' 9009 9181 9234
}

# firewall::_open_edge_clickhouse <backend> — ClickHouse native, for the
# collectors on the other nodes and for the edges that write to it directly.
firewall::_open_edge_clickhouse() {
  [ "$(firewall::_cluster_size)" -ge 2 ] 2>/dev/null || return 0
  [ "${ELCHI_INSTALL_COLLECTOR:-1}" = "1" ] || return 0
  firewall::_allow "$1" 9000/tcp
}

# firewall::_cluster_sources — every address a node may call from, one per
# line in the one spelling of topology::canonical_source: the --nodes list
# (names resolved), the source addresses the nodes' routing tables pick
# (install.sh orchestrate_node_sources) and the operator's --cluster-sources.
# Fails when a node name does not resolve: the caller must not close anything
# on an incomplete list.
firewall::_cluster_sources() {
  local h ips x out=''
  while IFS= read -r h; do
    [ -n "$h" ] || continue
    if topology::looks_like_ip "$h"; then
      ips=$h
    else
      # /etc/hosts maps this node's own name to loopback on many distros; a
      # link-local address (%interface) is nobody's way to another node.
      ips=$(getent ahosts "$h" | awk '$1 !~ /^127\.|^::1$|%/ {print $1}')
      if [ -z "$ips" ] && ! getent ahosts "$h" >/dev/null 2>&1; then
        firewall::_refuse "cluster node ${h} does not resolve"
        return 1
      fi
    fi
    out+=$ips$'\n'
  done < "${ELCHI_ETC}/nodes.list"
  out+=$(csv_split "$(topology::cluster_field node_sources)")$'\n'
  out+=$(csv_split "$(topology::cluster_field cluster_sources)")
  for x in $out; do
    topology::canonical_source "$x" || firewall::_refuse "${x} is not an address"
  done | sort -u
}

# firewall::_open_cluster <backend> [drop] — the cluster ports, for the cluster.
# New rules first, old ones only after every new one is in: a failure leaves
# the host as reachable as it was and says so.
firewall::_open_cluster() {
  local backend=$1 ports sources='' stale=1 open_to=''
  # First: on a host that let only the nodes in, 9000 must not close.
  firewall::_open_edge_clickhouse "$backend"
  ports=$(firewall::_cluster_ports)
  if [ -n "$ports" ] && ! sources=$(firewall::_cluster_sources); then
    log::warn "cluster ports left as they are: the node list is incomplete"
    firewall::_reload "$backend"
    return 0
  fi
  "firewall::_cluster_${backend}" "$ports" "$sources" || {
    stale=0
    log::warn "not every cluster rule could be added — older, wider rules were kept"
  }
  [ "$stale" = 0 ] || [ "${2:-}" != drop ] || firewall::_drop_wide "$backend" "$sources"
  firewall::_reload "$backend"
  [ -z "$open_to" ] || log::info "cluster ports open to:${open_to}"
}

firewall::_rich_rule() {
  local family=ipv4
  [[ "$1" != *:* ]] || family=ipv6
  printf 'rule family="%s" source address="%s" service name="%s" accept' \
    "$family" "$1" "$ELCHI_FW_MARK"
}

# One firewalld service holds the ports, one rich rule per source admits it.
# This and its ufw twin add what they can (open_to, the caller's), and fail
# without removing anything when a rule was refused.
firewall::_cluster_firewalld() {
  local ports=$1 sources=$2 x want='' rc=0
  local -a perm=(firewall-cmd --quiet --permanent)
  if [ -n "$ports" ]; then
    # No --quiet here: firewall-cmd refuses it together with --info-*.
    firewall-cmd --permanent --info-service="$ELCHI_FW_MARK" >/dev/null 2>&1 \
      || "${perm[@]}" --new-service="$ELCHI_FW_MARK" \
      || { firewall::_refuse "firewalld takes no service ${ELCHI_FW_MARK}"; return 1; }
    for x in $ports; do
      "${perm[@]}" --service="$ELCHI_FW_MARK" --add-port="${x}/tcp" \
        || { firewall::_refuse "firewalld refused port ${x}"; rc=1; }
    done
    for x in $sources; do
      want+=$(firewall::_rich_rule "$x")$'\n'
      "${perm[@]}" --zone=public --add-rich-rule="$(firewall::_rich_rule "$x")" \
        || { firewall::_refuse "firewalld refused the rule for ${x}"; rc=1; continue; }
      open_to+=" $x"
    done
  fi
  [ "$rc" = 0 ] || return 1
  # Ours, but no longer wanted: nodes that left, ports of removed variants.
  while IFS= read -r x; do
    [[ "$x" == *"service name=\"${ELCHI_FW_MARK}\""* ]] || continue
    grep -qxF -- "$x" <<<"$want" \
      || "${perm[@]}" --zone=public --remove-rich-rule="$x" || true
  done < <(firewall-cmd --permanent --zone=public --list-rich-rules)
  for x in $(firewall-cmd --permanent --service="$ELCHI_FW_MARK" --get-ports 2>/dev/null); do
    grep -qxF -- "${x%/tcp}" <<<"$ports" \
      || "${perm[@]}" --service="$ELCHI_FW_MARK" --remove-port="$x" || true
  done
}

firewall::_port_set() { tr ',' '\n' <<<"$1" | sort | paste -sd, -; }

# One ufw rule per source, all ports in it.
firewall::_cluster_ufw() {
  local ports=$1 sources=$2 x p rule csv want='' rc=0
  local -a spec
  # ufw takes at most 15 ports in a rule; the control-plane slots are a range.
  csv=$(printf '%s\n' "$ports" | awk -v base="${ELCHI_PORT_CONTROL_PLANE_BASE:-1990}" '
    !NF { next }
    $1 >= base && $1 < base + 1000 { last = $1; next }
    { out = out sep $1; sep = "," }
    END { if (last) out = out sep (last > base ? base ":" last : base); print out }')
  for x in $sources; do
    # A host whose ufw does not manage IPv6 takes no IPv6 rule.
    [[ "$x" != *:* ]] || grep -qiE '^IPV6="?yes' /etc/default/ufw 2>/dev/null || continue
    spec=(allow from "$x" to any port "$csv" proto tcp comment "$ELCHI_FW_MARK")
    ufw "${spec[@]}" >/dev/null 2>&1 \
      || { firewall::_refuse "ufw refused the rule for ${x}"; rc=1; continue; }
    want+="from ${x} "$'\n'
    open_to+=" $x"
  done
  [ "$rc" = 0 ] || return 1
  while IFS= read -r rule; do
    [[ "$rule" == "ufw allow "*" comment '${ELCHI_FW_MARK}'" ]] || continue
    x=${rule#*from }; x="from ${x%% *} "
    p=${rule#* port }
    # Compared as a set: ufw keeps the ports in its own order.
    [ "$(firewall::_port_set "${p%% *}")" = "$(firewall::_port_set "$csv")" ] \
      && grep -qxF -- "$x" <<<"$want" && continue
    rule=${rule#ufw }
    # shellcheck disable=SC2086 # our own rule: plain words once the comment is off
    ufw delete ${rule% comment *} >/dev/null 2>&1 || true
  done < <(ufw show added 2>/dev/null)
}

# firewall::_wide_ports <backend> — which cluster ports still have the
# "<port>/tcp from anywhere" rule older installers opened, whatever the
# cluster looks like today (9090 and every variant slot included). Never the
# public port, never a port sshd answers on, not 9000. A tool that is switched
# off still shows its rules.
firewall::_wide_ports() {
  local p keep rules base=${ELCHI_PORT_CONTROL_PLANE_BASE:-1990}
  keep=" ${ELCHI_PORT:-443} ${ELCHI_SSH_PORT:-22} $( (sshd -T 2>/dev/null || true) | awk '$1 == "port" {print $2}' | paste -sd' ' -) "
  # Only the exact rule: a range that covers the port is the operator's.
  rules=$(
    if [ "$1" = firewalld ]; then firewall-cmd --permanent --zone=public --list-ports
    elif command -v ufw >/dev/null 2>&1; then ufw show added
    elif command -v firewall-offline-cmd >/dev/null 2>&1; then firewall-offline-cmd --zone=public --list-ports
    fi 2>/dev/null | sed 's/^ufw allow //' | tr ' ' '\n') || true
  for p in 1870 1960 1980 $(seq "$base" $(( base + 9 ))) 9009 9090 9181 9234 27017; do
    [[ "$keep" == *" $p "* ]] || ! grep -qxF "${p}/tcp" <<<"$rules" || printf '%s\n' "$p"
  done
}

# firewall::_note_wide <backend> — the first run of a narrowing (--firewall on
# an existing installation) lists the ports whose "from anywhere" rule has to
# go. A rule looks the same whoever wrote it, so it takes the operator's word,
# and once per round: a rule added back later stays.
firewall::_note_wide() {
  local ports round
  case "$(topology::cluster_field firewall)" in
    narrowing)
      round="# $(topology::cluster_field firewall_round)"
      [ ! -f "$ELCHI_FW_WIDE" ] || [ "$(head -n1 "$ELCHI_FW_WIDE")" != "$round" ] || return 0
      install -d -m 0755 "$ELCHI_LIB"
      { printf '%s\n' "$round"; firewall::_wide_ports "$1"; } > "$ELCHI_FW_WIDE" ;;
    legacy)
      [ "$1" != none ] || return 0
      ports=$(firewall::_wide_ports "$1" | paste -sd, -)
      [ -n "$ports" ] || return 0
      log::warn "rules an older installer opened to every address were kept (${ports//,/, }):"
      log::warn "  nothing here says whether they are yours. Rerun the upgrade with --firewall to"
      log::warn "  remove them, or with --no-firewall to manage this firewall yourself." ;;
  esac
}

# firewall::_strangers <port> <sources> — who is connected to the port and is
# not a cluster source, one address per line. Fails when it cannot tell.
firewall::_strangers() {
  local sources=$2 x out filter="sport = :$1 and not dst 127.0.0.0/8 and not dst [::1]"
  for x in $sources; do
    if [[ "$x" == *:* ]]; then
      [[ "$x" != */* ]] && x="[$x]" || x="[${x%/*}]/${x#*/}"
    fi
    filter+=" and not dst $x"
  done
  out=$(ss -Htn state established "$filter" 2>/dev/null) || return 1
  awk 'NF {a = $NF; sub(/:[0-9]+$/, "", a); gsub(/[][]|^\[?::ffff:/, "", a); print a}' <<<"$out" | sort -u
}

# firewall::_drop_wide <backend> <sources> — remove the wide rules on this
# host's list. An agent, an Envoy or a load balancer pointed straight at a
# controller or control-plane port would be cut off in silence: while one is
# connected, that port keeps its rule and stays on the list.
firewall::_drop_wide() {
  local backend=$1 sources=$2 p who left='' gone=''
  local base=${ELCHI_PORT_CONTROL_PLANE_BASE:-1990}
  [ -s "$ELCHI_FW_WIDE" ] || return 0
  if [ "$backend" = none ]; then
    left=$(firewall::_wide_ports none | grep -xFf "$ELCHI_FW_WIDE" || true)
    printf '# %s\n%s' "$(topology::cluster_field firewall_round)" "${left:+$left$'\n'}" > "$ELCHI_FW_WIDE"
    return 0
  fi
  for p in $(firewall::_wide_ports "$backend"); do
    grep -qxF "$p" "$ELCHI_FW_WIDE" || continue
    if [ "$p" = 1960 ] || { [ "$p" -ge "$base" ] && [ "$p" -lt $(( base + 10 )) ]; }; then
      who=$(firewall::_strangers "$p" "$sources") || who='(cannot list connections)'
      if [ -n "$who" ]; then
        left+=$p$'\n'
        log::warn "port ${p} stays open to every address: $(paste -sd' ' - <<<"$who") connected to it directly"
        log::warn "  point them at the front door (port ${ELCHI_PORT:-443}), or name them in --cluster-sources;"
        log::warn "  the next upgrade tries again"
        continue
      fi
    fi
    case "$backend" in
      firewalld) firewall-cmd --quiet --permanent --zone=public --remove-port="${p}/tcp" ;;
      ufw)       ufw delete allow "${p}/tcp" >/dev/null 2>&1 ;;
    esac && gone+=" $p" || true
  done
  for p in $(firewall::_wide_ports "$backend"); do
    grep -qxF "$p" "$ELCHI_FW_WIDE" && ! grep -qxF "$p" <<<"$left" || continue
    left+=$p$'\n'
    log::warn "port ${p} stays open to every address: ${backend} did not remove the rule"
  done
  [ -z "$gone" ] || log::info "no longer open to every address:${gone}"
  printf '# %s\n%s' "$(topology::cluster_field firewall_round)" "$left" > "$ELCHI_FW_WIDE"
}

# firewall::open_early — the cluster ports at the start of phase 1.
#
# The old wide rules are dropped here and only here: no service has been
# restarted yet, so whoever uses a port directly is still connected to it.
#
# The replica set is initiated BETWEEN phase 1 and phase 2, and ClickHouse's
# embedded Keeper needs its Raft quorum at the start of phase 2, while
# firewall::open only runs at the end of phase 2: without this, every member
# is up and listening but its peers cannot reach it.
firewall::open_early() {
  ! firewall::_manual || return 0
  local backend
  backend=$(firewall::detect_backend)
  rm -f "$ELCHI_FW_REFUSED"
  firewall::_note_wide "$backend"
  if [ "$backend" = none ]; then
    # Switched off: nothing to protect with, only what is left is kept true.
    firewall::_drop_wide none ''
  else
    firewall::_open_cluster "$backend" drop
  fi
}

# firewall::settle <host>... — the end of a run, on M1: what every node could
# not do. A narrowing is over ("managed") only when no node has a wide rule of
# ours left. Fails when a node refused a rule or could not be asked.
firewall::settle() {
  ! firewall::_manual || return 0
  local host out ports rc=0 left=0
  for host in "$@"; do
    out=$(ssh::run_sudo "$host" sh -c 'for f; do [ ! -f "$f" ] || sed "s|^|${f##*-}: |" "$f" || exit 1; done; echo end' \
      sh "$ELCHI_FW_WIDE" "$ELCHI_FW_REFUSED" 2>/dev/null) || out=''
    if [ "${out##*$'\n'}" != end ]; then
      log::err "${host}: its firewall result could not be read"
      rc=1; left=1
      continue
    fi
    while IFS= read -r ports; do
      [ -z "$ports" ] || { log::err "${host}: firewall: ${ports}"; rc=1; }
    done < <(sed -n 's/^refused: //p' <<<"$out")
    ports=$(sed -n 's/^wide: \([0-9]*\)$/\1/p' <<<"$out" | paste -sd' ' -)
    if [ -z "$ports" ]; then
      # No list at all: this node was never looked at.
      grep -q '^wide: #' <<<"$out" || left=1
      continue
    fi
    left=1
    log::warn "${host}: an older installer's rule still opens to every address: ${ports}"
  done
  if [ "$(topology::cluster_field firewall)" = narrowing ]; then
    if [ "$left" = 0 ]; then
      topology::set_cluster_field firewall managed
    else
      log::warn "--firewall is not finished: the next upgrade goes on with it"
    fi
  fi
  return "$rc"
}

# firewall::close — best-effort revert of the rules opened by
# firewall::open. We don't know which ports the cluster actually used at
# install time after /etc/elchi is wiped, so we close the FULL union of
# ports we have ever opened (current + legacy 9090). `--remove-port` /
# `ufw delete allow` are no-ops on missing rules, so being over-broad
# here doesn't stomp on the operator's other firewall config.
firewall::close() {
  if firewall::_manual; then
    return 0
  fi
  log::step "Closing firewall ports opened by elchi-stack"
  rm -f "$ELCHI_FW_WIDE" "$ELCHI_FW_REFUSED"
  local backend
  backend=$(firewall::detect_backend)
  case "$backend" in
    firewalld) firewall::_close_firewalld ;;
    ufw)       firewall::_close_ufw ;;
    none)      log::info "no managed firewall active — nothing to revert" ;;
  esac
}

firewall::_close_firewalld() {
  local zone=public
  firewall::_cluster_firewalld '' '' 2>/dev/null || true
  firewall-cmd --quiet --permanent --delete-service="$ELCHI_FW_MARK" 2>/dev/null || true
  local public_port=${ELCHI_PORT:-443}
  local cp_base=${ELCHI_PORT_CONTROL_PLANE_BASE:-1990}
  # Always-known fixed ports + the legacy 9090 (in case a pre-fix
  # install opened it on this host).
  local p
  for p in "${public_port}/tcp" 27017/tcp 9090/tcp 1870/tcp 1960/tcp 1980/tcp \
           9000/tcp 9009/tcp 9181/tcp 9234/tcp 19000/tcp 53/tcp 53/udp; do
    firewall-cmd --quiet --zone="$zone" --remove-port="$p" --permanent 2>/dev/null || true
  done
  # Control-plane variant slots — close a generous window so previously
  # opened slots are revoked even if the variant count shrank between
  # install and uninstall. 1990..1999 covers 10 variants, comfortably
  # more than any realistic deployment.
  local i
  for i in $(seq 0 9); do
    firewall-cmd --quiet --zone="$zone" --remove-port=$(( cp_base + i ))/tcp --permanent 2>/dev/null || true
  done
  firewall-cmd --quiet --reload 2>/dev/null || true
}

firewall::_close_ufw() {
  firewall::_cluster_ufw '' '' || true
  local public_port=${ELCHI_PORT:-443}
  local cp_base=${ELCHI_PORT_CONTROL_PLANE_BASE:-1990}
  local p
  for p in "${public_port}/tcp" 27017/tcp 9090/tcp 1870/tcp 1960/tcp 1980/tcp \
           9000/tcp 9009/tcp 9181/tcp 9234/tcp 19000/tcp 53/tcp 53/udp; do
    ufw delete allow "$p" >/dev/null 2>&1 || true
  done
  local i
  for i in $(seq 0 9); do
    ufw delete allow $(( cp_base + i ))/tcp >/dev/null 2>&1 || true
  done
}
