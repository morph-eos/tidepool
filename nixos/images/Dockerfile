# The container images of the machine, one pin per line: `FROM <repository>:<tag>@<digest> AS <name>`. Nothing is built from this file.
# It has this shape because Dependabot reads it (.github/dependabot.yml) and moves tags and digests by itself; the modules read it through ./default.nix.
FROM docker.io/valkey/valkey:9.2.2-trixie@sha256:4f4df4329a2987d49cc51196136f523cbba2f8bd331cca23a7d85ca058e2d28d AS valkey
FROM ghcr.io/immich-app/immich-server:v4.0.1@sha256:f77527b0defb6cb2a031913d654664096258383d80888cae77c15661b9593907 AS immich-server
FROM ghcr.io/immich-app/immich-machine-learning:v4.0.1@sha256:0d8d2f2fcb6da353f4b1ed033300f96748b4a22153bea0d7c47f95053637ccc5 AS immich-machine-learning
FROM docker.io/jellyfin/jellyfin:12.4@sha256:fea863d0cd9ec445985d9c75fc6ed64e38a1d2766cf0c250a33d553f4fc1b771 AS jellyfin
FROM ghcr.io/dannyvfilms/floppy:26.12.10@sha256:df04ef1417a176eb86ff3a0e5c875c4fe167f997003c1772fd9073a19e84255e AS floppy
