#!/usr/bin/env bash
# crs-test.sh — proves tools/build-crs-bundle.py on a laptop or in CI.
#
#   tools/crs-test.sh all                 # every step below
#   tools/crs-test.sh equiv               # A-01: byte-equal to the coraza-coreruleset module
#   tools/crs-test.sh manifest            # A-03: manifest consistent with the tree
#   tools/crs-test.sh determinism         # A-06: two builds, one sha256
#   tools/crs-test.sh compat              # A-04: a real shield compiles it; a broken bundle is recorded incompatible
#   tools/crs-test.sh library             # A-05: the backend parser reads the bundle
#   tools/crs-test.sh entry               # A-07: index entry + index-upsert --check on a scratch copy
#   tools/crs-test.sh backfill            # A-08: crs-retest.sh backfills bundle_manifest_sha256 (noop after)
#   tools/crs-test.sh impact              # A-09: crs-impact.sh picks the newest shield ≥ the floor, measures, compares; entry type impact
#   tools/crs-test.sh impact-retest       # A-10: crs-retest.sh publishes a missing / changed impact report, re-signed; noop after
#   tools/crs-test.sh revoke              # A-11: crs-revocations.json moves a proven-but-broken shield out of compatible_shield (build + retest)
#   tools/crs-test.sh regressions         # A-12: requests the previous release passes and this one blocks → impact_regressions (entry, manifest, kept by a retest)
#
# Needs: python3, go (for the module cache + a shield build), the sibling
# elchi-shield checkout (SHIELD_DIR), network for the upstream zip (cached in
# $CACHE). CRS_VERSION defaults to the module version the shield pins.
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
SHIELD_DIR=${SHIELD_DIR:-$HERE/../elchi-shield}
CRS_VERSION=${CRS_VERSION:-$(awk '/corazawaf\/coraza-coreruleset\/v4 /{print $2}' "$SHIELD_DIR/go.mod")}
CACHE=${CRS_TEST_CACHE:-${TMPDIR:-/tmp}/elchi-crs-test}
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
mkdir -p "$CACHE"
ZIP="$CACHE/coreruleset-$CRS_VERSION.zip"
pass=0; fail=0
ok(){ echo "  PASS  $*"; pass=$((pass+1)); }
bad(){ echo "  FAIL  $*"; fail=$((fail+1)); }
builder(){ python3 -I "$HERE/tools/build-crs-bundle.py" "$@"; }

fetch_zip(){
  [[ -s $ZIP ]] && return 0
  curl -fsSL -o "$ZIP" "https://github.com/coreruleset/coreruleset/archive/refs/tags/$CRS_VERSION.zip"
}
module_rules(){
  local d
  d=$(go env GOMODCACHE)/github.com/corazawaf/coraza-coreruleset/v4@$CRS_VERSION/rules
  [[ -d $d ]] || (cd "$SHIELD_DIR" && go mod download github.com/corazawaf/coraza-coreruleset/v4@"$CRS_VERSION" >/dev/null)
  echo "$d"
}
build_once(){ # build_once OUTDIR
  fetch_zip
  builder build --crs-version "$CRS_VERSION" --out "$1" --upstream-zip "$ZIP" --commit test --generated-at 2026-01-01T00:00:00Z
}

