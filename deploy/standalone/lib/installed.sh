#!/usr/bin/env bash
# installed.sh — what the installation on this node (M1) runs with, read from
# the files it was rendered into. Used for an installation that kept no
# settings, and to notice a run that would change what runs (lib/settings.sh).

# installed::read <etc dir> [<unit dir>] — fails when nothing is installed.
installed::read() {
  local etc=$1 units=${2:-/etc/systemd/system} topo="$1/topology.full.yaml" conf key v
  # The controller's variant is the first one.
  v=$(sed -nE '/^  backend_variants:/{n;s/^    - *([^ ]+).*/\1/p;}' "$topo" 2>/dev/null || true)
  conf="${etc}/${v:-none}/config-prod.yaml"
  if [ ! -f "$conf" ]; then
    for conf in "${etc}"/*/config-prod.yaml; do break; done
    [ -f "$topo" ] || [ -f "$conf" ] || return 1
  fi
  _topo() { settings::take "$1" "$topo" "^  $2: *([^ ]*)"; }
  _conf() { settings::take "$1" "$conf" "^$2: *\"(.*)\" *$"; }

  v=$(paste -sd, - < "${etc}/nodes.list" 2>/dev/null || true)
  if [ -n "$v" ]; then settings::now ELCHI_NODES "$v"; else SETTINGS_UNREAD+=' ELCHI_NODES'; fi
  _topo ELCHI_MAIN_ADDRESS main_address; _topo ELCHI_PORT port; _topo ELCHI_HOSTNAMES hostnames
  _conf ELCHI_TLS_ENABLED ELCHI_TLS_ENABLED
  settings::take ELCHI_TIMEZONE "${units}/elchi-controller.service" '^Environment=TZ=([^ ]*)'

  _topo ELCHI_MONGO_MODE mongo_mode
  _conf ELCHI_MONGO_DATABASE MONGODB_DATABASE; _conf ELCHI_MONGO_TIMEOUT_MS MONGODB_TIMEOUTMS
  if [ "${SETTINGS_NOW[ELCHI_MONGO_MODE]:-}" = external ]; then
    for key in HOSTS USERNAME PASSWORD SCHEME PORT REPLICASET TLS_ENABLED AUTH_SOURCE AUTH_MECHANISM; do
      _conf "ELCHI_MONGO_${key}" "MONGODB_${key}"
    done
    settings::mongo_options "${etc}/collector.env"
  else
    # Only a node that is added gets the version from here; the others keep theirs.
    v=$(mongod --version 2>/dev/null | sed -nE 's/^db version v([0-9]+\.[0-9]+).*/\1/p' || true)
    [ -z "$v" ] || [ "$v" = 8.0 ] || settings::now ELCHI_MONGO_VERSION "$v"
  fi

  _topo ELCHI_VM_MODE vm_mode
  if [ "${SETTINGS_NOW[ELCHI_VM_MODE]:-}" = external ]; then _topo ELCHI_VM_ENDPOINT vm_endpoint
  else
    settings::take ELCHI_VM_RETENTION "${units}/elchi-victoriametrics.service" '.*-retentionPeriod=([^ ]+)'
    settings::take ELCHI_VM_DATA_DIR "${units}/elchi-victoriametrics.service" '.*-storageDataPath=([^ ]+)'
  fi

  _topo ELCHI_INSTALL_COLLECTOR install_collector; _topo ELCHI_CLICKHOUSE_MODE clickhouse_mode
  if [ "${SETTINGS_NOW[ELCHI_INSTALL_COLLECTOR]:-1}" != 0 ]; then
    settings::take ELCHI_COLLECTOR_RETENTION_DAYS "${etc}/collector.env" '^RETENTION_DAYS=(.*)'
    _conf ELCHI_CLICKHOUSE_DATABASE CLICKHOUSE_DATABASE; _conf ELCHI_CLICKHOUSE_TABLE CLICKHOUSE_TABLE
    if [ "${SETTINGS_NOW[ELCHI_CLICKHOUSE_MODE]:-}" = external ]; then _conf ELCHI_CLICKHOUSE_URI CLICKHOUSE_URI
    else settings::take ELCHI_CLICKHOUSE_USERNAME "$conf" '^CLICKHOUSE_URI: *"clickhouse://([^:]*):'; fi
  fi
  settings::take ELCHI_GRAFANA_ALLOW_PLUGINS "${etc}/config/grafana/grafana.ini" '^allow_loading_unsigned_plugins *= *(.*)'

  _topo ELCHI_INSTALL_GSLB install_gslb
  for key in ZONE ADMIN_EMAIL NAMESERVERS REGIONS TLS_SKIP_VERIFY TTL SYNC_INTERVAL TIMEOUT STATIC_RECORDS FORWARDERS; do
    _topo "ELCHI_GSLB_${key}" "gslb_${key,,}"
  done
  if grep -qsE '^ *require_signing' "${etc}/config/coredns/Corefile"; then settings::now ELCHI_GSLB_AUTH_MODE enforce; else settings::now ELCHI_GSLB_AUTH_MODE observe; fi
  _topo ELCHI_CORS_ALLOWED_ORIGINS cors_origins
  _topo ELCHI_JWT_ACCESS_TOKEN_DURATION jwt_access_duration; _topo ELCHI_JWT_REFRESH_TOKEN_DURATION jwt_refresh_duration
  # Not set by an installation from before.
  settings::now ELCHI_OUTBOUND_LOOPBACK_PORTS "$(sed -nE 's/^ELCHI_OUTBOUND_LOOPBACK_PORTS: *"(.*)" *$/\1/p' "$conf" 2>/dev/null || true)"
  v=$(sed -nE 's/^ELCHI_TRUSTED_PROXIES: *"(.*)" *$/\1/p' "$conf" 2>/dev/null || true)
  settings::now ELCHI_TRUSTED_PROXIES "$(proxies::untrusted "$v" "${SETTINGS_NOW[ELCHI_NODES]:-}")"
  _topo ELCHI_ENABLE_DEMO enable_demo; _topo ELCHI_LOG_LEVEL log_level; _topo ELCHI_LOG_FORMAT log_format

  for key in ELCHI_SERVICE_AUTH ELCHI_AGENT_AUTH ELCHI_XDS_AUTH; do
    v=$(sed -n "s/^${key}=//p" "${etc}/secrets.env" 2>/dev/null | sed -n '$p' || true)
    settings::now "$key" "${v:-observe}"
  done
  # What was written between quotes.
  for key in ELCHI_MONGO_USERNAME ELCHI_MONGO_PASSWORD ELCHI_CLICKHOUSE_URI; do
    [ -z "${SETTINGS_NOW[$key]:-}" ] || settings::now "$key" "$(settings::unyq "${SETTINGS_NOW[$key]}")"
  done
  unset -f _topo _conf
}
