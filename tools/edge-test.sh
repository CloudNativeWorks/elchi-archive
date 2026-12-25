#!/usr/bin/env bash
# edge-test.sh — proves what the installers' front Envoy and host firewall
# let in, on a laptop or in CI.
#
#   tools/edge-test.sh all          # every step below
#   tools/edge-test.sh standalone   # render 1 node, 3 nodes, IPv6, external VM: valid, and routed as intended
#   tools/edge-test.sh swarm        # the same for the Docker Swarm stack, 1 and 3 nodes
#   tools/edge-test.sh helm         # the same for the Helm chart's gateway, with and without TLS
#   tools/edge-test.sh upgrade      # an older installation closes /bridge.* and the open metric queries only after its last node
#   tools/edge-test.sh keep         # a re-run and an upgrade keep every setting, in all four installers
#   tools/edge-test.sh firewall     # real ufw and firewalld: cluster ports for the cluster only
#
# Needs: docker, go (builds tools/edge-stub), helm and the sibling elchi-helm
# checkout (HELM_DIR) for the helm step, network for the firewall step's
# packages. The routing is not read, it is asked: the rendered config runs in
# the Envoy version the installer ships, in front of stubs that say who was
# reached. EDGE_SRC tests another checkout.
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
SRC=${EDGE_SRC:-$HERE}
HELM_DIR=${HELM_DIR:-$HERE/../elchi-helm}
WORK=$(mktemp -d); BOXES=()
cleanup(){ [[ ${#BOXES[@]} -eq 0 ]] || docker rm -f "${BOXES[@]}" >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
pass=0; fail=0
ok(){ echo "  PASS  $*"; pass=$((pass+1)); }
bad(){ echo "  FAIL  $*"; fail=$((fail+1)); }
is(){ # is WHAT WANT GOT
  if [[ "$3" == "$2" ]]; then ok "$1"; else bad "$1: want '$2', got '$3'"; fi
}
like(){ # like WHAT PATTERN GOT
  # shellcheck disable=SC2053 # a pattern on purpose
  if [[ "$3" == $2 ]]; then ok "$1"; else bad "$1: want '$2', got '$3'"; fi
}

ARCH=$(docker version -f '{{.Server.Arch}}')
ENVOY=$(sed -n 's/.*ELCHI_DEFAULT_ENVOY_VERSION:*=*"*\(v[0-9.]*\).*/\1/p' "$HERE/deploy/standalone/lib/versions.sh" | head -1)
VARIANTS=elchi-v1.0.0-v0.15.0-envoy1.40.2,elchi-v1.0.0-v0.15.0-envoy1.39.4
# The backend from which on the controller answers metric queries, in the
# sources under test; OLD is from before it.
SINCE=v1.0.0; OLD=${VARIANTS//v1.0.0/v0.10.9}
BOX=''

box(){ # box IMAGE [docker args] — a container holding the sources, in $BOX
  local image=$1; shift
  BOX=$(docker run -q -d --init --platform "linux/$ARCH" "$@" --entrypoint sleep -u 0 "$image" 3600); BOXES+=("$BOX")
  docker exec "$BOX" mkdir -p /t
  COPYFILE_DISABLE=1 tar -C "$SRC" --no-xattrs -cf - deploy | docker exec -i "$BOX" tar -C /t -xf -
  docker exec "$BOX" sed -i "s/^ELCHI_METRICS_ROUTE_SINCE=.*/ELCHI_METRICS_ROUTE_SINCE=\"$SINCE\"/" /t/deploy/standalone/lib/versions.sh /t/deploy/docker/versions.env
}
sh_in(){ docker exec -i "$BOX" bash -euo pipefail -s -- "$@"; }

build_stub(){
  [[ -s $WORK/stub ]] || (cd "$HERE/tools/edge-stub" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 GO111MODULE=off go build -o "$WORK/stub" .)
}
envoy_box(){ # envoy_box VERSION [docker args]
  build_stub
  box "envoyproxy/envoy:$1" "${@:2}"
  docker cp -q "$WORK/stub" "$BOX:/t/stub"
  sh_in <<'IN'
cp /etc/hosts /t/hosts
mkdir -p /etc/elchi/tls /etc/envoy-tls
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=test -keyout /etc/elchi/tls/server.key -out /etc/elchi/tls/server.crt 2>/dev/null
cp /etc/elchi/tls/server.crt /etc/envoy-tls/tls.crt; cp /etc/elchi/tls/server.key /etc/envoy-tls/tls.key
cat > /t/standalone.sh <<'LIB'
# The standalone installer's own functions, without systemd.
set -Eeuo pipefail
cd /t/deploy/standalone
getent group elchi >/dev/null || { groupadd elchi; useradd -g elchi elchi; }
for m in common versions ssh topology secrets dirs tls systemd victoriametrics clickhouse backend envoy; do [ ! -f lib/$m.sh ] || . lib/$m.sh; done
mkdir -p "$ELCHI_CONFIG"
for k in JWT_SECRET MONGO_USERNAME MONGO_PASSWORD CLICKHOUSE_EDGE_PASSWORD; do echo "ELCHI_$k=test"; done > "$ELCHI_ETC/secrets.env"
LIB
IN
}

# route YAML PLAIN_PORT|- "LISTEN PORTS" — run Envoy on YAML; every upstream
# name gets its own loopback address, every upstream port a stub.
route(){
  sh_in "$1" "$3" "${NO_REGISTRY:+1870}" <<'IN'
yaml=$1; own=" $2 9901 $3 "
pkill envoy || true; pkill stub || true; while pgrep -x envoy >/dev/null; do sleep 0.1; done
cat /t/hosts > /etc/hosts; i=1
for h in $(grep -oE '\baddress: *"?[A-Za-z0-9._-]+' "$yaml" | awk '{print $2}' | tr -d '"' | grep -vE '^[0-9.]+$' | sort -u); do
  i=$((i+1)); echo "127.0.1.$i $h" >> /etc/hosts
done
ports=$(grep -oE 'port_value: *[0-9]+' "$yaml" | awk '{print $2}' | sort -un | while read -r p; do [[ "$own" == *" $p "* ]] || echo "$p"; done | paste -sd, -)
(/t/stub serve "$ports" >/t/stub.log 2>&1 &)
(envoy -c "$yaml" --base-id 7 -l warning >/t/envoy.log 2>&1 &)
for _ in $(seq 100); do pgrep -x envoy >/dev/null && grep -q . /proc/net/tcp && (exec 3<>/dev/tcp/127.0.0.1/${2%% *}) 2>/dev/null && exit 0; sleep 0.2; done
echo "envoy did not start:"; for f in envoy stub; do tail -n 3 /t/$f.log | cut -c1-300; done; exit 1
IN
}
# ask [-grpc] [-H k:v] URL — "<status> <upstream name>:<port> grpc=<status>"
ask(){ docker exec "$BOX" bash -c '/t/stub ask "$@" 2>&1 | awk "NR == FNR {n[\$1] = \$2; next} {split(\$2, a, \":\"); if (a[1] in n) \$2 = n[a[1]] \":\" a[2]; print}" /etc/hosts -' _ "$@"; }
validate(){ # validate WHAT YAML
  local out
  if out=$(docker exec "$BOX" envoy --mode validate -c "$2" 2>&1); then ok "$1: envoy accepts the config"; else bad "$1: $(tail -2 <<<"$out")"; fi
}
settle(){ # settle URL TARGET WANT — until the registry is healthy and asked
  local _; for _ in $(seq 60); do [[ $(ask -grpc -H "x-stub-target:$2" "$1/x.Y/Z") == *"$3"* ]] && return 0; sleep 0.5; done
  bad "the registry's routing decision never took effect on $1"
}

# metrics WHAT URL UPSTREAM — where the UI's metric queries end up
metrics(){
  local p
  for p in /api/v1/query_range /api/v1/query; do
    like "$1: $p goes to $3" "200 $3 grpc=" "$(ask "$2$p?query=up")"
    like "$1: $p from the UI too" "200 $3 grpc=" "$(ask -H "from-elchi:yes" "$2$p?query=up")"
  done
}

# What must hold on any front listener.
# edge WHAT URL UI REST CP_NAME CP CTRL_NAME CTRL
edge(){
  local w=$1 u=$2 ui=$3 rest=$4 cpn=$5 cp=$6 cn=$7 c=$8 p
  settle "$u" "$cpn" "$cp"
  metrics "$w" "$u" "$rest" # the controller, which asks who calls
  like "$w: whatever instance the caller names" "200 $rest grpc=" "$(ask -H "x-target-cluster:$cpn" "$u/api/v1/query?query=up")"
  for p in /api/v1/import /api/v1/write /api/v1/admin/tsdb/delete_series /api/v1/query/../import /api/v1/queryx; do
    like "$w: $p does not" "200 $ui grpc=" "$(ask "$u$p")"
  done
  like "$w: a caller cannot name the instance" "200 $ui grpc=" "$(ask -H "x-target-cluster:$cpn" "$u/x")"
  like "$w: nor over gRPC" "200 $ui grpc=*" "$(ask -grpc -H "x-target-cluster:$cn" "$u/x.Y/Z")"
  like "$w: nor by sending the header twice" "200 $ui grpc=" "$(ask -H "x-target-cluster:$cpn" -H "X-Target-Cluster:$cpn" "$u/x")"
  like "$w: a caller's x-request-id is kept (the public API echoes and audits it)" "200 $ui id=caller-7 grpc=" "$(ask -H "x-stub-show-id:1" -H "x-request-id:caller-7" "$u/x")"
  like "$w: the registry can (control plane)" "200 $cp grpc=0" "$(ask -grpc -H "x-stub-target:$cpn" "$u/envoy.service.discovery.v3.AggregatedDiscoveryService/StreamAggregatedResources")"
  like "$w: the registry can (controller)" "200 $c grpc=0" "$(ask -grpc -H "x-stub-target:$cn" "$u/x.Y/Z")"
  like "$w: the registry's choice beats the caller's" "200 $c grpc=0" "$(ask -grpc -H "x-stub-target:$cn" -H "x-target-cluster:$cpn" "$u/x.Y/Z")"
}

# What the edges send: access logs, metrics, xDS, agent gRPC, GSLB. The last
# two arguments are the ports of the collector and otel upstreams.
agents(){ # agents WHAT URL REST CP_NAME CP CTRL_NAME CTRL ALS OTEL
  like "$1: access logs reach the collector" "200 $8 grpc=0" "$(ask -grpc "$2/envoy.service.accesslog.v3.AccessLogService/StreamAccessLogs")"
  like "$1: metrics reach otel" "200 $9 grpc=0" "$(ask -grpc "$2/opentelemetry.proto.collector.metrics.v1.MetricsService/Export")"
  like "$1: GSLB snapshots reach the controller" "200 $3 grpc=" "$(ask "$2/dns/snapshot")"
  like "$1: agents reach their controller" "200 $7 grpc=0" "$(ask -grpc -H "x-stub-target:$6" "$2/client.CommandService/CommandStream")"
  like "$1: proxies reach their control plane" "200 $5 grpc=0" "$(ask -grpc -H "x-stub-target:$4" "$2/envoy.service.discovery.v3.AggregatedDiscoveryService/DeltaAggregatedResources")"
}

# late WHAT YAML PORTS URL CP_NAME CP — a registry that starts after Envoy is
# used within seconds.
late(){
  local _
  NO_REGISTRY=1 route "$2" - "$3" || { bad "$1: envoy did not start"; return; }
  sleep 5; docker exec -d "$BOX" /t/stub serve 1870
  for _ in $(seq 12); do [[ $(ask -grpc -H "x-stub-target:$5" "$4/x.Y/Z") == *"$6"* ]] && { ok "$1: a registry that starts after Envoy is found"; return; }; sleep 1; done
  bad "$1: a registry that starts after Envoy is not found in 12 s"
}

# The services' own gRPC: refused on the public listener, whoever asks and
# whatever the registry would answer; served on the internal one.
bridge(){ # bridge WHAT PUBLIC INTERNAL REGISTRY CP_NAME CP
  local s
  for s in ControllerRoutingService EnvoyRoutingService MetricsService SnapshotService ResourceService PokeService; do
    like "$1: public listener refuses /bridge.$s" "200 envoy grpc=7" "$(ask -grpc -H "x-stub-target:$5" "$2/bridge.$s/X")"
  done
  like "$1: public listener refuses /bridge.* without gRPC" "403 envoy grpc=" "$(ask "$2/bridge.SnapshotService/X")"
  settle "$3" "$5" "$6"
  for s in ControllerRoutingService EnvoyRoutingService MetricsService; do
    like "$1: internal listener takes /bridge.$s to the registry" "200 $4 grpc=0" "$(ask -grpc "$3/bridge.$s/X")"
  done
  for s in SnapshotService ResourceService PokeService; do
    like "$1: internal listener takes /bridge.$s to the control plane" "200 $6 grpc=0" "$(ask -grpc -H "x-stub-target:$5" "$3/bridge.$s/X")"
  done
}

# render_standalone "ENV=..." — topology + envoy.yaml + backend configs
render_standalone(){
  docker exec "$BOX" bash -c "rm -rf /etc/elchi/topology.full.yaml /etc/elchi/elchi-v*; env ELCHI_BACKEND_VARIANTS=$VARIANTS $1 bash -c '
    . /t/standalone.sh; topology::compute; envoy::render_bootstrap; backend::render_per_version_configs'" >"$WORK/render.log" 2>&1 \
    || { bad "render ($1): $(tail -3 "$WORK/render.log")"; return 1; }
}
backend_calls(){ # backend_calls WHAT GLOB WANT
  local got
  got=$(docker exec "$BOX" bash -c "cat $2" | sed -nE 's/^(REGISTRY_ADDRESS|REGISTRY_PORT|REGISTRY_TLS_ENABLED|ELCHI_INTERNAL_COMMUNICATION|ELCHI_INTERNAL_ADDRESS_PORT)[:=] *"?([^" ]*)"?.*/\1=\2/p' | sort -u | paste -sd' ' -)
  is "$1: the backends call the internal listener" "$3" "$got"
}

step_standalone(){
  echo "== standalone: envoy $ENVOY =="
  envoy_box "$ENVOY"
  local y=/etc/elchi/config/envoy.yaml own='ELCHI_INTERNAL_ADDRESS_PORT=127.0.0.1:8080 ELCHI_INTERNAL_COMMUNICATION=true REGISTRY_ADDRESS=127.0.0.1 REGISTRY_PORT=8080 REGISTRY_TLS_ENABLED=false'
  local nodes names n=''
  for nodes in 10.0.0.1 10.0.0.1,10.0.0.2,10.0.0.3; do
    names=n1; [[ $nodes != *,* ]] || names=n1,n2,n3
    n="standalone, $(tr ',' '\n' <<<"$nodes" | wc -l | tr -d ' ') node(s)"
    render_standalone "ELCHI_NODES=$nodes ELCHI_NODE_HOSTNAMES=$names ELCHI_MAIN_ADDRESS=elchi.example.com" || continue
    validate "$n" $y
    backend_calls "$n" '/etc/elchi/elchi-v*/common.env /etc/elchi/elchi-v*/config-prod.yaml' "$own"
    route $y - "443 8080 19000" || { bad "$n: envoy did not start"; continue; }
    local last=${names##*,} cp ctrl
    cp="$last-controlplane-1.39.4:1991"; ctrl="$last-controller:1960"
    [[ $nodes == *,* ]] || ctrl=localhost:1960 # its controller listens on loopback only
    edge "$n, public" https://127.0.0.1:443 "n*:8081" "n*-controller:1980" "$last-controlplane-1.39.4" "$cp" "$last-controller" "$ctrl"
    edge "$n, internal" http://127.0.0.1:8080 "n*:8081" "n*-controller:1980" "$last-controlplane-1.39.4" "$cp" "$last-controller" "$ctrl"
    bridge "$n" https://127.0.0.1:443 http://127.0.0.1:8080 '*:1870' "$last-controlplane-1.39.4" "$cp"
    agents "$n" https://127.0.0.1:443 'n*-controller:1980' "$last-controlplane-1.39.4" "$cp" "$last-controller" "$ctrl" '*:18090' '*:4317'
    like "$n: every node's :19000 reaches ClickHouse" "200 *:9000 grpc=" "$(ask http://127.0.0.1:19000/)"
    late "$n" $y "443 8080 19000" http://127.0.0.1:8080 "$last-controlplane-1.39.4" "$cp"
  done
  n="standalone, a backend without the metrics route"
  VARIANTS=$OLD render_standalone "ELCHI_NODES=10.0.0.1 ELCHI_NODE_HOSTNAMES=n1 ELCHI_MAIN_ADDRESS=elchi.example.com" && {
    validate "$n" $y
    is "$n: the installer says so" 1 "$(grep -c 'metric queries .* stay open to everybody' "$WORK/render.log" || true)"
    if route $y - "443 8080 19000"; then metrics "$n" https://127.0.0.1:443 "n1*:8428"; else bad "$n: envoy did not start"; fi; }
  render_standalone "ELCHI_NODES=fd00::1,fd00::2 ELCHI_NODE_HOSTNAMES=n1,n2 ELCHI_MAIN_ADDRESS=fd00::1" \
    && { validate "standalone, IPv6" $y; backend_calls "standalone, IPv6" '/etc/elchi/elchi-v*/common.env /etc/elchi/elchi-v*/config-prod.yaml' "$own"; }
  render_standalone "ELCHI_NODES=10.0.0.1 ELCHI_NODE_HOSTNAMES=n1 ELCHI_MAIN_ADDRESS=10.0.0.1 ELCHI_VM_MODE=external ELCHI_VM_ENDPOINT=http://vm.example.com:8428" \
    && { validate "standalone, external VM" $y
         is "standalone, external VM: two exact routes per listener" 4 "$(docker exec "$BOX" grep -cE 'match: \{path: "/api/v1/(query|query_range)"\}' $y)"; }
}
# render_swarm NODES [ENV=...]
render_swarm(){
  docker exec "$BOX" bash -c "rm -rf /etc/elchi/config /etc/elchi/secrets; env ELCHI_NODES=$1 ${2:-} ELCHI_BACKEND_VARIANTS=$VARIANTS ELCHI_MAIN_ADDRESS=10.0.0.1 bash -c '
      set -Eeuo pipefail; export ELCHI_ETC=/etc/elchi ELCHI_DOCKER_DIR=/t/deploy/docker; export CONFIG_DIR=\$ELCHI_ETC/config SECRETS_DIR=\$ELCHI_ETC/secrets TLS_DIR=\$ELCHI_ETC/tls; mkdir -p \$CONFIG_DIR \$SECRETS_DIR
      cd \$ELCHI_DOCKER_DIR; for m in versions.env lib/common.sh lib/versions_parse.sh lib/settings.sh lib/secrets.sh lib/render.sh; do . ./\$m; done
      secrets::mint; render::envoy; i=0; for v in \${ELCHI_BACKEND_VARIANTS//,/ }; do render::config_prod \$v \$i; i=\$((i+1)); done'" >"$WORK/render.log" 2>&1 \
    || { bad "swarm ($*): render: $(tail -3 "$WORK/render.log")"; return 1; }
}
step_swarm(){
  echo "== swarm: envoy $ENVOY =="
  envoy_box "$ENVOY"
  local n nodes y=/etc/elchi/config/envoy.yaml
  for nodes in host1 host1,host2,host3; do
    n="swarm, $(tr ',' '\n' <<<"$nodes" | wc -l | tr -d ' ') node(s)"
    render_swarm "$nodes" || continue
    docker exec "$BOX" bash -c "grep -oE '/[A-Za-z0-9/_.-]*server\.(crt|key)' $y | sort -u | while read -r f; do mkdir -p \$(dirname \$f); [ -f \$f ] || cp /etc/elchi/tls/\$(basename \$f) \$f; done"
    validate "$n" $y
    backend_calls "$n" '/etc/elchi/config/config-prod-*.yaml' 'ELCHI_INTERNAL_ADDRESS_PORT=elchi-envoy:8080 ELCHI_INTERNAL_COMMUNICATION=true REGISTRY_ADDRESS=elchi-envoy REGISTRY_PORT=8080 REGISTRY_TLS_ENABLED=false'
    # The UI's stub cannot share :8080 with the internal listener here.
    docker exec "$BOX" sed -E '/tasks\.elchi-ui/ s/port_value: 8080/port_value: 8088/' $y > "$WORK/swarm.yaml"; docker cp -q "$WORK/swarm.yaml" "$BOX:/t/swarm.yaml"
    route /t/swarm.yaml - "443 8080" || { bad "$n: envoy did not start"; continue; }
    local last=node${nodes##*host} cp ctrl reg rest ui
    cp="elchi-cp-1-39-4-$last:1991"; ctrl="elchi-controller-$last:1960"
    reg=tasks.elchi-registry:1870; rest='elchi-controller-node*:1980'; ui=tasks.elchi-ui:8088
    edge "$n, public" https://127.0.0.1:443 "$ui" "$rest" "$last-controlplane-1.39.4" "$cp" "$last-controller" "$ctrl"
    edge "$n, internal" http://127.0.0.1:8080 "$ui" "$rest" "$last-controlplane-1.39.4" "$cp" "$last-controller" "$ctrl"
    bridge "$n" https://127.0.0.1:443 http://127.0.0.1:8080 "$reg" "$last-controlplane-1.39.4" "$cp"
    agents "$n" https://127.0.0.1:443 'elchi-controller-node*:1980' "$last-controlplane-1.39.4" "$cp" "$last-controller" "$ctrl" 'elchi-collector:18090' 'elchi-otel:4317'
    late "$n" /t/swarm.yaml "443 8080" http://127.0.0.1:8080 "$last-controlplane-1.39.4" "$cp"
  done
  local what env
  for what in "a backend without the metrics route" "an old controller still up"; do
    n="swarm, $what"; env=''; nodes=$OLD
    [[ $what != *still* ]] || { env=ELCHI_METRICS_PENDING=1; nodes=$VARIANTS; }
    VARIANTS=$nodes render_swarm host1 $env || continue
    validate "$n" $y
    docker exec "$BOX" sed -E '/tasks\.elchi-ui/ s/port_value: 8080/port_value: 8088/' $y > "$WORK/swarm.yaml"; docker cp -q "$WORK/swarm.yaml" "$BOX:/t/swarm.yaml"
    if route /t/swarm.yaml - "443 8080"; then metrics "$n" https://127.0.0.1:443 elchi-victoriametrics:8428; else bad "$n: envoy did not start"; fi
  done
  # The installer's own order, with a docker that tells of these controllers.
  n=$(sh_in "$VARIANTS" "$OLD" <<'IN' 2>&1
cd /t/deploy/docker; for m in versions.env lib/common.sh lib/versions_parse.sh lib/render.sh; do . ./$m; done
for f in metrics_controllers_old metrics_gate metrics_close; do eval "$(sed -n "/^$f()/,/^}/p" install.sh)"; done
STACK_NAME=elchi new=${1%%,*} old=${2%%,*}
docker(){ case "$1 $2" in
  "service ls") [ "$UP" != fail ] || return 1; echo elchi_elchi-envoy; [ -z "$UP" ] || echo elchi_elchi-controller-node1; echo other_elchi-controller-node1 ;;
  "service ps") local t; for t in $UP; do [ "$t" = none ] || echo "r.example:5000/x/elchi-backend:$t@sha256:aa"; done ;; esac; }
for f in render::envoy stackgen::generate etc_harden verify_bind_sources distribute_etc; do eval "$f(){ :; }"; done
deploy(){ render::_metrics_closed && echo -n " deploy:closed" || echo -n " deploy:open"; }; health_wait(){ :; }
state(){ ELCHI_METRICS_PENDING=0 ELCHI_BACKEND_VARIANTS=$2 UP=$3
  echo -n "$1:"; metrics_gate >/dev/null 2>&1; deploy; UP=$4; metrics_close > /t/close 2>&1; grep -oE ' deploy:[a-z]+| still open to' /t/close | tr -d '\n' || true; echo; }
state "new stack" "$new" "" "$new"
state "old backend" "$old" "$old" "$old"
state "upgrade" "$new" "$old $old" "$new $new"
state "upgrade, one controller left behind" "$new" "$old $old" "$new $old"
state "the next run" "$new" "$new $new" "$new $new"
state "nothing to be read" "$new" fail fail
state "no task up" "$new" none none
state "back to an old backend" "$old" "$new" "$old"
IN
) || n+=" (stopped)"
  is "swarm: the metric queries move once every controller is new" \
"new stack: deploy:closed
old backend: deploy:open
upgrade: deploy:open deploy:closed
upgrade, one controller left behind: deploy:open still open to
the next run: deploy:closed
nothing to be read: deploy:open still open to
no task up: deploy:open still open to
back to an old backend: deploy:open" "$n"
}

step_helm(){
  local tag tls want cp cpu ctrl
  [[ -d $HELM_DIR/charts/elchi-stack ]] || { bad "helm: no elchi-helm checkout at $HELM_DIR (set HELM_DIR)"; return; }
  tag=$(awk '/^image:/{f=1} f && $1 == "tag:" {print $2; exit}' "$HELM_DIR/charts/elchi-stack/charts/envoy/values.yaml")
  echo "== helm: envoy $tag =="
  # The chart as it is once elchi-stack.metricsRouteSince is set (to a
  # release every tag is past); $CHART in the calls below.
  local real=$HELM_DIR/charts/elchi-stack CHART=$WORK/chart
  cp -R "$real" "$CHART"; since(){ perl -0pi -e 's/(define "elchi-stack.metricsRouteSince" -\}\}\n)[^{]*/$1'"$1"'/' "$CHART/templates/_helpers.tpl"; }
  since v0.0.1
  envoy_box "$tag"
  for tls in false true; do
    chart --set global.envoy.tls.enabled=$tls | gateway > "$WORK/helm.yaml"
    docker cp -q "$WORK/helm.yaml" "$BOX:/t/helm.yaml"
    validate "helm, tls=$tls" /t/helm.yaml
    is "helm, tls=$tls: every listener drops the caller's header" "$([[ $tls = true ]] && echo 3 || echo 2)" "$(grep -c -- '- remove: x-target-cluster' "$WORK/helm.yaml" || true)"
    want=$([[ $tls = true ]] && echo "listener_0 listener_https" || echo listener_0)
    is "helm, tls=$tls: GitOps refuses /bridge.*, on the public listeners only" "$want" "$(bridges <"$WORK/helm.yaml")"
    is "helm, tls=$tls: GitOps, told to leave it open for the first sync" "" "$(chart --set global.envoy.tls.enabled=$tls --set global.envoy.publicBridge=open | gateway | bridges)"
    is "helm, tls=$tls: a new install refuses it" "$want" "$(on_cluster "" $tls | gateway | bridges)"
    is "helm, tls=$tls: the first upgrade leaves it open for the old backends" "" "$(on_cluster envoy-service $tls | gateway | bridges)"
    is "helm, tls=$tls: the upgrade after the backends rolled refuses it" "$want" "$(on_cluster envoy-service,envoy-internal,backends=new $tls | gateway | bridges)"
    is "helm, tls=$tls: closed at once when told so" "$want" "$(on_cluster envoy-service $tls --set global.envoy.publicBridge=closed | gateway | bridges)"
  done
  # auto closes only when every backend in the cluster is on the new address.
  for st in none:"no backend to be seen" old:"the old address" one-old:"one version left on the old address" unseen:"a change the cluster has not looked at" \
            updating:"one pod to update" unready:"one pod not ready" surplus:"an old pod still there" no-registry:"no registry"; do
    is "helm: retry of a failed first upgrade, ${st#*:}: open" "" "$(on_cluster "envoy-service,envoy-internal,backends=${st%%:*}" false | gateway | bridges)"
  done
  is "helm: once closed, a backend that is down does not open it" listener_0 "$(on_cluster envoy-service,envoy-internal,backends=unready,gateway=closed false | gateway | bridges)"
  is "helm: a gateway that is open counts for nothing" "" "$(on_cluster envoy-service,envoy-internal,backends=unready,gateway=open false | gateway | bridges)"
  is "helm: no right to list the backends: the render fails, nothing is changed" listener_RENDER_FAILED "$(on_cluster envoy-service,envoy-internal,backends=forbidden false 2>"$WORK/err" | gateway | bridges)"
  is "helm: and names what is missing" 1 "$(grep -c 'statefulsets.*forbidden' "$WORK/err" || true)"
  is "helm: not needed once closed" listener_0 "$(on_cluster envoy-service,envoy-internal,backends=forbidden,gateway=moved false | gateway | bridges)"
  is "helm: nor with a fixed choice" listener_0 "$(on_cluster envoy-service,envoy-internal,backends=forbidden false --set global.envoy.publicBridge=closed,global.envoy.publicMetrics=closed | gateway | bridges)"
  is "helm: the rendered backends carry the address auto looks for" "3 envoy-internal.default:8080" "$(chart | awk '$1 == "elchi.io/internal-address:" {print $2}' | tr -d '"' | sort | uniq -c | awk '{print $1, $2}')"
  # Where the metric queries go: metric LISTENERS' clusters of the config.
  mroute(){ awk '/path: "\/api\/v1\/query"/{f=1} f && $1 == "cluster:" {print $2; f=0}' | sort -u | paste -sd' ' -; }
  is "helm: a new install sends metric queries to the controller" controller-rest-cluster "$(on_cluster "" true | gateway | mroute)"
  for st in none:"no controller to be seen" oldtag:"an old controller" unseen:"a change the cluster has not looked at" updating:"one pod to update" unready:"one pod not ready" surplus:"an old pod still there"; do
    is "helm: an upgrade, ${st#*:}: they stay at VictoriaMetrics" victoriametrics-cluster "$(on_cluster "envoy-service,envoy-internal,backends=${st%%:*},gateway=closed" true | gateway | mroute)"
  done
  is "helm: the upgrade after the controllers rolled moves them" controller-rest-cluster "$(on_cluster envoy-service,envoy-internal,backends=new,gateway=closed true | gateway | mroute)"
  is "helm: once moved, a controller that is down does not open them" controller-rest-cluster "$(on_cluster envoy-service,envoy-internal,backends=unready,gateway=moved true | gateway | mroute)"
  is "helm: moved at once when told so" controller-rest-cluster "$(on_cluster envoy-service,backends=oldtag true --set global.envoy.publicMetrics=closed | gateway | mroute)"
  is "helm: back to an older backend they return" victoriametrics-cluster "$(on_cluster envoy-service,envoy-internal,backends=new,gateway=moved true --set 'global.versions[0].tag=v0.0.0-v0.15.0-envoy1.40.2' | gateway | mroute)"
  mnotes(){ VERB=install on_cluster "$1" false "${@:2}" 2>/dev/null | sed -n '/^NOTES:/,$p' | grep -iE -A6 '^ *!*[! ]*metric queries' | sed 's/^ *//' ; }
  like "helm notes: metric queries ask for a login" "Metric queries*ask for a login.*" "$(mnotes "")"
  like "helm notes, during the upgrade: open, and the command that closes them" "*OPEN to everybody*helm upgrade t *" "$(mnotes envoy-service,backends=oldtag)"
  like "helm notes, an older backend: open, and why" "*OPEN to everybody*has no signed-in answer*" "$(mnotes "" --set 'global.versions[0].tag=v0.0.0-v0.15.0-envoy1.40.2')"
  is "helm: without a release named for it they stay at VictoriaMetrics" "$([[ -n $(sed -n '/define "elchi-stack.metricsRouteSince"/{n;/^v/p;}' "$real/templates/_helpers.tpl") ]] && echo set || echo victoriametrics-cluster)" \
    "$([[ -n $(sed -n '/define "elchi-stack.metricsRouteSince"/{n;/^v/p;}' "$real/templates/_helpers.tpl") ]] && echo set || CHART=$real chart | gateway | mroute)"
  notes(){ VERB=install on_cluster "$1" false "${@:2}" 2>/dev/null | sed -n '/^NOTES:/,$p' | grep -E '/bridge|helm upgrade' | sed 's/^ *//' ; }
  like "helm notes, open: still public, and the command that closes it" "*STILL PUBLIC*
*helm upgrade t elchi/elchi-stack --version $(awk '/^version:/{print $2}' "$HELM_DIR/charts/elchi-stack/Chart.yaml") -n default --reuse-values*" "$(notes envoy-service)"
  is "helm notes, closed: one line" "/bridge.* is closed on the public ports" "$(notes "" | cut -c1-39)"
  like "helm notes, opened by hand" "*STILL PUBLIC*publicBridge*" "$(notes "" --set global.envoy.publicBridge=open)"
  # The backends call the internal Service, whatever older values say, on a
  # port only the pods with that listener have.
  chart --set global.internalCommunication=false > "$WORK/all.yaml"
  is "helm: the backends always call envoy-internal" 'ELCHI_INTERNAL_COMMUNICATION: "true" ELCHI_INTERNAL_ADDRESS_PORT: "envoy-internal.default:8080"' \
    "$(grep -E '^ *ELCHI_INTERNAL_' "$WORK/all.yaml" | sed 's/^ *//' | paste -sd' ' -)"
  is "helm: envoy-internal is a ClusterIP Service on a named port" "ClusterIP 8080 internal" \
    "$(awk '/^---/{f=0} /^  name: envoy-internal$/{f=1} f && ($1 == "type:" || $1 == "targetPort:" || $2 == "port:") {print $NF}' "$WORK/all.yaml" | paste -sd' ' -)"
  is "helm: which is the internal listener's" "1988 1988" "$(awk '$2 == "containerPort:" {p=$3} $1 == "name:" && $2 == "internal" {print p}' "$WORK/all.yaml") $(awk '/name: listener_internal/{f=1} f && $1 == "port_value:" {print $2; f=0}' "$WORK/all.yaml")"
  # A copy of the chart with another internal address: its backends roll.
  cp -R "$CHART" "$WORK/moved"
  sed -i.bak 's/^envoy-internal\.{{/envoy-other.{{/' "$WORK/moved/templates/_helpers.tpl"
  is "helm: another internal address rolls the backends" "same differs" \
    "$([[ $(rolls) == $(rolls) ]] && echo same) $([[ $(rolls) == $(CHART=$WORK/moved rolls) ]] || echo differs)"
  # The control planes share :1990 with the TLS listener; run without it.
  chart --set global.envoy.tls.enabled=false | gateway > "$WORK/helm.yaml"
  docker cp -q "$WORK/helm.yaml" "$BOX:/t/helm.yaml"
  route /t/helm.yaml - "1988 1989" || { bad "helm: envoy did not start"; return; }
  cp=$(grep -oE 'exact: "elchi-control-plane-[^"]*' "$WORK/helm.yaml" | head -1 | cut -d'"' -f2)
  ctrl=$(grep -oE 'exact: "elchi-controller-[^"]*' "$WORK/helm.yaml" | head -1 | cut -d'"' -f2)
  edge helm http://127.0.0.1:1989 "$(helm_up elchi-cluster)" "$(helm_up controller-rest-cluster)" \
    "$cp" "$(helm_up "control-plane-cluster-${cp#elchi-control-plane-}")" "$ctrl" "$(helm_up "controller-grpc-cluster-${ctrl#elchi-controller-}")"
  cpu=$(helm_up "control-plane-cluster-${cp#elchi-control-plane-}")
  agents helm http://127.0.0.1:1989 "$(helm_up controller-rest-cluster)" "$cp" "$cpu" \
    "$ctrl" "$(helm_up "controller-grpc-cluster-${ctrl#elchi-controller-}")" "$(helm_up elchi_collector)" "$(helm_up otel-cluster)"
  like "helm: public listener refuses /bridge.*" "200 envoy grpc=7" "$(ask -grpc -H "x-stub-target:$cp" http://127.0.0.1:1989/bridge.SnapshotService/X)"
  settle http://127.0.0.1:1988 "$cp" "$cpu"
  like "helm: internal listener takes /bridge.* to the named instance" "200 $cpu grpc=0" \
    "$(ask -grpc -H "x-stub-target:$cp" http://127.0.0.1:1988/bridge.SnapshotService/X)"
}
chart(){ # without a cluster to look at, the gateway's certificate has to be somebody's
  local own=(); [[ -n ${VERB:-} || " $* " == *" --dry-run=server "* ]] || own=(--set global.envoy.tls.secretName=own)
  helm "${VERB:-template}" t "${CHART:-$HELM_DIR/charts/elchi-stack}" --set-string global.mainAddress=10.0.0.1 ${own[@]+"${own[@]}"} "$@"
}
rolls(){ chart --show-only charts/elchi-backend/templates/statefulset.yaml | grep checksum/config; }
gateway(){ awk '/^    static_resources:/{f=1} f && /^(---|  [a-z])/{f=0; done=1} f && !done {print substr($0,5)}'; } # the gateway's Envoy config
# bridges — the listeners of the config on stdin whose first route refuses /bridge.*
bridges(){ awk '/- name: listener_/{l=$3; n=0} /^ *- match:/{n++} n == 1 && /prefix: "\/bridge\."/{f=1} f && /status: 403/{print l; f=0}' | paste -sd' ' -; }
# on_cluster SERVICES TLS [helm args] — render as `helm upgrade` does, against
# an API server that holds these Services in the release namespace, and
# backends=STATE, gateway=closed|open: a cluster on its way to envoy-internal.
on_cluster(){
  local svcs=$1 tls=$2 pid port _; shift 2
  python3 -I - "$svcs" "$WORK/api-port" >/dev/null 2>&1 <<'PY' &
import base64, http.server, json, os, sys
have = [s for s in sys.argv[1].split(",") if s]
state = dict(s.split("=") for s in have if "=" in s)
own = {"labels": {"app.kubernetes.io/managed-by": "Helm"}, "annotations": {"meta.helm.sh/release-name": "t", "meta.helm.sh/release-namespace": "default"}}
def workload(kind, name, app, bad=""):
    o = {"kind": kind, "apiVersion": "apps/v1", "metadata": {"name": name, "namespace": "default", "generation": 4, "annotations": own["annotations"], "labels": dict(own["labels"], app=app)},
         "spec": {"replicas": 2, "template": {"metadata": {"annotations": {"elchi.io/internal-address": "envoy-internal.default:8080"}},
             "spec": {"containers": [{"name": "side", "image": "x"}, {"name": app, "image": "r.example:5000/x/elchi-backend:" + ("v0.0.0" if bad == "oldtag" else "v1.0.0") + "-v0.15.0-envoy1.40.2"}]}}},
         "status": {"observedGeneration": 4, "replicas": 2, "updatedReplicas": 2, "readyReplicas": 2}}
    if bad == "old": o["spec"]["template"]["metadata"] = {}
    if bad == "unseen": o["status"]["observedGeneration"] = 3
    if bad == "updating": o["status"]["updatedReplicas"] = 1
    if bad == "unready": o["status"]["readyReplicas"] = 1
    if bad == "surplus": o["status"]["replicas"] = 3
    return o
phase = state.get("backends", "none")
sets, reg = [], None
if phase not in ("none", "forbidden"):
    sets = [workload("StatefulSet", "elchi-controller-v1", "elchi-controller", phase), workload("StatefulSet", "elchi-control-plane-v1", "elchi-control-plane"),
            workload("StatefulSet", "elchi-control-plane-v0", "elchi-control-plane", "old" if phase == "one-old" else ""),
            {"kind": "StatefulSet", "apiVersion": "apps/v1", "metadata": {"name": "mongodb", "namespace": "default"}, "spec": {"replicas": 1}, "status": {}}]
    if phase != "no-registry": reg = workload("Deployment", "elchi-registry", "elchi-registry")
kinds = {"v1": ["Service", "Secret", "ConfigMap", "ServiceAccount"], "apps/v1": ["Deployment", "StatefulSet", "DaemonSet"], "policy/v1": ["PodDisruptionBudget"]}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        p, code = self.path.split("?")[0].strip("/").split("/"), 200
        if p == ["version"]: o = {"major": "1", "minor": "33", "gitVersion": "v1.33.0"}
        elif p == ["api"]: o = {"kind": "APIVersions", "versions": ["v1"]}
        elif p == ["apis"]: o = {"kind": "APIGroupList", "apiVersion": "v1", "groups": [
            {"name": g.split("/")[0], "versions": [{"groupVersion": g, "version": "v1"}], "preferredVersion": {"groupVersion": g, "version": "v1"}} for g in kinds if "/" in g]}
        elif "/".join(p[1:]) in kinds: o = {"kind": "APIResourceList", "groupVersion": "/".join(p[1:]), "resources": [
            {"name": k.lower() + "s", "singularName": k.lower(), "namespaced": True, "kind": k, "verbs": ["get", "list"]} for k in kinds["/".join(p[1:])]]}
        elif p[-1] == "statefulsets" and phase == "forbidden": code, o = 403, {"kind": "Status", "apiVersion": "v1", "status": "Failure", "reason": "Forbidden", "code": 403, "message": "statefulsets.apps is forbidden: User \"t\" cannot list resource"}
        elif p[-1] == "statefulsets": o = {"kind": "StatefulSetList", "apiVersion": "apps/v1", "metadata": {}, "items": sets}
        elif p[-1] == "elchi-registry" and p[-2] == "deployments" and reg: o = reg
        elif p[-1] == "envoy-config" and "gateway" in state: o = {"kind": "ConfigMap", "apiVersion": "v1", "metadata": dict(own, name=p[-1], namespace="default"),
            "data": {"envoy.yaml": "routes:\n- match:\n    prefix: \"/bridge.\"\n  direct_response:\n    status: 403\n" + ("- match:\n    path: \"/api/v1/query\"\n  route:\n    cluster: controller-rest-cluster\n" if state["gateway"] == "moved" else "") if state["gateway"] != "open" else "routes: []\n"}}
        elif p[-1] == "elchi-backend-config" and "agents" in state: o = {"kind": "Secret", "apiVersion": "v1", "metadata": dict(own, name=p[-1], namespace="default"),
            "data": {"config-prod.yaml": base64.b64encode(('ELCHI_PORT: "8080"\nELCHI_SERVICE_AUTH: "observe"\nELCHI_AGENT_AUTH: "%s"\n' % state["agents"]).encode()).decode()}}
        elif p[-1] == "secrets": o = {"kind": "SecretList", "apiVersion": "v1", "metadata": {}, "items": []}
        elif p[-1] == "serviceaccounts": o = {"kind": "ServiceAccountList", "apiVersion": "v1", "metadata": {}, "items": []}
        elif p[-1] == "services": o = {"kind": "ServiceList", "apiVersion": "v1", "metadata": {}, "items": [] if "namespaces" in p else [
            {"kind": "Service", "apiVersion": "v1", "metadata": {"name": "kubernetes", "namespace": "default"}, "spec": {"ports": []}}]}
        elif p[-2:-1] == ["services"] and p[-1] in have:
            o = {"kind": "Service", "apiVersion": "v1", "metadata": {"name": p[-1], "namespace": "default",
                "labels": {"app.kubernetes.io/managed-by": "Helm"}, "annotations": {"meta.helm.sh/release-name": "t", "meta.helm.sh/release-namespace": "default"}}, "spec": {"ports": []}}
        else: code, o = 404, {"kind": "Status", "apiVersion": "v1", "status": "Failure", "reason": "NotFound", "code": 404}
        b = json.dumps(o).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(sys.argv[2] + "~", "w").write(str(s.server_port)); os.rename(sys.argv[2] + "~", sys.argv[2]); s.serve_forever()
PY
  pid=$!
  for _ in $(seq 100); do [[ -s $WORK/api-port ]] && break; sleep 0.1; done
  port=$(cat "$WORK/api-port"); rm -f "$WORK/api-port"
  printf 'apiVersion: v1\nkind: Config\ncurrent-context: t\nclusters: [{name: t, cluster: {server: "http://127.0.0.1:%s"}}]\ncontexts: [{name: t, context: {cluster: t, user: t}}]\nusers: [{name: t, user: {}}]\n' "$port" > "$WORK/kube"
  KUBECONFIG=$WORK/kube chart --dry-run=server --disable-openapi-validation --set global.envoy.tls.enabled="$tls" "$@" \
    || printf '    static_resources:\n      - name: listener_RENDER_FAILED\n        - match: {prefix: "/bridge."}\n        status: 403\n'
  kill "$pid"; wait "$pid" 2>/dev/null || true
}
helm_up(){ # helm_up CLUSTER — its first endpoint, name:port
  awk -v c="$1" '$1 == "-" && $2 == "name:" {f = $3 == c} f && $1 == "address:" && $2 {h=$2} f && $1 == "port_value:" {print h ":" $2; exit}' "$WORK/helm.yaml"
}

step_upgrade(){
  echo "== upgrade: an installation from before the /bridge.* rule =="
  envoy_box "$ENVOY"
  local out
  out=$(sh_in "$VARIANTS" "$OLD" <<'IN' 2>&1
export ELCHI_BACKEND_VARIANTS=$1 ELCHI_NODES=10.0.0.1,10.0.0.2 ELCHI_NODE_HOSTNAMES=n1,n2 ELCHI_MAIN_ADDRESS=10.0.0.1
. /t/standalone.sh
eval "$(sed -n '/^orchestrate_close_bridge()/,/^}/p' install.sh)"
T=$ELCHI_ETC/topology.full.yaml
closed(){ grep -c 'match: {prefix: "/bridge\."}' "$ENVOY_CONFIG" || true; }
metrics(){ grep -A1 'match: {path: "/api/v1/query' "$ENVOY_CONFIG" | grep -oE 'cluster: [a-z-]+' | sort | uniq -c | awk '{print $1 $3}' | paste -sd, -; }
state(){ echo "$1 guard=$(topology::cluster_field bridge_guard),$(topology::cluster_field metrics_guard) refused=$(closed) metrics=$(metrics)"; }
run(){ topology::compute >/dev/null 2>&1; envoy::render_bootstrap >/dev/null 2>&1; }
rm -f "$T"; run; state fresh
sed -i '/_guard/d' "$T"; run; state old-first-node
run; state old-rerun-after-abort
# Both nodes: M1 applies here, the other gets the files; the order is kept.
ssh::is_local(){ [ "$1" = 10.0.0.1 ]; }
wait_for_tcp(){ :; }
envoy::apply(){ echo "apply M1 refused=$(closed)"; }
ssh::scp(){ echo "scp $2 $(basename "$3")"; }
ssh::run_sudo(){ [ "$FAIL" = 0 ] || return 1; echo "sudo $1"; bash -n -c "$4"; }
FAIL=0; orchestrate_close_bridge 10.0.0.1 10.0.0.2 2>/dev/null | grep -E '^(apply|scp|sudo)'; state closed
orchestrate_close_bridge 10.0.0.1 10.0.0.2 2>/dev/null; run; state next-upgrade
# A backend without the metrics route, then one with it: the second is the
# installation of today, /bridge.* closed long ago.
new=$ELCHI_BACKEND_VARIANTS; ELCHI_BACKEND_VARIANTS=$2; run; state old-backend
orchestrate_close_bridge 10.0.0.1 10.0.0.2 2>/dev/null; state old-backend-done
ELCHI_BACKEND_VARIANTS=$new; run; state new-backend-first-node; run; state new-backend-rerun
orchestrate_close_bridge 10.0.0.1 10.0.0.2 2>/dev/null | grep -E '^(apply|scp|sudo)'; state new-backend-done
ELCHI_BACKEND_VARIANTS=${2%%,*},${new##*,}; run; state old-controller-new-control-plane
ELCHI_BACKEND_VARIANTS=$new
sed -i 's/bridge_guard: on/bridge_guard: pending/' "$T"
FAIL=1; (orchestrate_close_bridge 10.0.0.1 10.0.0.2) >/dev/null 2>&1 && echo "a node that failed was ignored" || echo "a node that failed stops the run"
IN
) || bad "upgrade: $(tail -3 <<<"$out")"
  is "a fresh install refuses from the start and asks who queries metrics; an upgrade only after its last node, and stays so" \
"fresh guard=on,on refused=1 metrics=4controller-rest-cluster
old-first-node guard=pending,pending refused=0 metrics=4victoriametrics-cluster
old-rerun-after-abort guard=pending,pending refused=0 metrics=4victoriametrics-cluster
apply M1 refused=1
scp 10.0.0.2 topology.full.yaml
scp 10.0.0.2 envoy.yaml
sudo 10.0.0.2
closed guard=on,on refused=1 metrics=4controller-rest-cluster
next-upgrade guard=on,on refused=1 metrics=4controller-rest-cluster
old-backend guard=on,off refused=1 metrics=4victoriametrics-cluster
old-backend-done guard=on,off refused=1 metrics=4victoriametrics-cluster
new-backend-first-node guard=on,pending refused=1 metrics=4victoriametrics-cluster
new-backend-rerun guard=on,pending refused=1 metrics=4victoriametrics-cluster
apply M1 refused=1
scp 10.0.0.2 topology.full.yaml
scp 10.0.0.2 envoy.yaml
sudo 10.0.0.2
new-backend-done guard=on,on refused=1 metrics=4controller-rest-cluster
old-controller-new-control-plane guard=on,off refused=1 metrics=4victoriametrics-cluster
a node that failed stops the run" "$out"
  # --firewall / --no-firewall: upgrade.sh hands them to install.sh, which
  # knows them; saying nothing says nothing.
  out=$(sh_in "$VARIANTS" <<'IN' 2>&1
cd /t/deploy/standalone; mv install.sh install.real
printf '#!/bin/bash\necho "ARGS $*"; exit 1\n' > install.sh
for f in "" --firewall --no-firewall; do
  echo "[$f] $(bash upgrade.sh --backend-version="$1" $f 2>&1 | grep ARGS | grep -oE -- '--(no-)?firewall( |$)' | tr -d ' ')"
done
mv install.real install.sh
set +u; eval "$(sed -n '/^parse_args()/,/^}/p' install.sh)"; for f in defaults proxies::check gslb::check; do eval "$f(){ :; }"; done
for f in "" --firewall --no-firewall; do ELCHI_NO_FIREWALL=''; parse_args --nodes=a --main-address=a --port=443 $f; echo "parsed [$f] $ELCHI_NO_FIREWALL"; done
IN
) || out+=" (stopped)"
  is "upgrade.sh passes the firewall choice on" "[] 
[--firewall] --firewall
[--no-firewall] --no-firewall
parsed [] 
parsed [--firewall] 0
parsed [--no-firewall] 1" "$out"
  # An install that finished but for a firewall rule (3, and says it is
  # complete): the upgrade goes on to its health gate and summary, then fails;
  # any other error stops it, a 3 from some command too.
  out=$(sh_in "$VARIANTS" <<'IN' 2>&1
cd /t/deploy/standalone; mv install.sh install.real
for rc in 0 1 3 "3 complete"; do
  printf '#!/bin/bash\n[ -z "%s" ] || printf "complete\\nthe mode is NOT set\\n" > "$ELCHI_COMPLETE_FILE"\nexit %s\n' "${rc#?}" "${rc% *}" > install.sh
  got=0; bash upgrade.sh --backend-version="$1" --skip-health-gate >/t/up 2>&1 || got=$?
  echo "$rc: $got $(grep -o 'upgrade complete' /t/up)$([ "$got" != 3 ] || grep -oE ' (the mode|a firewall rule) is .*' /t/up)"
done
mv install.real install.sh
IN
) || out+=" (stopped)"
  is "upgrade.sh finishes an install that is complete with a remark, fails, and ends with that remark" "0: 0 upgrade complete
1: 1 
3: 1 
3 complete: 3 upgrade complete the mode is NOT set" "$out"
}

# step_keep — a re-run and an upgrade keep every setting the user gave, in all
# four installers. The installer's own code runs, up to what it renders.
metrics_since(){ # one line each, an empty one too
  sed -n 's/^ELCHI_METRICS_ROUTE_SINCE="\(.*\)"$/\1/p' "$SRC/deploy/standalone/lib/versions.sh"; sed -n 's/^ELCHI_METRICS_ROUTE_SINCE="\(.*\)"$/\1/p' "$SRC/deploy/docker/versions.env"
  local tpl=$HELM_DIR/charts/elchi-stack/templates/_helpers.tpl; [[ ! -f $tpl ]] || sed -n '/define "elchi-stack.metricsRouteSince"/{n;s/^{{- end.*//;p;}' "$tpl"
}
step_keep(){
  echo "== keep: settings over a re-run and an upgrade =="
  is "both installers, and the chart if it is there, name one release for the metric queries" "1 1" "$(metrics_since | sort -u | wc -l | tr -d ' ') $(metrics_since | sort -u | grep -cE '^v[0-9]+\.[0-9]+\.[0-9]+$')"
  is "keep: both installers have the same settings.sh" "" "$(diff "$SRC/deploy/standalone/lib/settings.sh" "$SRC/deploy/docker/lib/settings.sh" || true)"
  envoy_box "$ENVOY" --tmpfs /small:size=32k
  keep_files; keep_standalone; keep_swarm; keep_rotation; keep_kind; keep_helm
}
# same WHAT OUTPUT — every line of OUTPUT is "ok NAME" or tells what differs
same(){
  local l n=0
  while IFS= read -r l; do case "$l" in "ok "*) ok "$1: ${l#ok }"; n=$((n+1)) ;; *) bad "$1: $l" ;; esac; done <<<"$2"
  is "$1: every check ran" "$3" "$n"
}
KEEP='
# check NAME FILE FILE — the two are the same
check(){ if diff "$2" "$3" > /t/diff 2>&1; then echo "ok $1"; else echo "$1: $(grep "^[<>]" /t/diff | cut -c1-120 | head -4 | paste -sd" " -)"; fi; }
yes(){ local n=$1; shift; if "$@"; then echo "ok $n"; else echo "$n: no"; fi; }
'
keep_standalone(){
  local out
  out=$(sh_in "$VARIANTS" <<IN 2>&1
$KEEP
$(cat <<'BODY'
cd /t/deploy/standalone; V=$1; export ELCHI_DEFAULT_BACKEND_VARIANTS=
apt-get --version >/dev/null 2>&1 || true
getent group elchi >/dev/null || { groupadd elchi; useradd -g elchi elchi; }
# install.sh up to the rendered configuration of node 1, without its services
{ sed '$d' install.sh; cat <<'TRY'
main(){
  parse_args "$@"; _load_secrets_from_file; source_libs
  ssh::is_local(){ [ "$1" = 10.0.0.1 ]; }
  export ELCHI_NODE_HOSTNAMES=n1,n2 ELCHI_NODE_INDEX=1 ELCHI_NODE_HOST=10.0.0.1
  if [ "$ELCHI_SKIP_ORCHESTRATION" != 1 ]; then
    # saved with the node list, when every node was reached
    [ "$(sed -n '/^orchestrate()/,/^}/p' "$0.real" | grep -oE '^  .*(ssh::run "\$host" hostname|settings::save|topology::compute$)' | grep -oE '[a-z:]+( "\$host" hostname)?$' | sort -u | wc -l)" = 3 ] \
      && [ "$(sed -n '/^orchestrate()/,/^}/p' "$0.real" | grep -oE 'ssh::run "\$host" hostname|settings::save|^  topology::compute$' | tr -d ' ' | cut -c1-9 | paste -sd, -)" = 'ssh::run",settings:,topology:' ] \
      && ! sed -n '/^main()/,$p' "$0.real" | grep settings::save >/dev/null || echo "install.sh saves the settings before it reached the nodes" >&2
    install -d /etc/elchi; settings::save "$SETTINGS_FILE" || die "not saved"
    csv_split "$ELCHI_NODES" > /etc/elchi/nodes.list
    secrets::generate; topology::compute; tls::setup; backend::render_per_version_configs
    # the last step of orchestrate; is node 2 new?
    backend::nodes_current(){ [ ! -f /t/oldnode ]; }; backend::ship_config(){ backend::sync_from_secrets; }
    orchestrate_close_bridge(){ :; }; firewall::settle(){ echo settled > /t/settled; }; verify::print_summary(){ :; }
    rm -f /t/settled; eval "the_end(){ local -a hosts=(); $(sed -n '/^  orchestrate_close_bridge /,/^}/p' "$0.real")"
    set +e; ( set -e; the_end ); end_rc=$?; set -e
    install -d /opt/elchi-installer; _orchestrate_secrets k > /opt/elchi-installer/.orch-secrets.env
    declare -F coredns::render_corefile >/dev/null || . lib/coredns.sh
    install -d "${COREDNS_CONF%/*}"; [ "$ELCHI_INSTALL_GSLB" = 1 ] && coredns::render_corefile || rm -f "$COREDNS_CONF"
    collector::_mongo_uri > /t/collector-uri; printf '%s\n' "$@" > /t/argv
    cp "$ELCHI_ETC/$(csv_split "$ELCHI_BACKEND_VARIANTS" | head -1)/config-prod.yaml" /t/config
    ssh::run_sudo(){ shift 3; printf '%s\n' "$@" > /t/remote; }
    _orchestrate_remote_phase 10.0.0.2 2 k 1
  fi
  { for k in $SETTINGS_KEPT; do echo "$k=${!k:-}"; done; echo "sources=$(topology::cluster_field cluster_sources)"; } > /t/state
  return "${end_rc:-0}"
}
main "$@"
TRY
} > try.sh; cp install.sh install.real; cp install.sh try.sh.real
run(){ rm -f /t/state /t/config; bash try.sh "$@" >/t/log 2>&1 || { echo "run ($*): $(tail -2 /t/log)"; return 0; }; cp /t/state "/t/state.$N"; cp /t/config "/t/config.$N"; }
# stops NAME PATTERN [flags] — the run stops, says PATTERN, and the settings, the database and the modes are as they were
kept(){ cat /etc/elchi/settings.env "/etc/elchi/${V%%,*}/config-prod.yaml" /etc/elchi/secrets.env 2>&1 || true; }
stops(){ local n=$1 p=$2 rc=0; shift 2; kept > /t/kept.0; bash try.sh --backend-version="$V" "$@" >/t/log 2>&1 || rc=$?; kept > /t/kept.1
  if [ "$rc" = 0 ]; then echo "$n: it went on"; elif ! grep -qE -- "$p" /t/log; then echo "$n: $(tail -2 /t/log)"; else check "$n" /t/kept.0 /t/kept.1; fi; }
rm -rf /etc/elchi; mkdir -p /etc/elchi; mv install.real install.sh
all=(--nodes=10.0.0.1,10.0.0.2 --main-address=elchi.example.com --port=8443 --hostnames=a.example.com,b.example.com --timezone=Europe/Istanbul
  --mongo=external "--mongo-hosts=m1:27018,m2:27018" --mongo-username=u "--mongo-password=p w#1" --mongo-database=mydb --mongo-scheme=mongodb --mongo-port=27018
  --mongo-replicaset=rs9 --mongo-tls=true --mongo-auth-source=src --mongo-auth-mechanism=SCRAM-SHA-256 --mongo-timeout-ms=7000 --mongo-version=7.0 --mongo-data-dir=/data/m
  --vm=external --vm-endpoint=http://vm.example.com:8428 --vm-data-dir=/data/vm --vm-retention=90d
  --clickhouse=external "--clickhouse-uri=clickhouse://c:s@ch.example.com:9000/ev?x=1&y=2" --clickhouse-version=25.1 --clickhouse-database=ev --collector-retention-days=30
  --grafana-allow-plugin=pl --no-gslb --gslb-zone=z.example.com --gslb-admin-email=a@example.com --gslb-nameservers=ns1:10.0.0.1 --gslb-regions=eu --gslb-tls-skip-verify
  --gslb-ttl=60 --gslb-sync-interval=2m --gslb-timeout=9s --gslb-static-records=x:1.2.3.4 --gslb-forwarders=1.1.1.1
  --outbound-loopback-ports=8389,5000 --trusted-proxies=auto,203.0.113.7 --cors-origins=https://ui.example.com --jwt-access-duration=2h --jwt-refresh-duration=9h --enable-demo --log-level=debug --log-format=json
  --service-auth=enforce --agent-auth=warn --proxy-auth=enforce --cluster-sources=192.0.2.7)
export ELCHI_CLICKHOUSE_TABLE=my_events ELCHI_LOG_REPORT_CALLER=false
N=1; run "${all[@]}" --backend-version="$V"; unset ELCHI_CLICKHOUSE_TABLE ELCHI_LOG_REPORT_CALLER
yes "every setting is given in the first run" [ "$(grep -E '=$' /t/state.1)" = ELCHI_MONGO_URI= ]
printf 'ELCHI_JWT_SECRET_PREVIOUS=the-one-before\n' >> /etc/elchi/secrets.env # a rotation under way
N=2; run --backend-version="$V"
check "a re-run without a flag" /t/state.1 /t/state.2
check "and its backend configuration, but for the rotation" <(sed 's/^ELCHI_JWT_SECRET_PREVIOUS: ""/ELCHI_JWT_SECRET_PREVIOUS: "the-one-before"/' /t/config.1) /t/config.2
yes "the modes are the given ones" [ "$(grep -oE '^ELCHI_(SERVICE|AGENT|XDS)_AUTH: "[a-z]+"' /t/config.2 | paste -sd, -)" = 'ELCHI_SERVICE_AUTH: "enforce",ELCHI_AGENT_AUTH: "warn",ELCHI_XDS_AUTH: "enforce"' ]
yes "whose word is taken for an address, the nodes with auto" [ "$(grep -E '^ELCHI_(OUTBOUND_LOOPBACK_PORTS|TRUSTED_PROXIES):' /t/config.2 | cut -d' ' -f2 | paste -sd' ' -)" = '"8389,5000" "auto,203.0.113.7,10.0.0.1,10.0.0.2"' ]
stops "a list the controller could not read is refused" 'trusted-proxies: a comma' --trusted-proxies=lb.example.com
stops "of ports, too" 'loopback-ports: a comma' --outbound-loopback-ports=ldap
yes "CONTROLLER_ID is left to each host's name" [ "$(grep -c '^CONTROLLER_ID' /t/config.2)" = 0 ]
yes "the settings are root's alone" [ "$(stat -c %a /etc/elchi/settings.env)" = 600 ]
# what node 2 is told is what node 1 has; credentials travel in a file
cp /t/state.2 /t/m1; mapfile -t remote < /t/remote; mv /etc/elchi/settings.env /t/kept; echo ELCHI_GRAFANA_ALLOW_PLUGINS=stale > /etc/elchi/settings.env
bash try.sh "${remote[@]}" >/t/log 2>&1 || echo "node 2: $(tail -2 /t/log)"
mask(){ grep -v '^ELCHI_GRAFANA_ALLOW_PLUGINS=' "$1"; } # Grafana is on node 1 alone
yes "every setting without a flag is in that file" [ "$(for k in $(sed -n 's/^SETTINGS_NO_FLAG="\(.*\)"/\1/p' install.sh); do grep "^$k=" /opt/elchi-installer/.orch-secrets.env || echo "$k?"; done | paste -sd' ' -)" = 'ELCHI_TLS_ENABLED=true ELCHI_CLICKHOUSE_USERNAME=elchi ELCHI_CLICKHOUSE_TABLE=my_events ELCHI_LOG_REPORT_CALLER=false' ]
check "node 2 is told the same" <(mask /t/m1) <(mask /t/state); yes "and reads no settings of its own" [ "$(grep -c =stale /t/state)" = 0 ]; mv /t/kept /etc/elchi/settings.env
# upgrade.sh, its install.sh being the one above
upgrade(){ rm -f /t/state /t/config; mv install.sh /t/install.keep; cp try.sh install.sh; cp /t/install.keep install.sh.real
  bash upgrade.sh --skip-health-gate "$@" >/t/log 2>&1 || true; mv /t/install.keep install.sh; [ -f /t/state ] || { echo "upgrade: $(tail -3 /t/log)"; return 0; }; cp /t/state "/t/state.$N"; cp /t/config "/t/config.$N"; }
N=3; upgrade --ui-version=v9.9.9 --grafana-password=GPSECRET
check "an upgrade" /t/state.2 /t/state.3
yes "it writes no credential into its log or on a command line" [ "$(cat /t/log /t/argv | grep -cE 'GPSECRET|w#1|c:s@')" = 0 ]
check "and its backend configuration" /t/config.2 /t/config.3
# from an installer without settings.env: read back from what it rendered
rm /etc/elchi/settings.env; mkdir -p /etc/elchi/config/grafana
printf '[Service]\nEnvironment=TZ=Europe/Istanbul\n' > /etc/systemd/system/elchi-controller.service
printf 'ExecStart=vm \\\n  -storageDataPath=/data/vm \\\n  -retentionPeriod=90d \\\n' > /etc/systemd/system/elchi-victoriametrics.service
printf 'CLICKHOUSE_URI=clickhouse://c:s@ch.example.com:9000/ev?x=1&y=2\nCLICKHOUSE_DATABASE=ev\nRETENTION_DAYS=30\n' > /etc/elchi/collector.env
printf 'allow_loading_unsigned_plugins = pl\n' > /etc/elchi/config/grafana/grafana.ini
N=4; upgrade; cp /t/log /t/log.4
asked='^ELCHI_(MONGO_URI|MONGO_VERSION|MONGO_DATA_DIR|VM_RETENTION|VM_DATA_DIR|CLICKHOUSE_VERSION)=' # nowhere to be read; not used for an external one
check "the first upgrade of an older installation" <(grep -vE "$asked" /t/state.3) <(grep -vE "$asked" /t/state.4)
check "and its backend configuration, too" /t/config.3 /t/config.4
rm /etc/elchi/settings.env; N=4r; run --backend-version="$V"
check "a plain re-run of one" <(grep -vE "$asked" /t/state.3) <(grep -vE "$asked" /t/state.4r)
check "and its backend configuration as well" /t/config.3 /t/config.4r
# the release before wrote the login into the collector's address as it was typed
rm /etc/elchi/settings.env; printf 'MONGO_URI=mongodb://u:100%%Safe?cd&e=f@m1:27018,m2:27018/?authSource=src&replicaSet=rs9&tls=true&readPreference=nearest\n' >> /etc/elchi/collector.env
N=4u; run --backend-version="$V"
check "with a login no address can hold as it is" <(grep -vE "$asked" /t/state.3) <(grep -vE "$asked" /t/state.4u)
yes "the collector's own options are kept, nothing of the login" [ "$(grep ^ELCHI_MONGO_URI= /t/state.4u) $(cat /t/collector-uri)" = 'ELCHI_MONGO_URI=mongodb://m1:27018,m2:27018/?readPreference=nearest mongodb://u:p%20w%231@m1:27018,m2:27018/?authSource=src&replicaSet=rs9&tls=true&authMechanism=SCRAM-SHA-256&readPreference=nearest' ]
mv /etc/elchi/settings.env /t/kept; mv /etc/systemd/system/elchi-controller.service /etc/elchi/config/grafana/grafana.ini /t/
stops "what cannot be read back stops the re-run and is named" 'ELCHI_TIMEZONE=   \(install.sh --timezone=\)'
yes "all of it, and nothing else" [ "$(grep -oE '^  ELCHI_[A-Z_]+=' /t/log | tr -d ' ' | paste -sd, -)" = ELCHI_TIMEZONE=,ELCHI_GRAFANA_ALLOW_PLUGINS= ]
rm -f /t/state; mv install.sh /t/install.keep; cp try.sh install.sh; cp /t/install.keep install.sh.real; bash upgrade.sh --skip-health-gate >/t/log 2>&1 || true; mv /t/install.keep install.sh
yes "and the upgrade" [ "$(ls /t/state 2>/dev/null || true)$(grep -c 'ELCHI_TIMEZONE=   ' /t/log)" = 1 ]
N=4g; run --backend-version="$V" --timezone=Europe/Istanbul --grafana-allow-plugin=pl
check "given by hand it goes on, everything else as it was" <(grep -vE "$asked" /t/state.3) <(grep -vE "$asked" /t/state.4g)
mv /t/elchi-controller.service /etc/systemd/system/; mv /t/grafana.ini /etc/elchi/config/grafana/; cp /t/kept /etc/elchi/settings.env
for what in "cut short" empty; do
  if [ "$what" = empty ]; then : > /etc/elchi/settings.env; else head -c 700 /t/kept > /etc/elchi/settings.env; fi
  stops "settings that are $what stop the run" 'settings.env is not complete'
done
cp /t/kept /etc/elchi/settings.env
for what in NODES=10.0.0.1,10.0.0.2,10.0.0.9 MAIN_ADDRESS=other.example.com PORT=9443 MONGO_DATABASE=other MONGO_MODE=local TLS_ENABLED=false INSTALL_GSLB=1 CLICKHOUSE_URI=clickhouse://other:9000/ev; do
  k=ELCHI_${what%%=*}; { sed -E "/^$k=/d; /^# end/d" /t/kept; echo "ELCHI_$what"; echo '# end of the settings'; } > /etc/elchi/settings.env
  [ "$what" != MONGO_MODE=local ] || sed -i -E '/^ELCHI_MONGO_(URI|HOSTS)=/d' /etc/elchi/settings.env
  stops "a change nobody asked for stops the run: $k" "would change what runs now.*|$k="
done
cp /t/kept /etc/elchi/settings.env
touch /t/oldnode; cp /t/config.3 /t/config; rc=0; bash try.sh --backend-version="$V" --agent-auth=enforce >/t/log 2>&1 || rc=$?; echo "$rc" > /t/oldnode.rc; rm /t/oldnode
yes "enforce is not set while a node is not new, and the run says so" [ "$(sed -n 's/^ELCHI_AGENT_AUTH=//p' /etc/elchi/secrets.env) $(grep AGENT_AUTH "/etc/elchi/${V%%,*}/config-prod.yaml") $(grep -c 'is NOT set to enforce and stays' /t/log)" = 'warn ELCHI_AGENT_AUTH: "warn" 1' ]
yes "that run still ends in order: the firewall is settled, and it is complete with a remark (3)" [ "$(cat /t/settled /t/oldnode.rc | paste -sd' ' -)" = "settled 3" ]
N=5; run --backend-version="$V" --hostnames= --port=443 --gslb --no-demo --agent-auth=enforce
yes "a change that was asked for is said" [ "$(sed -n '/^CHANGE/,/^[^ C]/p' /t/log | grep -oE '^  [A-Z_]+' | tr -d ' ' | sort | paste -sd, -)" = AGENT_AUTH,INSTALL_GSLB,PORT ]
yes "a flag of the run wins, an empty one goes back to the default" [ "$(grep -E '^ELCHI_(HOSTNAMES|PORT|INSTALL_GSLB|ENABLE_DEMO|LOG_LEVEL)=' /t/state.5 | sort | paste -sd, -) $(grep AGENT_AUTH /t/config.5)" = 'ELCHI_ENABLE_DEMO=false,ELCHI_HOSTNAMES=,ELCHI_INSTALL_GSLB=1,ELCHI_LOG_LEVEL=debug,ELCHI_PORT=443 ELCHI_AGENT_AUTH: "enforce"' ]
# --gslb-auth=, with a CoreDNS that knows it
core=/etc/elchi/config/coredns/Corefile; signs(){ grep -c '^        require_signing$' $core || true; }
cp $core /t/core; stops "--gslb-auth=enforce with a CoreDNS that would not start is refused" 'needs a CoreDNS newer than 0.1.4' --gslb-auth=enforce --coredns-version=0.1.4
stops "a mode it does not have, too" "use observe or enforce" --gslb-auth=warn
yes "without it the Corefile has no line for it" [ "$(signs) $(grep -c '^$' $core)" = "0 $(( $(grep -c '^$' /t/core) ))" ]
run --backend-version="$V" --coredns-version=v0.1.5 --gslb-auth=enforce; got=$(signs); run --backend-version="$V" --coredns-version=v0.1.5
yes "--gslb-auth=enforce is in the Corefile, after a re-run too, and node 2 is told" [ "$got $(signs) $(grep -c -- '^--gslb-auth=enforce$' /t/remote)" = "1 1 1" ]
rm /etc/elchi/settings.env; run --backend-version="$V" --coredns-version=v0.1.5 --mongo-version=auto; yes "it is read back from the Corefile" [ "$(signs) $(grep -c '^ELCHI_GSLB_AUTH_MODE=enforce$' /etc/elchi/settings.env)" = "1 1" ]
run --backend-version="$V" --gslb-auth=observe; sed -i 's/^        webhook/        require_signing\n&/' $core
stops "a line put there by hand is not dropped without a word" "'enforce' runs, 'observe' would be installed: ELCHI_GSLB_AUTH_MODE=   .install.sh --gslb-auth=" --coredns-version=v0.1.5
sed -i '/require_signing/d' $core
N=6; run --backend-version="$V" --mongo-uri=mongodb://other:27017
yes "another database takes nothing of the one before" [ "$(grep -E '^ELCHI_MONGO_(HOSTS|USERNAME|PASSWORD|REPLICASET)=' /t/state.6 | paste -sd, -)" = 'ELCHI_MONGO_HOSTS=other:27017,ELCHI_MONGO_USERNAME=,ELCHI_MONGO_PASSWORD=,ELCHI_MONGO_REPLICASET=' ]
mongo(){ grep -E '^MONGODB_(HOSTS|USERNAME|PASSWORD|DATABASE|SCHEME|REPLICASET|TLS_ENABLED|AUTH_SOURCE)=' <(sed 's/: "/=/; s/"$//' "/t/config.$N") | cut -c9- | paste -sd' ' -; }
yes "nor its database, TLS and login database" [ "$(mongo)" = 'HOSTS=other:27017 USERNAME= PASSWORD= DATABASE=elchi SCHEME=mongodb REPLICASET= TLS_ENABLED=false AUTH_SOURCE=admin' ]
yes "and the collector logs in nowhere either" [ "$(cat /t/collector-uri)" = 'mongodb://other:27017/?authSource=admin' ]
N=7; run --backend-version="$V" '--mongo-uri=mongodb://us%40er:p%25w%3A1@a:27018,b/thedb?tls=true&replicaSet=rs1&authSource=log&readPreference=nearest'
yes "the address counts with everything it names" [ "$(mongo)" = 'HOSTS=a:27018,b USERNAME=us@er PASSWORD=p%w:1 DATABASE=thedb SCHEME=mongodb REPLICASET=rs1 TLS_ENABLED=true AUTH_SOURCE=log' ]
yes "and the collector is given the same" [ "$(cat /t/collector-uri)" = 'mongodb://us%40er:p%25w%3A1@a:27018,b:27017/?authSource=log&replicaSet=rs1&tls=true&readPreference=nearest' ]
N=8; run --backend-version="$V" '--mongo-uri=mongodb://u:p@a/thedb'
yes "a login database that is not named is the database, as for every driver" [ "$(mongo)" = 'HOSTS=a USERNAME=u PASSWORD=p DATABASE=thedb SCHEME=mongodb REPLICASET= TLS_ENABLED=false AUTH_SOURCE=thedb' ]
N=9; run --backend-version="$V" --mongo-hosts=c:1 --mongo-username=v --mongo-password=q
yes "new hosts replace the address, too" [ "$(mongo) $(cat /t/collector-uri)" = 'HOSTS=c:1 USERNAME=v PASSWORD=q DATABASE=elchi SCHEME=mongodb REPLICASET= TLS_ENABLED=false AUTH_SOURCE=admin mongodb://v:q@c:1/?authSource=admin' ]
N=10; run --backend-version="$V" --mongo=local
yes "back to the own database: nothing is left of the other" [ "$(grep -cE 'c:1|: "v"|: "q"' /t/config.10) $(grep -cE '^ELCHI_MONGO_(URI|HOSTS|USERNAME|PASSWORD)=' /etc/elchi/settings.env) $(grep -c 'c:1' /t/collector-uri)" = "0 0 0" ]
stops "the own database and an address at once are refused" 'give one of the two' --mongo=local --mongo-uri=mongodb://a
N=11; run --backend-version="$V" --grafana-allow-plugin=a --grafana-allow-plugin=b,a; run --backend-version="$V" --grafana-allow-plugin=a --grafana-allow-plugin=b,a
yes "a list flag given again is the list, not twice the list" grep -qx 'ELCHI_GRAFANA_ALLOW_PLUGINS=a,b' /t/state.11
cp /etc/elchi/secrets.env /t/before
bash try.sh --backend-version="$V" --agent-auth=off >/t/log 2>&1 && echo "an unknown mode is taken" || check "an unknown mode is refused and changes nothing" /t/before /etc/elchi/secrets.env
rm -f try.sh try.sh.real install.sh.real
BODY
)
IN
) || out+=$'\n'"stopped"
  same "keep, standalone" "$out" 56
}
keep_swarm(){
  local out
  out=$(sh_in "$VARIANTS" <<IN 2>&1
$KEEP
$(cat <<'BODY'
cd /t/deploy/docker; rm -rf /etc/elchi
{ sed '$d' install.sh; cat <<'TRY'
main(){ # the order of the real one, without docker
  [ "$(sed -n '/^main()/,$p' "$0.real" | grep -oE '^  (etc_prepare|settings::save|secrets::mint|render::all)' | tr -d ' ' | paste -sd, -)" = etc_prepare,settings::save,secrets::mint,render::all ] || die "main changed"
  etc_prepare; settings::save "$SETTINGS_FILE" || die "not saved"; secrets::mint; tls_setup; render::all; stackgen::generate
  # is every service new?
  sleep(){ :; }; backends_old(){ [ ! -f /t/oldnode ] || cat /t/oldnode; }; verify_bind_sources(){ :; }; distribute_etc(){ :; }; deploy(){ :; }; health_wait(){ :; }; summary(){ echo SUMMARY; }
  eval "the_end(){ $(sed -n '/^  enforce_last$/,/^}/p' "$0.real")"
  end_rc=0; ( the_end ) || end_rc=$?; [ "$end_rc" = 0 ] || exit "$end_rc"
  etc_harden; render::_mongo_uri > /t/collector-uri
  # what is copied to the other nodes
  eval "$(sed -n '/^distribute_etc()/,/^}/p' "$0.real")"; rm -rf /t/node2; mkdir /t/node2
  ( ELCHI_NODES=h1,h2; unset ELCHI_NO_SSH; ssh::configure(){ :; }; ssh::is_local(){ [ "$1" = h1 ]; }; ssh::_wrap(){ tar -C /t/node2 -xpf -; }; ssh::run_root(){ tar -C /t/node2 -xpf -; }
    ssh::copy_tree(){ local src=$2; shift 3; tar -C "$src" "$@" -cf - . | tar -C /t/node2 -xpf -; }; distribute_etc )
  cp "$CONFIG_DIR"/config-prod-*1.39.4.yaml /t/config; cp "$GEN_DIR/stack.yml" /t/stack
  for k in $SETTINGS_KEPT; do echo "$k=${!k:-}"; done > /t/state
}
main "$@"
TRY
} > try.sh; cp install.sh try.sh.real
export HOME=/t/home
run(){ bash try.sh "$@" >/t/log 2>&1 || { echo "run ($*): $(tail -2 /t/log)"; return 0; }; for f in state config stack; do cp /t/$f "/t/$f.$N"; done; }
kept(){ cat /etc/elchi/secrets/settings.env /etc/elchi/config/config-prod-*1.39.4.yaml /etc/elchi/secrets/ELCHI_*_AUTH 2>&1 || true; }
stops(){ local n=$1 p=$2 rc=0; shift 2; kept > /t/kept.0; bash try.sh --backend-version="$V" "$@" >/t/log 2>&1 || rc=$?; kept > /t/kept.1
  if [ "$rc" = 0 ]; then echo "$n: it went on"; elif ! grep -qE -- "$p" /t/log; then echo "$n: $(tail -2 /t/log)"; else check "$n" /t/kept.0 /t/kept.1; fi; }
V=$1
all=(--nodes=h1,h2 --main-address=elchi.example.com --port=8443 --tls-san=a.example.com --image-repo=r.example/x --no-ssh --ssh-user=me --ssh-port=2222 --ssh-key=/k --no-tune-host --overlay-mtu=1400
  "--placement-m1=node.labels.a == b" --mongo=external "--mongo-uri=mongodb://u:p%20w@m1:27018/mydb?tls=true&x=1" --mongo-hosts=m1:27018 --mongo-username=u "--mongo-password=p w" --mongo-database=mydb --mongo-replicaset=rs9
  --no-collector --clickhouse=external "--clickhouse-uri=clickhouse://c:s@ch:9000/ev?a=1&b=2" --vm=external --vm-endpoint=http://vm.example.com:8428
  --no-gslb --gslb-zone=z.example.com --gslb-publish --gslb-forwarders=1.1.1.1 --gslb-regions=eu --enable-demo --log-level=debug --ui-port=8088 --outbound-loopback-ports=8389 --trusted-proxies=203.0.113.0/24
  --service-auth=enforce --agent-auth=warn --proxy-auth=enforce)
N=1; run "${all[@]}" --backend-version="$1"
yes "the flags' settings are there" [ "$(grep -c '=.' /t/state.1)" -ge 30 ]
printf the-one-before > /etc/elchi/secrets/ELCHI_JWT_SECRET_PREVIOUS # a rotation under way
N=2; run --backend-version="$1"
check "a re-run without a flag" /t/state.1 /t/state.2
check "and its backend configuration, but for the rotation" <(sed 's/^ELCHI_JWT_SECRET_PREVIOUS: ""/ELCHI_JWT_SECRET_PREVIOUS: "the-one-before"/' /t/config.1) /t/config.2
check "and its services" <(sed 's/cfghash: .*//' /t/stack.1) <(sed 's/cfghash: .*//' /t/stack.2)
yes "the modes are the given ones" [ "$(grep -oE '^ELCHI_(SERVICE|AGENT|XDS)_AUTH: "[a-z]+"' /t/config.2 | paste -sd, -)" = 'ELCHI_SERVICE_AUTH: "enforce",ELCHI_AGENT_AUTH: "warn",ELCHI_XDS_AUTH: "enforce"' ]
yes "whose word is taken for an address" [ "$(grep -E '^ELCHI_(OUTBOUND_LOOPBACK_PORTS|TRUSTED_PROXIES):' /t/config.2 | cut -d' ' -f2 | paste -sd' ' -)" = '"8389" "203.0.113.0/24"' ]
stops "a list the controller could not read is refused" 'trusted-proxies: a comma' --trusted-proxies=lb.example.com
yes "the controllers have a name each, and none is set for all" [ "$(awk '/^  elchi-controller-/{f=1} f && $1 == "hostname:" {print $2; f=0}' /t/stack.2 | paste -sd, -) $(grep -c '^CONTROLLER_ID' /t/config.2)" = "node1,node2 0" ]
yes "the settings are root's alone" [ "$(stat -c %a /etc/elchi/secrets/settings.env)" = 600 ]
yes "only what a container mounts is readable for it" [ "$(find /etc/elchi/secrets -type f -perm /077 -printf '%f\n' | sort | paste -sd, -)" = ELCHI_GRAFANA_PASSWORD ]
yes "and only that goes to the other nodes" [ "$(find /t/node2/secrets -type f -printf '%f\n' | sort | paste -sd, -) $(ls /t/node2/config | grep -c config-prod)" = "ELCHI_GRAFANA_PASSWORD 2" ]
yes "the backend commands are given 30 s to stop" [ "$(awk '/^  [a-z]/{s=$1} $1 == "stop_grace_period:" {print s $2}' /t/stack.2 | sort | paste -sd' ' -)" = "$(awk '/^  elchi-(registry|controller-node|cp-)/{print $1 "30s"}' /t/stack.2 | sort | paste -sd' ' -)" ]
mv install.sh /t/install.keep; cp try.sh install.sh; cp /t/install.keep install.sh.real
bash upgrade.sh --backend-version="$1" --ui-version=v9.9.9 >/t/log 2>&1 || echo "upgrade: $(tail -2 /t/log)"; mv /t/install.keep install.sh
check "an upgrade" /t/state.2 /t/state; check "and its backend configuration" /t/config.2 /t/config
# from an installer without settings.env
cp /etc/elchi/secrets/settings.env /t/kept; rm /etc/elchi/secrets/settings.env
stops "without kept settings, what cannot be read back is asked for" 'ELCHI_NODES=   \(install.sh --nodes=\)'
yes "that alone" [ "$(grep -oE '^  ELCHI_[A-Z_]+=' /t/log | tr -d ' ' | paste -sd, -)" = ELCHI_NODES= ]
printf 'MONGO_URI=mongodb://u:100%%Safe?c&e=f@m1:27018/?authSource=mydb&x=1\n' > /etc/elchi/config/collector.env
N=2r; run --backend-version="$1" --nodes=h1,h2
yes "of the collector's address its own options" grep -qx 'ELCHI_MONGO_URI=mongodb://m1:27018/?x=1' /t/state.2r
asked='^ELCHI_(TLS_SAN|NO_SSH|SSH_USER|SSH_PORT|SSH_KEY|MONGO_URI|GSLB_ZONE|GSLB_PUBLISH|GSLB_FORWARDERS|GSLB_REGIONS|CLICKHOUSE_URI|CLICKHOUSE_MODE)=' # not part of what runs (no GSLB, no collector)
check "the rest is read from the stack" <(grep -vE "$asked" /t/state.2) <(grep -vE "$asked" /t/state.2r)
check "its backend configuration is as it was" /t/config.2 /t/config.2r
check "and its services are" <(sed 's/cfghash: .*//' /t/stack.2) <(sed 's/cfghash: .*//' /t/stack.2r)
for what in "cut short" empty; do
  if [ "$what" = empty ]; then : > /etc/elchi/secrets/settings.env; else head -c 700 /t/kept > /etc/elchi/secrets/settings.env; fi
  stops "settings that are $what stop the run" 'settings.env is not complete'
done
for what in MONGO_DATABASE=other INSTALL_GSLB=1 VM_ENDPOINT=http://other:8428; do
  k=ELCHI_${what%%=*}; { sed -E "/^$k=/d; /^# end/d" /t/kept; echo "ELCHI_$what"; echo '# end of the settings'; } > /etc/elchi/secrets/settings.env
  stops "a change nobody asked for stops the run: $k" "$k="
done
cp /t/kept /etc/elchi/secrets/settings.env
echo elchi_elchi-registry > /t/oldnode; rc=0; bash try.sh --backend-version="$1" --agent-auth=enforce >/t/log 2>&1 || rc=$?; rm /t/oldnode
yes "enforce is not set while a service is not new; the run names it, ends with the summary and with 3" [ "$rc $(cat /etc/elchi/secrets/ELCHI_AGENT_AUTH) $(grep -c SUMMARY /t/log) $(tail -1 /t/log | grep -c 'NOT set to enforce.*: elchi_elchi-registry\.')" = "3 warn 1 1" ]
N=3; run --backend-version="$1" --tls-san= --port=443 --gslb --collector --tune-host --ssh --no-demo --no-gslb-publish --agent-auth=enforce
yes "a flag of the run wins, an empty one goes back to the default" [ "$(grep -E '^ELCHI_(TLS_SAN|PORT|INSTALL_GSLB|INSTALL_COLLECTOR|TUNE_HOST|NO_SSH|ENABLE_DEMO|GSLB_PUBLISH|LOG_LEVEL)=' /t/state.3 | cut -c7- | paste -sd, -) $(grep AGENT_AUTH /t/config.3)" = 'PORT=443,TLS_SAN=,NO_SSH=0,TUNE_HOST=1,INSTALL_COLLECTOR=1,INSTALL_GSLB=1,GSLB_PUBLISH=0,ENABLE_DEMO=false,LOG_LEVEL=debug ELCHI_AGENT_AUTH: "enforce"' ]
N=4; run --backend-version="$1" --port=80; N=5; run --backend-version="$1" --port=443
yes "TLS follows the port when nobody chose" [ "$(grep -h '^ELCHI_TLS_ENABLED' /t/config.4 /t/config.5 | paste -sd, -)" = 'ELCHI_TLS_ENABLED: "false",ELCHI_TLS_ENABLED: "true"' ]
mongo(){ grep -hE '^MONGODB_(HOSTS|USERNAME|PASSWORD|DATABASE|REPLICASET|TLS_ENABLED|AUTH_SOURCE)=' <(sed 's/: "/=/; s/"$//' "/t/config.$N") | cut -c9- | paste -sd' ' -; }
N=6; run --backend-version="$1" '--mongo-uri=mongodb://us%40er:p%25w%3A1@a:27018,b/thedb?tls=true&authSource=log&readPreference=nearest'
yes "a new address of the database replaces the one before, with everything it names" [ "$(mongo)" = 'HOSTS=a:27018,b USERNAME=us@er PASSWORD=p%w:1 DATABASE=thedb REPLICASET= TLS_ENABLED=true AUTH_SOURCE=log' ]
yes "for the collector, too" [ "$(cat /t/collector-uri)" = 'mongodb://us%40er:p%25w%3A1@a:27018,b:27017/?authSource=log&tls=true&readPreference=nearest' ]
N=6n; run --backend-version="$1" --mongo-uri=mongodb://other:27017
yes "a database without a login is given none, not the own one's" [ "$(mongo) $(cat /t/collector-uri)" = 'HOSTS=other:27017 USERNAME= PASSWORD= DATABASE=elchi REPLICASET= TLS_ENABLED=false AUTH_SOURCE=admin mongodb://other:27017/?authSource=admin' ]
N=7; run --backend-version="$1" --mongo=local
yes "back to the own database: nothing is left of the other" [ "$(mongo | grep -cE 'thedb|us@er|a:27018') $(cat /t/collector-uri | grep -cE 'us%40er|a:27018') $(grep -cE '^ELCHI_MONGO_(URI|HOSTS|USERNAME|PASSWORD)=' /etc/elchi/secrets/settings.env)" = "0 0 0" ]
cp /t/home/.elchi-docker/gen/stack.yml /t/before; bash try.sh.real --backend-version="$1" --dry-run --port=9443 >/t/log 2>&1 || echo "dry-run: $(tail -2 /t/log)"
check "a dry run leaves the running stack's file alone" /t/before /t/home/.elchi-docker/gen/stack.yml

# one spelling of an external VictoriaMetrics
for e in vm.example.com:8428 http://vm.example.com:8428//; do
  N=8; run --backend-version="$1" --vm=external --vm-endpoint="$e"; cp /etc/elchi/config/grafana/datasources/datasources.yaml /t/ds; N=9; run --backend-version="$1"
  check "--vm-endpoint=$e goes on without the flag" /t/state.8 /t/state.9; check "and Grafana's address stays" /t/ds /etc/elchi/config/grafana/datasources/datasources.yaml
done
yes "it is that address" grep -q 'url: "*http://vm.example.com:8428"*$' /t/ds

# --gslb-auth=
core=/etc/elchi/config/Corefile; signs(){ grep -c '^        require_signing$' $core || true; }
stops "--gslb-auth=enforce with a CoreDNS that would not start is refused" 'needs a CoreDNS newer than 0.1.4' --gslb-auth=enforce --coredns-version=0.1.4
got=$(signs); run --backend-version="$1" --coredns-version=v0.1.5 --gslb-auth=enforce; got+=$(signs); run --backend-version="$1" --coredns-version=v0.1.5
yes "--gslb-auth=enforce is in the Corefile, after a re-run too" [ "$got$(signs)" = 011 ]
rm /etc/elchi/secrets/settings.env; run --backend-version="$1" --coredns-version=v0.1.5 --nodes=h1,h2 --placement-m1=; yes "and is read back from it" [ "$(signs)$(grep -c '^ELCHI_GSLB_AUTH_MODE=enforce$' /t/state)" = 11 ]
run --backend-version="$1" --gslb-auth=observe

# images and the DNS node's address of one's own
image(){ awk -v s="  $1:" '$0 == s {f=1} f && $1 == "image:" {print $2; exit}' /t/stack; }
export ELCHI_VM_IMAGE=mirror:5000/vm:v1.93.5 ELCHI_GRAFANA_IMAGE=mirror:5000/grafana:1.2.3 ELCHI_GSLB_NODE_IP=192.0.2.9
run --backend-version="$1" --vm=local; unset ELCHI_VM_IMAGE ELCHI_GRAFANA_IMAGE ELCHI_GSLB_NODE_IP; run --backend-version="$1"
yes "images of one's own and the DNS node's address are kept" [ "$(image elchi-victoriametrics) $(image elchi-grafana) $(grep -c 'node_ip 192.0.2.9$' $core)" = "mirror:5000/vm:v1.93.5 mirror:5000/grafana:1.2.3 1" ]
yes "one with another tag than the installer's is named" [ "$(grep -oE 'ELCHI_[A-Z]+_IMAGE=[^ ]+ is used' /t/log | paste -sd, -)" = 'ELCHI_GRAFANA_IMAGE=mirror:5000/grafana:1.2.3 is used' ]
sed -i 's/^ELCHI_DEFAULT_ENVOY_IMAGE=.*/ELCHI_DEFAULT_ENVOY_IMAGE="envoyproxy\/envoy:v9.9.9"/' versions.env
rm /etc/elchi/secrets/settings.env; run --backend-version="$1" --nodes=h1,h2 --placement-m1=
yes "they are read back from the stack; the installer's own move with it" [ "$(image elchi-victoriametrics) $(image elchi-envoy) $(grep -c 'node_ip 192.0.2.9$' $core) $(grep -c '^ELCHI_[A-Z]*_IMAGE=.' /t/state)" = "mirror:5000/vm:v1.93.5 envoyproxy/envoy:v9.9.9 1 2" ]

# the UI's address as installers until 2026-07 wrote it
ui=/etc/elchi/config/ui-config.js; api(){ sed -n 's/^ *API_URL: *\(.*\),$/\1/p' $ui; }
run --backend-version="$1" --port=8443
for e in https://elchi.example.com:8443 https://ui.example.com; do
  sed -i "s~^\( *API_URL: \).*~\1\"$e\",~" $ui; rm -f /etc/elchi/secrets/settings.env; run --backend-version="$1" --nodes=h1,h2 --placement-m1=; run --backend-version="$1" --port=9443; echo "$(api)"
  run --backend-version="$1" --port=8443
done > /t/api
yes "the main address in it was nobody's choice, another one was" [ "$(paste -sd' ' /t/api)" = 'window.location.origin "https://ui.example.com"' ]
rm -f try.sh try.sh.real install.sh.real
BODY
)
IN
) || out+=$'\n'"stopped"
  same "keep, swarm" "$out" 45
}
# What happens to the files themselves: a full disk, a rotation that fails, what
# a node says of itself. The installers' own functions, with stubs around them.
keep_files(){
  local out
  out=$(sh_in <<IN 2>&1
$KEEP
$(cat <<'BODY'
cd /t/deploy; getent group elchi >/dev/null || { groupadd elchi; useradd -g elchi elchi; }
# full WHAT FILE COMMAND — on a full disk the command fails and the file stays
full(){ local n=$1 f=$2 rc=0; shift 2; cp "$f" /t/good; dd if=/dev/zero of=/small/fill bs=512 >/dev/null 2>&1 || true
  ( set -e; "$@" ) >/t/log 2>&1 || rc=$?; rm -f /small/fill
  if [ "$rc" = 0 ]; then echo "$n: it says all is well"; else check "$n" /t/good "$f"; fi; }
for d in standalone docker; do
  ( . $d/lib/settings.sh; SETTINGS_KEPT="A B"; A=1; B=$(printf 'x%.0s' $(seq 9000)); settings::save /small/$d.env )
  full "disk full, $d: the settings of before stay, and it is said" /small/$d.env bash -c ". $d/lib/settings.sh; SETTINGS_KEPT='A B'; A=2; B=\$(printf 'y%.0s' \$(seq 9000)); settings::save /small/$d.env"
done
rm -f /small/*.env; printf 'ELCHI_JWT_SECRET=one\nELCHI_X=%s\n' "$(printf 'x%.0s' $(seq 9000))" > /small/secrets.env; chmod 600 /small/secrets.env
sa='cd standalone; . lib/common.sh; . lib/secrets.sh; . lib/topology.sh; . lib/backend.sh'
full "disk full, standalone: so do the secrets" /small/secrets.env bash -c "export ELCHI_ETC=/small; $sa; secrets::set ELCHI_JWT_SECRET two"
mkdir /small/v; { echo 'ELCHI_JWT_SECRET: "one"'; printf 'X: %s\n' "$(printf 'x%.0s' $(seq 5000))"; } > /small/v/config-prod.yaml; sed -i 's/=one/=two/' /small/secrets.env
full "disk full, standalone: so does the backend's configuration" /small/v/config-prod.yaml bash -c "export ELCHI_ETC=/small; $sa; backend::sync_from_secrets"
rm -rf /small/*; mkdir /small/s; printf one > /small/s/ELCHI_AGENT_AUTH
dk='cd docker; export SECRETS_DIR=/small/s CONFIG_DIR=/small/c; . lib/common.sh; . lib/settings.sh; . lib/render.sh; . lib/secrets.sh; require_cmd(){ :; }'
full "disk full, swarm: so does a mode" /small/s/ELCHI_AGENT_AUTH bash -c "$dk; ELCHI_AGENT_AUTH=warn secrets::mint"
rm -rf /small/*

# is this node new? (backend::node_current)
mkdir -p /t/proc/11 /t/proc/12 /t/proc/13; echo "has ELCHI_XDS_AUTH" > /t/new; echo "has not" > /t/old
all="elchi-registry.service:11 elchi-controller.service:12 elchi-control-plane-v1@0.service:13"
node(){ local n=$1 want=$2 units=$3 i; for i in 11 12 13; do ln -sfn "/t/$4" "/t/proc/$i/exe"; done; [ -z "${5:-}" ] || ln -sfn "$5" /t/proc/13/exe
  got=$(UNITS=$units ELCHI_PROC=/t/proc bash -c "$sa"'
systemctl(){ local u; case "$1" in
  list-units) for u in $UNITS; do echo "${u%:*} loaded active running x"; done ;;
  show) for u in $UNITS; do [ "${u%:*}" != "${@: -1}" ] || echo "${u#*:}"; done ;;
  is-active) case " $UNITS " in *" ${@: -1}:0 "*) return 1 ;; esac ;; esac; }
backend::node_current >/dev/null 2>&1 && echo new || echo old'); yes "a node, $n: $want" [ "$got" = "$want" ]; }
node "all on the new version" new "$all" new
node "all on the one before" old "$all" old
node "one on the one before" old "$all" new /t/old
node "one still running a binary that was replaced" old "$all" new "/t/new (deleted)"
node "one that does not run" old "${all/:13/:0}" new
node "no control plane to be seen" old "elchi-registry.service:11 elchi-controller.service:12" new
node "nothing to be seen" old "" new

# is every service new? (backends_old)
sw(){ local n=$1 want=$2 got; got=$(TASKS=$3 LS=${4:-0} bash -c "$dk; . lib/stackgen.sh; ELCHI_IMAGE_REPO=r:5000/x STACK_NAME=elchi ELCHI_BACKEND_VARIANTS=v2,v3; "'
set -o pipefail; eval "$(sed -n "/^backends_old()/,/^}/p" install.sh)"
docker(){ case "$1 $2" in "service ls") [ "$LS" = 0 ] || return 1; printf "%s\n" elchi_elchi-registry elchi_elchi-controller-node1 elchi_elchi-cp-1-40-2-node1 elchi_elchi-ui other_elchi-registry ;;
  "service ps") [ "$TASKS" != fail ] || return 1; printf "$TASKS" ;; esac; }
backends_old' 2>/dev/null | sed 's/elchi_elchi-//' | paste -sd, -); yes "the stack, $n: ${want:-all new}" [ "$got" = "$want" ]; }
r="elchi_elchi-registry.n1 r:5000/x/elchi-backend" c="elchi_elchi-controller-node1.1 r:5000/x/elchi-backend" p="elchi_elchi-cp-1-40-2-node1.1 r:5000/x/elchi-backend"
sw "all on this run's images" '' "$r:v2@sha256:a Running 5 seconds ago\n$c:v2 Running 1 minute ago\n$p:v3 Running 1 minute ago\n"
sw "one on another" registry "$r:v2 Running 5 seconds ago\n${r/n1/n2}:v1 Running 1 minute ago\n$c:v2 Running 1 minute ago\n$p:v3 Running 1 minute ago\n"
sw "one that is starting" cp-1-40-2-node1 "$r:v2 Running 5 seconds ago\n$c:v2 Running 1 minute ago\n$p:v3 Starting 1 second ago\n"
sw "one without a task" controller-node1 "$r:v2 Running 5 seconds ago\n$p:v3 Running 1 minute ago\n"
sw "tasks that cannot be listed" registry,controller-node1,cp-1-40-2-node1 fail
sw "services that cannot be listed" "none can be listed" "$r:v2 Running 5 seconds ago\n" 1

# the stack's name: kept, and a second one from the same files is refused
one(){ LIST=$2 ST=$1 bash -c "$dk; CONFIG_DIR=/etc/elchi/config ELCHI_ETC=/etc/elchi ELCHI_PORT=443 STACK_NAME=\$ST; "'
eval "$(sed -n "/^one_stack()/,/^}/p" install.sh)"
docker(){ case "$2" in ls) echo id ;; inspect) printf "$LIST" ;; esac; }; one_stack; echo went on' 2>&1 | grep -oE 'went on|runs from.*second one|--stack-name=[a-z]*|port 443 is published by the service [a-z_-]*' | paste -sd, -; }
prod='prod_elchi-ui|prod|/etc/elchi/config/ui-config.js |\nprod_elchi-envoy|prod|/etc/elchi/config/envoy.yaml |443 \n'
yes "its own stack goes on" [ "$(one prod "$prod")" = "went on" ]
yes "another one from the same files does not, and is named" [ "$(one elchi "$prod")" = "runs from /etc/elchi, and this run would deploy a second one,--stack-name=prod" ]
yes "nor one that holds the port" [ "$(one elchi "${prod//etc/srv}")" = "port 443 is published by the service prod_elchi-envoy,--stack-name=prod" ]
yes "a second installation of its own files and port does" [ "$(one elchi "${prod//443/8443}" | grep -c second)$(one two "$(sed 's/443/8443/g; s/etc/srv/g' <<<"$prod")")" = "1went on" ]

# a node that is added is given the key and the user on record
mkdir -p /t/ssh; for t in ssh ssh-keygen ssh-copy-id sshpass; do printf '#!/bin/bash\necho "%s $*" >> /t/ssh/calls; [ "%s" != ssh ] || case "$*" in *"-i /t/k "*me@h[23]*) ;; *) exit 255 ;; esac\n' $t $t > /t/ssh/$t; chmod +x /t/ssh/$t; done
touch /t/k; mkdir -p /t/add/secrets /t/home/.ssh; printf 'ELCHI_STACK_NAME=prod\nELCHI_NODES=h1,h2\nELCHI_MAIN_ADDRESS=a.example\nELCHI_SSH_KEY=/t/k\nELCHI_SSH_USER=me\n# end of the settings\n' > /t/add/secrets/settings.env
{ sed '$d' docker/install.sh; cat <<'TRY'
docker(){ case "$1 $2" in "node ls") echo 1; echo 2 ;; "node inspect") case "$*" in *State*) echo ready ;; *) printf 'h%s\t\t\n' "$3" ;; esac ;; "swarm join-token") echo tok ;; esac; }
orchestrate_swarm; settings::save "$SETTINGS_FILE"; echo "stack=$STACK_NAME"
TRY
} > docker/add.sh
( export HOME=/t/home PATH=/t/ssh:$PATH ELCHI_NON_INTERACTIVE=1; bash docker/add.sh --etc-dir=/t/add --nodes=h1,h2,h3 ) >/t/log 2>&1 || echo "a node is added: $(tail -2 /t/log)"; rm docker/add.sh
yes "a node is added with the key on record, and only with it" [ "$(grep -vc '^ssh .*-i /t/k .*me@h[23]' /t/ssh/calls) $(grep -c 'me@h3 .*swarm.*join' /t/ssh/calls) $(grep -E '^ELCHI_SSH_(KEY|USER)=' /t/add/secrets/settings.env | paste -sd' ' -)" = "0 1 ELCHI_SSH_USER=me ELCHI_SSH_KEY=/t/k" ]
yes "the stack's name is kept, too" [ "$(tail -1 /t/log) $(grep -c '^ELCHI_STACK_NAME=prod$' /t/add/secrets/settings.env)" = "stack=prod 1" ]

# uninstall --purge: that stack, and the CA beside the tree
mkdir -p /t/add.ca; touch /t/add.ca/ca.key; printf '#!/bin/bash\necho "$*" >> /t/ssh/docker\n' > /t/ssh/docker.sh; mkdir /t/dbin; mv /t/ssh/docker.sh /t/dbin/docker; chmod +x /t/dbin/docker
( export HOME=/t/home PATH=/t/dbin:$PATH; bash docker/uninstall.sh --purge --etc-dir=/t/add ) >/t/log 2>&1 || echo "uninstall: $(tail -2 /t/log)"
yes "uninstall --purge removes the stack on record and the CA's key" [ "$(grep -c '^stack rm prod$' /t/ssh/docker) $(ls -d /t/add /t/add.ca 2>/dev/null | wc -l)" = "1 0" ]

# another --coredns-version= is installed over the one that is there
mkdir -p /opt/elchi/bin; printf '#!/bin/sh\necho dns.elchi\n' > /opt/elchi/bin/coredns-elchi; chmod +x /opt/elchi/bin/coredns-elchi
( cd standalone; . lib/common.sh; . lib/coredns.sh; secrets::value(){ echo s; }; binary::download_and_verify(){ echo "$1 $2 $3" > /t/dl; exit 0; }; coredns::render_corefile(){ exit 0; }
  ELCHI_INSTALL_GSLB=1 ELCHI_COREDNS_VERSION=v0.1.5 ELCHI_ARCH=amd64; coredns::setup ) >/dev/null 2>&1 || true
yes "another CoreDNS version replaces the installed one" [ "$(grep -c '/elchi-gslb-v0.1.5/coredns-elchi-linux-amd64 .*\.sha256 /opt/elchi/bin/coredns-elchi$' /t/dl 2>/dev/null)" = 1 ]

# a deploy is finished when the new tasks are up, not while the old ones still are
for s in "old,- a" "new,-updating a" "new,-completed " "new,- "; do
  got=$(NOW=${s%% *} bash -c 'eval "$(sed -n "/^tasks_outdated()/,/^}/p" docker/install.sh)"; STACK_NAME=x
docker(){ case "$1 $2" in "stack services") echo i1 ;; "service inspect") echo "S i1 a ${NOW#*,} new" ;; "service ps") echo t1 ;; "inspect --type") echo "T i1 ${NOW%,*}" ;; esac; }; tasks_outdated' 2>&1)
  yes "a service with a task that is ${s%% *} is $([ -n "${s#* }" ] && echo "still being updated" || echo done)" [ "$got" = "${s#* }" ]
done

# the system's own updates restart a service after each package, 11 times in 3
# minutes measured: at 5 a minute systemd left mongod down. A service that
# crashes at once must still reach the limit.
for f in mongodb clickhouse; do
  read -r every most wait < <(sed -nE 's/^(StartLimitIntervalSec|StartLimitBurst|RestartSec)=([0-9]+)s?$/\2/p' standalone/lib/$f.sh | paste -sd' ' -)
  yes "$f outlives a round of system updates, a crash loop still ends" [ "$((most >= 20)) $((most * (wait + 1) < every))" = "1 1" ]
done

# what the DNS node says of itself reaches the operator (curl -f drops the body of a 503)
for s in healthy degraded; do
  got=$(S=$s bash -c 'eval "$(sed -n "/^  # GSLB CoreDNS plugin webhook/,/^  fi/p" standalone/lib/verify.sh | sed "1i gslb(){" ; echo "}")"
ELCHI_INSTALL_GSLB=1 ELCHI_PORT_COREDNS_WEBHOOK=1; verify::_tcp(){ :; }; log::ok(){ echo "ok $*"; }; log::warn(){ echo "warn $*"; }
curl(){ local a; [ "$S" = healthy ] || for a in "$@"; do [[ "$a" =~ ^(-[a-zA-Z]*f[a-zA-Z]*|--fail)$ ]] && return 22; done; echo "{\"status\":\"$S\"}"; }; gslb' 2>&1)
  yes "a DNS node that is $s is said to be" [ "$(cut -d' ' -f1-4 <<<"$got")" = "$([ $s = healthy ] && echo ok || echo warn) coredns plugin: $s" ]
done

yes "no installer gives a program a password as an argument" [ -z "$(grep -rnE -- 'sshpass -p|-pass "?pass:|--password "?\$|-p "?\$(pwd|\{?root_pwd)|reset-admin-password "' standalone docker | grep -v '\.md:')" ]
yes "the backend's units have 30 s to stop" [ "$(cat standalone/lib/controller.sh standalone/lib/registry.sh standalone/templates/elchi-control-plane@.service.tmpl | grep -c '^TimeoutStopSec=30s$')" = 3 ]
BODY
)
IN
) || out+=$'\n'"stopped"
  same "keep, files" "$out" 36
}
# A rotation of the JWT secret, the backend's elchi-reencrypt being a stub that
# tells what it was given: RC is its exit code.
keep_rotation(){
  local out
  out=$(sh_in <<IN 2>&1
$KEEP
$(cat <<'BODY'
cd /t/deploy; export ELCHI_ETC=/t/rot ELCHI_NON_INTERACTIVE=1; rm -rf /t/rot; mkdir -p /t/rot
reen='echo "$ELCHI_REENCRYPT_OLD_SECRET>$ELCHI_REENCRYPT_NEW_SECRET $*" >> /t/reen; exit "$(cat /t/rc)"'
printf '#!/bin/bash\n[ "$2" != --help ] || exit 0\n%s\n' "$reen" > /t/backend; chmod +x /t/backend
{ sed '/^# ----- dispatch/,$d' standalone/elchi-stack | sed 's/^require_root$/:/'; } > /t/stack-lib
sa(){ ( cd standalone; bash -c '. lib/common.sh; . lib/secrets.sh; . lib/topology.sh; . lib/backend.sh
eval "$(sed -n "/^rotate::reencrypt_jwt()/,/^}/p; /^rotate::reseal()/,/^}/p; /^cmd_rotate_secret()/,/^}/p" elchi-stack)"
elchi_backend_binary(){ echo /t/backend; }; elchi_version_dir(){ echo /t/rot/v; }; _ship_backend_config(){ backend::sync_from_secrets; echo shipped; }
cmd_rotate_secret "$1"' _ "$1" ) >/t/log 2>&1; }
s(){ sed -n "s/^$1=//p" /t/rot/secrets.env; }
printf 'cluster:\n  backend_variants:\n    - v\n' > /t/rot/topology.full.yaml; mkdir /t/rot/v; printf 'ELCHI_JWT_SECRET: "one"\nELCHI_JWT_SECRET_PREVIOUS: ""\n' > /t/rot/v/config-prod.yaml
printf 'ELCHI_JWT_SECRET=one\nELCHI_GSLB_SECRET=g\n' > /t/rot/secrets.env; getent group elchi >/dev/null || groupadd elchi
echo 1 > /t/rc; sa jwt && echo "standalone: a failed re-encryption is taken"
yes "standalone: a failed re-encryption leaves the secret" [ "$(s ELCHI_JWT_SECRET) $(s ELCHI_JWT_SECRET_PREVIOUS)" = "one " ]
echo 0 > /t/rc; sa jwt || echo "standalone: $(tail -2 /t/log)"; new=$(s ELCHI_JWT_SECRET)
yes "standalone: the next attempt goes on with the same new secret" [ "$(sort -u /t/reen | cut -d' ' -f1)" = "one>$new" ]
yes "standalone: it is new, the one before is accepted still, the backend has both" [ "${#new} $(s ELCHI_JWT_SECRET_PREVIOUS) $(sed 's/.*: //' /t/rot/v/config-prod.yaml | paste -sd, -) $(ls /t/rot | grep -c next)" = "64 one \"$new\",\"one\" 0" ]
yes "standalone: neither is in the output" [ "$(grep -cE "$new|one>" /t/log)" = 0 ]
sa jwt && echo "standalone: a second rotation is taken"; yes "standalone: a second one waits for the end of the first" [ "$(s ELCHI_JWT_SECRET) $(s ELCHI_JWT_SECRET_PREVIOUS)" = "$new one" ]
echo 1 > /t/rc; sa jwt-finish && echo "standalone: a finish that could not re-encrypt is taken"
yes "standalone: without re-encrypting once more the one before stays" [ "$(s ELCHI_JWT_SECRET_PREVIOUS) $(tail -n1 /t/reen | cut -d' ' -f1)" = "one one>$new" ]
echo 0 > /t/rc; : > /t/reen; sa jwt-finish || echo "standalone: $(tail -2 /t/log)"; yes "standalone: jwt-finish re-encrypts once more and ends it" [ "$(cut -d' ' -f1 /t/reen) $(s ELCHI_JWT_SECRET)$(s ELCHI_JWT_SECRET_PREVIOUS) $(grep -c 'PREVIOUS: ""' /t/rot/v/config-prod.yaml)" = "one>$new $new 1" ]
echo 2 > /t/rc; sa jwt; yes "standalone: values that were unreadable before do not stop it" [ "$(s ELCHI_JWT_SECRET_PREVIOUS) $(s ELCHI_GSLB_SECRET)" = "$new g" ]

rm -rf /t/rot/* /t/reen; mkdir -p /t/rot/s /t/rot/c; printf one > /t/rot/s/ELCHI_JWT_SECRET; touch /t/rot/c/config-prod-v2.yaml
sw(){ ( cd docker; ELCHI_ROTATE_JWT=$1 bash -c 'set -euo pipefail; export SECRETS_DIR=/t/rot/s CONFIG_DIR=/t/rot/c STACK_NAME=elchi ELCHI_BACKEND_VARIANTS=v2
. lib/common.sh; . lib/settings.sh; . lib/render.sh; . lib/stackgen.sh
docker(){ printf "%s\n" "$@" > /t/argv; ('"$reen"'); }
eval "$(sed -n "/^rotate_jwt()/,/^}/p; /^reseal_jwt()/,/^}/p" install.sh)"; rotate_jwt' ) >/t/log 2>&1; }
f(){ cat "/t/rot/s/$1" 2>/dev/null || true; }
echo 1 > /t/rc; sw start && echo "swarm: a failed re-encryption is taken"
yes "swarm: a failed re-encryption leaves the secret" [ "$(f ELCHI_JWT_SECRET) $(f ELCHI_JWT_SECRET_PREVIOUS)" = "one " ]
echo 0 > /t/rc; sw start || echo "swarm: $(tail -2 /t/log)"; new=$(f ELCHI_JWT_SECRET)
yes "swarm: the next attempt goes on with the same new secret" [ "$(cut -d' ' -f1 /t/reen | sort -u)" = "one>$new" ]
yes "swarm: it is new, the one before is accepted still" [ "${#new} $(f ELCHI_JWT_SECRET_PREVIOUS) $(ls /t/rot/s | paste -sd, -)" = "64 one ELCHI_JWT_SECRET,ELCHI_JWT_SECRET_PREVIOUS" ]
yes "swarm: neither is in the output or an argument" [ "$(cat /t/log /t/argv | grep -cE "$new|^one")" = 0 ]
sw start && echo "swarm: a second rotation is taken"; yes "swarm: a second one waits for the end of the first" [ "$(f ELCHI_JWT_SECRET) $(f ELCHI_JWT_SECRET_PREVIOUS)" = "$new one" ]
echo 1 > /t/rc; sw finish && echo "swarm: a finish that could not re-encrypt is taken"
yes "swarm: without re-encrypting once more the one before stays" [ "$(f ELCHI_JWT_SECRET_PREVIOUS) $(tail -n1 /t/reen | cut -d' ' -f1)" = "one one>$new" ]
echo 0 > /t/rc; : > /t/reen; sw finish || echo "swarm: $(tail -2 /t/log)"; yes "swarm: --rotate-jwt-finish re-encrypts once more and ends it" [ "$(cut -d' ' -f1 /t/reen) $(f ELCHI_JWT_SECRET)$(f ELCHI_JWT_SECRET_PREVIOUS)" = "one>$new $new" ]
BODY
)
IN
) || out+=$'\n'"stopped"
  same "keep, rotation" "$out" 15
}
# The kind installer, with tools that tell what they were asked.
keep_kind(){
  local out
  docker cp -q "$SRC/install.sh" "$BOX:/t/kind.sh"
  out=$(sh_in <<IN 2>&1
$KEEP
$(cat <<'BODY'
mkdir -p /t/bin; cd /t
for t in sudo docker kubectl kind helm ping nslookup git df sleep; do printf '#!/bin/bash\n. /t/tools\n%s "$@"\n' "do_$t" > /t/bin/$t; chmod +x /t/bin/$t; done
cat > /t/tools <<'T'
do_sudo(){ :; }; do_kubectl(){ :; }; do_ping(){ :; }; do_nslookup(){ :; }; do_git(){ :; }; do_sleep(){ :; }
do_df(){ printf 'x\n/ 0 0 99999999 0 /\n'; }
do_docker(){ case "$1" in port) [ "$3" != 30080/tcp ] || echo 0.0.0.0:30080 ;; esac; }
do_kind(){ case "$1 $2" in "get clusters") [ ! -f /t/cluster ] || echo elchi-cluster ;; "create cluster") echo create >> /t/did; touch /t/cluster ;; "delete cluster") echo delete >> /t/did; rm -f /t/cluster /t/release ;; esac; }
do_helm(){ case "$1" in status) [ -f /t/release ] ;; upgrade) if [ "$2" = --help ]; then [ -f /t/oldhelm ] || echo "  --reset-then-reuse-values"; else touch /t/release; shift; echo "helm $*" >> /t/did; fi ;; install) echo "install: would fail on a release" >> /t/did ;; esac; }
T
run(){ rm -f /t/did; touch /t/did; PATH=/t/bin:$PATH bash /t/kind.sh "$@" </dev/null >/t/log 2>&1; rc=$?; }
did(){ grep -oE '^(create|delete)$|--(reset-then-)?reuse-values|global\.auth[^ ]*' /t/did | paste -sd' ' - || true; }
set +e; sed -i 's/^ID=.*/ID=ubuntu/; s/^VERSION_ID=.*/VERSION_ID="24.04"/' /etc/os-release
run a.example 30080 --set global.auth.agents=enforce; yes "a new installation passes helm's flags on" [ "$rc $(did)" = "0 create global.auth.agents=enforce" ]
run a.example 30080; yes "a re-run keeps the cluster and its values" [ "$rc $(did)" = "0 --reset-then-reuse-values" ]
touch /t/oldhelm; run a.example 30080; yes "an older helm too" [ "$rc $(did)" = "0 --reuse-values" ]
run a.example 30090; yes "a port the cluster does not publish is refused, nothing is touched" [ "$rc $(did)" = "1 " ]
run a.example 30080 --recreate; yes "--recreate starts anew" [ "$rc $(did)" = "0 delete create" ]
run a.example; yes "a missing port is refused" [ "$rc $(did)" = "1 " ]
BODY
)
IN
) || out+=$'\n'"stopped"
  same "keep, kind" "$out" 6
}
keep_helm(){
  local modes full got
  [[ -d $HELM_DIR/charts/elchi-stack ]] || { bad "helm: no elchi-helm checkout at $HELM_DIR (set HELM_DIR)"; return; }
  conf(){ awk '/config-prod.yaml: \|/{f=1} f && /^---/{exit} f' | grep -oE 'ELCHI_(SERVICE_AUTH|AGENT_AUTH|XDS_AUTH|JWT_SECRET_PREVIOUS): .*|^ *CONTROLLER_ID.*' | sed 's/^ELCHI_//' | paste -sd, -; }
  modes='JWT_SECRET_PREVIOUS: "",SERVICE_AUTH: "observe",AGENT_AUTH: "observe",XDS_AUTH: "observe"'
  is "keep, helm: the defaults only observe" "$modes" "$(chart | conf)"
  is "keep, helm: values of a release from before these keys (--reuse-values)" "$modes" \
    "$(chart --set global.auth=null,global.jwt.previousSecret=null,global.envoy.publicMetrics=null,global.envoy.publicBridge=null | conf)"
  full='global.auth.services=enforce,global.auth.agents=warn,global.auth.proxies=enforce,global.jwt.previousSecret=the-one-before'
  is "keep, helm: every value reaches the backend" 'JWT_SECRET_PREVIOUS: "the-one-before",SERVICE_AUTH: "enforce",AGENT_AUTH: "warn",XDS_AUTH: "enforce"' "$(chart --set "$full" | conf)"
  local st
  enforce(){ if on_cluster "$@" 2>"$WORK/err" | grep RENDER_FAILED >/dev/null; then grep -oE 'enforce would refuse backends[^:]*: [a-z0-9, -]* are' "$WORK/err" || echo "failed: $(grep -i error "$WORK/err" | tail -1)"; else echo taken; fi; }
  local on='--set global.auth.agents=enforce' tag='global.versions[0].tag=v1.0.0-v0.15.0-envoy1.40.2'
  is "keep, helm: a new installation may enforce at once" taken "$(enforce "" false $on)"
  is "keep, helm: enforce once every backend is on this release's version" taken "$(enforce envoy-service,envoy-internal,backends=new false $on --set "$tag")"
  is "keep, helm: not in the upgrade that brings the version" "enforce would refuse backends that still run: elchi-controller-v1, elchi-control-plane-v1, elchi-control-plane-v0, elchi-registry are" \
    "$(enforce envoy-service,envoy-internal,backends=new false $on --set 'global.versions[0].tag=v1.0.1-v0.15.0-envoy1.40.2')"
  for st in unseen updating unready surplus oldtag; do
    is "keep, helm: nor with a backend that is $st" "enforce would refuse backends that still run: elchi-controller-v1 are" "$(enforce envoy-service,envoy-internal,backends=$st false $on --set "$tag")"
  done
  like "keep, helm: nor when they cannot be listed" 'failed: *forbidden*' "$(enforce envoy-service,envoy-internal,backends=forbidden,gateway=moved false $on --set "$tag")"
  is "keep, helm: what is enforced already is no question" taken "$(enforce envoy-service,envoy-internal,backends=updating,agents=enforce false $on --set "$tag")"
  is "keep, helm: but another mode is" "enforce would refuse backends that still run: elchi-controller-v1 are" "$(enforce envoy-service,envoy-internal,backends=updating,agents=enforce false --set global.auth.agents=enforce,global.auth.services=enforce --set "$tag")"
  is "keep, helm: the backend pods have 30 s to stop, a controller 10 more for its preStop" "elchi-controller 40,elchi-control-plane 30,elchi-registry 30" \
    "$(chart | awk '/^---/{a=""} /^    app: elchi-/ && !a {a=$2} $1 == "terminationGracePeriodSeconds:" {print a, $2}' | sort -r | uniq | awk '{print}' | sort -t' ' -k1,1 | awk '{l[$1]=$0} END {print l["elchi-controller"] "," l["elchi-control-plane"] "," l["elchi-registry"]}')"
  is "keep, helm: the collector's database is the backend's" 'mongodb://u:$(MONGODB_PASSWORD)@a:27018,b:27018/?authSource=log&replicaSet=rs&tls=true&authMechanism=SCRAM-SHA-256' \
    "$(chart --set 'global.installMongo=false,global.installClickhouse=true,global.installCollector=true,global.mongodb.hosts=a\,b:27018,global.mongodb.username=u,global.mongodb.password=longenough,global.mongodb.replicaset=rs,global.mongodb.authSource=log,global.mongodb.authMechanism=SCRAM-SHA-256' --set-string global.mongodb.tlsEnabled=true,global.mongodb.port=27018 | grep -A1 'name: MONGO_URI' | sed -n 's/.*value: "\(.*\)"/\1/p')"
  got=$(chart --set 'global.installMongo=false,global.installClickhouse=true,global.installCollector=true,global.mongodb.hosts=c.example.com,global.mongodb.password=longenough,global.mongodb.scheme=mongodb+srv')
  is "keep, helm: TLS nobody set is on for an SRV address, for the backend as for the collector" 'MONGODB_TLS_ENABLED: "true" 0' \
    "$(grep -oE 'MONGODB_TLS_ENABLED: "[a-z]*"' <<<"$got") $(grep -E 'mongodb\+srv://' <<<"$got" | grep -c 'tls=false' || true)"
  is "keep, helm: an unknown mode is refused" refused "$(chart --set global.auth.agents=off >/dev/null 2>&1 && echo taken || echo refused)"
  for got in global.auth.services=warn global.auth.agents=warn global.auth.proxies=warn global.jwt.previousSecret=x; do
    is "keep, helm: $got restarts every backend" "3 changed" "$( (diff <(chart | grep checksum/config) <(chart --set "$got" | grep checksum/config) || true) | awk '/^>/{n++} END {print n+0, "changed"}')"
  done
  is "keep, helm: the controllers are pods of a StatefulSet, a name each" "StatefulSet 3" \
    "$(chart --set global.elchiBackend.controllerDefaultReplicas=3 | awk '/^---/{k=""; c=0} $1 == "kind:" && !k {k=$2} /^  name: elchi-controller-/{c=1} k == "StatefulSet" && c && /^  replicas:/{print k, $2}')"
  chart_lint(){ helm lint "$HELM_DIR/charts/elchi-stack" --set-string global.mainAddress=10.0.0.1 --set global.envoy.tls.secretName=own "$@" 2>&1 | tail -1; }
  is "keep, helm: lint" "1 chart(s) linted, 0 chart(s) failed" "$(chart_lint)"
  is "keep, helm: lint, everything set" "1 chart(s) linted, 0 chart(s) failed" "$(chart_lint --set "$full",global.envoy.tls.enabled=true,global.installGslb=true,global.gslb.zone=z.example.com,'global.gslb.nameservers[0].name=ns1,global.gslb.nameservers[0].ip=10.0.0.1',global.installClickhouse=true,global.installCollector=true)"
}

# fw NODES NAMES — topology for NODES, then the firewall as install.sh does it:
# firewall::open_early in phase 1, firewall::open at the end of phase 2.
FW='
set -Eeuo pipefail; cd /t/deploy/standalone
systemctl(){ [ "${FW:-}" = firewalld ]; }
. lib/common.sh; [ ! -f lib/versions.sh ] || . lib/versions.sh; . lib/topology.sh; . lib/ssh.sh; . lib/firewall.sh
mkdir -p "$ELCHI_ETC"
phases(){ firewall::open_early; firewall::open; }
fw(){
  ELCHI_NODES=$1 ELCHI_NODE_HOSTNAMES=$2 ELCHI_MAIN_ADDRESS=10.0.0.1 topology::compute >/dev/null 2>&1
  phases
}
'
step_firewall(){
  local tool image out
  for tool in ufw firewalld; do
    if [[ $tool = ufw ]]; then image=ubuntu:24.04; else image=almalinux:10; fi
    echo "== firewall: $tool on $image =="
    box "$image" --cap-add NET_ADMIN --cap-add NET_RAW --sysctl net.ipv6.conf.all.disable_ipv6=0
    if ! sh_in >"$WORK/fw.log" 2>&1 <<'IN'
if command -v apt-get >/dev/null; then
  apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ufw iptables iproute2
  ufw allow 22/tcp; ufw --force enable
else
  dnf install -y -q firewalld dbus-daemon procps-ng iproute
  mkdir -p /run/dbus && dbus-daemon --system --fork
  (firewalld --nofork >/t/firewalld.log 2>&1 &)
  for _ in $(seq 50); do firewall-cmd --state >/dev/null 2>&1 && break; sleep 0.2; done
  firewall-cmd --state
fi
IN
    then bad "$tool did not start: $(tail -2 "$WORK/fw.log")"; continue; fi
    docker cp -q "$HERE/tools/edge-test-firewall.sh" "$BOX:/t/check.sh"
    printf '%s' "$FW" | docker exec -i "$BOX" sh -c 'cat > /t/fw.sh'
    out=$(docker exec -e FW="$tool" -e ELCHI_BACKEND_VARIANTS="$VARIANTS" "$BOX" bash /t/check.sh 2>"$WORK/fw.err") || out+=$'\n'"FAIL  the check itself stopped: $(tail -2 "$WORK/fw.err")"
    while IFS= read -r l; do
      case "$l" in PASS*) ok "$tool: ${l#PASS  }";; FAIL*) bad "$tool: ${l#FAIL  }";; esac
    done <<<"$out"
    fw_reach "$tool" "$image"
  done
}

# The same rules, asked from outside: another container connects to a stub on
# every port of the host.
fw_reach(){
  local t=$1 out ip oip holder
  out=$(docker run -q -d --init --platform "linux/$ARCH" --entrypoint sleep "$2" 3600); BOXES+=("$out")
  addr(){ docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$1" | awk '{print $1}'; }
  ip=$(addr "$BOX"); oip=$(addr "$out")
  build_stub; docker cp -q "$WORK/stub" "$BOX:/t/stub"
  docker exec -d "$BOX" /t/stub serve 443,1870,1960,1980,1990,1991,8053,8428,9000,19000,27017
  # reach — which of the ports the outsider can open
  reach(){ docker exec "$out" bash -c "for p in 443 1870 1960 1980 1990 1991 8053 8428 9000 19000 27017; do timeout 1 bash -c \"exec 3<>/dev/tcp/$ip/\$p\" 2>/dev/null && echo \$p; done; true" | paste -sd' ' -; }
  run(){ # run "ENV=..." NODES NAMES [COMMAND]
    docker exec -e FW="$t" -e ELCHI_BACKEND_VARIANTS="$VARIANTS" "$BOX" env $1 bash -c ". /t/fw.sh; w(){ if [ \$FW = ufw ]; then ufw allow \$1/tcp; else firewall-cmd -q --permanent --add-port=\$1/tcp; firewall-cmd -q --reload; fi; }; ELCHI_NODES=$2 ELCHI_NODE_HOSTNAMES=$3 ELCHI_MAIN_ADDRESS=$ip topology::compute >/dev/null 2>&1; ${4:-phases}" 2>&1
  }
  docker exec "$BOX" rm -rf /etc/elchi /var/lib/elchi
  run A=1 "$ip,10.0.0.2,10.0.0.3" n1,n2,n3 firewall::open_early >/dev/null
  is "$t, outsider: phase 1 opens ClickHouse native" 9000 "$(reach)"
  run A=1 "$ip,10.0.0.2" n1,n2 >/dev/null
  is "$t, outsider: a new installation" "443 9000 19000" "$(reach)"
  run ELCHI_INSTALL_GSLB=1 "$ip,$oip" n1,n2 >/dev/null
  is "$t, a node: reaches the GSLB notify port and the others" "443 1870 1960 1980 1990 1991 8053 8428 9000 19000 27017" "$(reach)"
  run ELCHI_INSTALL_GSLB=1 "$ip,10.0.0.2" n1,n2 >/dev/null
  is "$t, outsider: GSLB notify is not for it" "443 9000 19000" "$(reach)"
  # A host an earlier build of this script narrowed 9000 on.
  if [[ $t = ufw ]]; then docker exec "$BOX" bash -c "ufw delete allow 9000/tcp; ufw allow from 10.0.0.2 to any port 1870,9000 proto tcp comment elchi-cluster"
  else docker exec "$BOX" bash -c "firewall-cmd -q --permanent --remove-port=9000/tcp; firewall-cmd -q --permanent --service=elchi-cluster --add-port=9000/tcp; firewall-cmd -q --reload"; fi >/dev/null
  is "$t, outsider: 9000 closed by an earlier build" "443 19000" "$(reach)"
  run A=1 "$ip,10.0.0.2" n1,n2 >/dev/null
  is "$t, outsider: is open again after the next run" "443 9000 19000" "$(reach)"
  # An older installation, with a proxy pointed straight at a control plane and
  # an agent straight at the controller.
  run A=1 "$ip,10.0.0.2" n1,n2 'for p in 27017 1870 1960 1980 1990 1991 9000; do w $p; done; sed -i "/^  firewall:/d" /etc/elchi/topology.full.yaml' >/dev/null
  run A=1 "$ip,10.0.0.2" n1,n2 >/dev/null
  is "$t, outsider: an upgrade cuts nobody off" "443 1870 1960 1980 1990 1991 9000 19000 27017" "$(reach)"
  docker exec -d "$out" bash -c "exec 3<>/dev/tcp/$ip/1990 4<>/dev/tcp/$ip/1960; echo \$\$ > /holder; exec sleep 3000"; sleep 1
  holder=$(run ELCHI_NO_FIREWALL=0 "$ip,10.0.0.2" n1,n2 firewall::open_early)
  is "$t, outsider: --firewall, between the phases: 9000 has not closed" "443 1960 1990 9000 19000" "$(reach)"
  run A=1 "$ip,10.0.0.2" n1,n2 "firewall::open; . lib/ssh.sh; ELCHI_SSH_USER=root; firewall::settle 127.0.0.1; echo \"state=\$(topology::cluster_field firewall)\"" > "$WORK/settle" || true
  is "$t: with ports still open the narrowing is not done, and says so" "state=narrowing 1" "$(grep -o 'state=.*' "$WORK/settle") $(grep -c 'WARN.*127.0.0.1.* 1960 1990$' "$WORK/settle")"
  is "$t, outsider: --firewall closes all but 9000 and the ports in use" "443 1960 1990 9000 19000" "$(reach)"
  is "$t: and names who uses them" 2 "$(grep -cE "port 19[69]0 stays open to every address: $oip connected" <<<"$holder" || true)"
  run A=1 "$ip,10.0.0.2" n1,n2 >/dev/null
  is "$t, outsider: upgraded again: 9000 and the ports in use are still open" "443 1960 1990 9000 19000" "$(reach)"
  run "ELCHI_CLUSTER_SOURCES=${oip%.*}.0/24" "$ip,10.0.0.2" n1,n2 >/dev/null
  is "$t: a stranger named in --cluster-sources is none" 0 "$(docker exec "$BOX" bash -c "if [ $t = ufw ]; then ufw show added; else firewall-cmd --zone=public --list-ports | tr ' ' '\n'; fi" | grep -cE '^(ufw allow )?19[69]0/tcp' || true)"
  run "ELCHI_CLUSTER_SOURCES=none" "$ip,10.0.0.2" n1,n2 'echo 1990 > /var/lib/elchi/.firewall-wide; w 1990; ss(){ return 1; }; phases' >/dev/null
  is "$t, outsider: connections that cannot be listed keep the port" "443 1990 9000 19000" "$(reach)"
  # The services restart between the two phases and drop their connections.
  run A=1 "$ip,10.0.0.2" n1,n2 firewall::open_early >/dev/null
  docker exec "$out" bash -c 'kill $(cat /holder)'; sleep 1
  run A=1 "$ip,10.0.0.2" n1,n2 firewall::open >/dev/null
  is "$t, outsider: cut by this upgrade's own restart is not gone" "443 1990 9000 19000" "$(reach)"
  run A=1 "$ip,10.0.0.2" n1,n2 >/dev/null
  is "$t, outsider: gone on the next upgrade, closed" "443 9000 19000" "$(reach)"
  is "$t: and the narrowing is done" managed "$(run A=1 "$ip,10.0.0.2" n1,n2 '. lib/ssh.sh; ELCHI_SSH_USER=root; firewall::settle 127.0.0.1; topology::cluster_field firewall' | tail -1)"
  run A=1 "$ip,10.0.0.2,10.0.0.3" n1,n2,n3 >/dev/null
  is "$t, outsider: add-node" "443 9000 19000" "$(reach)"
}

case "${1:-all}" in
  all) step_standalone; step_swarm; step_helm; step_upgrade; step_keep; step_firewall ;;
  standalone|swarm|helm|upgrade|keep|firewall) "step_$1" ;;
  *) sed -n '2,21p' "$0"; exit 2 ;;
esac
echo "== $pass passed, $fail failed =="
[[ $fail -eq 0 && $pass -gt 0 ]]
