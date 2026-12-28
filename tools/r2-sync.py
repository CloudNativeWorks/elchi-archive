#!/usr/bin/env python3
"""Keep https://download.elchi.io (the R2 bucket elchi-downloads) in step with index.json.

The build-* workflows publish a release on GitHub and list it in index.json.
This copies the newest release of every list to the bucket, as
<component>/<version>/<file> (version without the "v"), and proves each copy
by downloading it from the public address without an account.

Usage:
  r2-sync.py sync [--key LIST] [--version V] [--full-verify] [--done FILE]
      Without --version: of every list, the newest version and the one
      published last (a new patch of an older line is not the newest by
      number), and the versions the standalone installer installs by default
      (PINNED). Writes the releases that are complete and proven to FILE.
      Exit 1 when any release failed; the others are still finished.
  r2-sync.py scripts
      Copy what the install commands need, from this checkout: the third-party
      programs of the standalone installer (THIRD_PARTY), the installer itself
      (deploy/standalone and deploy/docker as one package; installer/latest
      names the current one) and the get.sh scripts (SCRIPTS), which are not
      versioned: the newest one replaces the one before.
  r2-sync.py switch --done FILE
      Point index.json's download_url at the public address for the releases
      in FILE.

Rules:
  * Nothing in the bucket is ever deleted, and a published file is never
    replaced by other content: it is cached for a year, so customers would go
    on getting the old one. The same content is skipped, other content is an
    error that asks for a new version number. MUTABLE names the exceptions.
  * A file is uploaded only when it has the sha256 index.json lists and, where
    the release has a SHA256SUMS.asc, when the Elchi release key signed it.
  * A release without a SHA256SUMS gets a <file>.sha256 beside each file, as its
    GitHub release has: the standalone installer reads it.
  * SHA256SUMS.asc goes last: where a release has one, its presence in the
    bucket says that the release is complete.
  * index.json names the public address only after the copy was proven, so a
    release whose copy failed keeps its GitHub address and stays installable.

Environment: R2_ACCOUNT_ID, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY (needed by
sync and scripts). For tests: R2_ENDPOINT, R2_BUCKET, R2_PUBLIC_URL, ELCHI_KEY_URL,
R2_RETRY_WAIT. Needs aws (CLI v2), curl and gpg.
"""
import argparse
import gzip
import hashlib
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path

_spec = importlib.util.spec_from_file_location("index_upsert", Path(__file__).with_name("index-upsert.py"))
index_upsert = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(index_upsert)

BUCKET = os.environ.get("R2_BUCKET", "elchi-downloads")
PUBLIC = os.environ.get("R2_PUBLIC_URL", "https://download.elchi.io").rstrip("/")
KEY_URL = os.environ.get("ELCHI_KEY_URL", "https://archive.elchi.io/elchi-release-signing.asc")
RETRY_WAIT = float(os.environ.get("R2_RETRY_WAIT", "30"))
FPR = "D822FA7D843D531B0BB72517E0CD85572DDF1ACE"

# index.json list -> folder in the bucket. A list that is not here is an
# error, so a new component cannot be forgotten silently.
FOLDERS = {
    "releases": "envoy",
    "elchi_client_releases": "client",
    "elchi_shield_releases": "shield",
    "elchi_ai_gateway_releases": "ai-gateway",
    "ai_gateway_extproc_releases": "ai-gateway-extproc",
    "backend_releases": "backend",
    "ui_releases": "ui",
    "elchi_collector_releases": "collector",
    "elchi_gslb_releases": "gslb",
    "coroza_releases": "coraza",
    "crs_releases": "crs",
    "install_script_releases": "install-script",
    "elchi_os_releases": "os",
}
# File types that are re-published under the same version by design (a CRS
# retest rewrites the compatibility manifest and the checksums; the install
# scripts are tagged by day). They are cached briefly and may be replaced.
MUTABLE = {
    "crs_releases": {"manifest", "checksums", "signature", "impact"},
    "install_script_releases": {"script"},
}
# The bootstrap scripts customers pipe to bash: name in the bucket -> file here.
SCRIPTS = {f"{d}/get.sh": f"deploy/{d}/get.sh" for d in ("standalone", "docker", "client")}
INSTALLER_DIRS = ("deploy/standalone", "deploy/docker")
# The standalone installer's default versions, and the lists they are in.
VERSIONS = "deploy/standalone/lib/versions.sh"
PINNED = {
    "releases": "ELCHI_DEFAULT_ENVOY_VERSION",
    "ui_releases": "ELCHI_DEFAULT_UI_VERSION",
    "backend_releases": "ELCHI_DEFAULT_BACKEND_VARIANTS",
    "elchi_gslb_releases": "ELCHI_DEFAULT_COREDNS_VERSION",
    "elchi_collector_releases": "ELCHI_DEFAULT_COLLECTOR_VERSION",
}
# Other projects' releases the installer needs: version setting, folder, the
# release's address, its file, the file with its checksums. binary::mirror
# (deploy/standalone/lib/binary.sh) knows the same folders.
THIRD_PARTY = (
    ("ELCHI_DEFAULT_VM_VERSION", "third-party/victoriametrics",
     "https://github.com/VictoriaMetrics/VictoriaMetrics/releases/download/v{v}",
     "victoria-metrics-linux-amd64-v{v}.tar.gz", "victoria-metrics-linux-amd64-v{v}_checksums.txt"),
    ("ELCHI_DEFAULT_OTEL_VERSION", "third-party/otelcol-contrib",
     "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v{v}",
     "otelcol-contrib_{v}_linux_amd64.tar.gz", "opentelemetry-collector-releases_checksums.txt"),
)
IMMUTABLE_CACHE = "public, max-age=31536000, immutable"
MUTABLE_CACHE = "public, max-age=300"
RANGE = 1024 * 1024