step_equiv(){
  echo "== equiv: builder output vs coraza-coreruleset $CRS_VERSION =="
  local out ref
  out="$WORK/equiv"; build_once "$out" >/dev/null
  ref=$(module_rules)
  if diff -r "$out/$CRS_VERSION/rules/@owasp_crs" "$ref/@owasp_crs" >/dev/null; then ok "@owasp_crs byte-equal to the module"; else bad "@owasp_crs differs: $(diff -rq "$out/$CRS_VERSION/rules/@owasp_crs" "$ref/@owasp_crs" | head -3)"; fi
  if cmp -s "$out/$CRS_VERSION/rules/@crs-setup.conf.example" "$ref/@crs-setup.conf.example"; then ok "@crs-setup.conf.example byte-equal"; else bad "@crs-setup.conf.example differs"; fi
  if cmp -s "$out/$CRS_VERSION/rules/LICENSE" "$ref/LICENSE"; then ok "LICENSE byte-equal"; else bad "LICENSE differs"; fi
  [[ -e $out/$CRS_VERSION/rules/@coraza.conf-recommended ]] && bad "bundle ships @coraza.conf-recommended" || ok "no @coraza.conf-recommended in the bundle"
  local n conf data
  n=$(ls "$out/$CRS_VERSION/rules/@owasp_crs" | wc -l | tr -d ' '); conf=$(ls "$out/$CRS_VERSION/rules/@owasp_crs"/*.conf | wc -l | tr -d ' '); data=$(ls "$out/$CRS_VERSION/rules/@owasp_crs"/*.data | wc -l | tr -d ' ')
  [[ $n -ge 40 && $n == $((conf+data)) ]] && ok "$n rule files ($conf .conf + $data .data), no .example" || bad "rule file count $n ($conf+$data)"
  # The tarball unpacks to the same tree.
  mkdir -p "$WORK/untar" && tar -xzf "$out/crs-bundle-$CRS_VERSION.tar.gz" -C "$WORK/untar"
  diff -r "$WORK/untar" "$out/$CRS_VERSION" >/dev/null && ok "tarball unpacks to the bundle tree" || bad "tarball differs from the tree"
}

step_manifest(){
  echo "== manifest =="
  local out; out="$WORK/manifest"; build_once "$out" >/dev/null
  python3 -I - "$out/$CRS_VERSION" "$CRS_VERSION" <<'PY' && ok "manifest lists every file with its sha256/size, sorted, version marker matches" || bad "manifest check failed"
import hashlib, json, os, re, sys
d, ver = sys.argv[1], sys.argv[2]
m = json.load(open(os.path.join(d, "manifest.json")))
assert m["crs_version"] == ver, m["crs_version"]
assert m["built_from"]["tag"] == ver and m["built_from"]["commit"] == "test"
assert re.match(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$", m["generated_at"])
paths = [f["path"] for f in m["files"]]
assert paths == sorted(paths), "files not sorted"
ondisk = []
for root, _, files in os.walk(os.path.join(d, "rules")):
    for f in files:
        ondisk.append(os.path.relpath(os.path.join(root, f), d))
assert sorted(ondisk) == paths, (sorted(set(ondisk) ^ set(paths)))
for f in m["files"]:
    b = open(os.path.join(d, f["path"]), "rb").read()
    assert hashlib.sha256(b).hexdigest() == f["sha256"] and len(b) == f["size"], f["path"]
init = open(os.path.join(d, "rules/@owasp_crs/REQUEST-901-INITIALIZATION.conf")).read()
assert f'SecComponentSignature "OWASP_CRS/{ver[1:]}"' in init
assert not any(p.endswith("@coraza.conf-recommended") for p in paths)
PY
  # The fingerprint an edge reports (elchi-shield hashes the manifest bytes it
  # loads) is the sha256 of the manifest INSIDE the tar, and it equals the
  # tree's manifest.json byte for byte.
  python3 -I - "$out" "$CRS_VERSION" <<'PY' && ok "in-tar manifest.json sha256 == tree manifest.json sha256 (the edge fingerprint)" || bad "in-tar manifest differs from the tree's"
import hashlib, os, sys, tarfile
out, ver = sys.argv[1], sys.argv[2]
with tarfile.open(os.path.join(out, f"crs-bundle-{ver}.tar.gz"), "r:gz") as t:
    intar = hashlib.sha256(t.extractfile("manifest.json").read()).hexdigest()
ondisk = hashlib.sha256(open(os.path.join(out, ver, "manifest.json"), "rb").read()).hexdigest()
assert intar == ondisk, (intar, ondisk)
PY
}

step_determinism(){
  echo "== determinism =="
  local a b; a="$WORK/det-a"; b="$WORK/det-b"
  build_once "$a" >/dev/null; build_once "$b" >/dev/null
  local sa sb; sa=$(shasum -a 256 "$a/crs-bundle-$CRS_VERSION.tar.gz" | cut -d' ' -f1); sb=$(shasum -a 256 "$b/crs-bundle-$CRS_VERSION.tar.gz" | cut -d' ' -f1)
  [[ $sa == "$sb" ]] && ok "two builds, one tarball sha256 ($sa)" || bad "tarballs differ ($sa / $sb)"
  cmp -s "$a/$CRS_VERSION/manifest.json" "$b/$CRS_VERSION/manifest.json" && ok "manifests identical" || bad "manifests differ"
}

step_compat(){
  echo "== compat: the shield binary compiles the bundle =="
  local bin out
  bin="$WORK/elchi-shield"
  (cd "$SHIELD_DIR" && go build -o "$bin" ./cmd/elchi-shield) || { bad "shield build"; return; }
  out="$WORK/compat"; build_once "$out" >/dev/null
  local res
  res=$(builder compat --bundle-root "$out" --crs-version "$CRS_VERSION" --shield "dev=$bin") || { bad "compat run"; return; }
  echo "$res" | python3 -I -c 'import json,sys; r=json.load(sys.stdin); assert r["compatible_shield"]==["dev"], r; assert not r["incompatible_shield"]; assert "dev" in r["coraza_tested"]' && ok "real bundle: compatible_shield=[dev], coraza recorded" || bad "compat verdict: $res"
  # An honest incompatible case: a rule with an operator Coraza does not know
  # compiles nowhere; the matrix must record it with the shield's error.
  local badroot; badroot="$WORK/compat-bad"; build_once "$badroot" >/dev/null
  printf 'SecRule ARGS "@noSuchOperator x" "id:9980001,phase:1,deny"\n' > "$badroot/$CRS_VERSION/rules/@owasp_crs/REQUEST-998-SYNTH.conf"
  python3 -I - "$badroot/$CRS_VERSION" <<'PY'
import hashlib, json, os, sys
d = sys.argv[1]; m = json.load(open(os.path.join(d, "manifest.json")))
p = "rules/@owasp_crs/REQUEST-998-SYNTH.conf"; b = open(os.path.join(d, p), "rb").read()
m["files"].append({"path": p, "sha256": hashlib.sha256(b).hexdigest(), "size": len(b)}); m["files"].sort(key=lambda f: f["path"])
json.dump(m, open(os.path.join(d, "manifest.json"), "w"), indent=2)
PY
  res=$(builder compat --bundle-root "$badroot" --crs-version "$CRS_VERSION" --shield "dev=$bin") || { bad "compat run (bad bundle)"; return; }
  echo "$res" | python3 -I -c 'import json,sys; r=json.load(sys.stdin); assert r["compatible_shield"]==[], r; i=r["incompatible_shield"]; assert len(i)==1 and i[0]["shield"]=="dev" and "build waf" in i[0]["error"], r' && ok "synthetic bad bundle: recorded incompatible with the compile error" || bad "bad-bundle verdict: $res"
  # A binary that cannot run is a failure of the matrix, never silently compatible.
  builder compat --bundle-root "$out" --crs-version "$CRS_VERSION" --shield "nope=/nonexistent/elchi-shield" >/dev/null 2>&1 && bad "missing binary accepted" || ok "missing shield binary fails the matrix"
}

step_library(){
  echo "== library: the backend parser reads the bundle (A-05) =="
  local parser="$HERE/tools/parse_coraza_rules.py"
  # The parser is vendored here: elchi-backend ignores its scripts/ directory
  # (.gitignore), so no checkout of that repo can supply it. When a backend
  # checkout sits next to this one, the two copies must not have drifted.
  local upstream="$HERE/../elchi-backend/scripts/parse_coraza_rules.py"
  if [[ -f $upstream ]]; then
    cmp -s "$parser" "$upstream" && ok "parser identical to elchi-backend/scripts copy" || bad "tools/parse_coraza_rules.py differs from ../elchi-backend/scripts/parse_coraza_rules.py"
  fi
  local out; out="$WORK/library"; build_once "$out" >/dev/null
  python3 -I "$parser" --rules-dir "$out/$CRS_VERSION/rules/@owasp_crs" --crs-version "$CRS_VERSION" --coraza-version test --output-dir "$out" >/dev/null 2>&1 || { bad "parser run"; return; }
  python3 -I - "$out" "$CRS_VERSION" <<'PY' && ok "library ≥500 rules, metadata matches, rule links carry one v" || bad "library check"
import json, os, sys
d, ver = sys.argv[1], sys.argv[2]
rules = json.load(open(os.path.join(d, f"crs_rules_coreruleset_{ver}.json")))
meta = json.load(open(os.path.join(d, f"crs_rules_coreruleset_{ver}_metadata.json")))
assert len(rules) >= 500, len(rules)
assert meta["crs_version"] == ver and meta["total_rules"] == len(rules)
assert all(r["characteristics"]["id"] for r in rules)
links = [r["description"]["rulelink"] for r in rules if r["description"].get("rulelink")]
assert links and all("/blob/v4" in l and "/blob/vv" not in l for l in links), links[:2]
PY
}

step_entry(){
  echo "== entry: standalone manifest + index entry + index-upsert --check =="
  local out rel; out="$WORK/entry"; build_once "$out" >/dev/null
  rel="$WORK/release"; mkdir -p "$rel"
  cp "$out/crs-bundle-$CRS_VERSION.tar.gz" "$rel/"
  echo '{"compatible_shield":["v0.6.0"],"incompatible_shield":[],"coraza_tested":{"v0.6.0":"v3.8.1"}}' > "$WORK/compat.json"
  echo '[]' > "$rel/crs_rules_coreruleset_$CRS_VERSION.json"; echo '{}' > "$rel/crs_rules_coreruleset_${CRS_VERSION}_metadata.json"
  builder entry --crs-version "$CRS_VERSION" --release-dir "$rel" --repo CloudNativeWorks/elchi-archive --tag "crs-$CRS_VERSION" --compat "$WORK/compat.json" --manifest "$out/$CRS_VERSION/manifest.json" --out "$WORK/entry.json" --date 2026-01-01T00:00:00Z >/dev/null
  python3 -I - "$WORK/entry.json" "$rel" "$CRS_VERSION" <<'PY' && ok "entry: version without prefix, compat carried, every asset with its sha256" || bad "entry check failed"
import hashlib, json, os, sys
e = json.load(open(sys.argv[1])); rel = sys.argv[2]; ver = sys.argv[3]
assert e["version"] == ver and e["compatible_shield"] == ["v0.6.0"] and e["coraza_tested"] == {"v0.6.0": "v3.8.1"}
names = {f["name"]: f for f in e["files"]}
assert f"crs-bundle-{ver}.tar.gz" in names and "manifest.json" in names and f"crs_rules_coreruleset_{ver}.json" in names
for f in e["files"]:
    assert hashlib.sha256(open(os.path.join(rel, f["name"]), "rb").read()).hexdigest() == f["sha256"], f["name"]
    assert f["download_url"] == f"https://github.com/CloudNativeWorks/elchi-archive/releases/download/crs-{ver}/{f['name']}"
m = json.load(open(os.path.join(rel, "manifest.json")))
assert m["compatible_shield"] == ["v0.6.0"] and m["crs_version"] == ver and m["files"]
PY
  # bundle_manifest_sha256: the in-tar manifest's sha — present, 64 hex, equal
  # on the entry and the standalone manifest, and NOT the standalone asset's
  # own sha (that one carries the compatibility fields and changes on retest).
  python3 -I - "$WORK/entry.json" "$rel" "$CRS_VERSION" <<'PY' && ok "entry carries bundle_manifest_sha256 = in-tar manifest sha (≠ standalone manifest asset sha)" || bad "bundle_manifest_sha256 check failed"
import hashlib, json, os, re, sys, tarfile
e = json.load(open(sys.argv[1])); rel = sys.argv[2]; ver = sys.argv[3]
with tarfile.open(os.path.join(rel, f"crs-bundle-{ver}.tar.gz"), "r:gz") as t:
    intar = hashlib.sha256(t.extractfile("manifest.json").read()).hexdigest()
got = e.get("bundle_manifest_sha256")
assert got == intar and re.fullmatch(r"[0-9a-f]{64}", got), (got, intar)
m = json.load(open(os.path.join(rel, "manifest.json")))
assert m.get("bundle_manifest_sha256") == intar, m.get("bundle_manifest_sha256")
standalone_sha = {f["name"]: f["sha256"] for f in e["files"]}["manifest.json"]
assert standalone_sha != intar, "standalone manifest asset must differ from the in-tar manifest (it carries compat fields)"
PY
  # Without the tarball there is nothing an edge can verify: entry refuses.
  mkdir -p "$WORK/notar" && cp "$rel/crs_rules_coreruleset_$CRS_VERSION.json" "$WORK/notar/"
  builder entry --crs-version "$CRS_VERSION" --release-dir "$WORK/notar" --repo CloudNativeWorks/elchi-archive --tag "crs-$CRS_VERSION" --compat "$WORK/compat.json" --manifest "$out/$CRS_VERSION/manifest.json" --out "$WORK/notar.json" >/dev/null 2>&1 && bad "entry accepted a release dir without the tarball" || ok "entry refuses a release dir without the tarball"
  # The entry merges into a scratch copy of index.json and passes the checker.
  mkdir -p "$WORK/idx" && cp "$HERE/index.json" "$WORK/idx/index.json" && cp "$HERE/tools/index-upsert.py" "$WORK/idx/"
  (cd "$WORK/idx" && python3 -I index-upsert.py --key crs_releases --entry "$WORK/entry.json" >/dev/null && python3 -I index-upsert.py --check >/dev/null) && ok "index-upsert: crs_releases entry merges and --check passes" || bad "index-upsert"
  # An entry whose fingerprint is missing fails --check (a published bundle
  # without one leaves every edge "unverified").
  python3 -I -c 'import json; e=json.load(open("'"$WORK"'/entry.json")); e.pop("bundle_manifest_sha256"); json.dump(e, open("'"$WORK"'/entry-nosha.json","w"))'
  (cd "$WORK/idx" && python3 -I index-upsert.py --key crs_releases --entry "$WORK/entry-nosha.json" >/dev/null; python3 -I index-upsert.py --check >/dev/null 2>&1) && bad "--check accepted an entry without bundle_manifest_sha256" || ok "--check refuses an entry without bundle_manifest_sha256"
  (cd "$WORK/idx" && python3 -I index-upsert.py --key crs_releases --entry "$WORK/entry.json" >/dev/null)
  # A second upsert of the same version replaces, never duplicates.
  (cd "$WORK/idx" && python3 -I index-upsert.py --key crs_releases --entry "$WORK/entry.json" >/dev/null && python3 -I -c 'import json; d=json.load(open("index.json")); vs=[e["version"] for e in d["crs_releases"]]; assert vs.count("'"$CRS_VERSION"'")==1, vs') && ok "re-upsert replaces the entry" || bad "re-upsert duplicated"
}

step_backfill(){
  echo "== backfill: tools/crs-retest.sh adds bundle_manifest_sha256 to an entry that lacks it (A-08) =="
  local out rel root idx; out="$WORK/bf"; build_once "$out" >/dev/null
  rel="$WORK/bf-release"; root="$WORK/bf-root"; idx="$WORK/bf-idx"; mkdir -p "$rel" "$root" "$idx" "$WORK/bf-shields"
  cp "$out/crs-bundle-$CRS_VERSION.tar.gz" "$rel/"
  echo '[]' > "$rel/crs_rules_coreruleset_$CRS_VERSION.json"; echo '{}' > "$rel/crs_rules_coreruleset_${CRS_VERSION}_metadata.json"
  # A published release as the retest finds it: standalone manifest with the
  # compat fields, an index entry WITHOUT the fingerprint and with its own date.
  python3 -I - "$out/$CRS_VERSION/manifest.json" "$rel/manifest.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])); m["compatible_shield"] = ["v1.0.0"]; m["incompatible_shield"] = []; m["coraza_tested"] = {"v1.0.0": "v3.8.1"}
json.dump(m, open(sys.argv[2], "w"), indent=2); open(sys.argv[2], "a").write("\n")
PY
  echo '{"compatible_shield":["v1.0.0"],"incompatible_shield":[],"coraza_tested":{"v1.0.0":"v3.8.1"}}' > "$WORK/bf-compat.json"
  (cd "$rel" && shasum -a 256 crs-bundle-*.tar.gz manifest.json crs_rules_coreruleset_* > SHA256SUMS && cp SHA256SUMS SHA256SUMS.asc)
  builder entry --crs-version "$CRS_VERSION" --release-dir "$rel" --repo CloudNativeWorks/elchi-archive --tag "crs-$CRS_VERSION" --compat "$WORK/bf-compat.json" --manifest "$out/$CRS_VERSION/manifest.json" --out "$WORK/bf-entry.json" --date 2025-12-24T00:00:00Z >/dev/null
  python3 -I -c 'import json; e=json.load(open("'"$WORK"'/bf-entry.json")); e.pop("bundle_manifest_sha256"); json.dump({"crs_releases":[e]}, open("'"$idx"'/index.json","w"), indent=2)'
  local res
  res=$(cd "$idx" && bash "$HERE/tools/crs-retest.sh" "$CRS_VERSION" "$rel" "$root" "$WORK/bf-shields" index.json entries) || { bad "crs-retest.sh backfill run: $res"; return; }
  [[ $res == *"mode=backfill"* ]] && ok "retest on a complete matrix without the fingerprint runs in backfill mode" || bad "mode: $res"
  python3 -I - "$idx/entries/$CRS_VERSION.json" "$idx/index.json" "$rel" "$CRS_VERSION" <<'PY' && ok "backfill: fingerprint added, date and tarball sha unchanged, compat untouched, nothing to upload" || bad "backfill entry check"
import hashlib, json, os, sys, tarfile
e = json.load(open(sys.argv[1])); old = json.load(open(sys.argv[2]))["crs_releases"][0]; rel = sys.argv[3]; ver = sys.argv[4]
with tarfile.open(os.path.join(rel, f"crs-bundle-{ver}.tar.gz"), "r:gz") as t:
    intar = hashlib.sha256(t.extractfile("manifest.json").read()).hexdigest()
assert e["bundle_manifest_sha256"] == intar
assert e["date"] == old["date"] == "2025-12-24T00:00:00Z"
a = {f["name"]: f["sha256"] for f in e["files"]}; b = {f["name"]: f["sha256"] for f in old["files"]}
assert a[f"crs-bundle-{ver}.tar.gz"] == b[f"crs-bundle-{ver}.tar.gz"]
assert e["compatible_shield"] == ["v1.0.0"] and e["coraza_tested"] == {"v1.0.0": "v3.8.1"}
PY
  [[ $res != *"upload="* ]] && ok "backfill uploads nothing" || bad "backfill wanted to upload: $res"
  # With the fingerprint present and the matrix complete: noop.
  (cd "$idx" && python3 -I "$HERE/tools/index-upsert.py" --key crs_releases --entry "entries/$CRS_VERSION.json" >/dev/null)
  res=$(cd "$idx" && bash "$HERE/tools/crs-retest.sh" "$CRS_VERSION" "$rel" "$root" "$WORK/bf-shields" index.json entries) && [[ $res == *"mode=noop"* ]] && ok "second run is a noop" || bad "second run: $res"
}

# fake_shield PATH LABEL — a published shield as crs-impact.sh drives it:
# `crs impact --crs-dir D --version V --generated-at T --out O` writes a
# report (one case; its score from FAKE_SCORE, a wrong crs_version with
# FAKE_BAD=1) after checking the bundle is unpacked as D/V; every call is
# appended to $FAKE_CALLS. `crs check` (the compat matrix) answers compiled.
# A shield without `crs impact` answers 2.
fake_shield(){
  cat > "$1" <<EOF
#!/usr/bin/env bash
set -euo pipefail
echo "$2" >> "\${FAKE_CALLS:?}"
if [[ \${1:-} == crs && \${2:-} == check ]]; then echo '{"ok":true,"compiled":true,"coraza_version":"v3.8.1"}'; exit 0; fi
[[ \${1:-} == crs && \${2:-} == impact ]] || { echo "unknown command" >&2; exit 2; }
shift 2
while [[ \$# -gt 0 ]]; do case \$1 in --crs-dir) d=\$2;; --version) v=\$2;; --generated-at) g=\$2;; --out) o=\$2;; esac; shift 2; done
[[ -s \$d/\$v/manifest.json ]] || { echo "no bundle at \$d/\$v" >&2; exit 1; }
python3 -I - "\$o" "\$v" "\$g" "$2" "\${FAKE_SCORE:-5}" "\${FAKE_BAD:-0}" <<'PY'
import json, sys
o, v, g, label, score, bad = sys.argv[1:7]
lvl = {"action": "block", "score": int(score), "threshold": 5, "rules": [{"id": "942100", "score": int(score)}]}
r = {"crs_version": "v0.0.0" if bad == "1" else v, "shield_version": label, "coraza_version": "v3.8.1", "generated_at": g,
     "corpus_sha256": "a" * 64, "cases": [{"id": "sqli", "category": "attack", "title": "t", "who": "w", "direction": "request",
     "method": "GET", "path": "/", "levels": {k: lvl for k in ("1", "2", "3", "4")}}]}
json.dump(r, open(o, "w"), indent=2)
PY
EOF
  chmod +x "$1"
}
old_shield(){ printf '#!/usr/bin/env bash\necho %s >> "${FAKE_CALLS:?}"; echo "unknown subcommand" >&2; exit 2\n' "$2" > "$1"; chmod +x "$1"; }

step_impact(){
  echo "== impact: tools/crs-impact.sh measures the published tarball with the newest shield ≥ the floor (A-09) =="
  local out sh tar res; out="$WORK/imp"; build_once "$out" >/dev/null
  tar="$out/crs-bundle-$CRS_VERSION.tar.gz"; sh="$WORK/imp-shields"; mkdir -p "$sh"
  export FAKE_CALLS="$WORK/imp-calls"; : > "$FAKE_CALLS"
  old_shield "$sh/v1.2.2" v1.2.2; fake_shield "$sh/v1.3.0" v1.3.0; fake_shield "$sh/v1.10.0" v1.10.0
  res=$(IMPACT_GENERATED_AT=2026-01-01T00:00:00Z bash "$HERE/tools/crs-impact.sh" "$CRS_VERSION" "$tar" "$sh" v1.3.0 "$WORK/imp1.json") || { bad "crs-impact.sh run: $res"; return; }
  [[ $res == *"mode=new"* && $res == *"shield=v1.10.0"* ]] && ok "newest by version (v1.10.0 over v1.3.0), mode=new" || bad "selection: $res"
  [[ $(cat "$FAKE_CALLS") == v1.10.0 ]] && ok "only that shield ran; v1.2.2 (below the floor) never did" || bad "calls: $(tr '\n' ' ' < "$FAKE_CALLS")"
  python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["crs_version"]==sys.argv[2] and r["shield_version"]=="v1.10.0" and r["generated_at"]=="2026-01-01T00:00:00Z"' "$WORK/imp1.json" "$CRS_VERSION" \
    && ok "report written for the bundle version, by that shield" || bad "report content"
  # The same measurement by a newer shield, at another time: nothing new.
  fake_shield "$sh/v1.11.0" v1.11.0
  res=$(IMPACT_GENERATED_AT=2026-02-02T00:00:00Z bash "$HERE/tools/crs-impact.sh" "$CRS_VERSION" "$tar" "$sh" v1.3.0 "$WORK/imp2.json" "$WORK/imp1.json")
  [[ $res == *"mode=same"* && ! -e $WORK/imp2.json ]] && ok "same measurement (other time, other shield) → mode=same, nothing written" || bad "same: $res"
  res=$(FAKE_SCORE=4 bash "$HERE/tools/crs-impact.sh" "$CRS_VERSION" "$tar" "$sh" v1.3.0 "$WORK/imp3.json" "$WORK/imp1.json")
  [[ $res == *"mode=changed"* && -s $WORK/imp3.json ]] && ok "a changed measurement → mode=changed, written" || bad "changed: $res"
  # Nothing at or above the floor: skip, no shield runs.
  rm -rf "$WORK/imp-old" && mkdir -p "$WORK/imp-old" && old_shield "$WORK/imp-old/v1.2.2" v1.2.2; : > "$FAKE_CALLS"
  res=$(bash "$HERE/tools/crs-impact.sh" "$CRS_VERSION" "$tar" "$WORK/imp-old" v1.3.0 "$WORK/imp4.json")
  [[ $res == *"mode=skip"* && ! -e $WORK/imp4.json && ! -s $FAKE_CALLS ]] && ok "no shield ≥ the floor → mode=skip, nothing runs" || bad "skip: $res"
  # A report the control plane would refuse is never published.
  FAKE_BAD=1 bash "$HERE/tools/crs-impact.sh" "$CRS_VERSION" "$tar" "$sh" v1.3.0 "$WORK/imp5.json" >/dev/null 2>&1 \
    && bad "a report for another crs_version was accepted" || { [[ ! -e $WORK/imp5.json ]] && ok "a report for another crs_version fails the run, nothing written" || bad "bad report written"; }
  # The entry lists it as type impact; index-upsert --check wants its name.
  local rel; rel="$WORK/imp-release"; mkdir -p "$rel"
  cp "$tar" "$rel/"; cp "$WORK/imp1.json" "$rel/crs_impact_$CRS_VERSION.json"
  echo '[]' > "$rel/crs_rules_coreruleset_$CRS_VERSION.json"
  echo '{"compatible_shield":["v1.3.0"],"incompatible_shield":[],"coraza_tested":{"v1.3.0":"v3.8.1"}}' > "$WORK/imp-compat.json"
  builder entry --crs-version "$CRS_VERSION" --release-dir "$rel" --repo CloudNativeWorks/elchi-archive --tag "crs-$CRS_VERSION" --compat "$WORK/imp-compat.json" --manifest "$out/$CRS_VERSION/manifest.json" --out "$WORK/imp-entry.json" --date 2026-01-01T00:00:00Z >/dev/null
  python3 -I - "$WORK/imp-entry.json" "$rel" "$CRS_VERSION" <<'PY' && ok "entry: crs_impact_<v>.json as type impact with its sha256" || bad "entry impact asset"
import hashlib, json, os, sys
e = json.load(open(sys.argv[1])); rel = sys.argv[2]; ver = sys.argv[3]
f = [x for x in e["files"] if x["type"] == "impact"]
assert len(f) == 1 and f[0]["name"] == f"crs_impact_{ver}.json", f
assert f[0]["sha256"] == hashlib.sha256(open(os.path.join(rel, f[0]["name"]), "rb").read()).hexdigest()
PY
  mkdir -p "$WORK/imp-idx" && cp "$HERE/index.json" "$HERE/tools/index-upsert.py" "$WORK/imp-idx/"
  (cd "$WORK/imp-idx" && python3 -I index-upsert.py --key crs_releases --entry "$WORK/imp-entry.json" >/dev/null && python3 -I index-upsert.py --check >/dev/null) && ok "index-upsert --check accepts it" || bad "index-upsert with impact"
  python3 -I -c 'import json,sys; e=json.load(open(sys.argv[1])); [f.update(name="impact.json") for f in e["files"] if f["type"]=="impact"]; json.dump(e, open(sys.argv[2],"w"))' "$WORK/imp-entry.json" "$WORK/imp-entry-bad.json"
  (cd "$WORK/imp-idx" && python3 -I index-upsert.py --key crs_releases --entry "$WORK/imp-entry-bad.json" >/dev/null; python3 -I index-upsert.py --check >/dev/null 2>&1) && bad "--check accepted a misnamed impact asset" || ok "--check refuses an impact asset not named crs_impact_<version>.json"
}

step_impact_retest(){
  echo "== impact-retest: tools/crs-retest.sh publishes a missing or changed impact report (A-10) =="
  local out rel root idx sh res; out="$WORK/ir"; build_once "$out" >/dev/null
  rel="$WORK/ir-release"; root="$WORK/ir-root"; idx="$WORK/ir-idx"; sh="$WORK/ir-shields"; mkdir -p "$rel" "$root" "$idx" "$sh"
  export FAKE_CALLS="$WORK/ir-calls"; : > "$FAKE_CALLS"
  fake_shield "$sh/v1.3.0" v1.3.0
  export GNUPGHOME; GNUPGHOME=$(mktemp -d); chmod 700 "$GNUPGHOME"; export GPG_PASSPHRASE=crs-test
  gpg --batch --quiet --pinentry-mode loopback --passphrase "$GPG_PASSPHRASE" --quick-gen-key "crs-test <crs-test@example.invalid>" default default never 2>/dev/null
  # A published release with a complete matrix (v1.3.0 has its verdict), the
  # fingerprint in the entry, and no impact report yet.
  cp "$out/crs-bundle-$CRS_VERSION.tar.gz" "$rel/"
  echo '[]' > "$rel/crs_rules_coreruleset_$CRS_VERSION.json"; echo '{}' > "$rel/crs_rules_coreruleset_${CRS_VERSION}_metadata.json"
  python3 -I - "$out/$CRS_VERSION/manifest.json" "$rel/manifest.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])); m["compatible_shield"] = ["v1.3.0"]; m["incompatible_shield"] = []; m["coraza_tested"] = {"v1.3.0": "v3.8.1"}
json.dump(m, open(sys.argv[2], "w"), indent=2); open(sys.argv[2], "a").write("\n")
PY
  echo '{"compatible_shield":["v1.3.0"],"incompatible_shield":[],"coraza_tested":{"v1.3.0":"v3.8.1"}}' > "$WORK/ir-compat.json"
  (cd "$rel" && sha256sum crs-bundle-*.tar.gz manifest.json crs_rules_coreruleset_* > SHA256SUMS && gpg --batch --yes --pinentry-mode loopback --passphrase "$GPG_PASSPHRASE" --armor --detach-sign --output SHA256SUMS.asc SHA256SUMS)
  builder entry --crs-version "$CRS_VERSION" --release-dir "$rel" --repo CloudNativeWorks/elchi-archive --tag "crs-$CRS_VERSION" --compat "$WORK/ir-compat.json" --manifest "$out/$CRS_VERSION/manifest.json" --out "$WORK/ir-entry.json" --date 2025-12-24T00:00:00Z >/dev/null
  python3 -I -c 'import json,sys; json.dump({"crs_releases":[json.load(open(sys.argv[1]))]}, open(sys.argv[2],"w"), indent=2)' "$WORK/ir-entry.json" "$idx/index.json"
  res=$(cd "$idx" && bash "$HERE/tools/crs-retest.sh" "$CRS_VERSION" "$rel" "$root" "$sh" index.json entries) || { bad "crs-retest.sh impact run: $res"; return; }
  [[ $res == *"mode=impact"* ]] && ok "complete matrix, no report → mode=impact" || bad "mode: $res"
  [[ $res == *"upload=$rel/crs_impact_$CRS_VERSION.json $rel/SHA256SUMS $rel/SHA256SUMS.asc"* && $res != *"manifest.json"* ]] && ok "uploads the report and the checksums (not the manifest, not the tarball)" || bad "upload: $res"
  (cd "$rel" && sha256sum -c --quiet SHA256SUMS && gpg --batch --quiet --verify SHA256SUMS.asc SHA256SUMS 2>/dev/null && grep -q "crs_impact_$CRS_VERSION.json" SHA256SUMS) && ok "SHA256SUMS covers the report, verifies and is signed" || bad "checksums/signature"
  python3 -I - "$idx/entries/$CRS_VERSION.json" "$idx/index.json" "$rel" "$CRS_VERSION" <<'PY' && ok "entry: impact asset with its sha, tarball sha and publish date unchanged" || bad "impact entry check"
import hashlib, json, os, sys
e = json.load(open(sys.argv[1])); old = json.load(open(sys.argv[2]))["crs_releases"][0]; rel = sys.argv[3]; ver = sys.argv[4]
a = {f["name"]: f for f in e["files"]}; b = {f["name"]: f["sha256"] for f in old["files"]}
imp = a[f"crs_impact_{ver}.json"]
assert imp["type"] == "impact" and imp["sha256"] == hashlib.sha256(open(os.path.join(rel, imp["name"]), "rb").read()).hexdigest()
assert a[f"crs-bundle-{ver}.tar.gz"]["sha256"] == b[f"crs-bundle-{ver}.tar.gz"]
assert e["date"] == old["date"] == "2025-12-24T00:00:00Z"
PY
  # Published: the same measurement again is a noop.
  (cd "$idx" && python3 -I "$HERE/tools/index-upsert.py" --key crs_releases --entry "entries/$CRS_VERSION.json" >/dev/null)
  res=$(cd "$idx" && bash "$HERE/tools/crs-retest.sh" "$CRS_VERSION" "$rel" "$root" "$sh" index.json entries)
  [[ $res == *"mode=noop"* ]] && ok "same measurement again → noop" || bad "second run: $res"
  # A new shield release: its compat verdict AND a changed measurement — one
  # retest publishes both (manifest, report, checksums).
  fake_shield "$sh/v1.4.0" v1.4.0
  local before; before=$(sha256sum "$rel/crs_impact_$CRS_VERSION.json" | cut -d' ' -f1)
  res=$(cd "$idx" && FAKE_SCORE=4 bash "$HERE/tools/crs-retest.sh" "$CRS_VERSION" "$rel" "$root" "$sh" index.json entries)
  [[ $res == *"mode=retest"* && $res == *"upload=$rel/manifest.json $rel/crs_impact_$CRS_VERSION.json $rel/SHA256SUMS $rel/SHA256SUMS.asc"* ]] \
    && ok "new shield + changed measurement → mode=retest uploads manifest, report and checksums" || bad "retest+impact: $res"
  [[ $(sha256sum "$rel/crs_impact_$CRS_VERSION.json" | cut -d' ' -f1) != "$before" ]] && grep -q '"shield_version": "v1.4.0"' "$rel/crs_impact_$CRS_VERSION.json" \
    && python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); assert "v1.4.0" in m["compatible_shield"]' "$rel/manifest.json" \
    && (cd "$rel" && sha256sum -c --quiet SHA256SUMS && gpg --batch --quiet --verify SHA256SUMS.asc SHA256SUMS 2>/dev/null) \
    && ok "report measured by v1.4.0, its verdict in the manifest, checksums re-signed" || bad "retest+impact content"
  # Another new shield that measures the same: the retest uploads no report.
  fake_shield "$sh/v1.5.0" v1.5.0
  (cd "$idx" && python3 -I "$HERE/tools/index-upsert.py" --key crs_releases --entry "entries/$CRS_VERSION.json" >/dev/null)
  res=$(cd "$idx" && FAKE_SCORE=4 bash "$HERE/tools/crs-retest.sh" "$CRS_VERSION" "$rel" "$root" "$sh" index.json entries)
  [[ $res == *"mode=retest"* && $res != *"crs_impact_"* ]] && grep -q '"shield_version": "v1.4.0"' "$rel/crs_impact_$CRS_VERSION.json" \
    && ok "new shield, same measurement → retest without the report (v1.4.0's is kept)" || bad "retest same: $res"
  (cd "$rel" && sha256sum -c --quiet SHA256SUMS && grep -q "crs_impact_$CRS_VERSION.json" SHA256SUMS) \
    && ok "the re-signed checksums still cover the kept report" || bad "kept report dropped from SHA256SUMS"
  # Before any shield can measure, the published report stays as it is.
  before=$(sha256sum "$rel/crs_impact_$CRS_VERSION.json" | cut -d' ' -f1)
  (cd "$idx" && python3 -I "$HERE/tools/index-upsert.py" --key crs_releases --entry "entries/$CRS_VERSION.json" >/dev/null)
  res=$(cd "$idx" && IMPACT_SHIELD_FLOOR=v9.0.0 FAKE_SCORE=3 bash "$HERE/tools/crs-retest.sh" "$CRS_VERSION" "$rel" "$root" "$sh" index.json entries)
  [[ $res == *"mode=noop"* && $(sha256sum "$rel/crs_impact_$CRS_VERSION.json" | cut -d' ' -f1) == "$before" ]] && ok "no shield ≥ the floor → noop, report untouched" || bad "floor: $res"
  rm -rf "$GNUPGHOME"; unset GNUPGHOME
}

step_revoke(){
  echo "== revoke: crs-revocations.json moves a shield the matrix proved but that breaks traffic (A-11) =="
  local c res
  # The published file: CRS 4.31 and later × shield before v1.4.0 (rule 911100 method format).
  python3 -I - "$HERE/crs-revocations.json" <<'PY' && ok "the published revocation names CRS ≥ v4.31.0 × shield < v1.4.0 with its reason" || bad "crs-revocations.json content"
import json, sys
r = json.load(open(sys.argv[1]))["revocations"]
assert any(x["crs_from"] == "v4.31.0" and x["shields_below"] == "v1.4.0" and "911100" in x["reason"] for x in r), r
PY
  c="$WORK/rv-compat.json"
  for v in v4.30.0 v4.31.0 v4.32.0; do
    echo '{"compatible_shield":["v1.10.0","v1.4.0","v1.3.2","v1.2.1"],"incompatible_shield":[{"shield":"v0.9.0","coraza":"v3.7.0","error":"refused"}],"coraza_tested":{"v1.10.0":"v3.8.1","v1.4.0":"v3.8.1","v1.3.2":"v3.8.1","v1.2.1":"v3.8.1"}}' > "$c"
    res=$(builder revoke --compat "$c" --crs-version "$v" --revocations "$HERE/crs-revocations.json")
    if [[ $v == v4.30.0 ]]; then
      [[ $res == '{"revoked": []}' ]] && python3 -I -c 'import json,sys; assert json.load(open(sys.argv[1]))["compatible_shield"]==["v1.10.0","v1.4.0","v1.3.2","v1.2.1"]' "$c" \
        && ok "$v: before the revocation's range, nothing moves" || bad "$v: $res"
    else
      python3 -I - "$c" "$res" <<'PY' && ok "$v: v1.3.2 and v1.2.1 move to incompatible_shield with the reason; v1.4.0 and v1.10.0 (by version, not text) stay" || bad "$v: $res"
import json, sys
m = json.load(open(sys.argv[1])); out = json.loads(sys.argv[2])
assert sorted(out["revoked"]) == ["v1.2.1", "v1.3.2"], out
assert m["compatible_shield"] == ["v1.10.0", "v1.4.0"], m["compatible_shield"]
inc = {i["shield"]: i for i in m["incompatible_shield"]}
assert inc["v0.9.0"]["error"] == "refused"
assert inc["v1.3.2"]["error"].startswith("revoked: blocks every request") and inc["v1.3.2"]["coraza"] == "v3.8.1"
PY
    fi
  done
  # Through tools/crs-retest.sh: a published release that lists the revoked
  # shield as compatible is retested (no matrix run: both shields have a
  # verdict), the manifest re-signed and uploaded, the entry regenerated.
  local out rel root idx sh rf; out="$WORK/rv"; build_once "$out" >/dev/null
  rel="$WORK/rv-release"; root="$WORK/rv-root"; idx="$WORK/rv-idx"; sh="$WORK/rv-shields"; mkdir -p "$rel" "$root" "$idx" "$sh"
  export FAKE_CALLS="$WORK/rv-calls"; : > "$FAKE_CALLS"
  fake_shield "$sh/v1.3.2" v1.3.2; fake_shield "$sh/v1.4.0" v1.4.0
  export GNUPGHOME; GNUPGHOME=$(mktemp -d); chmod 700 "$GNUPGHOME"; export GPG_PASSPHRASE=crs-test
  gpg --batch --quiet --pinentry-mode loopback --passphrase "$GPG_PASSPHRASE" --quick-gen-key "crs-test <crs-test@example.invalid>" default default never 2>/dev/null
  cp "$out/crs-bundle-$CRS_VERSION.tar.gz" "$rel/"
  echo '[]' > "$rel/crs_rules_coreruleset_$CRS_VERSION.json"; echo '{}' > "$rel/crs_rules_coreruleset_${CRS_VERSION}_metadata.json"
  python3 -I - "$out/$CRS_VERSION/manifest.json" "$rel/manifest.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])); m["compatible_shield"] = ["v1.4.0", "v1.3.2"]; m["incompatible_shield"] = []; m["coraza_tested"] = {"v1.4.0": "v3.8.1", "v1.3.2": "v3.8.1"}
m["impact_regressions"] = [{"id": "client-curl", "category": "client", "title": "curl", "paranoia_level": 1, "rules": ["911100"], "from": "v0.0.1"}]
json.dump(m, open(sys.argv[2], "w"), indent=2); open(sys.argv[2], "a").write("\n")
PY
  python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); json.dump({k: m[k] for k in ("compatible_shield","incompatible_shield","coraza_tested","impact_regressions")}, open(sys.argv[2],"w"))' "$rel/manifest.json" "$WORK/rv-c.json"
  (cd "$rel" && sha256sum crs-bundle-*.tar.gz manifest.json crs_rules_coreruleset_* > SHA256SUMS && gpg --batch --yes --pinentry-mode loopback --passphrase "$GPG_PASSPHRASE" --armor --detach-sign --output SHA256SUMS.asc SHA256SUMS)
  builder entry --crs-version "$CRS_VERSION" --release-dir "$rel" --repo CloudNativeWorks/elchi-archive --tag "crs-$CRS_VERSION" --compat "$WORK/rv-c.json" --manifest "$out/$CRS_VERSION/manifest.json" --out "$WORK/rv-entry.json" --date 2025-12-24T00:00:00Z >/dev/null
  python3 -I -c 'import json,sys; json.dump({"crs_releases":[json.load(open(sys.argv[1]))]}, open(sys.argv[2],"w"), indent=2)' "$WORK/rv-entry.json" "$idx/index.json"
  # A revocation for the version under test (the published one starts at v4.31.0).
  rf="$WORK/rv-revocations.json"
  echo '{"revocations":[{"crs_from":"'"$CRS_VERSION"'","shields_below":"v1.4.0","reason":"test revocation"}]}' > "$rf"
  res=$(cd "$idx" && CRS_REVOCATIONS="$rf" IMPACT_SHIELD_FLOOR=v9.0.0 bash "$HERE/tools/crs-retest.sh" "$CRS_VERSION" "$rel" "$root" "$sh" index.json entries) || { bad "crs-retest.sh revoke run: $res"; return; }
  [[ $res == *"revoked=v1.3.2"* && $res == *"mode=retest"* && $res == *"upload=$rel/manifest.json $rel/SHA256SUMS $rel/SHA256SUMS.asc"* ]] \
    && ok "a revocation → mode=retest, uploads the manifest and the checksums" || bad "retest: $res"
  [[ ! -s $FAKE_CALLS ]] && ok "no shield ran (both had a verdict)" || bad "calls: $(tr '\n' ' ' < "$FAKE_CALLS")"
  python3 -I - "$rel/manifest.json" "$idx/entries/$CRS_VERSION.json" "$idx/index.json" "$CRS_VERSION" <<'PY' && ok "manifest and entry: v1.3.2 revoked with the reason, impact_regressions kept, tarball sha and date unchanged" || bad "revoked content"
import json, sys
m = json.load(open(sys.argv[1])); e = json.load(open(sys.argv[2])); old = json.load(open(sys.argv[3]))["crs_releases"][0]; ver = sys.argv[4]
for x in (m, e):
    assert x["compatible_shield"] == ["v1.4.0"], x["compatible_shield"]
    assert [i["shield"] for i in x["incompatible_shield"]] == ["v1.3.2"] and x["incompatible_shield"][0]["error"] == "revoked: test revocation"
    assert x["impact_regressions"][0]["id"] == "client-curl"
a = {f["name"]: f["sha256"] for f in e["files"]}; b = {f["name"]: f["sha256"] for f in old["files"]}
assert a[f"crs-bundle-{ver}.tar.gz"] == b[f"crs-bundle-{ver}.tar.gz"] and e["date"] == old["date"]
PY
  (cd "$rel" && sha256sum -c --quiet SHA256SUMS && gpg --batch --quiet --verify SHA256SUMS.asc SHA256SUMS 2>/dev/null) && ok "checksums cover the new manifest and are re-signed" || bad "checksums/signature"
  (cd "$idx" && python3 -I "$HERE/tools/index-upsert.py" --key crs_releases --entry "entries/$CRS_VERSION.json" >/dev/null)
  res=$(cd "$idx" && CRS_REVOCATIONS="$rf" IMPACT_SHIELD_FLOOR=v9.0.0 bash "$HERE/tools/crs-retest.sh" "$CRS_VERSION" "$rel" "$root" "$sh" index.json entries)
  [[ $res == *"mode=noop"* && $res != *"revoked="* && ! -s $FAKE_CALLS ]] && ok "second run: noop, the revoked shield is never retested" || bad "second run: $res"
  rm -rf "$GNUPGHOME"; unset GNUPGHOME
}

step_regressions(){
  echo "== regressions: requests the previous release passes and this one blocks (A-12) =="
  local prev new res
  prev="$WORK/rg-prev.json"; new="$WORK/rg-new.json"
  python3 -I - "$prev" "$new" <<'PY'
import json, sys
def case(i, cat, a1, rules=()):
    lv = {"action": a1, "score": 5 if a1 == "block" else 0, "threshold": 5, "rules": [{"id": r, "score": 5} for r in rules]}
    return {"id": i, "category": cat, "title": i, "levels": {k: lv for k in ("1", "2", "3", "4")}}
p = {"crs_version": "v4.30.0", "corpus_sha256": "a" * 64, "cases": [
    case("client-browser-get", "client", "pass"), case("api-json-post", "api", "pass"),
    case("client-ip-host", "client", "block", ["920350"]), case("sqli", "attack", "pass")]}
n = {"crs_version": "v4.31.0", "corpus_sha256": "a" * 64, "cases": [
    case("client-browser-get", "client", "block", ["911100", "949110"]), case("api-json-post", "api", "pass"),
    case("client-ip-host", "client", "block", ["920350"]), case("sqli", "attack", "block", ["942100"]),
    case("client-new", "client", "block", ["911100"])]}
json.dump(p, open(sys.argv[1], "w")); json.dump(n, open(sys.argv[2], "w"))
PY
  res=$(builder regressions --report "$new" --previous "$prev" --level 1)
  python3 -I - "$res" <<'PY' && ok "only client/api cases passing before and blocked now (an attack, a case blocked on both, a new case are not regressions)" || bad "regressions: $res"
import json, sys
r = json.loads(sys.argv[1])["impact_regressions"]
assert [x["id"] for x in r] == ["client-browser-get"], r
assert r[0]["rules"] == ["911100", "949110"] and r[0]["from"] == "v4.30.0" and r[0]["paranoia_level"] == 1
PY
  res=$(builder regressions --report "$prev" --previous "$new" --level 1)
  [[ $(python3 -I -c 'import json,sys; print(len(json.loads(sys.argv[1])["impact_regressions"]))' "$res") == 0 ]] && ok "going back is no regression" || bad "reverse: $res"
}

case "${1:-all}" in
  equiv) step_equiv;;
  manifest) step_manifest;;
  determinism) step_determinism;;
  compat) step_compat;;
  library) step_library;;
  entry) step_entry;;
  backfill) step_backfill;;
  impact) step_impact;;
  impact-retest) step_impact_retest;;
  revoke) step_revoke;;
  regressions) step_regressions;;
  all) step_equiv; step_manifest; step_determinism; step_compat; step_library; step_entry; step_backfill; step_impact; step_impact_retest; step_revoke; step_regressions;;
  *) echo "usage: $0 {all|equiv|manifest|determinism|compat|library|entry|backfill|impact|impact-retest|revoke|regressions}" >&2; exit 2;;
esac
echo "RESULT: $pass passed, $fail failed"
[[ $fail == 0 ]]
