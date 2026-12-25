# The services (ADR 0011): native NixOS modules where the module is current (Nextcloud, Vaultwarden, Syncthing, smartd, nginx WebDAV), pinned containers under Podman where it is not (Immich, Jellyfin).
# All state is under /srv/data (one ZFS dataset, backed up by Borg); every database is in PostgreSQL over its Unix socket.
{ config, lib, pkgs, ... }:
let
  cfg = config.tidepool;
  images = import ../images { inherit lib; };   # the container pins (../images/Dockerfile)
  d = cfg.domain;
  dbEnv = { DB_HOSTNAME = "/run/postgresql"; DB_USERNAME = "immich"; DB_PASSWORD = "unused-peer-auth"; DB_DATABASE_NAME = "immich"; REDIS_HOSTNAME = "127.0.0.1"; };
in
{
  services.nextcloud = {
    enable = true;
    package = pkgs.nextcloud35;
    hostName = "cloud.${d}";
    https = true;
    home = "/srv/data/nextcloud";
    maxUploadSize = "50G";
    configureRedis = true;
    database.createLocally = true;   # the module creates the role and database and orders itself after them
    config.dbtype = "pgsql";
    extraApps = { inherit (pkgs.nextcloud35Packages.apps) oidc; };   # Nextcloud as the single sign-on provider: the app is declared, the clients are created by `occ oidc:create` (exceptions.md, planned entry)
    extraAppsEnable = true;
    settings.maintenance_window_start = 22;   # the heavy background jobs run in 4 hours from 22:00 UTC (23:00 to 03:00 in winter), before the nightly backups and the reboot window, not while the family uses the cloud
  };

  # The module installs without an admin account since 26.11. On a NEW installation only (no account at all) this makes `root` with the password of the secret; a machine that has accounts is left alone.
  systemd.services.nextcloud-first-admin = {
    description = "Nextcloud's first admin account, on a new installation";
    wantedBy = [ "multi-user.target" ]; after = [ "nextcloud-setup.service" ]; requires = [ "nextcloud-setup.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; User = "nextcloud"; };
    path = [ config.services.nextcloud.occ pkgs.jq ];
    script = ''
      set -euo pipefail
      if [ "$(nextcloud-occ user:list --output=json --limit=1 | jq length)" = 0 ]; then
        OC_PASS="$(cat ${config.sops.secrets.nextcloud-admin-pass.path})" nextcloud-occ user:add --password-from-env --group=admin root
      fi
    '';
  };

  services.vaultwarden = {
    enable = true;
    dbBackend = "postgresql";
    config = {
      DOMAIN = "https://vault.${d}";
      ROCKET_ADDRESS = "127.0.0.1"; ROCKET_PORT = 8222;
      DATABASE_URL = "postgresql:///vaultwarden?host=/run/postgresql";
      SIGNUPS_ALLOWED = false;
      WEB_VAULT_ENABLED = cfg.services.vaultwarden.webVault.enable;
      SSO_AUTH_ONLY_NOT_SESSION = true;   # when single sign-on is on, it only authenticates: Vaultwarden's own session is not tied to the provider's refresh token, so a refused token (`Invalid refresh token`) does not end a session
    };
    environmentFile = config.sops.secrets.vaultwarden-env.path;
  };
  systemd.services.vaultwarden = { after = [ "postgresql-setup.service" ]; requires = [ "postgresql-setup.service" ]; };   # the module does not order itself after its database

  services.syncthing = {
    enable = true;
    dataDir = "/srv/data/syncthing";
    openDefaultPorts = false;   # the module would open the sync port AND the local-discovery port (UDP 21027) on every interface; the two rules below say which, where
    guiAddress = "127.0.0.1:8384";   # the GUI is behind nginx, on the VPN address only (edge.nix)
    settings.gui.insecureSkipHostcheck = true;
    # a move from another Syncthing keeps the device's identity (its ID): the certificate and the key are secrets. The devices and folders are the PRIVATE repository's to declare
    # (services.syncthing.settings.devices and .folders): with the module's defaults, anything not declared is removed at each start.
    cert = lib.mkIf cfg.services.syncthing.restoreIdentity config.sops.secrets.syncthing-cert.path;
    key = lib.mkIf cfg.services.syncthing.restoreIdentity config.sops.secrets.syncthing-key.path;
  };
  # The sync port is public by decision (ADR 0008); local discovery is a LAN broadcast, so its port is open on the LAN interface only (none, if the host has none: devices then find each other by address).
  networking.firewall = {
    allowedTCPPorts = [ 22000 ];
    allowedUDPPorts = [ 22000 ];   # QUIC
    interfaces = lib.mkIf (config.tidepool.lanInterface != null) { ${config.tidepool.lanInterface}.allowedUDPPorts = [ 21027 ]; };
  };
  sops.secrets = lib.mkIf cfg.services.syncthing.restoreIdentity {
    syncthing-cert = { owner = config.services.syncthing.user; };
    syncthing-key = { owner = config.services.syncthing.user; };
  };

  # WebDAV for Seedvault: nginx with its DAV modules (ADR 0011), the user file a bcrypt file from sops
  services.nginx.additionalModules = [ pkgs.nginxModules.dav ];
  systemd.services.nginx.serviceConfig.ReadWritePaths = [ "/srv/data/webdav" ];

  services.smartd = lib.mkIf (!cfg.lab) {
    enable = true;
    autodetect = false;
    devices = map (device: { inherit device; }) [ cfg.disks.system cfg.disks.tank cfg.disks.backup16 cfg.disks.big2tb ];
  };

  # Immich's settings are declared (tidepool.services.immich.settings): the file is rendered by sops-nix, because the single sign-on's client secret is in it
  sops.templates."immich-config.json" = { content = builtins.toJSON cfg.services.immich.settings; restartUnits = [ "podman-immich-server.service" ]; };   # the file is read at start
  tidepool.services.immich.settings = {
    server.externalDomain = "https://photos.${d}";
    server.loginPageMessage = lib.mkIf cfg.brand.enable "${cfg.brand.name}, ${cfg.brand.tagline}";
    theme.customCss = lib.mkIf cfg.brand.enable cfg.brand.css.immich;
  };

  virtualisation.oci-containers.containers = {
    immich-redis = {
      image = images.valkey;
      cmd = [ "valkey-server" "--bind" "127.0.0.1" "-::1" ];   # the containers share the host's network: without this it listens on every interface (the firewall blocks it, this is the second lock)
      extraOptions = [ "--network=host" ];
    };
    immich-server = {
      image = images.immich-server;
      environment = dbEnv // { IMMICH_MACHINE_LEARNING_URL = "http://127.0.0.1:3003"; IMMICH_HOST = "127.0.0.1"; IMMICH_CONFIG_FILE = "/etc/immich/config.json"; };
      volumes = [ "/srv/data/immich/upload:/data" "/srv/data/immich/cache:/cache" "/run/postgresql:/run/postgresql" "${config.sops.templates."immich-config.json".path}:/etc/immich/config.json:ro" ] ++ lib.mapAttrsToList (inside: outside: "${outside}:${inside}:ro") cfg.services.immich.externalLibraries;
      dependsOn = [ "immich-redis" ];
      extraOptions = [ "--network=host" ] ++ lib.optional (!cfg.lab) "--device=/dev/dri";
    };
  } // lib.optionalAttrs cfg.services.immichMachineLearning.enable {
    immich-machine-learning = {
      image = images.immich-machine-learning;
      environment.MACHINE_LEARNING_HOST = "127.0.0.1";
      volumes = [ "/srv/data/immich/model-cache:/cache" ];
      extraOptions = [ "--network=host" ] ++ lib.optional (!cfg.lab) "--device=/dev/dri";
    };
  } // lib.optionalAttrs cfg.services.jellyfin.enable {
    jellyfin = {
      image = images.jellyfin;
      volumes = [ "/srv/data/jellyfin/config:/config" "/srv/data/jellyfin/cache:/cache" ] ++ lib.mapAttrsToList (inside: outside: "${outside}:${inside}:ro") cfg.services.jellyfin.mediaMounts;
      # the image's own health check is off: podman runs it once the second the container starts, before Jellyfin listens, and that run, a transient unit that exits 1, left the whole system "degraded" after every boot. The site is watched by its probe instead.
      extraOptions = [ "--network=host" "--no-healthcheck" ] ++ lib.optional (!cfg.lab) "--device=/dev/dri";
    };
  };
  systemd.services.podman-immich-server = { after = [ "postgresql.service" "tidepool-db-setup.service" ]; requires = [ "postgresql.service" "tidepool-db-setup.service" ]; };   # the setup: the extensions and the ownership Immich's role needs

  systemd.tmpfiles.rules = lib.mapAttrsToList (_: outside: "d ${outside} 0755 root root -") cfg.services.immich.externalLibraries ++ [
    # the photos and the media server's database (password hashes, API keys) are for the containers, which run as root: closed to every other local user, the TV session's included (ADR 0022)
    "d /srv/data/immich 0700 root root -" "d /srv/data/immich/upload 0700 root root -" "d /srv/data/immich/model-cache 0700 root root -" "d /srv/data/immich/cache 0700 root root -"
    "d /srv/data/jellyfin 0700 root root -" "d /srv/data/jellyfin/config 0700 root root -" "d /srv/data/jellyfin/cache 0700 root root -"
    "d /srv/data/webdav 0750 nginx nginx -" "d /srv/data/webdav/.tmp 0750 nginx nginx -"
  ];
}
