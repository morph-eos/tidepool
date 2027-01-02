# Observability (ADR 0012): Prometheus and Alertmanager with declared rules, email only (Brevo's relay), and a heartbeat to an outside dead-man's switch (Healthchecks.io).
# Lab: the mail goes to a local sink and the heartbeat to a local sink (hosts/lab/fixtures.nix).
{ config, lib, pkgs, ... }:
let
  cfg = config.tidepool;
  d = cfg.domain;
  mailFrom = "${config.tidepool.brand.name} alerts <alerts@${d}>"; mailTo = "admin@${d}";
  smtp = if cfg.lab
    then { smarthost = "127.0.0.1:1025"; require_tls = false; }
    else { smarthost = "smtp-relay.brevo.com:587"; require_tls = true; auth_username = if cfg.mail.smtpLogin != null then cfg.mail.smtpLogin else "alerts@${d}"; auth_password_file = "/run/credentials/alertmanager.service/smtp-password"; };
  heartbeat = if cfg.lab then { url = "http://127.0.0.1:8112/ping"; } else { url_file = "/run/credentials/alertmanager.service/heartbeat-url"; };
  blackboxCfg = pkgs.writeText "blackbox.yml" (builtins.toJSON { modules = {
    https = { prober = "http"; timeout = "10s"; http = { valid_status_codes = [ 200 301 302 401 403 404 ]; tls_config.insecure_skip_verify = cfg.lab; }; };   # production verifies the chain: a placeholder certificate must fail
    caa = { prober = "dns"; timeout = "10s"; dns = { query_name = d; query_type = "CAA"; preferred_ip_protocol = "ip4"; validate_answer_rrs.fail_if_not_matches_regexp = [ ".*letsencrypt\\.org.*" ]; }; };
  }; });
  rules = pkgs.writeText "rules.yml" ''
    groups:
    - name: tidepool
      rules:
      - alert: Watchdog
        expr: vector(1)
        labels: { severity: heartbeat }
      - alert: UnitFailed
        expr: node_systemd_unit_state{state="failed"} == 1
        for: 5m
        labels: { severity: warning }
        annotations: { summary: "{{ $labels.name }} has failed" }
      - alert: EndpointDown
        expr: probe_success{job="https"} == 0
        for: 5m
        labels: { severity: critical }
        annotations: { summary: "{{ $labels.instance }} does not answer" }
      - alert: CertificateExpiring
        expr: probe_ssl_earliest_cert_expiry{job="https"} - time() < 1209600
        labels: { severity: warning }
        annotations: { summary: "the certificate of {{ $labels.instance }} expires within 14 days" }
      - alert: CaaMissing
        expr: probe_success{job="caa"} == 0
        for: 10m
        labels: { severity: critical }
      - alert: DiskAlmostFull
        expr: node_filesystem_avail_bytes{fstype=~"ext4|zfs"} / node_filesystem_size_bytes{fstype=~"ext4|zfs"} < 0.10
        for: 10m
        labels: { severity: critical }
        annotations: { summary: "{{ $labels.mountpoint }} has less than 10% free" }
      - alert: MemoryPressure
        expr: rate(node_pressure_memory_waiting_seconds_total[5m]) > 0.2
        for: 10m
        labels: { severity: warning }
      - alert: PostgresArchiveFailing
        expr: increase(pg_stat_archiver_failed_count[1h]) > 0
        labels: { severity: critical }
      # a backup timer that has not fired (a never-triggered timer reads 0, hence the "machine up longer than the window" guard). Not while a borgmatic check runs, nor in the 90 minutes after it: the check holds the repository's lock, the hourly job waits for it, and a timer does not fire again while its job is still running, so it looks stale for hours without being so. A check that hangs is BackupJobRunningLong's
      - alert: BorgBackupStale
        expr: (time() - node_systemd_timer_last_trigger_seconds{name=~"borgbackup-job-.*\\.timer"} > 14400) and on() (time() - node_boot_time_seconds > 14400) unless on() (max(max_over_time(node_systemd_unit_state{name="borgmatic.service", state=~"active|activating"}[90m])) == 1)
        labels: { severity: critical }
      # the copy to Proton Drive (offsite.nix): the unit failing is UnitFailed; this is for a timer that stopped firing. Three days: a copy runs every night
      - alert: ProtonOffsiteStale
        expr: (time() - node_systemd_timer_last_trigger_seconds{name="proton-offsite-sync.timer"} > 259200) and on() (time() - node_boot_time_seconds > 259200)
        labels: { severity: warning }
        annotations: { summary: "the copy of the offsite repository to Proton Drive has not run for three days" }
      # each timer by its own period: the daily one fires every day (60 hours), the weekly full backup on a Sunday (8 days); the monthly restore test is RestoreTestStale's
      - alert: PgBackrestStale
        expr: (time() - node_systemd_timer_last_trigger_seconds{name="pgbackrest-default-daily.timer"} > 216000) and on() (time() - node_boot_time_seconds > 216000)
        labels: { severity: critical }
        annotations: { summary: "the daily pgBackRest backup has not run for 60 hours" }
      - alert: PgBackrestFullStale
        expr: (time() - node_systemd_timer_last_trigger_seconds{name="pgbackrest-default-weekly.timer"} > 691200) and on() (time() - node_boot_time_seconds > 691200)
        labels: { severity: critical }
        annotations: { summary: "the weekly full pgBackRest backup has not run for 8 days" }
      # a backup unit whose last SUCCESS is older than it may be (the stale rules above see that a timer fired, BackupJobFailed that a run failed; this one sees that nothing ended well, however it came about).
      # A unit appears after its first success; the file stays, so a unit taken out of the configuration is cleared by deleting its file in ${metricsDir}
      - alert: BackupNoRecentSuccess
        expr: (time() - tidepool_backup_last_success_timestamp_seconds) > on(unit) tidepool_backup_max_age_seconds
        labels: { severity: critical }
        annotations: { summary: "{{ $labels.unit }} has not ended well for longer than it may" }
      # a backup unit that has been running for too long (a one-shot unit such as borgmatic's reads "activating" while it runs, not "active"). Three limits, each above the longest legitimate run of its units:
      # the weekly check reads every byte of both repositories and lasts longer than a working night (14 hours); a Borg job waits for the check of its own repository, at most 12 hours (backup.nix), so its
      # warning comes before it gives up (10 hours); the restore test and the Proton Drive copy stay at 8 hours (a first upload of a day or more warns too: expected)
      - alert: BackupJobRunningLong
        expr: node_systemd_unit_state{name=~"borgmatic\\.service", state=~"active|activating"} == 1
        for: ${if cfg.lab then "2m" else "14h"}
        labels: { severity: warning }
        annotations: { summary: "{{ $labels.name }} has been running for a long time" }
      - alert: BackupJobRunningLong
        expr: node_systemd_unit_state{name=~"borgbackup-job-.*\\.service", state=~"active|activating"} == 1
        for: ${if cfg.lab then "2m" else "10h"}
        labels: { severity: warning }
        annotations: { summary: "{{ $labels.name }} has been running for a long time" }
      - alert: BackupJobRunningLong
        expr: node_systemd_unit_state{name=~"pgbackrest-restore-test\\.service|proton-offsite-sync\\.service", state=~"active|activating"} == 1
        for: ${if cfg.lab then "2m" else "8h"}
        labels: { severity: warning }
        annotations: { summary: "{{ $labels.name }} has been running for a long time" }
      # the verification jobs of verify.nix must keep running: a check nobody runs is no check
      - alert: BorgChecksStale
        expr: (time() - node_systemd_timer_last_trigger_seconds{name="borgmatic.timer"} > 691200) and on() (time() - node_boot_time_seconds > 691200)   # the timer is weekly: 8 days
        labels: { severity: warning }
      - alert: RestoreTestStale
        expr: (time() - node_systemd_timer_last_trigger_seconds{name="pgbackrest-restore-test.timer"} > 3888000) and on() (time() - node_boot_time_seconds > 3888000)
        labels: { severity: warning }
      - alert: CertificateRenewalStale
        expr: (time() - node_systemd_timer_last_trigger_seconds{name=~"acme-renew-.*\\.timer"} > 259200) and on() (time() - node_boot_time_seconds > 259200)   # 3 days: the renewal timers are daily with a random delay of up to 24 h and an accuracy of 4 h, so two runs can be almost 48 h apart
        labels: { severity: warning }
      # the disks (the smartctl exporter, production only: the lab's virtual disks have no SMART data, so these never fire there); smartd mails on its own as well, this is the second path.
      # They read generic attributes, so they hold for SATA, NVMe and spinning disks alike. A counter that already stood above zero when the disk arrived does not alert forever: the rules look at growth.
      - alert: SmartFailing
        expr: smartctl_device_smart_status == 0
        for: 5m
        labels: { severity: critical }
        annotations: { summary: "{{ $labels.device }} reports a failing SMART status: replace it" }
      - alert: SmartUnreadable
        expr: (smartctl_device_smartctl_exit_status % 4 >= 2) or on() (up{job="smartctl"} == 0)   # smartctl's exit bit 1 is "the device could not be opened": a disk that fell off the bus, or the exporter itself gone
        for: 15m
        labels: { severity: critical }
        annotations: { summary: "a disk cannot be read for SMART (or the exporter is down)" }
      - alert: DiskErrorsGrowing
        expr: increase(smartctl_device_attribute{attribute_value_type="raw", attribute_id=~"5|187|197|198"}[1d]) > 0   # reallocated, reported uncorrectable, pending and offline-uncorrectable sectors
        labels: { severity: warning }
        annotations: { summary: "{{ $labels.device }}: {{ $labels.attribute_name }} grew in the last day" }
      - alert: DiskLinkErrors
        expr: increase(smartctl_device_attribute{attribute_value_type="raw", attribute_id="199"}[1d]) > 0   # CRC errors on the SATA link: a cable, a connector or a port, not the flash
        labels: { severity: warning }
        annotations: { summary: "{{ $labels.device }}: link CRC errors in the last day (check the cable)" }
      - alert: NvmeMediaErrors
        expr: smartctl_device_critical_warning > 0 or increase(smartctl_device_media_errors[1d]) > 0
        labels: { severity: critical }
        annotations: { summary: "{{ $labels.device }}: the NVMe controller reports a critical warning or media errors" }
      # wear: NVMe reports the percentage used; SATA SSDs from several makers (Samsung among them) report a normalized "wear leveling" value that counts down from 100
      - alert: SsdWornOut
        expr: smartctl_device_percentage_used > 80 or smartctl_device_attribute{attribute_value_type="value", attribute_id="177"} < 20
        for: 1h
        labels: { severity: warning }
        annotations: { summary: "{{ $labels.device }} has used most of its rated endurance: plan its replacement" }
      - alert: DiskHot
        expr: smartctl_device_temperature > 55
        for: 30m
        labels: { severity: warning }
        annotations: { summary: "{{ $labels.device }} has been above 55 C for half an hour" }
  '';
  # A failed service tells Alertmanager itself, at the moment it fails (`OnFailure=`, put on every service by one drop-in below): the alert does not wait for a scrape and a 5-minute rule.
  # `UnitFailed` alone saw only the failures that lasted five minutes, and a switch of the deploy removes a unit's failed state (measured: a unit that failed and was seen failed
  # for a minute was gone after the next switch), so a failure in the last five minutes before a tick was never seen. The alert ends after two hours: a job that keeps failing posts
  # it again at its next run, and the repeat interval below keeps that to one mail every 12 hours. A backup unit is critical (mail and push), any other service a warning (mail).
  alertFailedUnit = pkgs.writeShellApplication {
    name = "tidepool-alert-failed-unit";
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.jq ];
    text = ''
      unit=$1
      case $unit in
        borgbackup-job-*|borgmatic.service|pgbackrest-*|proton-offsite-sync.service|tidepool-db-dump.service) name=BackupJobFailed severity=critical ;;
        *) name=ServiceFailed severity=warning ;;
      esac
      # startsAt is set: with only endsAt, Alertmanager takes the end as the start too (two hours ahead), and the mail would say so
      jq -n --arg name "$name" --arg severity "$severity" --arg unit "$unit" --arg starts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg ends "$(date -u -d '+2 hours' +%Y-%m-%dT%H:%M:%SZ)" \
        '[{ labels: { alertname: $name, severity: $severity, unit: $unit }, annotations: { summary: ($unit + " has failed") }, startsAt: $starts, endsAt: $ends }]' \
        | curl -fsS --retry 5 --retry-connrefused --retry-delay 5 -H 'Content-Type: application/json' -d @- http://127.0.0.1:9093/api/v2/alerts
    '';
  };
  # The last SUCCESSFUL run of a backup unit (BackupNoRecentSuccess): the unit writes it itself when it ends well, as a file the node exporter's textfile collector reads. Each unit
  # says how old that may get: the hourly Borg jobs wait up to 12 hours for the weekly check's lock (backup.nix), the others run daily, weekly, monthly and nightly.
  metricsDir = "/var/lib/tidepool-metrics";
  stamped = {
    borgbackup-job-everything = 46800; borgbackup-job-offsite = 46800;   # 13 hours
    pgbackrest-default-daily = 172800; pgbackrest-default-weekly = 777600;   # 2 days, 9 days
    borgmatic = 777600;   # weekly, 9 days
    pgbackrest-restore-test = 3456000;   # monthly, 40 days
  } // lib.optionalAttrs (cfg.backup.databaseDumps != [ ]) { tidepool-db-dump = 46800; }
    // lib.optionalAttrs cfg.offsite.proton.enable { proton-offsite-sync = 259200; };   # nightly, 3 days
  stampSuccess = pkgs.writeShellApplication {
    name = "tidepool-stamp-success";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      # $1: the unit, $2: how old its last success may get, in seconds. systemd sets SERVICE_RESULT for ExecStopPost=: `success` only if the unit ended well
      [ "''${SERVICE_RESULT:-}" = success ] || exit 0
      f=${metricsDir}/$1.prom
      printf '%s\n' "tidepool_backup_last_success_timestamp_seconds{unit=\"$1\"} $(date +%s)" "tidepool_backup_max_age_seconds{unit=\"$1\"} $2" > "$f.tmp"
      mv "$f.tmp" "$f"
    '';
  };
  probe = name: module: targets: {
    job_name = name; metrics_path = "/probe"; params.module = [ module ];
    static_configs = [ { inherit targets; } ];
    relabel_configs = [ { source_labels = [ "__address__" ]; target_label = "__param_target"; } { source_labels = [ "__param_target" ]; target_label = "instance"; } { target_label = "__address__"; replacement = "127.0.0.1:9115"; } ];
  };
  probedAddresses = [ "https://vault.${d}/alive" "https://cloud.${d}/status.php" "https://photos.${d}/api/server/ping" "https://media.${d}/health" "https://backup.${d}/" ] ++ lib.optional cfg.services.floppy.enable "https://track.${d}/health/";
