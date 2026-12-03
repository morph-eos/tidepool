# 0024. Grafana on, for the machine's state

- **Status:** accepted; built (`nixos/modules/grafana.nix`, **on by default**) and proven in the lab. It **replaces** the line "Grafana: not by default" of [ADR 0012](0012-observability.md).
- **Date:** 2026-11-15
- **Phase:** observability, after the first deployment

## The question

[ADR 0012](0012-observability.md) left Grafana out: it costs memory, and nobody opens a dashboard to find a failure; the alerts do that. I have since found the other half of the work: **trends**. Is the disk filling slowly, is memory creeping, how old is the last good backup, how many series does Prometheus hold. Prometheus' own page answers one query at a time; a dashboard answers them at a glance. I also want a place where a private repository can add its own data sources and dashboards without touching this one.

## What was decided

| Choice | Decision |
|---|---|
| Grafana | **on by default**, one `enable` away from off |
| Where | `grafana.<domain>`, **the VPN only**, like Prometheus and Alertmanager (the `vpnOnly` helper of `edge.nix`); the program itself listens on the loopback |
| Who can see it | **whoever reaches the VPN name**. No login, no sign-up, no sign-on: the VPN is the door. Anonymous visitors are **viewers** |
| Who can change it | **nobody, from the interface.** The data sources and the dashboards are provisioned from files; the initial admin account is not created (`disable_initial_admin_creation`), sign-up is off, basic authentication is off. A wrong password gets the same read-only view as no password |
| The dashboard | one, **"The machine"**, the home page: units failed, endpoints answering, uptime, the certificate's time left, processor, memory, disks, network, time since each backup's last success, Prometheus' series and samples |
| Prometheus and Alertmanager | **keep their own names.** Grafana does not replace Prometheus' targets and rules pages, and Alertmanager's address is the link in every alert mail |
| Prometheus scrapes itself | **yes** (`job="prometheus"`): its series and samples are what tells how big the store will get |
| Retention | **2 years**, up from 30 days: it is the trend that is wanted, and the data is small |
| Where its data lives | on the SSD with the services' data (`/srv/data/prometheus`, a bind mount of the directory the module insists on), **not on the system disk**, and **left out of the Borg job**: a time-series database written while it is copied is not a consistent copy, and its history is a convenience, not data to restore |
| For other repositories | `services.grafana.provision` takes more data sources and dashboard providers (both are lists: they concatenate) |

## What was considered

| Option | Verdict |
|---|---|
| Single sign-on in front of Grafana (through Nextcloud) | **not now.** The access is already limited to people on the VPN, and there is nothing per user to protect: no personal dashboards, no saved queries. It would be a login in front of a page that changes nothing. Easy to add later |
| A login with a local admin | **no.** An account is a password to keep, and with it a place to edit dashboards by hand that the next deployment would overwrite. Everything is in the repository instead |
| Keep Grafana off and use Prometheus' page | the cost of leaving it off was the trend view, not memory |
| Put the dashboards in the interface (save by hand) | no: they would not survive a rebuild, and they would not be reviewed |

## Measured in the lab

- It starts on a fresh machine with no account. Anonymous reads the dashboards and the data source; **every write is refused (403)**, also with the default `admin:admin`, which is ignored.
- `grafana.<domain>` answers on the VPN address and not on the public side; the program listens on the loopback only.
- All ten panels of the dashboard return data; about **175 MiB** of memory at rest (ADR 0012 had 217 MiB for a first look).
- Prometheus starts on an empty directory through the bind mount, keeps 2 years, and its directory is in no Borg job.
- `lab/smoke-test.sh` checks all of this on every run.

## Consequences

- **A key is made once** (`/var/lib/grafana-secret`) because the module asks for one; none of our data sources holds a secret, so rotating it breaks nothing.
- **A provisioned data source that is removed from the files stays in Grafana's database** until it is deleted by hand: removing one is not enough.
- **On a machine that already has history in `/var/lib/prometheus2`**, stop Prometheus and copy it into `/srv/data/prometheus` before the switch, or accept starting the history again: the bind mount hides the old directory.
- The memory is one more service's worth, and the dashboard is a new thing to keep in line with the exporters' metric names.
- **The size of Prometheus' store is to be measured** (`prometheus_tsdb_head_series` and the directory) after a few weeks on the real machine, and written in [capacity](../capacity.md).
