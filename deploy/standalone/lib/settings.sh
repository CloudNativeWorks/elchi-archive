#!/usr/bin/env bash
# settings.sh — what the operator chose stays chosen. A run writes its settings
# down; the next one (a re-run, an upgrade, a new node) takes from there what
# it is not given, instead of the installer's default. A flag or a variable of
# this run always wins, an empty one too: that is the way back to the default.
# Versions are not among them: moving those is what an upgrade is for.
#
# The same file is in deploy/standalone/lib and deploy/docker/lib, each of which
# has to work alone; tools/edge-test.sh compares the two. The installer names
# its settings in SETTINGS_KEPT. The file holds credentials (an external
# database's address): root only.

# settings::load <file> <the run's arguments…>
settings::load() {
  local file=$1 line key arg uri=${ELCHI_MONGO_URI:-}; shift
  [ -r "$file" ] || return 0
  for arg in "$@"; do case "$arg" in --mongo-uri=*) uri=$arg ;; esac; done
  while IFS= read -r line; do
    key=${line%%=*}
    case " ${SETTINGS_KEPT} " in *" ${key} "*) ;; *) continue ;; esac
    [ -z "${!key+x}" ] || continue
    # A new address of the database is all of it: no part of the old one stays.
    case "$key" in
      ELCHI_MONGO_HOSTS|ELCHI_MONGO_USERNAME|ELCHI_MONGO_PASSWORD|ELCHI_MONGO_DATABASE|ELCHI_MONGO_SCHEME|ELCHI_MONGO_PORT|ELCHI_MONGO_REPLICASET|ELCHI_MONGO_TLS_ENABLED|ELCHI_MONGO_AUTH_*)
        [ -z "$uri" ] || continue ;;
    esac
    export "${key}=${line#*=}"
  done < "$file"
}

# settings::save <file> — the settings of this run, as they are now.
settings::save() {
  local file=$1 key
  for key in $SETTINGS_KEPT; do
    case "${!key:-}" in *$'\n'*) printf 'fatal: %s holds a line break\n' "$key" >&2; return 1 ;; esac
  done
  (
    umask 077
    {
      echo "# Written by the installer: the settings of the last run, kept for the next."
      for key in $SETTINGS_KEPT; do
        [ -z "${!key:-}" ] || printf '%s=%s\n' "$key" "${!key}"
      done
    } > "${file}.tmp"
  ) && mv -f "${file}.tmp" "$file"
}
