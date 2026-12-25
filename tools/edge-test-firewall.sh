#!/usr/bin/env bash
# edge-test-firewall.sh — the firewall step of edge-test.sh, inside a
# container with a real ufw or firewalld ($FW). Prints PASS / FAIL lines.
# shellcheck disable=SC1091,SC2154
. /t/fw.sh

is(){ if [ "$3" = "$2" ]; then echo "PASS  $1"; else echo "FAIL  $1: want '$2', got '$3'"; fi; }

# from ADDRESS — the cluster ports that address may open; "any" = everybody.
from(){
  if [ "$FW" = ufw ]; then
    if [ "$1" = any ]; then ufw show added | sed -nE 's/^ufw allow ([0-9]+)\/(tcp|udp).*/\1/p'
    else ufw show added | grep -F "from $1 " | sed -E 's/.* port ([0-9,:]+) .*/\1/' | tr ',' '\n' \
      | awk -F: 'NF == 2 {for (i = $1; i <= $2; i++) print i; next} {print}'; fi
  else
    if [ "$1" = any ]; then firewall-cmd --zone=public --list-ports | tr ' ' '\n' | sed 's/\/.*//'
    else ! firewall-cmd --zone=public --list-rich-rules | grep -qF "address=\"$1\" service name=\"elchi-cluster\"" \
      || firewall-cmd --service=elchi-cluster --get-ports --permanent | tr ' ' '\n' | sed 's/\/.*//'; fi
  fi | grep . | sort -un | paste -sd' ' - || true
}
wide(){ if [ "$FW" = ufw ]; then ufw allow "$1/tcp" >/dev/null; else firewall-cmd -q --permanent --add-port="$1/tcp"; firewall-cmd -q --add-port="$1/tcp"; fi; }
unwide(){ if [ "$FW" = ufw ]; then ufw delete allow "$1/tcp" >/dev/null; else firewall-cmd -q --permanent --remove-port="$1/tcp"; firewall-cmd -q --remove-port="$1/tcp"; fi; }
again(){ rm -f /var/lib/elchi/.firewall-wide; topology::set_cluster_field firewall narrowing; } # the run after --firewall
ssh_open(){ if [ "$FW" = ufw ]; then ufw show added | grep -cx 'ufw allow 22/tcp'; else firewall-cmd --zone=public --list-services | tr ' ' '\n' | grep -cx ssh; fi; }
rules(){ if [ "$FW" = ufw ]; then ufw show added; else firewall-cmd --permanent --zone=public --list-all; firewall-cmd --permanent --service=elchi-cluster --get-ports; fi; }
have22=''; [ "$FW" != ufw ] || have22='22 '
ALL='1870 1960 1980 1990 1991 3000 8081 8428 9009 9181 9234 27017'
TOPO=/etc/elchi/topology.full.yaml
old_topology(){ sed -i '/^  firewall:/d' $TOPO; } # as an older installer wrote it

fw 10.0.0.1 n1 2>/dev/null
is "one node opens no cluster port" "${have22}443 19000" "$(from any)"

# What an older installer left behind on three nodes, and one rule of the operator's.
for p in 27017 1870 1960 1980 1990 1991 9000 9009 9181 9234 8443; do wide $p; done
old_topology
fw 10.0.0.1,10.0.0.2,10.0.0.3 n1,n2,n3 2>/t/warn
is "an older installation keeps its wide rules until told" "${have22}443 1870 1960 1980 1990 1991 8443 9000 9009 9181 9234 19000 27017" "$(from any)"
is "and says how to remove them" 1 "$(grep -c -- '--firewall to' /t/warn)"
ELCHI_NO_FIREWALL=0 ELCHI_NODE_SOURCES=10.0.0.1,192.168.7.2 ELCHI_CLUSTER_SOURCES='172.16.0.0/16, 10.9.9.9' fw 10.0.0.1,10.0.0.2,10.0.0.3 n1,n2,n3 2>/dev/null
for a in 10.0.0.1 10.0.0.2 10.0.0.3; do is "node $a reaches every cluster port" "$ALL" "$(from $a)"; done
is "so does a node's second address" "$ALL" "$(from 192.168.7.2)"
is "so does a --cluster-sources range" "$ALL" "$(from 172.16.0.0/16)"
is "and every entry of the list, spaces or not" "$ALL" "$(from 10.9.9.9)"
is "--firewall: the older wide rules are gone, the operator's, the public ones and 9000 stay" "${have22}443 8443 9000 19000" "$(from any)"
is "ssh is still open" 1 "$(ssh_open)"
wide 1870; ELCHI_NO_FIREWALL=0 fw 10.0.0.1,10.0.0.2,10.0.0.3 n1,n2,n3 2>/dev/null
is "a rule the operator adds later is not removed, not even by a rerun of an unfinished upgrade" "narrowing 1870" "$(topology::cluster_field firewall) $(from any | grep -ow 1870)"
topology::set_cluster_field firewall managed; rm -f /var/lib/elchi/.firewall-wide
fw 10.0.0.1,10.0.0.2,10.0.0.3 n1,n2,n3 2>/dev/null
is "nor on a node that never had the older rules" 1870 "$(from any | grep -ow 1870)"
unwide 1870