in
{
  tidepool.deploy.health.urls = probedAddresses;   # what must go on answering after a deploy (modules/deploy.nix)
  services.prometheus = {
    enable = true;
    listenAddress = "127.0.0.1";
    webExternalUrl = "https://metrics.${d}/";
    retentionTime = "2y";   # on the SSD of the services' data (below), not on the system disk
    globalConfig = { scrape_interval = "30s"; evaluation_interval = "30s"; };
    exporters = {
      node = { enable = true; listenAddress = "127.0.0.1"; enabledCollectors = [ "systemd" ]; extraFlags = [ "--collector.textfile.directory=${metricsDir}" ]; };
      postgres = { enable = true; listenAddress = "127.0.0.1"; runAsLocalSuperUser = true; };
      blackbox = { enable = true; listenAddress = "127.0.0.1"; configFile = "${blackboxCfg}"; };
      smartctl = lib.mkIf (!cfg.lab) { enable = true; listenAddress = "127.0.0.1"; devices = [ cfg.disks.system cfg.disks.tank cfg.disks.backup16 cfg.disks.big2tb ]; };
    };
    ruleFiles = [ rules ];
    alertmanagers = [ { static_configs = [ { targets = [ "127.0.0.1:9093" ]; } ]; } ];
    scrapeConfigs = [
      { job_name = "node"; static_configs = [ { targets = [ "127.0.0.1:9100" ]; } ]; }
      { job_name = "prometheus"; static_configs = [ { targets = [ "127.0.0.1:9090" ]; } ]; }   # its own series and samples: the size of the store is read from here
      { job_name = "postgres"; static_configs = [ { targets = [ "127.0.0.1:9187" ]; } ]; }
      (probe "https" "https" probedAddresses)
      (probe "caa" "caa" [ "1.1.1.1" ])   # the CAA record, asked of a public resolver, as a CA would see it
    ] ++ lib.optional (!cfg.lab) { job_name = "smartctl"; static_configs = [ { targets = [ "127.0.0.1:9633" ]; } ]; };
    alertmanager = {
      enable = true;
      listenAddress = "127.0.0.1";
      webExternalUrl = "https://alerts.${d}";
      extraFlags = [ "--cluster.listen-address=" ];   # one instance: no gossip port (it listened on every interface)
      environmentFile = config.sops.secrets.alertmanager-env.path;
      checkConfig = false;   # amtool cannot check the unexpanded address
      configuration = {
        route = {
          receiver = "mail";
          group_by = [ "alertname" ]; group_wait = "30s"; group_interval = "30m"; repeat_interval = "12h";   # 30m: a flapping alert is at most one mail per half hour per alert name (Brevo's free plan allows 300 mails a day)
          routes = lib.optional cfg.push.enable { matchers = [ "severity = critical" ]; receiver = "mail-and-push"; } ++ [
            # the Watchdog goes two ways: a webhook ping every 2 minutes (a dead machine or a dead Alertmanager is noticed within minutes) ...
            { matchers = [ "severity = heartbeat" ]; receiver = "heartbeat"; repeat_interval = "1m"; group_interval = "2m"; group_wait = "0s"; continue = true; }
            # ... and a MAIL through the same relay as the real alerts, to the address of a second check (its period is a day): if the mail path breaks, that check goes silent
            # and Healthchecks.io says so by its own mail, which does not depend on our relay. (A webhook ping alone would hide a broken relay.)
            { matchers = [ "severity = heartbeat" ]; receiver = "mailpath"; repeat_interval = if cfg.lab then "1m" else "5h"; group_interval = if cfg.lab then "3m" else "1h"; group_wait = "0s"; }
            # security advisories (versions/rules.yml): at once, not at the weekend
            { matchers = [ "severity = security" ]; receiver = if cfg.push.enable then "mail-and-push" else "mail"; group_wait = "5m"; repeat_interval = "47h"; }
            # the weekend version watch (versions/rules.yml): the alerts of a tier in ONE mail (weekly: every weekend; monthly: the first weekend), sent once (47 h > the two days they are raised for); no "resolved" mail is sent by the email receiver
            { matchers = [ "severity =~ \"weekly|monthly\"" ]; receiver = "mail"; group_by = [ "severity" ]; group_wait = "5m"; group_interval = "12h"; repeat_interval = "47h"; }
            # Alertmanager resends only at a group_interval tick, and only if repeat_interval has already passed: with the two EQUAL the tick comes a few milliseconds too early and a tick is skipped
            # (measured: pings every 4 minutes with both at 2 minutes). So repeat_interval is kept below group_interval: a ping every 2 minutes, a mail every 6 hours in production.
          ];
        };
        receivers = [
          { name = "mail"; email_configs = [ ({ to = mailTo; from = mailFrom; } // smtp) ]; }
          { name = "heartbeat"; webhook_configs = [ heartbeat ]; }
        ] ++ lib.optional cfg.push.enable { name = "mail-and-push"; email_configs = [ ({ to = mailTo; from = mailFrom; } // smtp) ]; webhook_configs = [ { url = "http://127.0.0.1:8111/hook"; } ]; } ++ [
          # $HEALTHCHECKS_MAIL is replaced from the sops file below: the check's address is a secret (whoever knows it can fake a ping), and `to` cannot be read from a file
          { name = "mailpath"; email_configs = [ ({ to = "$HEALTHCHECKS_MAIL"; from = mailFrom; headers.Subject = "tidepool mail path alive"; } // smtp) ]; }
        ];
      };
    };
  };
  # The metrics store lives with the other services' data, on the SSD, not on the system disk: the module keeps it in /var/lib/prometheus2 and has no option for another place, so that directory is a bind mount of
  # /srv/data/prometheus (the pattern of vms.nix). Borg skips it (backup.nix). On a machine that already has history in /var/lib/prometheus2, stop Prometheus and copy it into /srv/data/prometheus before the switch.
  fileSystems."/var/lib/prometheus2" = { device = "/srv/data/prometheus"; fsType = "none"; options = [ "bind" "nofail" ]; depends = [ "/srv/data" ]; };
  systemd.tmpfiles.rules = [ "d /srv/data/prometheus 0700 prometheus prometheus -" ];
  # Alertmanager runs as a dynamic user: systemd hands it the two secrets as credentials (they never enter the Nix store and are readable by that unit only)
  systemd.services = {
    prometheus.unitConfig.RequiresMountsFor = "/var/lib/prometheus2";
    alertmanager.serviceConfig.LoadCredential = [
      "smtp-password:${config.sops.secrets.smtp-password.path}"
      "heartbeat-url:${config.sops.secrets.heartbeat-url.path}"
    ];
    "tidepool-alert@" = {
      description = "Tell Alertmanager that %i has failed";
      serviceConfig = { Type = "oneshot"; DynamicUser = true; ExecStart = "${alertFailedUnit}/bin/tidepool-alert-failed-unit %i"; };
    };
  } // lib.mapAttrs (unit: maxAge: { serviceConfig.ExecStopPost = [ "+${stampSuccess}/bin/tidepool-stamp-success ${unit} ${toString maxAge}" ]; }) stamped;   # `+`: with full rights, the dump unit runs as postgres
  # every backup unit leaves its last success when it ends well (above, in the services); the metrics directory is also versions.nix's: its file is linked in
  systemd.tmpfiles.settings."10-tidepool-metrics".${metricsDir}.d = { mode = "0755"; user = "root"; group = "root"; };
  # one drop-in for every service (the type-level `service.d`): the alert needs no list of units to keep up to date. The alert's own unit opts out, or a failed alert would start another.
  systemd.units."service.d/10-tidepool-alert.conf".text = "[Unit]\nOnFailure=tidepool-alert@%n.service\n";
  systemd.units."tidepool-alert@.service.d/10-no-alert.conf".text = "[Unit]\nOnFailure=\n";
}
