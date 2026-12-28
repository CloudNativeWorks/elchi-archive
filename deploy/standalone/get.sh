#!/usr/bin/env bash
# get.sh — bootstrap entry point. The installer itself is unversioned;
# operators always run whatever's on the elchi-archive `main` branch.
# What gets versioned independently is the elchi-backend / elchi UI /
# envoy / coredns artifacts — see `--backend-version`, `--ui-version`,
# etc. on install.sh.
#
# Typical use:
#
#   curl -fsSL https://download.elchi.io/standalone/get.sh \
#     | sudo bash -s -- \
#         --nodes=10.10.10.2,10.10.10.3,10.10.10.4 \
#         --ssh-user=ubuntu --ssh-key=/root/.ssh/cluster_key \
#         --main-address=elchi.example.com \
#         --ui-version=v1.11.0 \
#         --backend-version=elchi-v2.1.0-v0.15.0-envoy1.39.4,elchi-v1.9.2-v0.15.0-envoy1.40.2 \
#         --envoy-version=v1.39.4
#
# What this script does:
#   1. Downloads the installer package of the elchi-archive `main` branch from
#      download.elchi.io and checks its sha256.
#   2. Extracts it to a tempdir.
#   3. exec's deploy/standalone/install.sh with all the args forwarded.
#
# To pin to a specific commit (e.g. for reproducible runs), set
# ELCHI_REF=<sha-or-branch-or-tag> before invoking (fetched from GitHub).
# Default: main.

set -Eeuo pipefail

ELCHI_REF=${ELCHI_REF:-main}
ELCHI_REPO=${ELCHI_REPO:-CloudNativeWorks/elchi-archive}

if [ "$(id -u)" -ne 0 ]; then
  printf 'get.sh must be run as root (try: sudo)\n' >&2
  exit 1
fi

# Quick parse — strip --ref=, --uninstall, --upgrade if the operator
# passed them inline; everything else is forwarded verbatim to whichever
# script ends up being exec'd.
#
# Default action: run install.sh. Override with one of:
#   --uninstall          run uninstall.sh instead
#   --upgrade            run upgrade.sh instead
#   --script=<basename>  generic escape hatch (e.g. --script=elchi-stack)
TARGET_SCRIPT=install.sh
fwd=()
for arg in "$@"; do
  case "$arg" in
    --ref=*)        ELCHI_REF=${arg#*=} ;;
    --uninstall)    TARGET_SCRIPT=uninstall.sh ;;
    --upgrade)      TARGET_SCRIPT=upgrade.sh ;;
    --script=*)     TARGET_SCRIPT=${arg#*=} ;;
    --version=*)
      printf 'note: --version is no longer used; the installer is unversioned (main branch).\n' >&2
      printf '      use --backend-version=, --ui-version=, --envoy-version= for component versions.\n' >&2
      ;;
    *) fwd+=("$arg") ;;
  esac
done

ARCH_RAW=$(uname -m)
case "$ARCH_RAW" in
  x86_64|amd64) : ;;
  *) printf 'unsupported arch: %s — only linux_amd64 is published\n' "$ARCH_RAW" >&2; exit 2 ;;
esac

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

URL="https://codeload.github.com/${ELCHI_REPO}/tar.gz/refs/heads/${ELCHI_REF}"
# The codeload endpoint also accepts tag/sha refs:
#   .../tar.gz/refs/tags/<tag>
#   .../tar.gz/<sha>
# If --ref looks like a sha (40 hex), use the bare-sha form.
if [[ "$ELCHI_REF" =~ ^[0-9a-fA-F]{7,40}$ ]]; then
  URL="https://codeload.github.com/${ELCHI_REPO}/tar.gz/${ELCHI_REF}"
fi

