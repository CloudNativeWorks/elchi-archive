#!/usr/bin/env bash
# settings.sh — what the operator chose stays chosen. A run writes its settings
# down; the next one (a re-run, an upgrade, a new node) takes from there what
# it is not given, instead of the installer's default. A flag or a variable of
# this run always wins, an empty one too: that is the way back to the default.
# Versions are not among them: moving those is what an upgrade is for.
#
# Without that file (an earlier installer) the settings are read from what is
# installed (lib/installed.sh); what cannot be read stops the run and is asked
# for. Neither way does a default silently take the place of a setting.
#
# The same file is in deploy/standalone/lib and deploy/docker/lib, each of which
# has to work alone; tools/edge-test.sh compares the two. The installer names
# its settings in SETTINGS_KEPT. The file holds credentials (an external
# database's address): root only. No log library yet when this runs.

# What installed::read found (setting -> value; an empty one is a found one),
# and the settings it could not read.
declare -gA SETTINGS_NOW=()
SETTINGS_UNREAD=''
SETTINGS_GIVEN=' '   # given by this run, by flag or variable
SETTINGS_END='# end of the settings'
# The parts of the one address of the database.
SETTINGS_MONGO='URI HOSTS USERNAME PASSWORD DATABASE SCHEME PORT REPLICASET TLS_ENABLED AUTH_SOURCE AUTH_MECHANISM'

settings::fail() { printf 'fatal: %s\n' "$1" >&2; return 1; }

# settings::put <file> <text> — write it beside, to the disk, compare it, and
# only then move it in. On a full disk the file of before stays as it is.
settings::put() {
  local file=$1 text=$2 got=''
  rm -f "${file}.tmp" 2>/dev/null
  if ( umask 077; printf '%s' "$text" > "${file}.tmp" ) 2>/dev/null \
     && sync "${file}.tmp" 2>/dev/null \
     && got=$(cat "${file}.tmp" && echo x) && [ "$got" = "${text}x" ] \
     && mv -f "${file}.tmp" "$file"; then return 0; fi
  rm -f "${file}.tmp" 2>/dev/null
  settings::fail "${file} could not be written (is the disk full?); it is as it was"
}

# settings::save <file> — the settings of this run, as they are now.
settings::save() {
  local key text="# Written by the installer: the settings of the last run, kept for the next."$'\n'
  for key in $SETTINGS_KEPT; do
    case "${!key:-}" in *$'\n'*) settings::fail "${key} holds a line break"; return 1 ;; esac
    [ -z "${!key:-}" ] || text+="${key}=${!key}"$'\n'
  done
  settings::put "$1" "${text}${SETTINGS_END}"$'\n'
}

# settings::now <setting> <value> / settings::take <setting> <file> <pattern> —
# for installed::read. The pattern's first group is the value; a file or a line
# that is not there leaves the setting unread.
settings::now() { SETTINGS_NOW[$1]=$2; }
settings::take() {
  local v=''
  [ ! -r "$2" ] || v=$(sed -nE "s~${3}.*~=\\1~p" "$2" | sed -n 1p)
  if [ -n "$v" ]; then SETTINGS_NOW[$1]=${v#=}; else SETTINGS_UNREAD+=" $1"; return 1; fi
}

# proxies::check — the two lists about addresses; the controller does not start
# with one it cannot read.
proxies::check() {
  [[ "${ELCHI_OUTBOUND_LOOPBACK_PORTS:-}" =~ ^[0-9,\ ]*$ ]] || { echo "--outbound-loopback-ports: a comma separated list of ports, not '${ELCHI_OUTBOUND_LOOPBACK_PORTS}'" >&2; exit 1; }
  [[ "${ELCHI_TRUSTED_PROXIES:-}" =~ ^(auto|none|[0-9A-Fa-f.:/]+|[,\ ])*$ ]] || { echo "--trusted-proxies: a comma separated list of addresses and networks, auto or none, not '${ELCHI_TRUSTED_PROXIES}'" >&2; exit 1; }
}
# gslb::check — --gslb-auth=. A CoreDNS that does not know require_signing (up
# to v0.1.4) would not start with it.
gslb::check() {
  local v=${ELCHI_COREDNS_VERSION#v}
  case "$ELCHI_GSLB_AUTH_MODE" in
    observe) return 0 ;;
    enforce) ;;
    *) echo "--gslb-auth is '${ELCHI_GSLB_AUTH_MODE}': use observe or enforce" >&2; exit 1 ;;
  esac
  [ "${ELCHI_INSTALL_GSLB:-1}" = 1 ] && [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
  [ "$(printf '%s\n' "$v" 0.1.4 | sort -V | tail -n1)" != 0.1.4 ] \
    || { echo "--gslb-auth=enforce needs a CoreDNS newer than v0.1.4, this run installs v${v}, which would not start with it: give --coredns-version= too, or --gslb-auth=observe" >&2; exit 1; }
}
# proxies::trusted <nodes, comma separated> — the setting, and with auto in it
# every node: each one's front door serves every controller, and a node may have
# a public address.
proxies::trusted() {
  local t=${ELCHI_TRUSTED_PROXIES:-auto} n; t=${t// /}
  case ",$t," in *,auto,*) for n in ${1//,/ }; do [[ "$n" =~ ^[0-9.]+$|: ]] && t+=",$n"; done ;; esac
  printf '%s' "$t"
}
# proxies::untrusted <rendered> <nodes> — the setting proxies::trusted was given.
proxies::untrusted() {
  local n out=''
  case ",$1," in *,auto,*) ;; *) printf '%s' "${1:-auto}"; return 0 ;; esac
  for n in ${1//,/ }; do case ",${2// /}," in *",$n,"*) ;; *) out+="${out:+,}$n" ;; esac; done
  printf '%s' "$out"
}

