# The values that are private (ADR 0003): the domain, the disks by serial, the VPN peers, the admin's key, where to deploy from. Replace every example below.
{ ... }:
{
  networking.hostName = "tidepool";
  tidepool = {
    domain = "example.invalid";
    secretsFile = ./secrets.yaml;        # sops, encrypted to the machine's age key; holds `deploy-key` (the read-only deploy key of THIS repository) among the others
    admin = { name = "admin"; key = "ssh-ed25519 AAAA... admin"; };
    boot.mode = "uefi";
    # Where the machine is and who uses it (modules/locale.nix): set once, nothing to configure by hand afterwards. The defaults are Europe/Rome, English and a US keyboard.
    locale = { timeZone = "Europe/Rome"; formats = "it_IT.UTF-8"; keyboard.layout = "it"; };   # `language = "it_IT.UTF-8";` too, if the logs may be in your language
    disks = {
      system = "/dev/disk/by-id/REPLACE-system-ssd";
      tank = "/dev/disk/by-id/REPLACE-tank-ssd";
      backup16 = "/dev/disk/by-id/REPLACE-16tb-part1";
      big2tb = "/dev/disk/by-id/REPLACE-2tb-part1";
    };
    # The network. Until the Ethernet cable is connected the machine is on WiFi: the LAN interface is then the WiFi one (set by tidepool.wifi). With the cable: remove `wifi`, set lanInterface to the Ethernet interface's name.
    wifi = { enable = true; interface = "REPLACE-wifi-interface"; ssid = "REPLACE-with-your-network-name"; };   # the secret `wifi-psk` in secrets.yaml holds one line: psk_home=<64 hex digits from `wpa_passphrase 'SSID' 'passphrase'`>
    # mail.smtpLogin = "<your SMTP login>";   # Brevo's login is an id of its own (of the form xxxxxx001@smtp-brevo.com, on its SMTP page), not an address of your domain: without this line Alertmanager logs in as alerts@<domain>, which Brevo refuses. The password is the secret `smtp-password`.
    wireguard.peers = import ./vpn-peers.nix;   # one entry per device: tools/add-peer.sh (docs/vpn-clients.md); the server's own public key is in vpn-server.pub (written by tools/secrets-init.sh)
    nas.enable = true;
    nas.timeMachine.path = "/mnt/timemachine";   # the Time Machine partition of the large disk; Linux cannot write a journaled HFS+, so make it ext4 and mount it below. Remove both if you have no Mac
    # The brand is ON by default (nixos/brand/ of the public repository). For your own, ONE file does it all: edit brand/brand.json and brand/logo.svg next to this file and say `brand.file = ./brand/brand.json;`.
    # It holds the name ("Example"), the tagline, the label of each service ("Example Cloud", "Example Photos", ... are the names of the pages, the tabs and the apps), the text of the single sign-on button, six colours and the logo;
    # every program that takes a brand (Nextcloud, Immich, Jellyfin, Floppy, the admin page, the TV session) follows it. `brand.enable = false;` turns it off (nixos/brand/README.md, docs/decisions/0020-brand-identity.md)
    # brand.file = ./brand/brand.json;
    # sso.enable = true;                 # Nextcloud as the single sign-on of Immich (and of Floppy, and of Jellyfin below); needs the secret `immich-oauth-secret` (tools/secrets-init.sh makes it)
    # sso.jellyfin.enable = true;        # Jellyfin's sign-in through Nextcloud: the client, the plugin and its settings, the button (nixos/jellyfin/sso/README.md); needs the secret `jellyfin-oauth-secret`
    # services.floppy.enable = true;     # the tracker at track.<domain> (ADR 0023): needs sso.enable, the secrets `floppy-secret` and `floppy-oauth-secret` (tools/secrets-init.sh makes them) and a DNS record for the name (the wildcard covers it)
    # services.floppy.accounts = true;   # (default) an account in Floppy for every enabled Nextcloud user, linked to their sign-in; needs sso.enable
    # services.floppy.recap.enable = true;   # the yearly recap by mail, one per person, to the address in their Nextcloud account (the mail relay is the alerts' one); `recap.calendar` sets the date
    # The admin page, admin.<domain> on the VPN (the private tools and the services on one page, with a status for each), is ON by default; it needs the DNS record `admin` (docs/names.md, ADR 0021). `admin.enable = false;` leaves it out
    # compute.names.enable = true;        # <instance>.compute.<domain> for the Incus instances' port 80, VPN only: needs the DNS of docs/names.md first
    # compute.public = [ "alpha" ];      # the instances that are also reachable from the Internet (each needs its own DNS record)
    # offsite.proton.enable = true;   # the copy of the 2 TB Borg repository to Proton Drive (ADR 0007): needs the secret `proton-keyring-password` (a long random line) and one `sudo proton-offsite-cli auth login`, runbook 1.6
    push.enable = true;
    encryption.enable = true;          # LUKS on the disks, the TPM opens them: docs/encryption-runbook.md of the public repository
    # encryption.secureBoot = true;    # stage 2 of that runbook, after `sbctl create-keys`
    deploy = {
      enable = false;                   # switched on at runbook 1.9, once the first kernel update has been rehearsed at the console
      interval = "Mon..Sat *:3/10";     # minutes 3, 13, 23 ...: off the hour, where the hourly backup jobs start. No tick on Sunday: the weekly borgmatic checks (Sunday 00:30, hours on a large repository) must not be cut by the 06:00 reboot (ADR 0018 section 9)
      flake = "git+ssh://git@github.com/OWNER/PRIVATE-REPO.git#tidepool";   # this repository
      privateRepo = { };                                                      # use the deploy key, GitHub's host key pinned
      # inputs = { };  # empty: the server deploys EXACTLY the revision of the public repository that flake.lock pins (two merges). To follow the public main directly (one merge):
      # inputs.tidepool = "git+https://github.com/OWNER/tidepool?ref=main&dir=nixos";
      # a new kernel is followed by a reboot by itself, in the hour after the Sunday checks (ADR 0018 section 9). The TPM must be sealed to PCR 7 ONLY (the signing key), no PIN, nothing about the kernel
      # (ADR 0005, update 2026-10-03), and the FIRST kernel update must be rehearsed at the console before this is left to run alone. If the machine does not come back, the heartbeat mail says so.
      reboot = { allow = true; window = { lower = "06:00"; upper = "07:00"; }; };
    };
    # Jellyfin: the paths INSIDE the container are what existing libraries point at; the right-hand side is where the folder is on the machine
    # services.jellyfin.mediaMounts = { "/media" = "/mnt/backup16/media"; };
    # services.immich.externalLibraries = { "/import" = "/srv/data/immich/import"; };   # folders Immich reads as external libraries, read-only: the path inside the container = the path on the machine (an existing database keeps the paths it was read from)
    # services.vaultwarden.webVault.enable = false;   # no web vault in a browser, only the API for the apps and extensions (single sign-on in the apps opens the web vault: with it off only the master password logs in)
    # admin.sshFromLan = "192.168.1.0/24";   # SSH also from the home network, on the LAN interface (needs lanInterface or wifi); key-only login and fail2ban stay on
    # services.syncthing.restoreIdentity = true;   # the device keeps its ID: secrets `syncthing-cert` and `syncthing-key`
    # Grafana is on by default (ADR 0024): `grafana.<domain>` on the VPN. A private repository adds its own data sources and dashboards (both are lists, they concatenate with the public ones):
    # services.grafana.provision.datasources.settings.datasources = [ { name = "Mine"; uid = "mine"; type = "prometheus"; access = "proxy"; url = "http://127.0.0.1:8428"; editable = false; } ];
    # services.grafana.provision.dashboards.settings.providers = [ { name = "mine"; type = "file"; disableDeletion = true; allowUiUpdates = false; options.path = ./dashboards; } ];
    renovate = { enable = false; repositories = [ "OWNER/tidepool" ]; };   # Renovate on this server, for the PUBLIC repository, with a machine user's token (sops secret `renovate-token`)
  };
  fileSystems."/mnt/timemachine" = { device = "/dev/disk/by-id/REPLACE-16tb-part2"; fsType = "ext4"; options = [ "nofail" ]; };
}
