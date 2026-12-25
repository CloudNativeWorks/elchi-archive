#!/usr/bin/env bash
# upgrade.sh — in-place upgrade of the elchi Docker Swarm stack.
#
# install.sh is fully idempotent: secrets are preserved, configs are bind-mounted
# from /etc/elchi and carry a per-service `elchi.cfghash` label (changed file →
# new label → Swarm rolling update), and `docker stack deploy` rolling-updates
# every changed service. So an upgrade is just install.sh re-run with the new
# --*-version flags.
#
#   upgrade.sh --ui-version=v1.11.0 --backend-version=v2.1.0-v0.15.0-envoy1.39.4
#
# The other settings stay as the last run had them (secrets/settings.env; after
# an installer that did not write them, as the stack runs with them).
#
set -Eeuo pipefail
ELCHI_DOCKER_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
exec bash "${ELCHI_DOCKER_DIR}/install.sh" "$@"
