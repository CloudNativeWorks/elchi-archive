#!/usr/bin/env bash
# versions.sh — SINGLE SOURCE OF TRUTH for the elchi-stack component
# default versions.
#
# ┌──────────────────────────────────────────────────────────────────┐
# │  EDIT THIS FILE to change which version each component installs.  │
# └──────────────────────────────────────────────────────────────────┘
#
# install.sh sources this once at startup. Every `ELCHI_<x>_VERSION`
# default is `${ELCHI_<x>_VERSION:-$ELCHI_DEFAULT_<x>}`, so an explicit
# environment variable or CLI flag (--backend-version=, --ui-version=,
# --envoy-version=, --coredns-version=, --collector-version=) STILL
# overrides whatever is pinned here — this file only sets the fallback.
#
# Only STATICALLY-PINNED components live here. The ones below pick their
# version automatically by design and intentionally have no knob:
#
#   * mongodb    — canonical major 8.0, resolved in lib/mongodb.sh
#   * clickhouse — current `stable` channel from packages.clickhouse.com
#   * grafana    — latest from the Grafana apt / yum repository
#   * nginx      — latest from the distribution's own repository
#
# This file ships inside lib/ so it reaches every node (the installer
# payload + the encrypted bundle both carry lib/ verbatim).

# elchi-backend — one or more full variant asset tags, comma-separated.
# Each tag is the release-asset basename; the GitHub release tag is
# derived per-variant (e.g. elchi-v1.6.20-... → release v1.6.20).
ELCHI_DEFAULT_BACKEND_VARIANTS="elchi-v1.10.4-v0.15.0-envoy1.39.4"

# The first elchi-backend release whose controller answers the UI's metric
# queries (/api/v1/query, /api/v1/query_range) itself, for signed-in callers.
# SET IT WHEN THAT RELEASE IS MADE, as "vX.Y.Z", here and in deploy/docker/versions.env.
# From that release on the front Envoy sends the two paths to the controller;
# for an older backend, or while this is empty, they stay where they were:
# at VictoriaMetrics, which answers everybody who reaches the port.
ELCHI_METRICS_ROUTE_SINCE=""

# elchi UI bundle (static web assets served by nginx).
ELCHI_DEFAULT_UI_VERSION="v1.9.4"

# Envoy proxy binary (served from the elchi-archive release mirror).
ELCHI_DEFAULT_ENVOY_VERSION="v1.39.4"

# CoreDNS build carrying the elchi GSLB plugin.
ELCHI_DEFAULT_COREDNS_VERSION="v0.1.4"

# elchi-collector — Envoy ALS ingestion service.
ELCHI_DEFAULT_COLLECTOR_VERSION="v0.2.0"

# VictoriaMetrics single-node (the metrics TSDB). Keep the leading "v".
ELCHI_DEFAULT_VM_VERSION="v1.93.5"

# OpenTelemetry Collector, contrib distribution. NO leading "v" — the
# download URL adds it (releases/download/v<ver>/otelcol-contrib_<ver>_...).
ELCHI_DEFAULT_OTEL_VERSION="0.89.0"