class Problem(Exception):
    """This release cannot be finished; the others go on."""


def run(cmd, timeout, **kw):
    try:
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout, **kw)
    except subprocess.TimeoutExpired:
        raise Problem(f"{cmd[0]} did not finish within {timeout}s")
    except FileNotFoundError:
        raise Problem(f"{cmd[0]} is not installed")


def last_line(raw):
    lines = raw.decode(errors="replace").strip().splitlines()
    return lines[-1] if lines else "no output"


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


# ---------------------------------------------------------------- bucket --
def configured():
    return all(os.environ.get(k) for k in ("R2_ACCOUNT_ID", "R2_ACCESS_KEY_ID", "R2_SECRET_ACCESS_KEY"))


def aws(*args, timeout=120):
    env = dict(
        os.environ,
        AWS_ACCESS_KEY_ID=os.environ["R2_ACCESS_KEY_ID"],
        AWS_SECRET_ACCESS_KEY=os.environ["R2_SECRET_ACCESS_KEY"],
        AWS_DEFAULT_REGION="auto",
        AWS_EC2_METADATA_DISABLED="true",
        AWS_PAGER="",
        # R2 does not take the checksum headers newer AWS CLIs add by default.
        AWS_REQUEST_CHECKSUM_CALCULATION="when_required",
        AWS_RESPONSE_CHECKSUM_VALIDATION="when_required",
    )
    env.pop("AWS_SESSION_TOKEN", None)
    env.pop("AWS_PROFILE", None)
    endpoint = os.environ.get("R2_ENDPOINT") or f"https://{os.environ['R2_ACCOUNT_ID']}.r2.cloudflarestorage.com"
    return run(["aws", "--endpoint-url", endpoint, *args], timeout, env=env)


def list_bucket(prefix):
    """The names below a prefix. A listing that fails is an error, not "absent"."""
    r = aws("s3api", "list-objects-v2", "--bucket", BUCKET, "--prefix", prefix, "--output", "json")
    if r.returncode:
        raise Problem(f"cannot list the bucket {BUCKET} (token, account id?): {last_line(r.stderr)}")
    found = json.loads(r.stdout or b"{}").get("Contents") or []
    return {o["Key"] for o in found}


def stored_sha(key, tmp):
    """The sha256 of a stored file: noted at its upload, else computed."""
    r = aws("s3api", "head-object", "--bucket", BUCKET, "--key", key, "--output", "json")
    if r.returncode:
        raise Problem(f"cannot read {key} in the bucket: {last_line(r.stderr)}")
    noted = (json.loads(r.stdout).get("Metadata") or {}).get("sha256", "")
    if re.fullmatch(r"[0-9a-f]{64}", noted):
        return noted
    path = Path(tmp) / "stored"
    r = aws("s3", "cp", f"s3://{BUCKET}/{key}", str(path), "--no-progress", timeout=1800)
    if r.returncode:
        raise Problem(f"cannot read {key} in the bucket: {last_line(r.stderr)}")
    try:
        return sha256(path)
    finally:
        path.unlink()