# settings::mongo_options <file> — for installed::read, after the parts of the
# database: from the collector's address in <file>, only the options that have
# no part of their own. Installers before this one wrote the login into it as it
# was typed, so nothing before the last ? can be taken apart.
settings::mongo_options() {
  local v opt list='' IFS='&'
  [ -r "$1" ] || return 0
  v=$(sed -n 's/^MONGO_URI=//p' "$1" | sed -n 1p)
  case "$v" in *\?*) v=${v##*\?} ;; *) v='' ;; esac
  for opt in $v; do
    [[ "$opt" =~ ^[A-Za-z]+=[A-Za-z0-9._:,%-]+$ ]] || continue
    case "${opt,,}" in replicaset=*|authsource=*|authmechanism=*|tls=*|ssl=*) ;; *) list+="${list:+&}${opt}" ;; esac
  done
  [ -z "$list" ] || settings::now ELCHI_MONGO_URI "${SETTINGS_NOW[ELCHI_MONGO_SCHEME]:-mongodb}://${SETTINGS_NOW[ELCHI_MONGO_HOSTS]:-}/?${list}"
}

# settings::load <file> — after the flags, before the defaults.
settings::load() {
  local file=$1 line key last='' left='' new=0
  local -A kept=()
  for key in $SETTINGS_KEPT; do [ -z "${!key+x}" ] || SETTINGS_GIVEN+="${key} "; done
  if [ -e "$file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      last=$line; key=${line%%=*}
      case " ${SETTINGS_KEPT} " in *" ${key} "*) kept[$key]=${line#*=} ;; esac
    done < "$file" || { settings::fail "${file} cannot be read"; return 1; }
    [ "$last" = "$SETTINGS_END" ] || {
      settings::fail "${file} is not complete (its last line is missing), so nobody knows what it lacks. Put a copy of it back, or remove it: the settings are then read from the installation"
      return 1; }
  else
    for key in "${!SETTINGS_NOW[@]}"; do kept[$key]=${SETTINGS_NOW[$key]}; done
    left=$SETTINGS_UNREAD
    # TLS that is as the port alone would have it was not chosen: it goes on
    # following the port.
    if [ "${SETTINGS_TLS_BY_PORT:-0}" = 1 ]; then
      case "${kept[ELCHI_PORT]:-}:${kept[ELCHI_TLS_ENABLED]:-}" in
        80:false) unset 'kept[ELCHI_TLS_ENABLED]' ;;
        80:*|:*) ;;
        *:true) unset 'kept[ELCHI_TLS_ENABLED]' ;;
      esac
    fi
  fi

  # The database is one address: a new one takes no part of the one before.
  if [ -n "${ELCHI_MONGO_URI:-}" ] && [ "$ELCHI_MONGO_URI" != "${kept[ELCHI_MONGO_URI]:-}" ]; then new=1
  elif [ -n "${ELCHI_MONGO_HOSTS:-}" ] && [ "$ELCHI_MONGO_HOSTS" != "${kept[ELCHI_MONGO_HOSTS]:-}" ]; then new=1
  elif [ -n "${ELCHI_MONGO_MODE:-}" ] && [ "$ELCHI_MONGO_MODE" != "${kept[ELCHI_MONGO_MODE]:-local}" ]; then new=1; fi
  if [ "$new" = 1 ]; then
    # shellcheck disable=SC2086 # one word per part
    for key in MODE $SETTINGS_MONGO; do unset "kept[ELCHI_MONGO_${key}]"; left=" ${left} "; left=${left/ ELCHI_MONGO_${key} / }; done
  fi

  line=''
  for key in $left; do [ -n "${!key+x}" ] || line+=$'\n'"  $(settings::name "$key")"; done
  [ -z "$line" ] || {
    settings::fail "this installation's settings are not on record, and these could not be read back from it. Give each as it is now (a variable goes before the command: sudo NAME=value bash …):${line}"
    return 1; }
  for key in $SETTINGS_KEPT; do
    [ -z "${kept[$key]:-}" ] || [ -n "${!key+x}" ] || export "${key}=${kept[$key]}"
  done
}

