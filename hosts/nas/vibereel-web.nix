#
# VibeReel at https://reel.kirill.es, one address for every device and with two
# ways in:
#
#   outside home:  through Cloudflare and the tunnel "vibereel-web", which runs
#                    below. What is asked of whom there: public.nix.
#
#   at home:       the name's own address (names.nix). Never leaves the LAN.
#
# Both listeners serve the same thing:
#
#   /          the app: the phone's build (/var/lib/vibereel-phone/current) for
#              iPhones and Android phones, the browser build
#              (/var/lib/vibereel-web/current) for everything else, iPads and
#              tablets included. By User-Agent, so an iPhone that asks for the
#              desktop site gets it. (SPA fallback)
#   /jf/       Jellyfin  127.0.0.1:8096, prefix stripped
#   /ml/       reel-api  127.0.0.1:8790, prefix stripped, Host passed through
#              (reel-api's Host/Origin guard: the name is in its allowedHosts)
#   /net.json  {"via":"lan"} or {"via":"tunnel"}, answered by nginx itself, so
#              the app knows whether to default to a capped bitrate
#
# Deploys: vibe-reel's `web/deploy.sh` rsyncs releases/<stamp>/ and swaps the
# `current` symlink, like the phone app (vibereel-phone.nix). Nothing is
# factored out of that file on purpose: it belongs to another deploy.
#
# Secrets, secrets/vibereel-web.yaml (sops, same recipients as the others):
#   cloudflare-dns-token  API token "nas-acme-vr": Zone Read + DNS Write on
#                         kirill.es only (lego's DNS-01 for *.kirill.es,
#                         names.nix). Not the admin token.
#   tunnel-token          the remotely-managed tunnel's run token. Ingress
#                         (<name>.kirill.es -> http://127.0.0.1:8798) lives in
#                         the Cloudflare dashboard/API, not here.
#
# Not the kirill.es microVMs (kirill-es.nix): those tunnels are walled off from
# the LAN by design. This one has to reach Jellyfin and reel-api, so it runs on
# the host, confined by IPAddressAllow to loopback, Cloudflare's tunnel edge
# and the host's DNS resolvers.
#
{
  config,
  lib,
  pkgs,
  ...
}:
let
  root = "/var/lib/vibereel-web";
  lanIf = "enp2s0"; # adguard.nix

  netJson = via: {
    extraConfig = ''
      default_type application/json;
      add_header Cache-Control "no-store" always;
      return 200 '{"via":"${via}"}';
    '';
  };

  # $vibereel: which build this device gets (the map below).
  builds = "/var/lib/$vibereel/current";

  files = {
    "/" = {
      # Unknown paths fall back to the shell (client-side routing).
      tryFiles = "$uri $uri/ /index.html";
      extraConfig = ''
        add_header Cache-Control "no-cache" always;
        add_header Vary User-Agent always;
      '';
    };
    # Vite's content-hashed bundles never change under one name.
    "/assets/" = {
      tryFiles = "$uri =404";
      extraConfig = ''
        add_header Cache-Control "public, max-age=31536000, immutable"; # 200s only, not a 404
      '';
    };
    # The phone's service worker, or the one that takes it off a browser that
    # once got the phone's build (vibe-reel, web/sw.js).
    "= /sw.js".extraConfig = ''
      add_header Cache-Control "no-cache, no-store, must-revalidate" always;
      add_header Vary User-Agent always;
    '';
    "= /manifest.webmanifest".extraConfig = ''
      default_type application/manifest+json;
      add_header Cache-Control "no-cache" always;
    '';
  };

  prewarmArtwork = pkgs.writers.writePython3Bin "prewarm-artwork" { flakeIgnore = [ "E501" ]; } (
    builtins.readFile ./prewarm-artwork.py
  );