before=$(rules); fw 10.0.0.1,10.0.0.2,10.0.0.3 n1,n2,n3 2>/dev/null
is "a rerun keeps --cluster-sources" "$ALL" "$(from 172.16.0.0/16)"
is "a rerun without the second address drops it" "" "$(from 192.168.7.2)"
before=$(rules); fw 10.0.0.1,10.0.0.2,10.0.0.3 n1,n2,n3 2>/dev/null
is "a rerun changes nothing" "$before" "$(rules)"

fw 10.0.0.1,10.0.0.2,10.0.0.3,10.0.0.4 n1,n2,n3,n4 2>/dev/null
is "add-node lets the new node in" "$ALL" "$(from 10.0.0.4)"
ELCHI_CLUSTER_SOURCES=none fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null
is "a node that left is out" "" "$(from 10.0.0.4)$(from 10.0.0.3)"
is "--cluster-sources=none clears the range" "" "$(from 172.16.0.0/16)"
is "two nodes: no ClickHouse cluster ports" "1870 1960 1980 1990 1991 3000 8081 8428 27017" "$(from 10.0.0.2)"

fw fd00::1,fd00::2 n1,n2 2>/dev/null
is "IPv6 nodes" "1870 1960 1980 1990 1991 3000 8081 8428 27017" "$(from fd00::2)"

# The tools store a rule in one spelling; so does the list it is compared with.
two=$(from fd00::2)
odd=10.9.9.9/32,172.16.5.7/16,FD00::0:9,fd01:0:0:0::7/64,fd00:0:0:0:0:0:0:8/128,2001:0DB8:0:0:1:0:0:1,fd02:1:2:3:4:5:6:7/120
ELCHI_CLUSTER_SOURCES=$odd fw 2001:db8:0:0::1,2001:DB8::2 n1,n2 2>/dev/null
for a in 10.9.9.9 172.16.0.0/16 fd00::9 fd01::/64 fd00::8 2001:db8::1:0:0:1 fd02:1:2:3:4:5:6:0/120 2001:db8::1 2001:db8::2; do
  is "a source however it was written: $a" "$two" "$(from "$a")"
done
before=$(rules); fw 2001:db8:0:0::1,2001:DB8::2 n1,n2 2>/dev/null
is "and a rerun changes nothing" "$before" "$(rules)"

ELCHI_CLUSTER_SOURCES=none ELCHI_BACKEND_VARIANTS=${ELCHI_BACKEND_VARIANTS%%,*} fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null
ELCHI_BACKEND_VARIANTS=${ELCHI_BACKEND_VARIANTS%%,*} fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null
is "one variant left, twice: its slot only" "1870 1960 1980 1990 3000 8081 8428 27017" "$(from 10.0.0.2)"

echo '10.0.0.9 nine.example' >> /etc/hosts
fw 10.0.0.1,nine.example n1,n2 2>/dev/null
is "a node given by name" "1870 1960 1980 1990 1991 3000 8081 8428 27017" "$(from 10.0.0.9)"
wide 1870; again; before=$(from 10.0.0.9)
fw 10.0.0.1,no-such.invalid n1,n2 2>/dev/null
is "a name that does not resolve: nothing is closed" "$before / 1870" "$(from 10.0.0.9) / $(from any | grep -ow 1870)"