# settings::name <setting> — how to say it: the variable, and the flag if any.
settings::name() {
  local f
  case "$1" in
    ELCHI_*_AUTH) f='' ;;
    ELCHI_INSTALL_GSLB) f='--gslb | --no-gslb' ;;
    ELCHI_INSTALL_COLLECTOR) f='--collector | --no-collector' ;;
    ELCHI_ENABLE_DEMO) f='--enable-demo | --no-demo' ;;
    ELCHI_*_MODE) f=${1#ELCHI_}; f="--${f%_MODE}=" ;;
    ELCHI_MONGO_TLS_ENABLED) f='--mongo-tls=' ;;
    ELCHI_CORS_ALLOWED_ORIGINS) f='--cors-origins=' ;;
    ELCHI_JWT_*_TOKEN_DURATION) f=${1#ELCHI_JWT_}; f="--jwt-${f%_TOKEN_DURATION}-duration=" ;;
    ELCHI_GRAFANA_ALLOW_PLUGINS) f='--grafana-allow-plugin=' ;;
    *) f="--${1#ELCHI_}=" ;;
  esac
  f=${f,,}; f=${f//_/-}
  case " ${SETTINGS_NO_FLAG:-} " in *" $1 "*) f='' ;; esac
  printf '%s=%s' "$1" "${f:+   (install.sh ${f})}"
}

