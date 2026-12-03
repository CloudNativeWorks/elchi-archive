# Product

<!-- impeccable:product-schema 1 -->

## Platform

web

## Users

Primary: an SRE / DevOps / platform engineer doing a **first install** of Elchi, usually arriving from elchi.io or the docs. They must pick an install path (Helm on kind, bare-metal standalone, Docker Swarm, or the data-plane agent on an edge host), copy a correct command, and run it on a Linux VM. Confirmed with the user (2026-12-03).

Secondary: existing operators who come back to find a specific artifact version (backend variant per Envoy version, Envoy binary, client, UI bundle) and verify its sha256; and automation that reads `index.json` directly.

## Product Purpose

elchi-archive is the public release mirror and installer home of the Elchi stack (a visual control plane for Envoy). The GitHub Pages page (`index.html`) is its download portal: it routes an operator to the right installer and lists every mirrored artifact with its version, date, sha256 and download URL.

Success: the operator leaves with a command that works on the first paste, for the topology they actually have, and can find and verify any artifact without asking anyone.

## Positioning

The only public place an operator can fetch Elchi from: every component repo is private, so every install-time download and every installer lives here, unauthenticated, checksummed and listed in one machine-readable manifest.

## Operating Context

- Static page on GitHub Pages; cards are filled in the browser from `index.json` (`fetch('index.json')`). No build step. `deploy-pages.yml` republishes when `index.html` / `index.json` change on main.
- Operators copy commands into a terminal on a Linux VM; snippet boxes must be `white-space: pre`, one complete command per line (a split `wget` + URL once shipped broken).
- Four install paths: root `install.sh` (kind + Helm, Ubuntu 24.04), `deploy/standalone/` (systemd, 1/2/3+ VMs), `deploy/docker/` (Swarm, offline capable), `deploy/client/get.sh` (edge agent + elchi-shield).
- Artifact families in `index.json`: Envoy, elchi-backend variants, UI bundle, Coraza WASM, elchi-client, Elchi OS images, GSLB (CoreDNS), collector, shield, AI gateway + extproc, CRS bundles, install scripts.
- Version strings written into the page's own snippets go stale by hand; `tools/bump-versions.sh` maintains them.

## Capabilities and Constraints

- The long per-installer flag/option references (standalone and Docker) may stay on the page or move to the docs site; the user delegated that structure decision (2026-12-03).
- Never link a `raw.githubusercontent` URL of a private component repo.
- Client/shield/collector/backend binaries are amd64-only; Envoy has amd64 + arm64.
- Elchi OS downloads are verified with `SHA256SUMS.asc` (signing key fingerprint shown on the page).

## Brand Commitments

- NOT a copy of elchi.io (user, 2026-12-03, after seeing relief-world sketches: "daha basit tasarımlar olsun, elchi.io'nun kopyasını istemiyorum"). The archive gets its own, simpler look: no terrain/contours, no big rounded marketing panels, no map lettering. The Elchi logo (`elchi-website/public/logo.svg`) and the product name stay.
- Simplicity is a binding constraint: plain, quiet, tool-like; nothing decorative that does not help pick a path, copy a command or verify a download.
- Product names as used in the product: Elchi Core, Shield, API Discovery, GSLB, Elchi OS, elchi-client.
- Voice: plain, technical, factual.

## Evidence on Hand

- Real data: `index.json` (every release, date, sha256, URL); installer READMEs (`deploy/docker/README.md`, `deploy/standalone/README.md`); the current page's install copy.
- Absent: download counts, customer names, benchmarks. Do not invent them.

## Product Principles

1. The command is the product: correct, complete, copyable on the first try.
2. Pick the path before reading details: topology choice comes first, reference depth comes after.
3. Every number on the page comes from `index.json`, never hand-typed where it can be read.
4. Verification is first-class: sha256 and signatures are visible, not buried.
5. Recognisably Elchi (logo, product names), in its own simple look; never a copy of elchi.io.