# The tool refuses the new rule: the old one must not go.
ufw(){ [[ "$*" != "allow from"* ]] || return 1; command ufw "$@"; }
firewall-cmd(){ [[ "$*" != *--add-rich-rule* ]] || return 1; command firewall-cmd "$@"; }
again
fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null
unset -f ufw firewall-cmd
is "a rule that cannot be added: nothing is closed" 1870 "$(from any | grep -ow 1870)"

# It refuses one source only: the others get in, and the run ends in an error.
. lib/backend.sh
eval "finish(){ local -a hosts=(127.0.0.1); $(sed -n '/^  orchestrate_close_bridge "/,/^}/p' install.sh)"
orchestrate_close_bridge(){ :; }
verify::print_summary(){ echo SUMMARY; }
finished(){ local rc=0; (finish) >/t/log 2>&1 || rc=$?; echo "rc=$rc state=$(topology::cluster_field firewall)$(grep -o SUMMARY /t/log | sed 's/^/ /')"; }
ELCHI_SSH_USER=root
ufw(){ [[ "$*" != "allow from 10.0.0.2 "* ]] || return 1; command ufw "$@"; }
firewall-cmd(){ [[ "$*" != *'--add-rich-rule='*'"10.0.0.2"'* ]] || return 1; command firewall-cmd "$@"; }
fw 10.0.0.1 n1 2>/dev/null; wide 1870; again
fw 10.0.0.1,10.0.0.2,10.0.0.5 n1,n2,n5 2>/t/log
unset -f ufw firewall-cmd
is "one source refused: the others have their rule, nothing is closed" "$ALL / $ALL / / 1870" "$(from 10.0.0.1) / $(from 10.0.0.5) / $(from 10.0.0.2)/ $(from any | grep -ow 1870)"
is "the refused one is not reported as open" 0 "$(grep 'open to:' /t/log | grep -cw '10\.0\.0\.2')"
is "the run finishes, then fails" "rc=3 state=narrowing SUMMARY" "$(finished)"
is "and names it" 1 "$(grep -c 'ERR.*127.0.0.1.*10\.0\.0\.2' /t/log)"
fw 10.0.0.1,no-such.invalid n1,n2 2>/dev/null
is "a node without an address fails the run too" "rc=3 state=narrowing SUMMARY" "$(finished)"
fw 10.0.0.1,10.0.0.2,10.0.0.5 n1,n2,n5 2>/dev/null
is "the next run mends it" "$ALL / / rc=0 state=managed SUMMARY" "$(from 10.0.0.2) / $(from any | grep -ow 1870 || true)/ $(finished)"
for deny in 443/tcp 9000/tcp 19000/tcp 53/tcp 53/udp reload; do
  [ "$FW$deny" != ufwreload ] || continue
  ufw(){ [ "$*" != "allow $deny" ] || return 1; command ufw "$@"; }
  firewall-cmd(){ [[ "$* " != *"--add-port=$deny "* && "$* " != *"--$deny "* ]] || return 1; command firewall-cmd "$@"; }
  ELCHI_INSTALL_GSLB=1 fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null
  unset -f ufw firewall-cmd
  is "a public port the firewall refuses fails the run and is named: $deny" "rc=3 1" "$(finished | cut -d' ' -f1) $(grep 'ERR.*127.0.0.1' /t/log | grep -cw "$deny" || true)"
done
is "the way out it names is upgrade.sh, also after add-node" 1 "$(grep -c 'ERR.*/upgrade\.sh' /t/log)"
rm -f /t/complete; ELCHI_COMPLETE_FILE=/t/complete finished >/dev/null
is "and it leaves word that the installation is complete, and what is not in place" "complete not every firewall rule is in place (named above)" "$(head -2 /t/complete 2>/dev/null | paste -sd' ' -)"
fw 10.0.0.1,10.0.0.2,10.0.0.5 n1,n2,n5 2>/dev/null
ssh::run_sudo(){ return 255; }
is "a node that cannot be asked is not counted as done" "rc=3 state=managed SUMMARY" "$(finished)"
topology::set_cluster_field firewall narrowing
is "nor as narrowed" "rc=3 state=narrowing SUMMARY" "$(finished)"
. lib/ssh.sh; ELCHI_SSH_USER=root

