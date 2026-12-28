#!/usr/bin/env bash
# victoriametrics.sh — install VictoriaMetrics single-node from upstream
# release tarball. Runs only on M1 (per topology). Provides the TSDB that
# OTel writes to and Grafana queries.

# VictoriaMetrics version: the default lives in lib/versions.sh
# (ELCHI_DEFAULT_VM_VERSION) and reaches here as ELCHI_VM_VERSION,
# which install.sh sets + exports.
readonly VM_BIN=/opt/elchi/bin/victoria-metrics-prod
readonly VM_UNIT=/etc/systemd/system/elchi-victoriametrics.service
# Data directory — operator-overridable via --vm-data-dir. Default
# preserves the path our older installs used.
VM_DATA=${ELCHI_VM_DATA_DIR:-/var/lib/elchi/victoriametrics}

# victoriametrics::url — VictoriaMetrics' base URL as THIS node reaches it:
# --vm=external → the operator's endpoint; --vm=local → it lives on M1: M1
# uses loopback, M2/M3 M1's hostname (lib/hosts.sh's managed block). The
# OTel exporter, Grafana's datasource and the backend's VICTORIAMETRICS_URL
# (the AI assistant's fault triage reads the proxies' stats there) use it.
victoriametrics::url() {
  if [ "${ELCHI_VM_MODE:-local}" = "external" ]; then
    [ -n "${ELCHI_VM_ENDPOINT:-}" ] || die "--vm=external requires --vm-endpoint=..."
    if [[ "$ELCHI_VM_ENDPOINT" == *://* ]]; then printf '%s' "${ELCHI_VM_ENDPOINT%/}"
    else printf 'http://%s' "${ELCHI_VM_ENDPOINT%/}"; fi
    return
  fi
  local vm_host=127.0.0.1
  if [ "${ELCHI_NODE_INDEX:-1}" != "1" ]; then
    vm_host=$(awk '/^  - index: 1$/{f=1; next} f && /^    host:/{print $2; exit}' \
      "${ELCHI_ETC}/topology.full.yaml" 2>/dev/null)
    [ -n "$vm_host" ] || die "could not resolve M1 host from topology.full.yaml for VictoriaMetrics"
  fi
  printf 'http://%s:%s' "$vm_host" "$ELCHI_PORT_VICTORIAMETRICS"
}

victoriametrics::setup() {
  if [ "${ELCHI_VM_MODE:-local}" = "external" ]; then
    log::info "VictoriaMetrics: external endpoint configured (${ELCHI_VM_ENDPOINT}); skipping local install"
    return 0
  fi
  log::step "Installing VictoriaMetrics (single-node)"

  local v=${ELCHI_VM_VERSION:?ELCHI_VM_VERSION not set (install.sh sources lib/versions.sh)}
  v=${v#v}  # strip leading v if present

  VM_DATA=${ELCHI_VM_DATA_DIR:-/var/lib/elchi/victoriametrics}
  install -d -m 0750 -o "$ELCHI_USER" -g "$ELCHI_GROUP" "$VM_DATA"

  if [ ! -x "$VM_BIN" ]; then
    local url="https://github.com/VictoriaMetrics/VictoriaMetrics/releases/download/v${v}/victoria-metrics-linux-${ELCHI_ARCH}-v${v}.tar.gz"
    url=$(binary::mirror "$url")
    local tmp
    tmp=$(mktemp -d)
    log::info "downloading VictoriaMetrics ${v}"
    retry 3 5 curl -fL --retry 3 --retry-delay 2 -o "${tmp}/vm.tar.gz" "$url" \
      || { rm -rf "$tmp"; die "VictoriaMetrics download failed: $url"; }
    binary::check_mirrored "$url" "${tmp}/vm.tar.gz" \
      || { rm -rf "$tmp"; die "sha256 mismatch: $url"; }
    tar -xzf "${tmp}/vm.tar.gz" -C "$tmp" || { rm -rf "$tmp"; die "VM tarball extract failed"; }
    install -m 0755 -o root -g root "${tmp}/victoria-metrics-prod" "${VM_BIN}.new"
    mv -f "${VM_BIN}.new" "$VM_BIN"
    rm -rf "$tmp"
    log::ok "installed ${VM_BIN}"
  fi

  cat > "${VM_UNIT}.tmp" <<EOF
[Unit]
Description=elchi VictoriaMetrics single-node
Documentation=https://docs.victoriametrics.com/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${ELCHI_USER}
Group=${ELCHI_GROUP}
Environment=TZ=${ELCHI_TIMEZONE:-UTC}
ExecStart=${VM_BIN} \\
  -storageDataPath=${VM_DATA} \\
  -retentionPeriod=${ELCHI_VM_RETENTION:-15d} \\
  -httpListenAddr=0.0.0.0:${ELCHI_PORT_VICTORIAMETRICS}
Restart=on-failure
RestartSec=5s
LimitNOFILE=65536
LimitNPROC=65536
LimitCORE=0
MemoryMax=${ELCHI_VM_MEMORY_MAX:-2G}
CPUQuota=${ELCHI_VM_CPU_QUOTA:-100%}
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${VM_DATA}
PrivateTmp=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
ProtectClock=true
ProtectKernelLogs=true
ProtectHostname=true
ProtectProc=invisible
ProcSubset=pid
RestrictSUIDSGID=true
LockPersonality=true
RestrictRealtime=true
RestrictNamespaces=true
SystemCallArchitectures=native
KeyringMode=private
RemoveIPC=yes
UMask=0077
CapabilityBoundingSet=
AmbientCapabilities=
StandardOutput=journal
StandardError=journal
SyslogIdentifier=elchi-victoriametrics

[Install]
WantedBy=multi-user.target
EOF
  install -m 0644 -o root -g root "${VM_UNIT}.tmp" "$VM_UNIT"
  rm -f "${VM_UNIT}.tmp"
  systemd::reload
  systemd::install_and_apply elchi-victoriametrics.service
  wait_for_tcp 127.0.0.1 "$ELCHI_PORT_VICTORIAMETRICS" 30 \
    || die "VictoriaMetrics did not come up on :${ELCHI_PORT_VICTORIAMETRICS}"
  log::ok "VictoriaMetrics running on :${ELCHI_PORT_VICTORIAMETRICS}"
}
