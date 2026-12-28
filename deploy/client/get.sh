#!/usr/bin/env bash
# get.sh — bootstrap entry point for the elchi-client (and the elchi-shield
# sidecar it installs alongside itself) on an edge host.
#
# Why this exists: the client, shield and UI/backend repositories are private.
# Everything an operator needs is mirrored into THIS repository's public
# releases by the elchi-archive workflows, and index.json lists them with a
# sha256 each. So the one URL an operator ever needs is this script, and it
# resolves the rest from the public mirror — no GitHub account, no token.
#
# Typical use (always the newest published client):
#
#   curl -fsSL https://download.elchi.io/client/get.sh \
#     | sudo bash -s -- \
#         --name=web-server-01 \
#         --host=backend.example.com \
#         --port=443 \
#         --tls=true \
#         --token=<registration token from the UI>
#
# Pin a version:            --client-version=v1.6.3
# Skip the WAF sidecar:     --no-shield          (forwarded to the installer)
# Everything else is forwarded to elchi-install.sh verbatim; run with --help
# to see its options.
#
# What this script does:
#   1. Resolves the newest client release (or the one asked for) in index.json.
#   2. Downloads elchi-install.sh from the address index.json gives for it.
#   3. Verifies its sha256 against index.json when a checksum is published.
#   4. exec's it with every remaining argument forwarded.
#
# The installer then pulls the client and shield binaries from the SAME
# release (it resolves the mirror itself), so one release is one consistent
# set of artifacts.

set -Eeuo pipefail

ELCHI_REPO=${ELCHI_REPO:-CloudNativeWorks/elchi-archive}
ELCHI_INDEX_URL=${ELCHI_INDEX_URL:-https://archive.elchi.io/index.json}
CLIENT_VERSION=""

if [ "$(id -u)" -ne 0 ]; then
  printf 'get.sh must be run as root (try: sudo)\n' >&2
  exit 1
fi

fwd=()
for arg in "$@"; do
  case "$arg" in
    --client-version=*) CLIENT_VERSION=${arg#*=} ;;
    *) fwd+=("$arg") ;;
  esac
done

command -v curl >/dev/null 2>&1 || {
  printf '[ERR] curl is required to bootstrap the installer\n' >&2; exit 1; }

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT
SCRIPT="${WORKDIR}/elchi-install.sh"
INDEX="${WORKDIR}/index.json"
curl -fsSL --retry 3 --retry-delay 2 -o "$INDEX" "$ELCHI_INDEX_URL" 2>/dev/null || : > "$INDEX"

# from_index <field> [version]: a field of elchi-install.sh in that version's
# entry of index.json (its list is newest first: without a version, the first
# entry), or with <field> "version" the entry's version. Parsed with awk on
# purpose: a minimal cloud image has neither jq nor python3.
from_index() {
  awk -v field="\"$1\":" -v ver="${2:-}" '
    function value(s) { sub(/^[^:]*: *"/, "", s); sub(/".*$/, "", s); return s }
    /"elchi_client_releases"/ { inkey = 1 }
    inkey && /"version":/ {
      if (ver == "") ver = value($0)
      inver = (value($0) == ver); infile = 0
      if (inver && field == "\"version\":") { print ver; exit }
    }
    inkey && inver && /"name":/ { infile = (value($0) == "elchi-install.sh") }
    inkey && inver && infile && index($0, field) { print value($0); exit }
    inkey && /^  \]/ { exit }
  ' "$INDEX"
}

# ---- 1. which release ---------------------------------------------------------
if [ -n "$CLIENT_VERSION" ]; then
  case "$CLIENT_VERSION" in v*) : ;; *) CLIENT_VERSION="v${CLIENT_VERSION}" ;; esac
else
  printf '[INFO] resolving the newest published elchi-client release\n'
  CLIENT_VERSION=$(from_index version)
  [ -n "$CLIENT_VERSION" ] || {
    printf '[ERR] could not resolve a client release from %s\n' "$ELCHI_INDEX_URL" >&2
    printf '      pass --client-version=vX.Y.Z to pin one explicitly.\n' >&2
    exit 1; }
fi
printf '[INFO] elchi-client %s\n' "$CLIENT_VERSION"

# ---- 2. download --------------------------------------------------------------
# The index knows where each release is (download.elchi.io, or GitHub for an
# older one). A version it does not list may still be a GitHub release.
URL=$(from_index download_url "$CLIENT_VERSION")
case "$URL" in
  https://*) ;;
  *) URL="https://github.com/${ELCHI_REPO}/releases/download/elchi-client-${CLIENT_VERSION}/elchi-install.sh" ;;
esac
printf '[INFO] downloading %s\n' "$URL"
curl -fsSL --retry 3 --retry-delay 2 -o "$SCRIPT" "$URL" || {
  printf '[ERR] failed to fetch the installer for %s\n' "$CLIENT_VERSION" >&2
  printf '      see https://archive.elchi.io for the published versions.\n' >&2
  exit 1; }
[ -s "$SCRIPT" ] || { printf '[ERR] the downloaded installer is empty\n' >&2; exit 1; }

# ---- 3. verify ----------------------------------------------------------------
verify_sha256() {
  local want have
  command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 || {
    printf '[WARN] no sha256 tool on this host — skipping checksum verification\n' >&2; return 0; }
  want=$(from_index sha256 "$CLIENT_VERSION")
  if [ -z "${want:-}" ]; then
    printf '[WARN] no published checksum for %s — continuing (download was over TLS)\n' "$CLIENT_VERSION" >&2
    return 0
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    have=$(sha256sum "$SCRIPT" | cut -d' ' -f1)
  else
    have=$(shasum -a 256 "$SCRIPT" | cut -d' ' -f1)
  fi
  if [ "$have" != "$want" ]; then
    printf '[ERR] checksum mismatch for elchi-install.sh\n' >&2
    printf '      expected %s\n      got      %s\n' "$want" "$have" >&2
    exit 1
  fi
  printf '[INFO] checksum verified (%s…)\n' "$(printf '%s' "$want" | cut -c1-16)"
}
verify_sha256

# The installer names the GitHub release for the agent's and the WAF's binaries.
# A release the index has on download.elchi.io is complete there, with the
# same files: take them, and the release index, from our own hosts.
case "$URL" in
  https://download.elchi.io/*)
    sed -e "s|^MIRROR_BASE_URL=\"https://github.com/.*\"\$|MIRROR_BASE_URL=\"${URL%/*}\"|" \
        -e "s|^ELCHI_ARCHIVE_INDEX_URL=\"\${ELCHI_ARCHIVE_INDEX_URL:-\$ELCHI_ARCHIVE_INDEX_DEFAULT}\"\$|ELCHI_ARCHIVE_INDEX_URL=\"\${ELCHI_ARCHIVE_INDEX_URL:-https://archive.elchi.io/index.json}\"|" \
        "$SCRIPT" > "${SCRIPT}.new" && [ -s "${SCRIPT}.new" ] && mv -f "${SCRIPT}.new" "$SCRIPT" ;;
esac

# ---- 4. run -------------------------------------------------------------------
chmod +x "$SCRIPT"
printf '[INFO] running the installer\n\n'
exec bash "$SCRIPT" ${fwd[@]+"${fwd[@]}"}
