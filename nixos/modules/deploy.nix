# Deploys (ADR 0018): the SERVER pulls and applies what has been merged, through the NixOS module `system.autoUpgrade` (a timer that runs `nixos-rebuild switch` against the flake).
# Before a change is activated, every backup method runs (system.preSwitchChecks); if one fails the change is NOT activated. Off by default: tidepool.deploy.enable.
{ config, lib, pkgs, ... }:
let
  cfg = config.tidepool.deploy;
  systemctl = "${config.systemd.package}/bin/systemctl";
  readlink = "${pkgs.coreutils}/bin/readlink";
  sleep = "${pkgs.coreutils}/bin/sleep";
  cat = "${pkgs.coreutils}/bin/cat";
  mkdir = "${pkgs.coreutils}/bin/mkdir";
  find = "${pkgs.findutils}/bin/find";
  stamp = "/var/lib/tidepool-deploy/backed-up";   # the generation the last backups were made for
  rejected = "/var/lib/tidepool-deploy/rejected";   # the generation the health check rolled back
  # health-guard.sh with what it looks at (ADR 0025)
  units = [ "nginx" "postgresql" "sshd" "prometheus" "alertmanager" "phpfpm-nextcloud" "vaultwarden" "syncthing" ]
    ++ map (name: "podman-${name}") (lib.attrNames config.virtualisation.oci-containers.containers);
  guard = pkgs.writeShellScript "health-guard" ''
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.diffutils pkgs.curl pkgs.jq config.systemd.package config.nix.package ]}
    export HEALTH_UNITS="${lib.concatStringsSep " " units}"
    export HEALTH_URLS="${lib.concatStringsSep " " cfg.health.urls}"
    export HEALTH_OUTBOUND=https://${if cfg.privateRepo != null then cfg.privateRepo.host else "github.com"}
    export HEALTH_ALERTS=http://127.0.0.1:9093/api/v2/alerts
    export HEALTH_REBOOT=${if cfg.reboot.allow then "1" else "0"}
    exec ${pkgs.bash}/bin/bash ${./health-guard.sh} "$@"
  '';
  # the pre-switch script runs with an almost empty PATH: every command is called by its full path (a first version used a bare `readlink`, the check silently found nothing to do, and the
  # change was activated WITHOUT its backups); and it is fail-closed: any unexpected error stops the switch (set -e) instead of skipping the backups
  # a unit that is not a oneshot (the Borg jobs) returns from `start` at once: wait for it to leave the active state, then read its result
  run = unit: ''
    echo "pre-switch backup: ${unit}"
    ${systemctl} start --no-block ${unit}
    ${sleep} 2
    while [ "$(${systemctl} show ${unit} -p ActiveState --value)" = activating ] || [ "$(${systemctl} show ${unit} -p ActiveState --value)" = active ]; do ${sleep} 3; done
    [ "$(${systemctl} show ${unit} -p Result --value)" = success ] || { echo "pre-switch backup FAILED: ${unit}; the new configuration is not activated" >&2; exit 1; }
  '';
