#!/usr/bin/env python3
"""Is this change an update that may be merged without me? (docs/decisions/0025-unattended-updates.md)

Usage:  safe-update.py BASE HEAD      exit 0: yes; exit 1: no, with the reason
        safe-update.py --selftest

Yes: nothing changes but the revision of nixpkgs in nixos/flake.lock (same repository, same branch, newer), and the pins of nixos/images/Dockerfile move to a newer digest of the same
tag or to a newer patch release, and each new image was built AFTER the one it replaces (a tag can point to an older image than the pinned digest, and a
program cannot always read the data a newer one wrote). A minor or a major release of a program can migrate its database, which the previous generation cannot undo: those wait for me.
"""
import datetime, json, re, subprocess, sys

LOCK, IMAGES = "nixos/flake.lock", "nixos/images/Dockerfile"
# how many leading numbers of a tag must stay the same; Jellyfin numbers its point releases 12.1, 12.2, ...
KEEP = {"jellyfin": 1}

def lock_reason(old, new):
    old, new = json.loads(old), json.loads(new)
    a, b = old["nodes"]["nixpkgs"].pop("locked"), new["nodes"]["nixpkgs"].pop("locked")
    if old != new: return "the lock changes more than the revision of nixpkgs"
    if any(a.get(k) != b.get(k) for k in ("type", "owner", "repo")): return "nixpkgs comes from another repository"
    if b["lastModified"] <= a["lastModified"]: return "nixpkgs would go back"

def version(tag):
    m = re.fullmatch(r"v?(\d+(?:\.\d+)*)(-[\w.-]+)?", tag)
    return (tuple(map(int, m[1].split("."))), m[2]) if m else None

def created(repo, digest):
    """When the image was built, as its own configuration says (skopeo is on GitHub's runners). Any failure raises: the change is then not merged."""
    out = subprocess.run(["skopeo", "inspect", "--config", "--retry-times", "3", "--override-os", "linux", "--override-arch", "amd64", f"docker://{repo}@{digest}"],
                         check=True, capture_output=True, text=True, timeout=200).stdout
    return datetime.datetime.fromisoformat(json.loads(out)["created"].replace("Z", "+00:00")[:19])

def images_reason(old, new, created=created):
    old, new = old.splitlines(), new.splitlines()
    if len(old) != len(new): return "lines are added to or removed from the pins"
    tags = {}
    for a, b in zip(old, new):
        x, y = (re.fullmatch(r"FROM ([^ :@]+):([^ @]+)@(sha256:[0-9a-f]{64}) AS ([^ ]+)", line) for line in (a, b))
        if y: tags[y[4]] = y[2]
        if a == b: continue
        if not x or not y or (x[1], x[4]) != (y[1], y[4]): return "a line changes that is not a pin moving: " + b
        if x[2] != y[2]:
            p, q, keep = version(x[2]), version(y[2]), KEEP.get(y[4], 2)
            if not p or not q or p[1] != q[1] or q[0] <= p[0] or q[0][:keep] != p[0][:keep]:
                return f"{y[4]}: {x[2]} -> {y[2]} is not a patch release"
        if created(y[1], y[3]) <= created(x[1], x[3]):
            return f"{y[4]}: the new image is older than the one it replaces"
    if tags.get("immich-server") != tags.get("immich-machine-learning"): return "Immich's two images would differ"

CHECKS = {LOCK: lock_reason, IMAGES: images_reason}

def reason(files, **how):
    """files: {path: (old text, new text)}"""
    if not files: return "nothing changes"
    for path, (old, new) in files.items():
        if path not in CHECKS: return "a file that is not a pin changes: " + path
        if r := CHECKS[path](old, new, **(how if path == IMAGES else {})): return r

def selftest():
    lock = lambda rev, when, **more: json.dumps({"nodes": {"nixpkgs": {"locked": {"type": "github", "owner": "NixOS", "repo": "nixpkgs", "rev": rev, "lastModified": when}, **more}}})
    def pins(server="v3.3.6", ml=None, jellyfin="12.4", valkey="8-bookworm", digest="a"):
        d = "@sha256:" + digest * 64
        return "\n".join(["# pins", f"FROM g/immich-server:{server}{d} AS immich-server", f"FROM g/immich-ml:{ml or server}{d} AS immich-machine-learning",
                          f"FROM d/jellyfin:{jellyfin}{d} AS jellyfin", f"FROM d/valkey:{valkey}{d} AS valkey"])
    yes = [{LOCK: (lock("a", 1), lock("b", 2))}, {IMAGES: (pins(), pins(digest="b"))}, {IMAGES: (pins(), pins(server="v3.3.7", digest="b"))}, {IMAGES: (pins(), pins(jellyfin="12.5", digest="b"))}]
    no = [{}, {LOCK: (lock("a", 2), lock("b", 1))}, {LOCK: (lock("a", 1), lock("b", 2, original={"ref": "x"}))}, {"nixos/flake.nix": ("a", "b")},
          {IMAGES: (pins(), pins(server="v3.4.0"))}, {IMAGES: (pins(), pins(server="v3.3.5"))}, {IMAGES: (pins(), pins(server="v3.3.7", ml="v3.3.6"))},
          {IMAGES: (pins(), pins(jellyfin="13.0"))}, {IMAGES: (pins(), pins(valkey="9-bookworm"))}, {IMAGES: (pins(), pins(valkey="8-alpine"))},
          {IMAGES: (pins(), pins().replace("d/valkey", "evil/valkey"))}, {IMAGES: (pins(), pins() + "\nRUN true")}]
    # the selftest has no registry: an image's date is its digest's letter ("b" was built after "a")
    age = lambda repo, digest: digest[-1]
    for f in yes: assert reason(f, created=age) is None, (f, reason(f, created=age))
    for f in no: assert reason(f, created=age) is not None, f
    back = {IMAGES: (pins(digest="b"), pins(digest="a"))}   # same tag, an older image behind it
    assert "older" in reason(back, created=age), reason(back, created=age)
    print(f"safe-update: {len(yes)} accepted, {len(no) + 1} refused, as expected")

def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout

if __name__ == "__main__":
    if sys.argv[1:] == ["--selftest"]: selftest(); sys.exit(0)
    base, head = sys.argv[1:]
    base = git("merge-base", base, head).strip()
    changed = git("diff", "--name-only", "--no-renames", base, head).split()
    other = [p for p in changed if p not in CHECKS]
    r = "a file that is not a pin changes: " + other[0] if other else reason({p: (git("show", f"{base}:{p}"), git("show", f"{head}:{p}")) for p in changed})
    if r: print("left for me:", r); sys.exit(1)
    print("safe to merge:", ", ".join(changed))
