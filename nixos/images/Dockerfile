# The container images of the machine, one pin per line: `FROM <repository>:<tag>@<digest> AS <name>`. Nothing is built from this file.
# It has this shape because Dependabot reads it (.github/dependabot.yml) and moves tags and digests by itself; the modules read it through ./default.nix.
FROM docker.io/valkey/valkey:9.2.2-trixie@sha256:1789cb9924bde095461d6d1f4543deefa5929aaff7808a86f4b8f0f275a60b91 AS valkey
FROM ghcr.io/immich-app/immich-server:v3.3.6@sha256:e1981983b1c13f6024b57d72e7ecae3342eed1581201ab09fb248932d86c593a AS immich-server
FROM ghcr.io/immich-app/immich-machine-learning:v3.3.6@sha256:14367bfb374b8576ddf49abd67c5ca0190a4c7fcf6303cdad65d7f7bf1a50bc2 AS immich-machine-learning
FROM docker.io/jellyfin/jellyfin:12.4@sha256:fea863d0cd9ec445985d9c75fc6ed64e38a1d2766cf0c250a33d553f4fc1b771 AS jellyfin
FROM ghcr.io/dannyvfilms/floppy:26.10.29@sha256:5e88307d4af68ee397f0233670b4f35f50d6ce5d12c34fde6b9ecab74ac4836e AS floppy