def upload(path, f):
    kind = "text/plain; charset=utf-8" if f["text"] else "application/octet-stream"
    r = aws(
        "s3", "cp", str(path), f"s3://{BUCKET}/{f['key']}", "--no-progress",
        "--content-type", kind,
        "--cache-control", MUTABLE_CACHE if f["mutable"] else IMMUTABLE_CACHE,
        "--metadata", f"sha256={f['sha256']}",
        timeout=3600,
    )
    if r.returncode:
        raise Problem(f"the upload of {f['key']} failed: {last_line(r.stderr)}")


# -------------------------------------------------------------- downloads --
def fetch(url, path, timeout=3600):
    # Into a file, never a pipe: curl cannot take back what a broken attempt
    # already wrote to a pipe, and the retry would be appended to it.
    r = run(["curl", "-fsSL", "--connect-timeout", "20", "--retry", "3", "--retry-all-errors",
             "--speed-limit", "1024", "--speed-time", "60", "-o", str(path), url], timeout)
    if r.returncode:
        raise Problem(f"cannot download {url}: {last_line(r.stderr)}")


def public_url(f):
    # A replaced file may still be cached under its plain address.
    return f"{PUBLIC}/{f['key']}" + (f"?sha256={f['sha256']}" if f["mutable"] else "")


def index_url(key, f):
    """The address index.json gives. A CRS retest replaces files in place: with
    the sum in the address nobody gets the old one from a cache."""
    return public_url(f) if key == "crs_releases" else f"{PUBLIC}/{f['key']}"


def head_size(url):
    """The size a HEAD request answers, read the way elchi-upgrade reads it."""
    r = run(["curl", "-fsSIL", "--max-time", "60", url], 90)
    if r.returncode:
        raise Problem(f"HEAD {url} failed: {last_line(r.stderr)}")
    sizes = re.findall(r"(?im)^content-length:\s*(\d+)\s*$", r.stdout.decode(errors="replace"))
    return int(sizes[-1]) if sizes else None


def verify_once(f, tmp):
    url, got = public_url(f), Path(tmp) / "public"
    try:
        fetch(url, got)
        if sha256(got) != f["sha256"]:
            raise Problem(f"{url} is not the released file")
        if f["text"]:
            return
        # The appliance asks for the size with HEAD (free space check) and
        # resumes a dropped download with a Range request.
        size = got.stat().st_size
        said = head_size(url)
        if said != size:
            raise Problem(f"HEAD {url} says Content-Length {said}, the file has {size}")
        start = size - RANGE if size > RANGE else size // 2
        head, part = Path(tmp) / "head", Path(tmp) / "part"
        r = run(["curl", "-sS", "--max-time", "300", "--max-filesize", str(2 * RANGE), "-r", f"{start}-",
                 "-D", str(head), "-o", str(part), "-w", "%{http_code}", url], 330)
        code = r.stdout.decode()
        if code != "206":
            raise Problem(f"a resumed download of {url} is answered HTTP {code}, not 206")
        if r.returncode:
            raise Problem(f"the resumed download of {url} failed: {last_line(r.stderr)}")
        want = f"bytes {start}-{size - 1}/{size}"
        ranges = re.findall(r"(?im)^content-range:\s*(.+?)\s*$", head.read_text(errors="replace"))
        if ranges[-1:] != [want]:
            raise Problem(f"the resumed download of {url} has Content-Range {ranges}, not '{want}'")
        with open(got, "rb") as whole:
            whole.seek(start)
            if whole.read() != part.read_bytes():
                raise Problem(f"the resumed part of {url} is not the released file's")
    finally:
        for n in ("public", "head", "part"):
            (Path(tmp) / n).unlink(missing_ok=True)


def verify(f, tmp):
    # A "not found" from before the upload can be cached for some minutes.
    for attempt in range(1, 7):
        try:
            return verify_once(f, tmp)
        except Problem as e:
            if attempt == 6:
                raise
            print(f"    attempt {attempt}: {e}; again in {RETRY_WAIT:g}s", flush=True)
            time.sleep(RETRY_WAIT)


