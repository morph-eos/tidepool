# Pending items

Things not done yet, so they are not lost. Each waits for something I have to do, for a chance to try it, or for a decision. **This is the only list of what is left to do in this repository**: the other documents point here (a to-do anywhere else is a mistake, and the CI's `docs` check says so).

## Checks still open

| Item | What it needs |
|---|---|
| Hardware transcoding (ffmpeg in a container) and Immich's machine learning on the GPU under Podman | a short maintenance window |
| A backup made to fail on purpose, to see the alert arrive; whether to add a periodic test mail ([ADR 0012](decisions/0012-observability.md), [0015](decisions/0015-backup-verification.md)) | a maintenance window |
| The second heartbeat check, the one pinged by email ([ADR 0012](decisions/0012-observability.md)) | a look at the outside service |
| The alert rules for SMART and for the PostgreSQL archiver, seen firing | a fault, real or staged |
| The NAS from real clients, and the radio's reconnection after a router restart ([ADR 0019](decisions/0019-the-real-machine-network-and-hardware.md)) | a client and a router restart |
| The names of the Incus instances from a real client over the VPN, and `ssh <instance>.incus` ([ADR 0010](decisions/0010-vm-service-exposure.md), [names](names.md)) | an instance and a client |
| Incus with real VMs: their speed on the SMR disk, a stop after the first boot, `lxcfs`, an instance on the `fast` pool when the SSD is lost ([ADR 0013](decisions/0013-vms-and-containers.md)) | instances to run |
| The single sign-on for an Immich user that already exists with the same email ([ADR 0020](decisions/0020-brand-identity.md)) | such a user |
| A Jellyfin plugin update with the declared settings in place ([ADR 0011](decisions/0011-services.md)) | an update of the plugin |
| The Proton Drive session's life over many months ([ADR 0007](decisions/0007-offsite-copy.md)) | time |
| The pgBackRest overrides for a local repository, after module updates ([exceptions register](exceptions.md)) | every such update |

## Work and decisions

| Item | Notes |
|---|---|
| fail2ban against the proxy's logs, in front of the public services ([ADR 0008](decisions/0008-edge.md)) | only SSH has a jail |
| A way to tell a good-looking but wrong Borg backup from a good one ([ADR 0015](decisions/0015-backup-verification.md)) | design |
| A quota for VM disks on the SSD ([ADR 0013](decisions/0013-vms-and-containers.md)) | once VMs are in regular use |
| The admin page is a trial: keep it, replace it or drop it ([ADR 0021](decisions/0021-admin-page.md)) | a decision |
| Whether to publish the media tree as a second Samba share | a decision |
| A per-person opt-out from the yearly recap ([ADR 0023](decisions/0023-floppy.md)) | a decision on where the choice is kept |
| The visual identity is a placeholder ([ADR 0020](decisions/0020-brand-identity.md)) | a decision |
| Incus is not followed by the version watch ([ADR 0017](decisions/0017-version-watch-push-and-nas.md)) | a source that knows LTS from feature releases |

## Deferred on purpose

| Item | Why |
|---|---|
| **Memory**: the ZFS cache is capped at 3 GiB in the flake; watch the memory pressure counters in the first weeks and add RAM only if they show it ([ADR 0005](decisions/0005-storage-layout-and-filesystem.md)) | the first weeks |
| **Disk replacement on a SMART warning** (an alert from `smartd` or similar): the large disk holds the only copy of the media | when the alert arrives |
| **Self-healing of the primary disk** | deferred: done properly, with a second SSD attached as a mirror ([ADR 0005](decisions/0005-storage-layout-and-filesystem.md)) |
| **Scheduled ZFS snapshots** | dropped: the Borg repositories cover what they would undo; can be added later in code ([ADR 0004](decisions/0004-backup.md)) |
| **NixOS VM tests in the CI** for what needs a booted service (Nextcloud's theming, the sign-on): the modules are monolithic and need disks and ZFS, so a test node would need the services split first; `lab/gate.sh` does it by hand for now | if the manual gate is not enough |
| **An offsite provider other than Proton Drive** | only if Proton Drive fails; prices and measurements are in [ADR 0007](decisions/0007-offsite-copy.md) |