# Ensure the two tools this bootstrap needs to unpack the payload are
# present BEFORE we try to use them. Minimal RHEL / Rocky / Alma / Oracle
# cloud images ship neither `tar` nor `gzip` (and `tar -xzf` shells out
# to gzip), so without this the script dies at the extract step with a
# bare "tar: command not found" — long before install.sh's own
# preflight::install_tools (which installs the full toolchain) gets a
# chance to run. We run as root already, so a package install is fine.
_ensure_extract_tools() {
  local need=()
  command -v tar  >/dev/null 2>&1 || need+=(tar)
  command -v gzip >/dev/null 2>&1 || need+=(gzip)
  [ "${#need[@]}" -eq 0 ] && return 0
  printf '[INFO] installing bootstrap tools: %s\n' "${need[*]}"
  if   command -v dnf     >/dev/null 2>&1; then dnf install -y "${need[@]}"
  elif command -v yum     >/dev/null 2>&1; then yum install -y "${need[@]}"
  elif command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 update -qq || true
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y -qq "${need[@]}"
  elif command -v zypper  >/dev/null 2>&1; then zypper --non-interactive install "${need[@]}"
  else
    printf '[ERR] need %s to unpack the installer but no supported package manager was found.\n' "${need[*]}" >&2
    printf '      install them manually (e.g. `dnf install -y tar gzip`) and re-run.\n' >&2
    exit 1
  fi
  # Re-verify — a silent package-manager no-op (repo disabled, etc.)
  # should still fail loudly here rather than at the tar call.
  command -v tar  >/dev/null 2>&1 || { printf '[ERR] tar still missing after install attempt\n' >&2; exit 1; }
  command -v gzip >/dev/null 2>&1 || { printf '[ERR] gzip still missing after install attempt\n' >&2; exit 1; }
}

# fetch_payload <file> — the installer package from download.elchi.io
# (installer/latest names the current one and its sha256). Another ref or
# repository, or a package that cannot be reached, comes from GitHub.
fetch_payload() {
  local out=$1 base=https://download.elchi.io/installer want="" name="" have
  if [ "${ELCHI_REPO}@${ELCHI_REF}" = "CloudNativeWorks/elchi-archive@main" ]; then
    read -r want name < <(curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60 "${base}/latest") || true
    if [[ "$want" =~ ^[0-9a-f]{64}$ && "$name" =~ ^elchi-installer-[0-9a-f]+\.tar\.gz$ ]] \
      && curl -fL --retry 3 --retry-delay 2 --connect-timeout 15 -o "$out" "${base}/${name}"; then
      have=$( { sha256sum "$out" 2>/dev/null || shasum -a 256 "$out"; } | cut -d' ' -f1)
      [ "$have" = "$want" ] && return 0
      printf '[ERR] checksum mismatch for %s\n' "${base}/${name}" >&2
      exit 1
    fi
    printf '[WARN] the installer is not reachable at %s, trying GitHub\n' "$base" >&2
  fi
  curl -fL --retry 3 --retry-delay 2 -o "$out" "$URL" \
    || { printf '[ERR] failed to fetch %s\n' "$URL" >&2; exit 1; }
}

printf '[INFO] downloading installer payload (%s @ %s)\n' "$ELCHI_REPO" "$ELCHI_REF"
fetch_payload "${WORKDIR}/repo.tar.gz"

_ensure_extract_tools

printf '[INFO] extracting\n'
tar -xzf "${WORKDIR}/repo.tar.gz" -C "$WORKDIR"

# The archive has one top directory (GitHub's: <repo-name>-<ref>/). Find it with a pure
# bash glob rather than `find` — minimal RHEL/Alma/Rocky images that
# dropped tar also can't be assumed to ship findutils, and this script
# must stay runnable before install.sh's toolchain bootstrap.
ROOT=""
for _d in "$WORKDIR"/*/; do
  [ -d "$_d" ] && { ROOT=${_d%/}; break; }
done
[ -n "$ROOT" ] || { printf '[ERR] tarball produced no directory\n' >&2; exit 1; }

INSTALLER_DIR="${ROOT}/deploy/standalone"
[ -f "${INSTALLER_DIR}/${TARGET_SCRIPT}" ] \
  || { printf '[ERR] %s/%s missing — wrong ref or unsupported script?\n' "$INSTALLER_DIR" "$TARGET_SCRIPT" >&2; exit 1; }

chmod +x "${INSTALLER_DIR}"/*.sh "${INSTALLER_DIR}/elchi-stack" 2>/dev/null || true

# Persist the workdir so the target script can keep sourcing lib/ files.
trap - EXIT
exec "${INSTALLER_DIR}/${TARGET_SCRIPT}" "${fwd[@]}"