# --------------------------------------------------------------- releases --
def plan_files(key, entry):
    version = str(entry["version"])
    folder = f"{FOLDERS[key]}/{version[1:] if version[:1] in 'vV' else version}"
    files = []
    for e in (entry.get("files") or []) + (entry.get("binaries") or []):
        url, digest, typ = str(e.get("download_url", "")), str(e.get("sha256", "")), e.get("type") or ""
        # Some lists name the platform only; the file's name is the address's.
        name = e.get("name") or url.rsplit("/", 1)[-1]
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]*", name) or not re.match(r"https?://", url):
            raise Problem(f"index.json has an unusable file entry: {name!r} {url!r}")
        if not re.fullmatch(r"[0-9a-f]{64}", digest):
            raise Problem(f"index.json has no sha256 for {name}")
        files.append({
            "name": name, "key": f"{folder}/{name}", "sha256": digest, "url": url, "type": typ,
            "mutable": typ in MUTABLE.get(key, ()),
            "text": typ in ("checksums", "signature", "script") or name.endswith(".json"),
        })
    if not files:
        raise Problem("index.json lists no files")
    if not any(f["type"] == "checksums" for f in files):
        for f in [f for f in files if not f["mutable"]]:
            line = f"{f['sha256']}  {f['name']}\n".encode()
            files.append({
                "name": f["name"] + ".sha256", "key": f["key"] + ".sha256", "content": line, "url": "",
                "sha256": hashlib.sha256(line).hexdigest(), "type": "checksums", "mutable": False, "text": True,
            })
    # Stable: the checksums after the files, their signature last of all.
    files.sort(key=lambda f: {"checksums": 1, "signature": 2}.get(f["type"], 0))
    return folder, files


def check_signature(files, tmp):
    """The release's SHA256SUMS: signed by the release key, same sums as index.json."""
    by_type = {f["type"]: f for f in files}
    if "signature" not in by_type:
        return
    if "checksums" not in by_type:
        raise Problem("the release has a signature but no SHA256SUMS")
    d = Path(tmp)
    home = d / "gnupg"
    home.mkdir(mode=0o700)
    for typ in ("checksums", "signature"):
        fetch(by_type[typ]["url"], d / typ, 120)
        if sha256(d / typ) != by_type[typ]["sha256"]:
            raise Problem(f"{by_type[typ]['name']} is not the file index.json lists")
    fetch(KEY_URL, d / "key.asc", 120)
    gpg = ["gpg", "--homedir", str(home), "--batch"]
    run([*gpg, "--quiet", "--import", str(d / "key.asc")], 60)
    r = run([*gpg, "--status-fd", "1", "--verify", str(d / "signature"), str(d / "checksums")], 60)
    # The key came over the network: only the pinned fingerprint counts.
    if not re.search(rf"(?m)^\[GNUPG:\] VALIDSIG .* {FPR}$", r.stdout.decode(errors="replace")):
        raise Problem(f"SHA256SUMS is not signed by the Elchi release key ({FPR})")
    sums = {}
    for line in (d / "checksums").read_text().splitlines():
        parts = line.split()
        if len(parts) == 2:
            sums[parts[1].lstrip("*")] = parts[0]
    for f in files:
        if f["type"] not in ("checksums", "signature") and sums.get(f["name"]) != f["sha256"]:
            raise Problem(f"{f['name']} has another sha256 in the signed SHA256SUMS than in index.json")


def sync_release(key, entry, full_verify):
    folder, files = plan_files(key, entry)
    with tempfile.TemporaryDirectory() as tmp:
        present = list_bucket(folder + "/")
        missing, conflicts = [], []
        for f in files:
            if f["key"] not in present:
                missing.append(f)
            elif stored_sha(f["key"], tmp) != f["sha256"]:
                (missing if f["mutable"] else conflicts).append(f)
        # Before anything is written: a release is never half old, half new.
        if conflicts:
            raise Problem(
                f"{', '.join(f['name'] for f in conflicts)} is published at {PUBLIC}/{folder}/ with OTHER content. "
                "A published file is never replaced (it is cached for a year): release this under a new version number")
        if missing:
            check_signature(files, tmp)
        for f in missing:
            path = Path(tmp) / "file"
            if "content" in f:
                path.write_bytes(f["content"])
            else:
                fetch(f["url"], path)
            if sha256(path) != f["sha256"]:
                raise Problem(f"{f['url']} does not have the sha256 index.json lists")
            upload(path, f)
            path.unlink()
            print(f"    uploaded {f['key']}", flush=True)
        # Until index.json names the copy, nothing says it was ever proven.
        unproven = any(f["url"] != index_url(key, f) for f in files if "content" not in f)
        for f in files:
            if f in missing or unproven or full_verify:
                verify(f, tmp)
                print(f"    verified {f['key']}", flush=True)
            elif head_size(public_url(f)) is None and not f["text"]:
                raise Problem(f"HEAD {public_url(f)} gives no Content-Length")
    return {"key": key, "version": entry["version"],
            "files": [{"sha256": f["sha256"], "url": index_url(key, f), "name": f["name"]}
                      for f in files if "content" not in f]}


