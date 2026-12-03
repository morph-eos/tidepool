# Grafana (ADR 0024): on by default, on the VPN only (`grafana.<domain>`, edge.nix), open to whoever reaches it: no login, no sign-up, no sign-on. It reads Prometheus and shows ONE dashboard of the machine's
# state (this file); another repository adds data sources and dashboards through `services.grafana.provision` (providers and data sources are lists: they concatenate).
# Everything it shows is provisioned from files, so nobody edits anything in the interface and there is no account to protect: the initial admin is not created at all, basic authentication is off.
{ config, lib, pkgs, ... }:
let
  cfg = config.tidepool;
  d = cfg.domain;
  ds = { type = "prometheus"; uid = "prometheus"; };
  target = expr: legend: { datasource = ds; inherit expr; legendFormat = legend; refId = "A"; };
  targets = exprs: lib.imap0 (i: e: (target e.expr (e.legend or "")) // { refId = lib.elemAt lib.lowerChars i; }) exprs;
  stat = id: x: y: w: title: expr: unit: extra: {
    inherit id title; type = "stat"; datasource = ds; gridPos = { inherit x y w; h = 4; };
    targets = targets [ { inherit expr; } ];
    fieldConfig.defaults = { inherit unit; } // extra;
    options = { reduceOptions.calcs = [ "lastNotNull" ]; colorMode = "background"; graphMode = "none"; };
  };
  series = id: x: y: w: title: unit: exprs: extra: {
    inherit id title; type = "timeseries"; datasource = ds; gridPos = { inherit x y w; h = 8; };
    targets = targets exprs;
    fieldConfig.defaults = { inherit unit; custom = { lineWidth = 1; fillOpacity = 10; showPoints = "never"; }; } // extra;
    options.legend = { displayMode = "list"; placement = "bottom"; };
  };
  steps = s: { color.mode = "thresholds"; thresholds = { mode = "absolute"; steps = s; }; };
  green = { color = "green"; value = null; };
  server = pkgs.writeText "server.json" (builtins.toJSON {
    uid = "tidepool-server"; title = "The machine"; tags = [ "tidepool" ]; schemaVersion = 39; editable = false;
    time = { from = "now-24h"; to = "now"; }; refresh = "1m"; timezone = "browser";
    panels = [
      (stat 1 0 0 6 "Units failed" ''count(node_systemd_unit_state{state="failed"} == 1) or vector(0)'' "none" (steps [ green { color = "red"; value = 1; } ]))
      (stat 2 6 0 6 "Endpoints answering" ''sum(probe_success{job="https"}) / count(probe_success{job="https"})'' "percentunit" (steps [ { color = "red"; value = null; } { color = "green"; value = 1; } ]))
      (stat 3 12 0 6 "Up for" "time() - node_boot_time_seconds" "s" { color.mode = "fixed"; })
      (stat 4 18 0 6 "Certificate: time left" ''min(probe_ssl_earliest_cert_expiry{job="https"}) - time()'' "s" (steps [ { color = "red"; value = null; } { color = "orange"; value = 604800; } { color = "green"; value = 1209600; } ]))
      (series 5 0 4 12 "Processor in use" "percentunit" [ { expr = ''1 - avg(rate(node_cpu_seconds_total{mode="idle"}[5m]))''; legend = "busy"; } ] { min = 0; max = 1; })
      (series 6 12 4 12 "Memory in use" "percentunit" [ { expr = "1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes"; legend = "used"; } ] { min = 0; max = 1; })
      (series 7 0 12 12 "Disks: space free" "percentunit" [ { expr = ''node_filesystem_avail_bytes{fstype=~"ext4|zfs|xfs"} / node_filesystem_size_bytes{fstype=~"ext4|zfs|xfs"}''; legend = "{{mountpoint}}"; } ] { min = 0; max = 1; })
      (series 8 12 12 12 "Network" "Bps" [ { expr = ''sum(rate(node_network_receive_bytes_total{device!~"lo|veth.*|br.*|docker.*"}[5m]))''; legend = "received"; } { expr = ''sum(rate(node_network_transmit_bytes_total{device!~"lo|veth.*|br.*|docker.*"}[5m]))''; legend = "sent"; } ] { })
      (series 9 0 20 12 "Backups: time since the last success" "s" [ { expr = "time() - tidepool_backup_last_success_timestamp_seconds"; legend = "{{unit}}"; } ] { min = 0; })
      (series 10 12 20 12 "Prometheus: series and samples" "short" [ { expr = "prometheus_tsdb_head_series"; legend = "series in memory"; } { expr = "sum(rate(prometheus_tsdb_head_samples_appended_total[5m]))"; legend = "samples a second"; } ] { })
    ];
  });
  dashboards = pkgs.runCommand "grafana-dashboards" { } "mkdir $out && cp ${server} $out/server.json";
  secretKey = "/var/lib/grafana-secret/secret_key";
in
{
  services.grafana = {
    enable = true;
    dataDir = "/srv/data/grafana";
    settings = {
      server = { http_addr = "127.0.0.1"; http_port = 3000; domain = "grafana.${d}"; root_url = "https://grafana.${d}/"; enable_gzip = true; };
      security = {
        disable_initial_admin_creation = true;   # no account exists; the dashboards come from files
        secret_key = "$__file{/run/credentials/grafana.service/secret_key}";
        cookie_secure = true; disable_gravatar = true; allow_embedding = false;
      };
      "auth.anonymous" = { enabled = true; org_role = "Viewer"; };
      "auth.basic".enabled = false;
      auth.disable_login_form = true;
      users = { allow_sign_up = false; allow_org_create = false; default_theme = "dark"; };
      analytics = { reporting_enabled = false; check_for_updates = false; check_for_plugin_updates = false; feedback_links_enabled = false; };
      news.news_feed_enabled = false;
      dashboards.default_home_dashboard_path = "${dashboards}/server.json";
      log.level = "warn";
    };
    provision = {
      enable = true;
      datasources.settings = {
        apiVersion = 1;
        datasources = [ { name = "Prometheus"; uid = "prometheus"; type = "prometheus"; access = "proxy"; url = "http://127.0.0.1:9090"; isDefault = true; editable = false; } ];
      };
      dashboards.settings = {
        apiVersion = 1;
        providers = [ { name = "tidepool"; type = "file"; disableDeletion = true; allowUiUpdates = false; options.path = dashboards; } ];
      };
    };
  };
  # the key that signs what Grafana stores about its data sources: none of ours holds a secret, but the module wants one. It is made at the first start and kept (rotating it breaks nothing here).
  systemd.services.grafana-secret-key = {
    description = "Make Grafana's secret key once";
    wantedBy = [ "grafana.service" ]; before = [ "grafana.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; StateDirectory = "grafana-secret"; StateDirectoryMode = "0700"; UMask = "0077"; };
    script = ''[ -s ${secretKey} ] || ${pkgs.openssl}/bin/openssl rand -hex 32 > ${secretKey}'';
  };
  systemd.services.grafana = {
    requires = [ "grafana-secret-key.service" ]; after = [ "grafana-secret-key.service" ];
    serviceConfig.LoadCredential = [ "secret_key:${secretKey}" ];
  };
  systemd.tmpfiles.rules = [ "d /srv/data/grafana 0700 grafana grafana -" ];
}