in
{
  #############################################################################
  # Secrets
  #############################################################################

  sops.secrets = {
    "vibereel-web/cloudflare-dns-token" = {
      sopsFile = ../../secrets/vibereel-web.yaml;
      key = "cloudflare-dns-token";
      # root 0400 is enough: acme hands it over via LoadCredential (names.nix).
    };
    "vibereel-web/tunnel-token" = {
      sopsFile = ../../secrets/vibereel-web.yaml;
      key = "tunnel-token";
      restartUnits = [ "cloudflared-vibereel-web.service" ];
    };
  };

  #############################################################################
  # nginx
  #############################################################################

  systemd.tmpfiles.rules = [
    "d ${root}          0755 kirill users -"
    "d ${root}/releases 0755 kirill users -"
  ];

  services.nginx = {
    enable = true;

    # Jellyfin sends its HLS playlists uncompressed, a line of 900 bytes per
    # segment: 8 MB for a long film the web client has re-encoded, 0.2 MB as gzip.
    # A start waits for all of it, and away from home it goes up the home line.
    # Adds to the types of recommendedGzipSettings (vibereel-phone.nix).
    appendHttpConfig = ''
      gzip_types application/vnd.apple.mpegurl;
    '';

    commonHttpConfig = ''
      map $http_user_agent $vibereel {
        default vibereel-web;
        "~iPhone|iPod" vibereel-phone;
        "~Android.*Mobile" vibereel-phone;
      }
    '';
  };

  nas.names.reel = {
    root = builds;
    locations = files // {
      "= /net.json" = netJson "lan";
    };
    proxy = {
      "/jf/" = 8096;
      "/ml/" = 8790;
    };
  };

  nas.public.reel = {
    root = builds;
    locations = files // {
      "= /net.json" = netJson "tunnel";
    };
    backend = "http://127.0.0.1:8790";
    calls = [
      "(GET|HEAD) /(Items|Shows|[Vv]ideos|MediaSegments|Genres)(/|$)"
      "(GET|HEAD) /UserItems/Resume$"
      "(GET|HEAD) /Users/(Me|[0-9a-f-]{32,36})$"
      "POST /Items/[0-9a-f-]{32,36}/PlaybackInfo$"
      "POST /Sessions/(Logout|Playing(/Progress|/Stopped)?)$"
      "POST /UserItems/[0-9a-f-]{32,36}/UserData$"
      "(POST|DELETE) /UserPlayedItems/[0-9a-f-]{32,36}$"
      "DELETE /Videos/ActiveEncodings$"
    ];
  };

  # The names' ports, for the home network.
  networking.firewall.interfaces.${lanIf}.allowedTCPPorts = [
    80
    443
  ];

  #############################################################################
  # Title-page pictures, resized ahead of time (prewarm-artwork.py)
  #############################################################################

  systemd.services.prewarm-artwork = {
    description = "Have Jellyfin resize title-page pictures before anyone opens the page";
    after = [ "jellyfin.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe prewarmArtwork;
      # JELLYFIN_TOKEN, shared with the subtitle jobs (subtitles.nix).
      EnvironmentFile = config.sops.secrets."nas/opensubtitles-env".path;
      # A whole library from nothing is about 1.4 s a picture, two per title.
      TimeoutStartSec = "30m";
      DynamicUser = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };

  systemd.timers.prewarm-artwork = {
    description = "Look for title-page pictures to resize";
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "hourly";
  };

  #############################################################################
  # Cloudflare Tunnel "vibereel-web" (remotely managed)
  #############################################################################

  # Same shape as the microVM guests' unit (kirill-es-guest.nix): token from a
  # file, never in argv or the environment. Not services.cloudflared, which
  # only does locally-managed tunnels.
  systemd.services.cloudflared-vibereel-web = {
    description = "Cloudflare Tunnel for the names in public.nix";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network-online.target"
      "nginx.service"
    ];
    wants = [ "network-online.target" ];
    # Boots unattended after power loss, possibly long before the WAN is
    # back: never give up.
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = {
      ExecStart = lib.concatStringsSep " " [
        "${lib.getExe pkgs.cloudflared} tunnel"
        "--no-autoupdate"
        # 20241 is cloudflared's default; pinned to loopback.
        "--metrics 127.0.0.1:20241"
        # The LAN has no global IPv6 here, and the allowlist below is v4.
        "--edge-ip-version 4"
        "run --token-file %d/tunnel-token"
      ];
      LoadCredential = [
        "tunnel-token:${config.sops.secrets."vibereel-web/tunnel-token".path}"
      ];
      Restart = "always";
      RestartSec = 5;

      DynamicUser = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      PrivateUsers = true;
      ProtectHostname = true;
      ProtectClock = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectProc = "invisible";
      ProcSubset = "pid";
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
        "AF_NETLINK"
      ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [
        "@system-service"
        "~@privileged"
        "~@resources"
      ];
      # A remotely-managed tunnel takes its ingress from the Cloudflare
      # account, so a dashboard-side mistake (or takeover) could point it at
      # anything this host can reach -- the LAN, the VPN namespace, the
      # tailnet. Allow only: loopback (nginx :8798), Cloudflare's tunnel edge
      # (region1/region2.v2.argotunnel.com, port 7844, per
      # developers.cloudflare.com/cloudflare-one/connections/connect-networks/
      # deploy-tunnels/tunnel-with-firewall/) and the host's resolvers
      # (adguard.nix: networking.nameservers), which cloudflared needs for the
      # edge SRV lookup. If Cloudflare ever moves the edge, the tunnel goes
      # down rather than open (journal: "dial tcp/udp ... operation not
      # permitted").
      IPAddressDeny = "any";
      IPAddressAllow = [
        "localhost"
        "198.41.192.0/24"
        "198.41.200.0/24"
      ]
      ++ config.networking.nameservers;
      MemoryMax = "256M";
    };
  };
}