def pick(entries, version):
    if version:
        want = version.lstrip("vV")
        return [e for e in entries if str(e.get("version", "")).lstrip("vV") == want]
    newest = max(entries, key=lambda e: index_upsert.version_key(e.get("version")))
    latest = max(entries, key=lambda e: str(e.get("date", "")))
    return [newest] if latest is newest else [newest, latest]


def default_version(name):
    m = re.search(rf'(?m)^{name}="([^"]+)"', Path(VERSIONS).read_text())
    if not m:
        raise Problem(f"{VERSIONS} has no {name}")
    return m[1]


def pinned(key, entries):
    """The entries of the versions the standalone installer installs by default."""
    if key not in PINNED:
        return []
    value = default_version(PINNED[key])
    # A backend variant (elchi-v2.1.0-v0.15.0-envoy1.39.4) is a file of release v2.1.0.
    want = set(re.findall(r"elchi-(v\d+\.\d+\.\d+)-", value)) if key == "backend_releases" else {value}
    for v in sorted(want - {e.get("version") for e in entries}):
        print(f"::warning::{VERSIONS} installs {v}, which {key} in index.json does not have", flush=True)
    return [e for e in entries if e.get("version") in want]


def error(text):
    print(f"::error::r2-sync: {text}", flush=True)


def secrets_missing():
    if configured():
        return False
    error("R2_ACCOUNT_ID / R2_ACCESS_KEY_ID / R2_SECRET_ACCESS_KEY are not set (organization secrets "
          "R2_ACCOUNT_ID, ELCHI_R2_ACCESS_KEY_ID, ELCHI_R2_SECRET_ACCESS_KEY): nothing was copied, "
          "index.json keeps the GitHub addresses")
    return True


def put(f, source, tmp):
    """Upload and prove one file, unless the bucket has it. A published file
    with other content is replaced only when it is a mutable one."""
    if f["key"] in list_bucket(f["key"]):
        if stored_sha(f["key"], tmp) == f["sha256"]:
            print(f"{f['key']} is up to date", flush=True)
            return
        if not f["mutable"]:
            raise Problem(f"{f['key']} is published with OTHER content; a published file is never replaced")
    upload(source, f)
    verify(f, tmp)
    print(f"{f['key']} uploaded and verified", flush=True)


def put_text(key, text, tmp, mutable):
    path = Path(tmp) / "text"
    path.write_text(text)
    put({"key": key, "sha256": sha256(path), "mutable": mutable, "text": True}, path, tmp)


def third_party(setting, folder, base, name, sums, tmp):
    v = default_version(setting).lstrip("v")
    base, name = base.format(v=v), name.format(v=v)
    key = f"{folder}/{v}/{name}"
    # The checksum goes last: with it, the file was proven.
    if key + ".sha256" in list_bucket(key):
        print(f"{key} is up to date", flush=True)
        return
    fetch(f"{base}/{sums.format(v=v)}", Path(tmp) / "sums", 120)
    found = re.findall(rf"(?m)^([0-9a-f]{{64}}) [ *]{re.escape(name)}$", (Path(tmp) / "sums").read_text())
    if len(found) != 1:
        raise Problem(f"{base}/{sums.format(v=v)} has no checksum for {name}")
    path = Path(tmp) / "file"
    fetch(f"{base}/{name}", path)
    if sha256(path) != found[0]:
        raise Problem(f"{base}/{name} does not have its published checksum")
    put({"key": key, "sha256": found[0], "mutable": False, "text": False}, path, tmp)
    put_text(key + ".sha256", f"{found[0]}  {name}\n", tmp, mutable=False)


def installer_package():
    """The committed installer files as a .tar.gz; the same files give the same bytes."""
    r = run(["git", "ls-files", "-s", "-z", *INSTALLER_DIRS], 60)
    names = [x for x in r.stdout.decode().split("\0") if x]
    if r.returncode or not names:
        raise Problem(f"cannot list the installer's files: {last_line(r.stderr)}")
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.GNU_FORMAT) as tar:
        for line in sorted(names, key=lambda x: x.split("\t", 1)[1]):
            meta, name = line.split("\t", 1)
            mode = meta.split()[0]
            if mode not in ("100644", "100755"):
                raise Problem(f"{name} is not a plain file (mode {mode})")
            data = Path(name).read_bytes()
            info = tarfile.TarInfo(f"elchi-archive/{name}")
            info.size, info.mode = len(data), int(mode[-3:], 8)
            tar.addfile(info, io.BytesIO(data))
    return gzip.compress(raw.getvalue(), mtime=0)


