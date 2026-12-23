#!/usr/bin/env bash
# upgrade.sh — in-place upgrade of the elchi Docker Swarm stack.
#
# install.sh is fully idempotent: secrets are preserved, configs are bind-mounted
# from /etc/elchi and carry a per-service `elchi.cfghash` label (changed file →
# new label → Swarm rolling update), and `docker stack deploy` rolling-updates
# every changed service. So an upgrade is just install.sh re-run with the new
# --*-version flags.
#
#   upgrade.sh --ui-version=v1.9.4 --backend-version=v1.10.4-v0.15.0-envoy1.39.4
#
# The other settings stay as the last run had them (secrets/settings.env); after
# an installer that did not write them yet, give every flag once more.
#
set -Eeuo pipefail
ELCHI_DOCKER_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
exec bash "${ELCHI_DOCKER_DIR}/install.sh" "$@"
