#!/usr/bin/env bash
# installed.sh — what the running stack was installed with, read from the files
# it was rendered into. Used for an installation that kept no settings, and to
# notice a run that would change what runs (lib/settings.sh).

# installed::read — needs CONFIG_DIR, SECRETS_DIR, GEN_DIR. Fails when nothing
# is installed.
installed::read() {
  local stack="${GEN_DIR}/stack.yml" conf='' core="${CONFIG_DIR}/Corefile" ui="${CONFIG_DIR}/ui-config.js" key v w n
  # A stack file of another tree (--dry-run writes one) says nothing about this.
  if grep -qF "source: ${CONFIG_DIR}/" "$stack" 2>/dev/null; then
    v=$(sed -n '/^  elchi-registry:/,/^  elchi-controller/s/.*source: \([^,]*config-prod-[^,]*\.yaml\),.*/\1/p' "$stack" | sed -n 1p)
    [ ! -f "$v" ] || conf=$v
  else stack=/nonexistent; fi
  if [ -z "$conf" ]; then
    # shellcheck disable=SC2012 # names of our own making; the newest is the last rendered
    conf=$(ls -t "$CONFIG_DIR"/config-prod-*.yaml 2>/dev/null | sed -n 1p || true)
    [ -n "$conf" ] || return 1
  fi
  _conf() { settings::take "$1" "$conf" "^$2: *\"(.*)\" *$"; }
  _core() { settings::take "$1" "$core" "^ *$2 +(.*)"; }
  # _stack <setting> <line> <if there> <if not> — by whether the stack has such a line.
  _stack() {
    if [ ! -f "$stack" ]; then SETTINGS_UNREAD+=" $1"
    elif grep -qE "$2" "$stack"; then settings::now "$1" "$3"; else settings::now "$1" "$4"; fi
  }

  _conf ELCHI_MAIN_ADDRESS ELCHI_ADDRESS; _conf ELCHI_PORT ELCHI_PORT; _conf ELCHI_TLS_ENABLED ELCHI_TLS_ENABLED
  settings::take ELCHI_IMAGE_REPO "$stack" '^ *image: *(.*)/elchi-backend:'
  _stack ELCHI_OVERLAY_MTU 'network\.driver\.mtu:' "$(sed -nE 's/.*network\.driver\.mtu: *"?([0-9]+).*/\1/p' "$stack" 2>/dev/null || true)" ''
  if [ -f /etc/sysctl.d/99-elchi.conf ]; then settings::now ELCHI_TUNE_HOST 1; else settings::now ELCHI_TUNE_HOST 0; fi

  # A third-party image of another repository was chosen; one of the installer's
  # own moves with the installer, like every version.
  for key in ENVOY:envoy MONGO:mongo CLICKHOUSE:clickhouse GRAFANA:grafana VM:victoriametrics OTEL:otel; do
    v=$(sed -nE "/^  elchi-${key#*:}(-1)?:/,/^    image:/s/^    image: *//p" "$stack" 2>/dev/null | sed -n 1p || true)
    w=ELCHI_DEFAULT_${key%:*}_IMAGE
    [ -z "$v" ] || [ "$(installed::_repo "$v")" = "$(installed::_repo "${!w}")" ] || settings::now "ELCHI_${key%:*}_IMAGE" "$v"
  done

  # Swarm knows its nodes by id, not by what --nodes called them; one node
  # without --nodes is the one that can be told.
  n=$(grep -cE '^  elchi-controller-node[0-9]+:' "$stack" 2>/dev/null || true)
  v=$(installed::_constraint elchi-controller-node1 "$stack"); w=$(installed::_constraint elchi-grafana "$stack")
  if [ "${n:-0}" = 1 ] && [ "$v" = 'node.role == manager' ]; then settings::now ELCHI_NODES ''
  else SETTINGS_UNREAD+=' ELCHI_NODES'; fi
  if [ -z "$w" ]; then SETTINGS_UNREAD+=' ELCHI_PLACEMENT_M1'
  elif [ "$w" = "$v" ]; then settings::now ELCHI_PLACEMENT_M1 ''; else settings::now ELCHI_PLACEMENT_M1 "$w"; fi

  _conf ELCHI_MONGO_HOSTS MONGODB_HOSTS
  _conf ELCHI_MONGO_DATABASE MONGODB_DATABASE; _conf ELCHI_MONGO_TIMEOUT_MS MONGODB_TIMEOUTMS; _conf ELCHI_MONGO_REPLICASET MONGODB_REPLICASET
  case "${SETTINGS_NOW[ELCHI_MONGO_HOSTS]:-}" in
    '') SETTINGS_UNREAD+=' ELCHI_MONGO_MODE' ;;
    elchi-mongo|elchi-mongo-1:*)
      unset 'SETTINGS_NOW[ELCHI_MONGO_HOSTS]'
      if [ ! -f "$stack" ] || grep -qE '^  elchi-mongo(-1)?:' "$stack"; then settings::now ELCHI_MONGO_MODE local
      else # --mongo-uri alone reached only the collector: the address is there
        settings::now ELCHI_MONGO_MODE external; settings::take ELCHI_MONGO_URI "${CONFIG_DIR}/collector.env" '^MONGO_URI=(.*)'
      fi ;;
    *)
      settings::now ELCHI_MONGO_MODE external
      for key in USERNAME PASSWORD SCHEME PORT TLS_ENABLED AUTH_SOURCE AUTH_MECHANISM; do _conf "ELCHI_MONGO_${key}" "MONGODB_${key}"; done
      settings::mongo_options "${CONFIG_DIR}/collector.env" ;;
  esac

  if v=$(grep -E '^CLICKHOUSE_URI:' "$conf"); then
    case "$v" in
      'CLICKHOUSE_URI: ""') settings::now ELCHI_INSTALL_COLLECTOR 0 ;;
      *)
        settings::now ELCHI_INSTALL_COLLECTOR 1
        settings::take ELCHI_COLLECTOR_RETENTION_DAYS "${CONFIG_DIR}/collector.env" '^RETENTION_DAYS=(.*)'
        _conf ELCHI_CLICKHOUSE_DATABASE CLICKHOUSE_DATABASE; _conf ELCHI_CLICKHOUSE_TABLE CLICKHOUSE_TABLE
        case "$v" in
          *@elchi-clickhouse:*|*@elchi-clickhouse-1:*) settings::now ELCHI_CLICKHOUSE_MODE local ;;
          *) settings::now ELCHI_CLICKHOUSE_MODE external; _conf ELCHI_CLICKHOUSE_URI CLICKHOUSE_URI ;;
        esac ;;
    esac
  else SETTINGS_UNREAD+=' ELCHI_INSTALL_COLLECTOR'; fi

  # Grafana's datasource names it in every release; the backend's file does not.
  v=$(sed -nE 's/^ *url: *"?(https?:[^" ]*)"? *$/\1/p' "${CONFIG_DIR}/grafana/datasources/datasources.yaml" 2>/dev/null | sed -n 1p || true)
  case "$v" in
    '') SETTINGS_UNREAD+=' ELCHI_VM_MODE' ;;
    http://elchi-victoriametrics:*) settings::now ELCHI_VM_MODE local; settings::take ELCHI_VM_RETENTION "$stack" '.*--retentionPeriod=([^"]+)' ;;
    *) settings::now ELCHI_VM_MODE external; settings::now ELCHI_VM_ENDPOINT "$v" ;;
  esac

  _stack ELCHI_INSTALL_GSLB '^  elchi-coredns:' 1 0
  if [ "${SETTINGS_NOW[ELCHI_INSTALL_GSLB]:-1}" = 1 ]; then
    _stack ELCHI_GSLB_PUBLISH 'published: 53,' 1 0
    settings::take ELCHI_GSLB_ZONE "$core" '^ *file /etc/coredns/zones/[^ ]+ +([^ ]+)'
    _core ELCHI_GSLB_TTL ttl; _core ELCHI_GSLB_SYNC_INTERVAL sync_interval; _core ELCHI_GSLB_TIMEOUT timeout
    settings::take ELCHI_GSLB_FORWARDERS "$core" '^ *forward \. +(.*)'
    if [ -r "$core" ]; then # these two have no line when they are not set
      settings::now ELCHI_GSLB_REGIONS "$(sed -nE 's/^ *regions +(.*)/\1/p' "$core")"
      if grep -qE '^ *tls_skip_verify' "$core"; then settings::now ELCHI_GSLB_TLS_SKIP_VERIFY 1; else settings::now ELCHI_GSLB_TLS_SKIP_VERIFY 0; fi
    fi
    if grep -qsE '^ *require_signing' "$core"; then settings::now ELCHI_GSLB_AUTH_MODE enforce; else settings::now ELCHI_GSLB_AUTH_MODE observe; fi
    v=$(sed -nE 's/^ *node_ip +(.*)/\1/p' "$core" 2>/dev/null || true)
    [ "$v" = "${SETTINGS_NOW[ELCHI_MAIN_ADDRESS]:-}" ] || settings::now ELCHI_GSLB_NODE_IP "$v"
    for key in ELCHI_GSLB_FORWARDERS ELCHI_GSLB_REGIONS; do
      # shellcheck disable=SC2086 # words to a list
      [ -z "${SETTINGS_NOW[$key]:-}" ] || settings::now "$key" "$(printf '%s\n' ${SETTINGS_NOW[$key]} | paste -sd, -)"
    done
    # The first label of the zone's contact is the mailbox.
    if settings::take ELCHI_GSLB_ADMIN_EMAIL "${CONFIG_DIR}/coredns-zones/${SETTINGS_NOW[ELCHI_GSLB_ZONE]:-none}.db" '^@ IN SOA [^ ]+ ([^ ]+)\. \('; then
      settings::now ELCHI_GSLB_ADMIN_EMAIL "${SETTINGS_NOW[ELCHI_GSLB_ADMIN_EMAIL]/./@}"
      # The zone's own default follows the zone.
      [ "${SETTINGS_NOW[ELCHI_GSLB_ADMIN_EMAIL]}" != "hostmaster@${SETTINGS_NOW[ELCHI_GSLB_ZONE]}" ] || settings::now ELCHI_GSLB_ADMIN_EMAIL ''
    fi
  fi

  _conf ELCHI_CORS_ALLOWED_ORIGINS ELCHI_CORS_ALLOWED_ORIGINS
  _conf ELCHI_JWT_ACCESS_TOKEN_DURATION ELCHI_JWT_ACCESS_TOKEN_DURATION; _conf ELCHI_JWT_REFRESH_TOKEN_DURATION ELCHI_JWT_REFRESH_TOKEN_DURATION
  # Not set by an installation from before.
  settings::now ELCHI_OUTBOUND_LOOPBACK_PORTS "$(sed -nE 's/^ELCHI_OUTBOUND_LOOPBACK_PORTS: *"(.*)" *$/\1/p' "$conf" 2>/dev/null || true)"
  v=$(sed -nE 's/^ELCHI_TRUSTED_PROXIES: *"(.*)" *$/\1/p' "$conf" 2>/dev/null || true)
  settings::now ELCHI_TRUSTED_PROXIES "$(proxies::untrusted "$v" "${SETTINGS_NOW[ELCHI_NODES]:-}")"
  settings::take ELCHI_LOG_LEVEL "$conf" '^  level: *([^ ]*)'; settings::take ELCHI_LOG_FORMAT "$conf" '^  format: *([^ ]*)'
  settings::take ELCHI_ENABLE_DEMO "$ui" '^ *ENABLE_DEMO: *(true|false)'
  settings::take ELCHI_UI_PORT "${CONFIG_DIR}/envoy.yaml" '.*address: tasks\.elchi-ui, port_value: *([0-9]+)'
  if settings::take ELCHI_UI_API_URL "$ui" '^ *API_URL: *(.*),'; then
    v=${SETTINGS_NOW[ELCHI_UI_API_URL]}
    # Installers until 2026-07 wrote the main address there: nobody's choice.
    w=https; [ "${SETTINGS_NOW[ELCHI_TLS_ENABLED]:-true}" = true ] || w=http
    w="\"${w}://${SETTINGS_NOW[ELCHI_MAIN_ADDRESS]:-}"
    case "${SETTINGS_NOW[ELCHI_PORT]:-443}" in 80|443) ;; *) w+=":${SETTINGS_NOW[ELCHI_PORT]}" ;; esac
    case "$v" in "${w}\"") settings::now ELCHI_UI_API_URL '' ;; \"*\") v=${v#\"}; settings::now ELCHI_UI_API_URL "${v%\"}" ;; *) settings::now ELCHI_UI_API_URL '' ;; esac
  fi

  for key in ELCHI_SERVICE_AUTH ELCHI_AGENT_AUTH ELCHI_XDS_AUTH; do
    v=$(cat "${SECRETS_DIR}/${key}" 2>/dev/null || true); settings::now "$key" "${v:-observe}"
  done
  # What was written between quotes.
  for key in ELCHI_MONGO_USERNAME ELCHI_MONGO_PASSWORD ELCHI_CLICKHOUSE_URI; do
    [ -z "${SETTINGS_NOW[$key]:-}" ] || settings::now "$key" "$(settings::unyq "${SETTINGS_NOW[$key]}")"
  done
  unset -f _conf _core _stack
}

# installed::_repo <image> — without its tag and digest.
installed::_repo() { local i=${1%%@*}; case "${i##*/}" in *:*) i=${i%:*} ;; esac; printf '%s' "$i"; }

# installed::_constraint <service> <stack file> — where the stack puts it.
installed::_constraint() { [ ! -f "$2" ] || sed -n "/^  $1:/,/constraints:/s/.*constraints: *\[\"\(.*\)\"\].*/\1/p" "$2" | sed -n 1p; }