in
{
  options.tidepool.deploy = {
    enable = lib.mkEnableOption "the server pulls the flake and applies what changed";
    flake = lib.mkOption { type = lib.types.str; description = "The flake to apply, with the host: the private repository, e.g. git+ssh://git@github.com/OWNER/REPO.git#tidepool (a private value)."; };
    inputs = lib.mkOption { type = lib.types.attrsOf lib.types.str; default = { }; description = "Inputs replaced on every run by the newest commit of their repository, as name = url: the public repository, so that a merge there is a deploy. (`--update-input` does the same but is deprecated.)"; };
    privateRepo = lib.mkOption {
      type = lib.types.nullOr (lib.types.submodule { options = {
        host = lib.mkOption { type = lib.types.str; default = "github.com"; };
        hostKey = lib.mkOption { type = lib.types.str; default = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"; description = "The host's public key, pinned (GitHub's ed25519 key, from https://api.github.com/meta): a different key is refused."; };
      }; });
      default = null;
      description = "Set when the flake is a PRIVATE repository read over ssh: the deploy key (the sops secret `deploy-key`, a read-only key of that one repository) is used for that host, whose key is pinned.";
    };
    reboot = {
      allow = lib.mkOption { type = lib.types.bool; default = false; description = "Reboot by itself after a deploy that changed the kernel, the initrd or the kernel modules (the check NixOS makes by comparing /run/booted-system with the new system)."; };
      window = lib.mkOption { type = lib.types.nullOr (lib.types.submodule { options = { lower = lib.mkOption { type = lib.types.str; }; upper = lib.mkOption { type = lib.types.str; }; }; }); default = null; description = "Only reboot between these times (HH:MM); outside it the reboot waits for the window."; };
    };
    health = {
      enable = lib.mkOption { type = lib.types.bool; default = true; description = "Check the system after a deploy (and after the reboot it waited for); if something that worked no longer does, put the previous system back and do not apply that one again (ADR 0025)."; };
      urls = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; description = "Addresses of this machine that must go on answering after a deploy (asked on the loopback); the monitoring module sets the ones it probes."; };
    };
    interval = lib.mkOption { type = lib.types.str; default = "*:3/10"; description = "How often the server looks (a systemd calendar expression). It starts at minute 3, not 0: the hourly backup jobs start on the hour, and a switch that begins in the same second can clear a failed job before anything has seen it."; };
  };
  config = lib.mkIf cfg.enable (lib.mkMerge [ {
    environment.systemPackages = [ pkgs.git ];   # the flake is fetched from git repositories; git is there to look at them from a shell
    system.autoUpgrade = {
      enable = true;
      operation = "switch";
      flake = cfg.flake;
      flags = [ "--refresh" "--no-write-lock-file" ] ++ lib.concatLists (lib.mapAttrsToList (name: url: [ "--override-input" name url ]) cfg.inputs);
      dates = cfg.interval;
      randomizedDelaySec = "0";
      allowReboot = cfg.reboot.allow;   # off: a new kernel waits for a reboot by hand
      rebootWindow = cfg.reboot.window;
    };
    # only when the incoming system differs from the running one (the timer runs often; nothing changes most times) and the backup units exist (not at an installation)
    system.preSwitchChecks.backupsFirst = ''
      set -eu
      incoming="''${1-}"; action="''${2-}"
      if [ "$action" = switch ] || [ "$action" = boot ]; then
        running="$(${readlink} -f /run/current-system)"
        wanted="$(${readlink} -f "$incoming")"
        if [ -e ${rejected} ] && [ "$(${cat} ${rejected})" = "$wanted" ]; then
          echo "this generation left the machine unwell and was rolled back: it is not applied again (remove ${rejected} to try it anyway)" >&2; exit 1
        fi
        if [ "$running" != "$wanted" ] && ${systemctl} cat borgbackup-job-everything.service >/dev/null 2>&1; then
          # a new kernel is only prepared (`boot`) until the reboot window, and the server looks again every few minutes: the same generation is not backed up again for six hours
          if [ "$action" = boot ] && [ -n "$(${find} ${stamp} -mmin -360 2>/dev/null)" ] && [ "$(${cat} ${stamp})" = "$wanted" ]; then
            echo "pre-switch backup: already made for this generation"
          else
            ${run "borgbackup-job-everything.service"}
            ${run "borgbackup-job-offsite.service"}
            ${run "pgbackrest-default-daily.service"}
            ${mkdir} -p ${builtins.dirOf stamp}
            echo "$wanted" > ${stamp}
          fi
        fi
      fi
    '';
  } (lib.mkIf cfg.health.enable {
    # the versions of the programs that migrate their data when they are upgraded: a system that differs here from the previous one is never rolled back by itself
    environment.etc."tidepool/data-versions".text = lib.concatStringsSep "\n" ([
      "nextcloud ${config.services.nextcloud.package.version}"
      "vaultwarden ${config.services.vaultwarden.package.version}"
      "postgresql ${lib.versions.major config.services.postgresql.package.version}"
      "syncthing ${lib.versions.major config.services.syncthing.package.version}"
    ] ++ map (e: "postgresql-extension ${e.name}") (config.services.postgresql.extensions config.services.postgresql.package.pkgs)
      ++ lib.mapAttrsToList (_: app: "nextcloud-app ${app.name}") config.services.nextcloud.extraApps
      ++ map (name: "${name} ${lib.head (lib.splitString "@" config.virtualisation.oci-containers.containers.${name}.image)}")
      (lib.filter (name: !lib.hasSuffix "redis" name) (lib.attrNames config.virtualisation.oci-containers.containers))) + "\n";
    systemd.services.nixos-upgrade.script = lib.mkMerge [ (lib.mkBefore ''
      ${guard} before
      trap '${guard} after || exit 1' EXIT
    '') ];
    # a timer and not wantedBy multi-user: the check takes minutes, and a switch must not wait for it
    systemd.services.tidepool-health = {
      description = "Health check of a system that waited for the reboot (ADR 0025)";
      restartIfChanged = false;
      unitConfig.X-StopOnRemoval = false;   # a rollback must not kill the unit that is doing it
      serviceConfig.Type = "oneshot";
      script = "${guard} boot";
    };
    systemd.timers.tidepool-health = { wantedBy = [ "timers.target" ]; timerConfig.OnBootSec = "2min"; };
  }) (lib.mkIf (cfg.privateRepo != null) {
    sops.secrets.deploy-key = { mode = "0400"; owner = "root"; };
    programs.ssh.knownHosts.${cfg.privateRepo.host}.publicKey = cfg.privateRepo.hostKey;
    programs.ssh.extraConfig = ''
      Host ${cfg.privateRepo.host}
        IdentityFile ${config.sops.secrets.deploy-key.path}
        IdentitiesOnly yes
        StrictHostKeyChecking yes
    '';
  }) ]);
}
