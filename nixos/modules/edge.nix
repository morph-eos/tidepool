# The edge (ADR 0008): nginx through the NixOS module, certificates through the NixOS ACME module. One domain; public names and a VPN-only name (Syncthing's GUI).
# Real host: the DNS challenge by CNAME delegation to acme-dns, one wildcard certificate for the domain. Lab: the test CA (Pebble), HTTP-01, one certificate per name.
{ config, lib, pkgs, ... }:
let
  cfg = config.tidepool;
  d = cfg.domain;
  acme = if cfg.lab then { enableACME = true; } else { useACMEHost = d; };
  proxy = port: { proxyPass = "http://127.0.0.1:${toString port}"; proxyWebsockets = true; };
  public = port: acme // { forceSSL = true; locations."/" = proxy port; };
  # the lab orders each name's certificate by HTTP-01, and the challenge for a VPN-only name comes in on the loopback, where only these default virtual hosts answer: they hand out the challenge files (the real host uses the DNS challenge and needs no such thing)
  catchAll = lib.recursiveUpdate { rejectSSL = true; locations."/".return = "444"; } (lib.optionalAttrs cfg.lab { locations."/.well-known/acme-challenge".root = "/var/lib/acme/acme-challenge"; });   # nginx's 444 closes the connection with no answer; over TLS the handshake is refused (no certificate shown)
  # reachable only through the VPN: the name listens on the WireGuard address, whatever answers behind it stays on the loopback
  vpnOnly = port: acme // {
    forceSSL = true;
    listen = [ { addr = "10.100.0.1"; port = 443; ssl = true; } { addr = "10.100.0.1"; port = 80; ssl = false; } ];
    locations."/" = proxy port;
  };
in
{
  services.nginx = {
    enable = true;
    additionalModules = [ pkgs.nginxModules.dav ];   # PROPFIND and OPTIONS for the WebDAV share: no longer built in since 26.11
    recommendedTlsSettings = true;
    recommendedProxySettings = true;
    recommendedGzipSettings = true;
    sslProtocols = "TLSv1.2 TLSv1.3";
    clientMaxBodySize = "50G";
    proxyTimeout = "86400s";
    appendHttpConfig = ''
      add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
      add_header X-Content-Type-Options nosniff always;
      add_header X-Frame-Options SAMEORIGIN always;
      proxy_request_buffering off;
    '';
    virtualHosts = {
      # the admin panel (/admin) is not served at all: with a token in the settings file it would be a login page on the internet, and nothing needs it (the settings are in the declared configuration and the secret environment file)
      "vault.${d}" = lib.recursiveUpdate (public 8222) { locations."~ ^/admin(/|$)".return = "404"; };
      "photos.${d}" = public 2283;
      "media.${d}" = public 8096;
      # Nextcloud's own module defines its virtual host (php-fpm, headers, limits); only the certificate and TLS are added
      "cloud.${d}" = acme // { forceSSL = true; };
      "backup.${d}" = acme // {
        forceSSL = true;
        basicAuthFile = config.sops.secrets.webdav-htpasswd.path;
        locations."/" = {
          root = "/srv/data/webdav";
          extraConfig = ''
            dav_methods PUT DELETE MKCOL COPY MOVE;
            dav_ext_methods PROPFIND OPTIONS;   # nginxModules.dav, added below
            create_full_put_path on;
            dav_access user:rw group:rw;
            client_body_temp_path /srv/data/webdav/.tmp;
          '';
        };
      };
      # a name that is nobody's gets no answer at all, never another service's page (without these nginx answers an unknown name with the first virtual host of the address): one for the
      # public addresses, one for the VPN address
      "_" = catchAll // { default = true; };
      "_vpn" = catchAll // {
        listen = [ { addr = "10.100.0.1"; port = 443; ssl = true; extraParameters = [ "default_server" ]; } { addr = "10.100.0.1"; port = 80; ssl = false; extraParameters = [ "default_server" ]; } ];
      };
      # the names of the machine's own tools, VPN only (ADR 0008). Incus has no name here: it keeps its own TLS and client certificates on <VPN address>:8443, so a proxy would break them;
      # give that address a DNS name (compute.<domain>) and open https://compute.<domain>:8443
      "sync.${d}" = vpnOnly 8384;      # Syncthing's GUI
      "metrics.${d}" = vpnOnly 9090;   # Prometheus
      "alerts.${d}" = vpnOnly 9093;    # Alertmanager
      "grafana.${d}" = vpnOnly 3000;   # Grafana (grafana.nix): no login, whoever reaches the VPN name sees the dashboards
    };
  };
  networking.firewall.allowedTCPPorts = [ 80 443 ];

  security.acme = {
    acceptTerms = true;
    defaults.email = lib.mkDefault "admin@${d}";
    # every certificate of the real host is ordered by the DNS challenge, delegated by CNAME to acme-dns (ADR 0008); the lab has HTTP-01 and its own test CA
    defaults.dnsProvider = lib.mkIf (!cfg.lab) "acme-dns";
    defaults.environmentFile = lib.mkIf (!cfg.lab) (pkgs.writeText "acme-dns-env" ''
      ACME_DNS_API_BASE=${cfg.acmeDns.apiBase}
      ACME_DNS_STORAGE_PATH=${config.sops.secrets.acme-dns-credentials.path}
    '');
    certs = lib.mkIf (!cfg.lab) {
      ${d} = {
        extraDomainNames = [ "*.${d}" ];
        group = "nginx";
      };
    };
  };
  # The machine reaches its own names through itself. Without this a program on the machine that asks for a public name (Immich logging in at the identity provider
  # `cloud.<domain>`, the ntfy bridge, a browser on the TV session) goes out to the public address and has to come back through the router, which many home routers do not
  # allow ("hairpin" or NAT loopback). Every virtual host's name is taken from nginx itself, so a name added later (a private module's too) follows: the public ones to the
  # loopback (nginx listens on every address there), the VPN-only ones to the WireGuard address they listen on. The names keep their certificates: the wildcard is for the name.
  # Other machines of the LAN are not helped by this: they ask the router's DNS (docs/names.md, "Names from inside the home network"). The lab has its own DNS that answers 127.0.0.1.
  networking.hosts =
    let
      vhosts = config.services.nginx.virtualHosts;
      mine = lib.filter (n: n == d || lib.hasSuffix ".${d}" n) (lib.attrNames vhosts);
      onVpn = n: lib.any (l: (l.addr or "") == "10.100.0.1") (vhosts.${n}.listen or [ ]);
    in
    lib.mkIf (!cfg.lab) {
      "127.0.0.1" = lib.filter (n: !onVpn n) mine;
      "10.100.0.1" = lib.filter onVpn mine;
    };
  # the registrations' credentials, one entry per certificate name (docs/names.md, the template's README): a JSON file in lego's format, in the sops file. The module's user reads it; nothing is in the Nix store
  sops.secrets.acme-dns-credentials = lib.mkIf (!cfg.lab) { owner = "acme"; mode = "0400"; };
}
