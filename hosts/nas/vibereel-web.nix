#
# VibeReel at https://reel.kirill.es, one address for every device and with two
# ways in:
#
#   outside home:  browser -> Cloudflare (proxied)
#                    -> tunnel "vibereel-web" -> cloudflared (this host)
#                    -> nginx 127.0.0.1:8798 (plain http, loopback only)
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
#              (reel-api's Host/Origin guard: vr.kirill.es is in allowedHosts)
#   /net.json  {"via":"lan"} or {"via":"tunnel"}, answered by nginx itself, so
#              the app knows whether to default to a capped bitrate
#
# Auth is Jellyfin's and reel-api's own (a token per request), exactly as on
# the LAN ports that already exist. That isn't enough on the internet: Jellyfin
# hands out films, subtitles and pictures to whoever knows an item's id. So the
# tunnel's listener asks for a signed-in user's token before anything of
# Jellyfin's but the sign-in itself, and lets through only what the app calls
# (`outside` below). Managing the server is not part of that, not even for an
# admin: that is for the home network and the tailnet.
#
# Deploys: vibe-reel's `web/deploy.sh` rsyncs releases/<stamp>/ and swaps the
# `current` symlink, like the phone app (vibereel-phone.nix). Nothing is
# factored out of that file on purpose: it belongs to another deploy.
#
# Secrets, secrets/vibereel-web.yaml (sops, same recipients as the others):
#   cloudflare-dns-token  API token "nas-acme-vr": Zone Read + DNS Write on
#                         kirill.es only (lego's DNS-01; names.nix uses it for
#                         *.kirill.es). Not the admin token.
#   tunnel-token          the remotely-managed tunnel's run token. Ingress
#                         (vr.kirill.es -> http://127.0.0.1:8798) lives in the
#                         Cloudflare dashboard/API, not here.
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
  domain = "vr.kirill.es";
  root = "/var/lib/vibereel-web";
  # The static LAN address (adguard.nix pins enp2s0).
  lanIf = "enp2s0";
  lanAddr = (lib.head config.networking.interfaces.${lanIf}.ipv4.addresses).address;
  tunnelPort = 8798; # loopback only; the tunnel's ingress points here

  netJson = via: {
    extraConfig = ''
      default_type application/json;
      add_header Cache-Control "no-store" always;
      return 200 '{"via":"${via}"}';
    '';
  };

  proxyCommon = ''
    proxy_buffering off;
    proxy_request_buffering off;
    proxy_read_timeout 1h;
    proxy_send_timeout 1h;
    client_max_body_size 0;
  '';

  # Jellyfin: Range passes through untouched; no buffering for video and HLS.
  # Proto is always https: the tunnel listener speaks http, but the browser
  # reached Cloudflare over https.
  jfProxy = {
    proxyPass = "http://127.0.0.1:8096/"; # trailing / strips the prefix
    proxyWebsockets = true; # /socket (session messages)
    extraConfig = proxyCommon + ''
      proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto https;
    '';
  };

  # reel-api refuses Host names that aren't this box, so it must see the name
  # the browser used, not nginx's upstream 127.0.0.1.
  mlProxy = {
    proxyPass = "http://127.0.0.1:8790/";
    extraConfig = proxyCommon + ''
      proxy_set_header Host $host;
      proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto https;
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

  locations = via: files // {
    "= /net.json" = netJson via;
    "/jf/" = jfProxy;
    "/ml/" = mlProxy;
  };

  # Jellyfin through the tunnel. Its paths ignore upper and lower case, so what
  # isn't listed is refused, rather than the other way round.
  forwarded = ''
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Forwarded-Proto https;
  '';
  toJellyfin = proxyCommon + forwarded;
  signedIn = ''
    auth_request /_signed-in;
    # With Jellyfin down the question fails, which nginx calls a 500. The app takes
    # 502 for "server not reachable".
    error_page 500 =502 @jellyfin-down;
  '';
  outside = {
    "/jf/" = {
      proxyPass = "http://jellyfin/";
      extraConfig =
        toJellyfin
        + signedIn
        + ''
          if ($jf_allowed = 0) { return 403; }
          if ($jf_token = "") { return 401; }
          set $jf_ask $jf_token;
          add_header Set-Cookie $jf_picture_cookie;
        '';
    };
    # An <img> sends no token and has none in its address. It sends the cookie that
    # the app's first answer above came with, which counts for nothing else.
    "~ ^/jf/(Items/[0-9A-Fa-f-]+/Images/|UserImage$|System/Info/Public$)" = {
      proxyPass = "http://jellyfin";
      extraConfig =
        toJellyfin
        + signedIn
        + ''
          if ($request_method !~ ^(GET|HEAD)$) { return 403; }
          if ($jf_picture_token = "") { return 401; }
          set $jf_ask $jf_picture_token;
          rewrite ^/jf(/.*) $1 break;
        '';
    };
    # The one thing open to everyone. Slow enough that guessing gets nowhere: per
    # address, and for all together, or many addresses would do. A lockout by
    # account is no answer: a stranger could then lock the owner out.
    "= /jf/Users/AuthenticateByName" = {
      proxyPass = "http://jellyfin/Users/AuthenticateByName";
      extraConfig = forwarded + ''
        client_max_body_size 8k;
        limit_except POST { deny all; }
        limit_req zone=signin_each burst=5 nodelay;
        limit_req zone=signin_all burst=20 nodelay;
        limit_req_status 429;
      '';
    };
    # A yes counts for a minute: 15 ms each, and a page asks for a hundred pictures.
    # A no is not kept.
    "= /_signed-in" = {
      proxyPass = "http://jellyfin/Users/Me";
      extraConfig = ''
        internal;
        proxy_method GET;
        proxy_pass_request_body off;
        proxy_pass_request_headers off;
        proxy_set_header Content-Length "";
        proxy_set_header Host $host;
        proxy_set_header Authorization 'MediaBrowser Token="$jf_ask"';
        proxy_connect_timeout 5s;
        proxy_read_timeout 10s;
        proxy_cache signins;
        proxy_cache_key $jf_ask;
        proxy_cache_methods GET HEAD;
        proxy_cache_valid 200 1m;
        proxy_cache_lock on;
        proxy_ignore_headers Cache-Control Expires Set-Cookie Vary;
      '';
    };
    "@jellyfin-down".return = "502";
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
      # root 0400 is enough: acme hands it over via LoadCredential.
    };
    "vibereel-web/tunnel-token" = {
      sopsFile = ../../secrets/vibereel-web.yaml;
      key = "tunnel-token";
      restartUnits = [ "cloudflared-vibereel-web.service" ];
    };
  };

  #############################################################################
  # Certificate (DNS-01, so nothing has to be reachable from the internet)
  #############################################################################

  security.acme = {
    acceptTerms = true;
    defaults.email = "kirill.menke@outlook.de";
    certs.${domain} = {
      dnsProvider = "cloudflare";
      # Ask Cloudflare directly whether the TXT record is visible, rather than
      # whatever the host's resolvers cache.
      dnsResolver = "1.1.1.1:53";
      # lego reads CF_DNS_API_TOKEN_FILE; the module loads it as a credential.
      credentialFiles.CF_DNS_API_TOKEN_FILE =
        config.sops.secrets."vibereel-web/cloudflare-dns-token".path;
      group = "nginx";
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

    # Who may ask what through the tunnel (`outside` above).
    commonHttpConfig = ''
      map $http_user_agent $vibereel {
        default vibereel-web;
        "~iPhone|iPod" vibereel-phone;
        "~Android.*Mobile" vibereel-phone;
      }

      # The token as the app sends it: in a header, or in the address of a video, a
      # subtitle or a preview picture.
      map $http_authorization $jf_sent {
        default "$arg_api_key$arg_apikey";
        "~*[ ,]Token=\"([0-9a-z]+)\"" $1;
      }
      map $jf_sent $jf_token {
        default "";
        "~*^[0-9a-z]{16,128}$" $jf_sent;
      }
      map $cookie_vr_pictures $jf_cookie_token {
        default "";
        "~*^[0-9a-z]{16,128}$" $cookie_vr_pictures;
      }
      map $jf_token $jf_picture_token {
        default $jf_token;
        "" $jf_cookie_token;
      }
      # Only sent when the browser doesn't have it yet.
      map "$cookie_vr_pictures:$jf_token" $jf_picture_cookie {
        default "vr_pictures=$jf_token; Path=/jf/; Max-Age=31536000; Secure; HttpOnly; SameSite=Strict";
        "~^(.+):\1$" "";
      }

      # What VibeReel calls. A new call in the app has to be added here, or it
      # works at home and gets a 403 elsewhere.
      map "$request_method $uri" $jf_allowed {
        default 0;
        "~^(GET|HEAD) /jf/(Items|Shows|[Vv]ideos|MediaSegments|Genres)(/|$)" 1;
        "~^(GET|HEAD) /jf/UserItems/Resume$" 1;
        "~^(GET|HEAD) /jf/Users/(Me|[0-9a-f-]{32,36})$" 1;
        "~^POST /jf/Items/[0-9a-f-]{32,36}/PlaybackInfo$" 1;
        "~^POST /jf/Sessions/(Logout|Playing(/Progress|/Stopped)?)$" 1;
        "~^POST /jf/UserItems/[0-9a-f-]{32,36}/UserData$" 1;
        "~^(POST|DELETE) /jf/UserPlayedItems/[0-9a-f-]{32,36}$" 1;
        "~^DELETE /jf/Videos/ActiveEncodings$" 1;
      }

      # One household's IPv6 addresses count as one.
      map $remote_addr $signin_from {
        default $remote_addr;
        "~^([0-9a-f]*:[0-9a-f]*:[0-9a-f]*:[0-9a-f]*):" $1;
      }
      limit_req_zone $signin_from zone=signin_each:1m rate=6r/m;
      limit_req_zone $server_name zone=signin_all:64k rate=30r/m;
    '';
    proxyCachePath.signins = {
      enable = true;
      keysZoneName = "signins";
      keysZoneSize = "1m";
      inactive = "5m";
      maxSize = "16m";
    };

    # LAN: real certificate on the LAN address only. Not 0.0.0.0: tailscale
    # serve holds 443 on the tailnet addresses (finance.nix).
    virtualHosts.vibereel-web-lan = {
      serverName = domain;
      listen = [
        {
          addr = lanAddr;
          port = 443;
          ssl = true;
        }
      ];
      onlySSL = true;
      useACMEHost = domain;
      root = "${root}/current";
      locations = locations "lan";
    };

    # LAN plain http: only a redirect (a typed "vr.kirill.es" in some browsers).
    virtualHosts.vibereel-web-lan-http = {
      serverName = domain;
      listen = [
        {
          addr = lanAddr;
          port = 80;
        }
      ];
      locations."/".return = "301 https://${domain}$request_uri";
    };

    # Tunnel: cloudflared connects here over loopback.
    virtualHosts.vibereel-tunnel = {
      serverName = "reel.kirill.es";
      listen = [
        {
          addr = "127.0.0.1";
          port = tunnelPort;
        }
      ];
      root = builds;
      # The client's address: as below. And Cloudflare keeps nothing: by itself it
      # stores whatever ends in .js, .jpg or .mp4, for every device alike.
      extraConfig = ''
        set_real_ip_from 127.0.0.1;
        real_ip_header CF-Connecting-IP;
        add_header CDN-Cache-Control no-store always;
        add_header_inherit merge;
      '';
      locations = locations "tunnel" // outside;
    };
    virtualHosts.vibereel-web-tunnel = {
      serverName = domain;
      listen = [
        {
          addr = "127.0.0.1";
          port = tunnelPort;
        }
      ];
      root = "${root}/current";
      # Only cloudflared reaches this port, and Cloudflare's edge overwrites
      # CF-Connecting-IP, so the client address in logs and X-Forwarded-For
      # is the real one rather than 127.0.0.1.
      extraConfig = ''
        set_real_ip_from 127.0.0.1;
        real_ip_header CF-Connecting-IP;
      '';
      locations = locations "tunnel" // outside;
    };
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

  # 80/443 on the LAN interface only (nginx binds the LAN address anyway).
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
    description = "Cloudflare Tunnel for https://${domain}";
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
