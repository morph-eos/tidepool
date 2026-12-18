# 0025. Updates that apply themselves, and advisories by mail

- **Status:** accepted
- **Date:** 2026-12-17
- **Phase:** after the deployment, operations

## Context

The pieces of [ADR 0018](0018-deploys-by-the-server.md) pull, back up and switch by themselves, but everything before them waited: the pull requests were weekly and merged by hand, the deploy was a second merge, the container pins were edited by hand, and the version watch ([ADR 0017](0017-version-watch-push-and-nas.md)) writes at the weekend and does not read security advisories. A security fix could be published for days before anything on the server moved.

## Requirements

- **Must:** a security fix of the base system reaches the server within about a day without a hand; a serious advisory is in my mailbox the day it is published; the backups still run before any change.
- **Should:** no third-party service with write access, no new account, no token.
- **Won't:** upgrade a program across a minor or major release by itself.

## Options considered

| Option | Where it was tried | Result in one line |
|---|---|---|
| Renovate, hosted or on the server ([ADR 0018, section 10](0018-deploys-by-the-server.md)) | earlier | a third party with write access, or a second account and its token on the server |
| A workflow of my own that looks up new image tags | not tried | code to keep, for what a tool already does |
| Dependabot, with the image pins in a file it reads | this decision | the pins move to `nixos/images/Dockerfile`; the modules read it |

## Decision

- **Dependabot, every day.** `flake.lock` from the `nixos-26.11-small` channel (the one that gets security fixes first), with no cooldown; the container pins from `nixos/images/Dockerfile`, with the default three days.
- **Merged by itself** when [`.github/safe-update.py`](../../.github/safe-update.py) accepts the change: only the revision of nixpkgs, or only image pins that move to a new digest or a patch release (for Jellyfin, a point release), each new image built after the one it replaces: a tag can point back to an older image than the pinned digest, so "same tag, new digest" does not mean newer. GitHub's auto-merge then waits for `flake-check`.
- **Deployed by itself** when every public commit since the deployed revision is Dependabot's: the private repository's `bump-public.yml` merges its own pull request. A change of mine still takes the two merges.
- **Checked after it is applied, and put back if unwell** ([`health-guard.sh`](../../nixos/modules/health-guard.sh)). Before the server looks, what is healthy is noted (the services' units, the addresses it serves, the way out to the Internet). After a switch, or after the start that a new kernel waited for, all of it must come back within about ten minutes and stay, with no unit restarting over and over and none newly failed (a job that a timer starts is not counted: it can fail on its own, and has its own alert). If not, the previous system is put back, the rejected one is not applied again, and a mail says what was unwell. **It is not rolled back when a program that migrates its data changed version** (Nextcloud and its apps, Immich, Jellyfin, Floppy, Vaultwarden, the major of PostgreSQL and of Syncthing, PostgreSQL's extensions): the older program could not read the data, so only the mail is sent.
- **Advisories by mail:** Prometheus reads, through the JSON exporter it already runs, the advisories the projects publish on GitHub (high and critical) and CISA's list of vulnerabilities exploited in the wild (the vendors of what runs here); a new entry is a mail at once.

## Consequences

- **The checks before an automatic update are those of the CI: the system builds.** Nothing boots it, and no image is even pulled. A release that builds and does not work reaches the server, and the health check is what notices. It sees what stops starting or answering, not what answers wrongly; an Internet outage longer than the window, during a deploy, rolls a good update back; a kernel that does not boot is outside it (the older entry of the boot menu is); and after a version change it can only tell, with the backups made before the switch as the way back.
- **A rolled back generation blocks the deploys until another one exists**: each look of the timer fails with that reason, and the mail repeats. A newer commit unblocks it; `rm /var/lib/tidepool-deploy/rejected` tries the same one again.
- **A kernel update is only prepared until the reboot window**, and nothing else of that generation is active until then. The backups of a waiting generation run once every six hours, not at every look (`modules/deploy.nix`).
- **A release that needs me stays an open pull request**: the version watch and the advisories say when it matters.
- **The private repository needs no new setting**; the public one needs "Allow auto-merge".
- To revisit: the first time an automatic update breaks something.