settings::_unpct() { # settings::_unpct <text> — percent-decoded, in $REPLY
  [[ "$1" =~ ^([^%]|%[0-9A-Fa-f][0-9A-Fa-f])*$ ]] || return 1
  REPLY=${1//\\/\\\\}; printf -v REPLY '%b' "${REPLY//%/\\x}"
}
settings::_pct() { # settings::_pct <text> — percent-encoded
  local LC_ALL=C i c n
  for (( i = 0; i < ${#1}; i++ )); do
    c=${1:i:1}
    case "$c" in
      [A-Za-z0-9._~-]) printf '%s' "$c" ;;
      *) printf -v n '%d' "'$c"; printf '%%%02X' $(( n & 255 )) ;;
    esac
  done
}

# settings::mongo — the database this run uses, all of it, in ELCHI_MONGO_*.
# What --mongo-uri= names fills what no flag of its own names.
settings::mongo() {
  local uri=${ELCHI_MONGO_URI:-} scheme='' part v key val rest creds='' path='' query='' IFS=' '
  _part() { local n=ELCHI_MONGO_$1; [ -n "${!n:-}" ] || [ -z "$2" ] || export "$n=$2"; }
  if [ -z "${ELCHI_MONGO_MODE:-}" ]; then
    if [ -n "${uri}${ELCHI_MONGO_HOSTS:-}" ]; then export ELCHI_MONGO_MODE=external; else export ELCHI_MONGO_MODE=local; fi
  fi
  case "$ELCHI_MONGO_MODE" in
    local)
      [ -z "${uri}${ELCHI_MONGO_HOSTS:-}" ] \
        || { settings::fail "--mongo=local and the address of another database (--mongo-uri, --mongo-hosts): give one of the two"; return 1; } ;;
    external)
      if [ -n "$uri" ]; then
        case "$uri" in
          mongodb://*) scheme=mongodb ;;
          mongodb+srv://*) scheme=mongodb+srv ;;
          *) settings::fail "--mongo-uri must start with mongodb:// or mongodb+srv://"; return 1 ;;
        esac
        rest=${uri#*://}
        case "$rest" in *\?*) query=${rest#*\?}; rest=${rest%%\?*} ;; esac
        case "$rest" in */*) path=${rest#*/}; rest=${rest%%/*} ;; esac
        case "$rest" in *@*) creds=${rest%@*}; rest=${rest##*@} ;; esac
        for part in USERNAME PASSWORD DATABASE; do
          case "$part" in
            USERNAME) v=${creds%%:*} ;;
            PASSWORD) v=''; case "$creds" in *:*) v=${creds#*:} ;; esac ;;
            DATABASE) v=$path ;;
          esac
          settings::_unpct "$v" || { settings::fail "--mongo-uri: a % in it is not followed by two hex digits (write % as %25)"; return 1; }
          _part "$part" "$REPLY"
        done
        _part SCHEME "$scheme"; _part HOSTS "$rest"
        IFS='&'
        for v in $query; do
          key=${v%%=*}; settings::_unpct "${v#*=}" || { settings::fail "--mongo-uri: the value of ${key} is not percent-encoded"; return 1; }
          val=$REPLY
          case "${key,,}" in
            replicaset) _part REPLICASET "$val" ;;
            authsource) _part AUTH_SOURCE "$val" ;;
            authmechanism) _part AUTH_MECHANISM "$val" ;;
            tls|ssl) _part TLS_ENABLED "$val" ;;
          esac
        done
        IFS=' '
        # As every MongoDB driver reads such an address.
        [ "$scheme" != mongodb+srv ] || { _part TLS_ENABLED true; _part AUTH_SOURCE admin; }
        settings::_unpct "$path"; _part AUTH_SOURCE "$REPLY"
      fi
      [ -n "${ELCHI_MONGO_HOSTS:-}" ] || { settings::fail "--mongo=external needs --mongo-uri or --mongo-hosts"; return 1; } ;;
    *) settings::fail "--mongo is '${ELCHI_MONGO_MODE}': use local or external"; return 1 ;;
  esac
  _part SCHEME mongodb; _part PORT 27017; _part DATABASE elchi; _part TLS_ENABLED false; _part AUTH_SOURCE admin
  case "$ELCHI_MONGO_TLS_ENABLED" in true|false) ;; *) settings::fail "--mongo-tls (tls= in the address) is '${ELCHI_MONGO_TLS_ENABLED}': use true or false"; return 1 ;; esac
  unset -f _part
}

# settings::mongo_uri <user> <password> <hosts> <replica set> — the address for
# who takes one (elchi-collector). The backend is given the parts: the two are
# the same database because both come from them. Options that have no part of
# their own (readPreference, ...) are carried over from --mongo-uri.
settings::mongo_uri() {
  local user=$1 pwd=$2 hosts=$3 set=$4 list='' h out scheme=${ELCHI_MONGO_SCHEME:-mongodb} tls=${ELCHI_MONGO_TLS_ENABLED:-false} IFS=','
  if [ "$scheme" != mongodb+srv ]; then
    for h in $hosts; do
      h=${h// /}; case "$h" in '') continue ;; *:*) ;; *) h+=":${ELCHI_MONGO_PORT:-27017}" ;; esac
      list+="${list:+,}${h}"
    done
    hosts=$list
  fi
  out="${scheme}://"
  [ -z "$user" ] || [ -z "$pwd" ] || out+="$(settings::_pct "$user"):$(settings::_pct "$pwd")@"
  out+="${hosts}/?authSource=$(settings::_pct "${ELCHI_MONGO_AUTH_SOURCE:-admin}")"
  [ -z "$set" ] || out+="&replicaSet=$(settings::_pct "$set")"
  if [ "$tls" = true ] || [ "$scheme" = mongodb+srv ]; then out+="&tls=${tls}"; fi
  if [ "${ELCHI_MONGO_MODE:-local}" = external ]; then
    [ -z "${ELCHI_MONGO_AUTH_MECHANISM:-}" ] || out+="&authMechanism=$(settings::_pct "$ELCHI_MONGO_AUTH_MECHANISM")"
    case "${ELCHI_MONGO_URI:-}" in *\?*)
      IFS='&'
      for h in ${ELCHI_MONGO_URI#*\?}; do
        case "${h,,}" in ''|replicaset=*|authsource=*|authmechanism=*|tls=*|ssl=*) ;; *) out+="&$h" ;; esac
      done ;;
    esac
  fi
  printf '%s' "$out"
}

# settings::yq <text> — for between double quotes in YAML.
settings::yq() { local v=${1//\\/\\\\}; printf '%s' "${v//\"/\\\"}"; }
settings::unyq() { local v=${1//\\\"/\"}; printf '%s' "${v//\\\\/\\}"; }

# settings::changes — after the defaults: what this run makes different from
# what runs now. Said aloud when this run asked for it; when it did not (the
# record is another's, the last run did not finish), the run stops.
SETTINGS_WATCHED="ELCHI_NODES ELCHI_MAIN_ADDRESS ELCHI_PORT ELCHI_MONGO_MODE ELCHI_MONGO_HOSTS ELCHI_MONGO_SCHEME ELCHI_MONGO_DATABASE ELCHI_MONGO_TLS_ENABLED
  ELCHI_MONGO_AUTH_SOURCE ELCHI_MONGO_USERNAME ELCHI_TLS_ENABLED ELCHI_INSTALL_GSLB ELCHI_GSLB_ZONE
  ELCHI_INSTALL_COLLECTOR ELCHI_CLICKHOUSE_MODE ELCHI_CLICKHOUSE_URI ELCHI_CLICKHOUSE_DATABASE ELCHI_VM_MODE ELCHI_VM_ENDPOINT
  ELCHI_GSLB_AUTH_MODE ELCHI_SERVICE_AUTH ELCHI_AGENT_AUTH ELCHI_XDS_AUTH"
settings::changes() {
  local key now new asked mongo=0 same=0 said='' silent=''
  # shellcheck disable=SC2086 # one word per part
  for key in MODE $SETTINGS_MONGO; do case "$SETTINGS_GIVEN" in *" ELCHI_MONGO_${key} "*) mongo=1 ;; esac; done
  [ "${SETTINGS_NOW[ELCHI_MONGO_HOSTS]:-}" != "${ELCHI_MONGO_HOSTS:-}" ] || same=1
  for key in $SETTINGS_WATCHED; do
    [ -n "${SETTINGS_NOW[$key]+x}" ] || continue
    now=${SETTINGS_NOW[$key]}; new=${!key:-}
    [ "$key" != ELCHI_NODES ] || new=${new// /}
    case "$key" in
      ELCHI_*_AUTH) new=${new:-$now} ;; # not given: as it is (lib/secrets.sh)
      ELCHI_GSLB_*) [ "${ELCHI_INSTALL_GSLB:-1}" = 1 ] || continue ;;
      ELCHI_CLICKHOUSE_*) [ "${ELCHI_INSTALL_COLLECTOR:-1}" = 1 ] || continue ;;
    esac
    [ "$now" != "$new" ] || continue
    asked=0; case "$SETTINGS_GIVEN" in *" $key "*) asked=1 ;; esac
    case "$key" in
      # The parts of an address belong to it. But the same server with another
      # database or login database is what an address means by a part that
      # installers before this one did not read.
      ELCHI_MONGO_DATABASE|ELCHI_MONGO_AUTH_SOURCE) [ "$mongo$same" != 10 ] || asked=1 ;;
      ELCHI_MONGO_*) [ "$mongo" != 1 ] || asked=1 ;;
      ELCHI_*_AUTH) asked=1 ;;
      ELCHI_TLS_ENABLED) case "${SETTINGS_TLS_BY_PORT:-0}$SETTINGS_GIVEN" in 1*" ELCHI_PORT "*) asked=1 ;; esac ;;
    esac
    case "$key" in *_URI|*_ENDPOINT) now='(another address)'; new='(the new one)' ;; esac
    if [ "$asked" = 1 ]; then said+=$'\n'"  ${key#ELCHI_}: '${now}' -> '${new}'"
    else silent+=$'\n'"  '${now}' runs, '${new}' would be installed: $(settings::name "$key")"; fi
  done
  [ -z "$said" ] || printf 'CHANGE of the running installation, as this run asks:%s\n' "$said" >&2
  [ -z "$silent" ] || { settings::fail "this run would change what runs now, without being asked to. Say which it shall be:${silent}"; return 1; }
}

# settings::list <setting> <value> — a list flag that may be repeated: the
# first of a run starts it anew, a repeated value is there once.
settings::list() {
  local v IFS=','
  case " ${SETTINGS_LISTS:-} " in *" $1 "*) ;; *) SETTINGS_LISTS="${SETTINGS_LISTS:-} $1"; export "$1=" ;; esac
  for v in $2; do
    [ -n "$v" ] || continue
    case ",${!1}," in *",${v},"*) ;; *) export "$1=${!1}${!1:+,}${v}" ;; esac
  done
}