def installer(tmp):
    path = Path(tmp) / "installer"
    path.write_bytes(installer_package())
    digest = sha256(path)
    name = f"elchi-installer-{digest[:16]}.tar.gz"
    put({"key": f"installer/{name}", "sha256": digest, "mutable": False, "text": False}, path, tmp)
    put_text("installer/latest", f"{digest}  {name}\n", tmp, mutable=True)


def cmd_scripts(_args):
    if secrets_missing():
        return 1
    failed = 0
    for what, copy in [(x[1], lambda tmp, x=x: third_party(*x, tmp)) for x in THIRD_PARTY] + [("installer", installer)]:
        try:
            with tempfile.TemporaryDirectory() as tmp:
                copy(tmp)
        except (Problem, OSError) as e:
            error(f"{what}: {e}")
            failed += 1
    for key, source in SCRIPTS.items():
        try:
            r = run(["bash", "-n", source], 60)
            if r.returncode or not Path(source).stat().st_size:
                raise Problem(f"{source} is not a usable script: {last_line(r.stderr)}")
            f = {"key": key, "sha256": sha256(source), "mutable": True, "text": True}
            with tempfile.TemporaryDirectory() as tmp:
                put(f, source, tmp)
        except (Problem, OSError) as e:
            error(f"{key}: {e}")
            failed += 1
    return 1 if failed else 0


def cmd_sync(args):
    done, failed = [], []
    Path(args.done).write_text("[]\n")
    if secrets_missing():
        return 1
    index = index_upsert.load()
    lists = dict(index_upsert.release_lists(index))
    if args.key:
        if args.key not in lists:
            error(f"index.json has no list {args.key}")
            return 1
        lists = {args.key: lists[args.key]}
    elif args.version:
        error("--version needs --key")
        return 1
    for key, entries in lists.items():
        if key not in FOLDERS:
            error(f"index.json's list {key} has no folder in tools/r2-sync.py (FOLDERS): add it")
            failed.append(key)
            continue
        picked = pick(entries, args.version)
        if not args.version:
            try:
                picked += [e for e in pinned(key, entries) if e not in picked]
            except (Problem, OSError) as e:
                error(f"{key}: {e}")
                failed.append(key)
        if not picked:
            error(f"{key} has no version {args.version}")
            failed.append(key)
        for entry in picked:
            print(f"{key} {entry['version']}", flush=True)
            try:
                done.append(sync_release(key, entry, args.full_verify))
            except Problem as e:
                error(f"{key} {entry['version']}: {e}")
                failed.append(f"{key} {entry['version']}")
                continue
            Path(args.done).write_text(json.dumps(done, indent=2) + "\n")
            print("    complete", flush=True)
    print(f"{len(done)} releases complete on {PUBLIC}, {len(failed)} failed")
    return 1 if failed else 0


def cmd_switch(args):
    index = index_upsert.load()
    changed = 0
    for rel in json.loads(Path(args.done).read_text()):
        proven = {(f["name"], f["sha256"]): f["url"] for f in rel["files"]}
        for entry in index.get(rel["key"], []):
            if entry.get("version") != rel["version"]:
                continue
            files = (entry.get("files") or []) + (entry.get("binaries") or [])
            urls = [proven.get((f.get("name") or str(f.get("download_url")).rsplit("/", 1)[-1], f.get("sha256")))
                    for f in files]
            # The entry may have been re-published since: all of it or nothing.
            if None in urls:
                print(f"{rel['key']} {rel['version']} changed in index.json meanwhile; left as it is")
                continue
            for f, url in zip(files, urls):
                if f["download_url"] != url:
                    f["download_url"] = url
                    changed += 1
    if changed:
        index_upsert.dump(index)
    print(f"index.json: {changed} addresses moved to {PUBLIC}")
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("sync")
    s.add_argument("--key", default="", help="only this index.json list")
    s.add_argument("--version", default="", help="only this version (needs --key)")
    s.add_argument("--full-verify", action="store_true", help="download and compare also what was there already")
    s.add_argument("--done", default="r2-done.json")
    sub.add_parser("scripts")
    w = sub.add_parser("switch")
    w.add_argument("--done", default="r2-done.json")
    args = ap.parse_args()
    sys.exit({"sync": cmd_sync, "scripts": cmd_scripts, "switch": cmd_switch}[args.cmd](args))


if __name__ == "__main__":
    main()