# --firewall on fewer nodes than the older installer had, on a host it was
# already used on, and with a rule that does not go away.
old(){ ELCHI_NODES=$1 ELCHI_NODE_HOSTNAMES=$2 ELCHI_MAIN_ADDRESS=10.0.0.1 topology::compute >/dev/null 2>&1; old_topology; }
for p in 27017 1870 1960; do wide $p; done
old 10.0.0.1,10.0.0.2 n1,n2
fw 10.0.0.1 n1 2>/t/log
is "an older cluster down to one node still says what is open" "WARN 1870, 1960, 27017" "$(grep -oE 'WARN.*27017' /t/log | sed -E 's/WARN.*\((.*27017)/WARN \1/')"
ELCHI_NO_FIREWALL=0 fw 10.0.0.1 n1 2>/dev/null
is "--firewall takes them away there too" " rc=0 state=managed SUMMARY" "$(from any | tr ' ' '\n' | grep -xE '1870|1960|27017' | paste -sd' ' -) $(finished)"
for p in 27017 1870 1960; do wide $p; done
old 10.0.0.1,10.0.0.2 n1,n2
ELCHI_NO_FIREWALL=0 fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null
is "--firewall again, after the older installer ran again" " rc=0 state=managed SUMMARY" "$(from any | tr ' ' '\n' | grep -xE '1870|1960|27017' | paste -sd' ' -) $(finished)"
old 10.0.0.1,10.0.0.2 n1,n2
fw 10.0.0.1,10.0.0.2 n1,n2 2>/t/log
is "an older installation without such rules is not warned" 0 "$(grep -c -- --firewall /t/log)"
wide 1870; old 10.0.0.1,10.0.0.2 n1,n2
ufw(){ [[ "$*" != "delete allow 1870/tcp" ]] || return 1; command ufw "$@"; }
firewall-cmd(){ [[ "$*" != *--remove-port=1870/tcp* ]] || return 1; command firewall-cmd "$@"; }
ELCHI_NO_FIREWALL=0 fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null
unset -f ufw firewall-cmd
is "a rule that does not go away keeps the state open" "rc=0 state=narrowing SUMMARY" "$(finished)"
is "and is named" 1 "$(grep -c 'WARN.*127.0.0.1.* 1870$' /t/log)"
fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null
is "until it is gone" " rc=0 state=managed SUMMARY" "$(from any | grep -ow 1870 || true) $(finished)"

# A firewall that is switched off.
eval "real_$(declare -f firewall::detect_backend | sed '1s/firewall:://')"
firewall::detect_backend(){ printf none; }
wide 1870; old 10.0.0.1,10.0.0.2 n1,n2; rm -f /var/lib/elchi/.firewall-wide
fw 10.0.0.1,10.0.0.2 n1,n2 2>/t/log
is "switched off: nothing is said about kept rules" 0 "$(grep -c 'opened to every address' /t/log)"
ELCHI_NO_FIREWALL=0 fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null
is "switched off: --firewall is not done yet" "rc=0 state=narrowing SUMMARY" "$(finished)"
is "and says what is left" 1 "$(grep -c 'WARN.*127.0.0.1.* 1870$' /t/log)"
unwide 1870; fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null
is "switched off, no such rule: done" "rc=0 state=managed SUMMARY" "$(finished)"
firewall::detect_backend(){ real_detect_backend; }
fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null

wide 1870; wide 27017; again
ELCHI_PORT=1870 ELCHI_SSH_PORT=27017 fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null
is "the public port and the ssh port are never closed" "1870 27017" "$(from any | tr ' ' '\n' | grep -xE '1870|27017' | paste -sd' ' -)"

for bad in 10.0.0.0/0 ::/0 10.0.0.300 'x;y' 10.0.0.0/33 10.0.0.0/ 010.1.1.1 10.01.0.0/16 10.0.0.1/08 0.0.0.0 :: \
  ::ffff:10.1.2.3 ::ffff:a01:203 1:2:3 1::2::3 12345::1 :1::2 1:2:3:4:5:6:7:8: 1:2:3:4:5:6:7:8:9 1:2:3:4:5:6:7::8 ::1/129; do
  if (ELCHI_NODES=10.0.0.1 ELCHI_NODE_HOSTNAMES=n1 ELCHI_CLUSTER_SOURCES=$bad topology::compute) >/dev/null 2>&1; then r=taken; else r=refused; fi
  is "--cluster-sources=$bad" refused "$r"
done

