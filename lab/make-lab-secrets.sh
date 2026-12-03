#!/usr/bin/env bash
# =============================================================================
# lab/make-lab-secrets.sh — make the lab's age key (once) and write nixos/secrets/lab.yaml again, with test values, encrypted to it
#
# The lab host (`lab`, `tidepool-lab`) reads nixos/secrets/lab.yaml; the key that opens it is the lab's own, kept outside the repository ($TIDEPOOL_LAB/age-lab.key). The real machine uses another
# key and another file: nothing here touches it. If the lab key is lost the file cannot be opened any more: run this to make a new key, a new lab.yaml and the new recipient in nixos/.sops.yaml.
#
# Usage: lab/make-lab-secrets.sh        (needs age, sops, openssh, openssl, python3 with bcrypt; e.g. nix-shell -p age sops openssh openssl 'python3.withPackages (p: [p.bcrypt])')
# The values are test values (made here, never used anywhere else). The names are the ones the modules ask the lab host for; if a module asks for a new one, add it to the list below.
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
LAB="${TIDEPOOL_LAB:-$HOME/lab/tidepool}"
KEY="${TIDEPOOL_AGE_KEY:-$LAB/age-lab.key}"
for t in age-keygen sops ssh-keygen openssl python3; do command -v "$t" >/dev/null || { echo "error: $t not found" >&2; exit 1; }; done
python3 -c 'import bcrypt' 2>/dev/null || { echo "error: python3 needs the bcrypt module" >&2; exit 1; }
mkdir -p "$LAB"
[ -e "$KEY" ] || { age-keygen -o "$KEY" 2>/dev/null; chmod 600 "$KEY"; echo "made $KEY"; }
PUB="$(age-keygen -y "$KEY")"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
ssh-keygen -q -t ed25519 -N '' -C lab-deploy -f "$T/deploy"
openssl genpkey -algorithm X25519 -outform DER -out "$T/wg.der" 2>/dev/null
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$T/st.key" -out "$T/st.crt" -days 3650 -subj /CN=syncthing 2>/dev/null
python3 - "$T" <<'PY'
import base64, json, secrets, sys, bcrypt
t = sys.argv[1]
rnd = lambda n=32: secrets.token_urlsafe(n)
alnum = lambda n=48: "".join(secrets.choice("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") for _ in range(n))   # 32 to 64 printable characters, no colon: what Nextcloud's oidc app accepts
priv = base64.b64encode(open(f"{t}/wg.der", "rb").read()[-32:]).decode()
phone, bridge = rnd(18), rnd(18)
h = lambda p: bcrypt.hashpw(p.encode(), bcrypt.gensalt(10, prefix=b"2a")).decode()
out = {
    "borg-passphrase": rnd(), "pgbackrest-cipher": rnd(), "nextcloud-admin-pass": rnd(24),
    "vaultwarden-env": "# lab: no admin token\n",
    "webdav-htpasswd": "lab:{PLAIN}lab",
    "wg-private-key": priv, "smtp-password": "lab", "heartbeat-url": "http://127.0.0.1:8112/ping",
    "alertmanager-env": "HEALTHCHECKS_MAIL=lab@example.invalid",
    "ntfy-env": f"NTFY_AUTH_USERS=phone:{h(phone)}:user,bridge:{h(bridge)}:user\nNTFY_AUTH_ACCESS=phone:alerts:read-only,bridge:alerts:write-only",
    "ntfy-bridge-env": f"ntfy:\n  auth:\n    basic:\n      username: bridge\n      password: {bridge}",
    "deploy-key": open(f"{t}/deploy").read(), "renovate-token": "lab",
    "wifi-psk": "psk_home=" + secrets.token_hex(32),
    "syncthing-cert": open(f"{t}/st.crt").read(), "syncthing-key": open(f"{t}/st.key").read(),
    "proton-keyring-password": rnd(36), "immich-oauth-secret": alnum(), "floppy-secret": rnd(50),
    "floppy-oauth-secret": alnum(), "jellyfin-oauth-secret": alnum(),
}
with open(f"{t}/plain.yaml", "w") as f:
    for k, v in out.items():
        if "\n" in v:
            f.write(f"{k}: |\n" + "".join("  " + l + "\n" for l in v.rstrip("\n").split("\n")))
        else:
            f.write(f"{k}: {json.dumps(v)}\n")
PY
sops --filename-override secrets/lab.yaml -e --age "$PUB" --input-type yaml --output-type yaml "$T/plain.yaml" > "$T/lab.yaml"
mv "$T/lab.yaml" "$REPO/nixos/secrets/lab.yaml"
python3 - "$REPO/nixos/.sops.yaml" "$PUB" <<'PY'
import re, sys
p, pub = sys.argv[1:3]
s = open(p).read()
open(p, "w").write(re.sub(r"age1[0-9a-z]{58}", pub, s))
PY
echo "nixos/secrets/lab.yaml written for $PUB; nixos/.sops.yaml names it."