for bad in 010.0.0.2 10.0.0.256 fd00:::2 10.0.0; do
  if (ELCHI_NODES=10.0.0.1,$bad ELCHI_NODE_HOSTNAMES=n1,n2 topology::compute) >/dev/null 2>&1; then r=taken; else r=refused; fi
  is "--nodes=10.0.0.1,$bad" refused "$r"
done

# The addresses the nodes really call from, asked of the routing table.
eval "$(sed -n '/^orchestrate_node_sources()/,/^}/p' install.sh)"
ssh::run(){ [ "$1" != 10.0.0.9 ] || return 255; shift; "$@"; }
me=$(ip -o -4 addr show eth0 | sed -E 's/.* inet ([0-9.]+).*/\1/')
orchestrate_node_sources nine.example 10.0.0.9 127.0.0.1 2>/dev/null
is "node sources: the interface a peer is reached through; loopback and a silent node are skipped" "$me" "$ELCHI_NODE_SOURCES"
orchestrate_node_sources nine.example 2>/dev/null
is "node sources: none for one node" "" "$ELCHI_NODE_SOURCES"

# --no-firewall: kept by the topology, found in the history of an older one.
before=$(rules)
ELCHI_NO_FIREWALL=1 fw 10.0.0.1,10.0.0.2,10.0.0.3 n1,n2,n3 2>/dev/null
fw 10.0.0.1,10.0.0.2,10.0.0.3,10.0.0.4 n1,n2,n3,n4 2>/dev/null
is "--no-firewall outlives the run that said it" "manual $before" "$(topology::cluster_field firewall) $(rules)"
firewall::open_early 2>/dev/null; firewall::close 2>/dev/null
is "--no-firewall: phase 1 and uninstall touch nothing either" "$before" "$(rules)"
old_topology; printf '# x\n2026-01-01T00:00:00Z  install.sh --nodes=a --no-firewall --port=443\n2026-02-01T00:00:00Z  install.sh --nodes=a --upgrade-mode\n' > /etc/elchi/install-command
fw 10.0.0.1,10.0.0.2,10.0.0.3,10.0.0.4 n1,n2,n3,n4 2>/dev/null
is "--no-firewall is read from the command history" "manual $before" "$(topology::cluster_field firewall) $(rules)"
ELCHI_NO_FIREWALL=0 fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null
is "--firewall takes it back" narrowing "$(topology::cluster_field firewall)"

ELCHI_INSTALL_GSLB=1 fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null
is "GSLB: port 53 is open to every address" 53 "$(from any | grep -ow 53)"
is "GSLB: the notify port is for the nodes" "8053 / " "$(from 10.0.0.2 | grep -ow 8053) / $(from any | grep -ow 8053 || true)"
fw 10.0.0.1,10.0.0.2 n1,n2 2>/dev/null
is "no GSLB, no notify port" "" "$(from 10.0.0.2 | grep -ow 8053 || true)"
ELCHI_NODES=10.0.0.1,10.0.0.2 ELCHI_NODE_HOSTNAMES=n1,n2 ELCHI_MAIN_ADDRESS=10.0.0.1 ELCHI_GSLB_NAMESERVERS='ns1:1.1.1.1, ns2:2.2.2.2' ELCHI_HOSTNAMES='a.x, b.x' ELCHI_CORS_ALLOWED_ORIGINS='https://a, https://b' \
  ELCHI_GSLB_REGIONS='eu, us' ELCHI_GSLB_FORWARDERS='1.1.1.1, 8.8.8.8' ELCHI_GSLB_STATIC_RECORDS='a:60:A:1.1.1.1, b:60:A:2.2.2.2' topology::compute >/dev/null 2>&1
is "lists written with spaces are kept whole" 'ns1:1.1.1.1,ns2:2.2.2.2 a.x,b.x https://a,https://b eu,us 1.1.1.1,8.8.8.8 a:60:A:1.1.1.1,b:60:A:2.2.2.2' \
  "$(for k in gslb_nameservers hostnames cors_origins gslb_regions gslb_forwarders gslb_static_records; do topology::cluster_field $k; done | paste -sd' ' -)"

firewall::close 2>/dev/null
is "uninstall removes every cluster rule" "" "$(rules | grep -E 'elchi-cluster|1960|27017' || true)"
is "ssh survives the uninstall" 1 "$(ssh_open)"
