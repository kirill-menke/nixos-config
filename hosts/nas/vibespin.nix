#
# VibeAmp (VibeSpin until 2026-12-26, which the paths and units still say) --
# music and podcasts on the iPhone: the PWA and its backend.
#
#   https://amp.kirill.es/     -> the built PWA (nginx, below)
#   https://amp.kirill.es/jf/  -> Jellyfin  127.0.0.1:8096
#   https://amp.kirill.es/ml/  -> spin-api  127.0.0.1:8795
#
# At home, on the tailnet (names.nix) and from the internet (public.nix). The first address still
# serves the same app, through `tailscale serve`:
# https://nas.<tailnet>.ts.net:13443. vibereel-phone.nix explains why nginx
# serves the static part there.
#
# spin-api: discovery and recommendations (ListenBrainz, MusicBrainz, Deezer,
# Apple's charts), podcasts, and album requests to Lidarr (arr.nix). Every
# request needs a signed-in user's Jellyfin token.
#
# Playlists from a description: spin-api asks an OpenAI-style endpoint for songs,
# and vibespin-claude (loopback) answers with `claude -p` on the Claude plan, as
# paperless-claude does for Paperless (paperless-ai.nix). It sees what was typed
# and nothing else. VibeTweet's briefing, explaining and translating (tweet.nix) go
# through it, too. Logs: journalctl -u vibespin-claude, one line per answer.
#
# vibe-amp's `phone/deploy.sh` rsyncs a release into ${root}/releases as
# kirill and swaps `current`, without root.
#
# Covers: nginx keeps what Jellyfin made of them, and prewarm-covers.py asks for
# every one in the apps' sizes before anybody does.
#
{
  inputs,
  config,
  lib,
  pkgs,
  ...
}:
let
  root = "/var/lib/vibespin-phone";
  apiPort = 8795;
  staticPort = 8796; # loopback only, behind tailscale serve
  claudePort = 8793; # loopback
  httpsPort = 13443;

  serve = "${pkgs.tailscale}/bin/tailscale serve";

  claudeCode = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.claude-code;
  claudeBridge = pkgs.writers.writePython3Bin "vibespin-claude" { flakeIgnore = [ "E501" ]; } (
    builtins.readFile ./vibespin-claude.py
  );

  staticLocations = {
    "/" = {
      tryFiles = "$uri $uri/ /index.html";
      extraConfig = ''
        add_header Cache-Control "no-cache" always;
      '';
    };
    "/assets/" = {
      tryFiles = "$uri =404";
      extraConfig = ''
        add_header Cache-Control "public, max-age=31536000, immutable"; # 200s only, not a 404
      '';
    };
    "= /sw.js".extraConfig = ''
      add_header Cache-Control "no-cache, no-store, must-revalidate" always;
    '';
    "= /manifest.webmanifest".extraConfig = ''
      default_type application/manifest+json;
      add_header Cache-Control "no-cache" always;
    '';
  };

  # What a proxied request takes along. Replaces what the client sent.
  forwarded = ''
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Forwarded-Proto https;
    proxy_request_buffering off;
    proxy_read_timeout 1h;
    client_max_body_size 0;
  '';

  # Passed on as it arrives: sound, songs that are still being fetched, lines of
  # events. In pieces of up to 64 KB, half the work of the usual 4 KB.
  streamed = ''
    proxy_buffering off;
  ''
  + streamedPieces;
  streamedPieces = ''
    proxy_buffer_size 64k;
    proxy_buffers 4 64k;
  '';

  # An address says which picture (`tag`), how large and in which format, so
  # Jellyfin makes each once. Without a format it goes by Accept, which then counts
  # as part of the address; without a tag Jellyfin allows nobody to keep it.
  # No proxy_cache_lock: whoever comes second would wait for half a second.
  covers."~ ^/jf/Items/[0-9a-f]+/Images/" = {
    proxyPass = "http://jellyfin";
    extraConfig = forwarded + ''
      rewrite ^/jf(/.*) $1 break;
    ''
    + keptCovers;
  };
  keptCovers = ''
    proxy_cache covers;
    proxy_cache_key "$uri?$args $cover_accept";
    proxy_ignore_headers Vary;
  '';

  backends = covers // {
    "/jf/" = {
      proxyPass = "http://jellyfin/";
      extraConfig = forwarded + ''
        # Jellyfin packs its answers 4 KB at a time, each for itself: 127 KB for a page
        # of 100 songs, which nginx gets down to 30 KB.
        proxy_set_header Accept-Encoding "";
      '';
    };
    # Files of the library, lists and pieces of what Jellyfin converts.
    "~ ^/jf/(Audio|Videos)/" = {
      proxyPass = "http://jellyfin";
      extraConfig =
        forwarded
        + streamed
        + ''
          rewrite ^/jf(/.*) $1 break;
        '';
    };
    "/ml/" = {
      proxyPass = "http://spin-api/";
      extraConfig = forwarded + streamed;
    };
  };

  server = logged + ''
    # Smaller than gzip, in less time. phone/deploy.sh has packed the app's files
    # already, as small as they get.
    brotli on;
    brotli_static on;
    brotli_comp_level 4;
    brotli_min_length 256;
    brotli_types application/json application/vnd.apple.mpegurl text/css text/javascript;
    # The app's line to its other players holds one connection for as long as it is
    # open. A new one costs two rounds, after 1,000 pictures or an hour otherwise.
    keepalive_requests 100000;
    keepalive_time 1d;
  '';

  # A log of its own, for how long answers took. <audio> and <img> send no headers, so
  # their addresses have the Jellyfin token in them: it is not written down.
  logged = ''
    access_log /var/log/nginx/vibeamp.log vibeamp;
  '';

  prewarmCovers = pkgs.writers.writePython3Bin "prewarm-covers" { flakeIgnore = [ "E501" ]; } (
    builtins.readFile ./prewarm-covers.py
  );
in
{
  imports = [ inputs.spin-api.nixosModules.default ];

  services.spin-api = {
    enable = true;
    port = apiPort;
    lidarrConfigFile = "/var/lib/lidarr/.config/Lidarr/config.xml";
    # Runtime state in Lidarr: every official release type, so a requested EP or
    # live album shows up under its artist.
    lidarrMetadataProfile = "Spin";
    promptUrl = "http://127.0.0.1:${toString claudePort}/v1";
    promptModel = "claude"; # not a name the bridge knows: CLAUDE_MODEL below
  };

  # What a tap waits for stays in memory and is served first, whatever else the box is
  # at. Its memory is full and so is its swap: after a quiet hour Home had to be
  # unpacked before it was sent, some 45 ms. A slice of their own because nothing below
  # system.slice can be protected.
  systemd.slices.vibeamp = {
    description = "nginx and spin-api";
    sliceConfig = {
      MemoryMin = "400M";
      MemorySwapMax = 0;
      CPUWeight = 1000; # they work for milliseconds, others for hours
    };
  };
  systemd.services.nginx.serviceConfig.Slice = "vibeamp.slice";

  # Jellyfin, too, as far as that goes: it is swapped out only when nothing else can be.
  # A page of songs took 70 ms longer after a quiet hour.
  systemd.slices.jellyfin = {
    description = "Jellyfin";
    sliceConfig.MemoryLow = "1G";
  };
  systemd.services.jellyfin.serviceConfig.Slice = "jellyfin.slice";

  systemd.services.vibespin-claude = {
    description = "OpenAI-style bridge from spin-api and tweet-api to Claude Code";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    path = [ claudeCode ];
    environment = {
      PORT = toString claudePort;
      CLAUDE_MODEL = "sonnet";
      # Else `@/some/file` in a prompt puts that file into it, also without any tools.
      CLAUDE_CODE_DISABLE_FILE_MENTIONS = "1";
    };
    serviceConfig = {
      ExecStart = "${claudeBridge}/bin/vibespin-claude";
      User = "kirill"; # his Claude login; `claude` can at most search the web
      RuntimeDirectory = "vibespin-claude"; # the empty working directory
      Restart = "always";
      RestartSec = 10;
      # Strangers' words go into the prompts. Whatever they talk Claude Code into, there is
      # nothing to see here but its own login (which it renews by itself).
      ProtectHome = "tmpfs";
      BindPaths = [ "/home/kirill/.claude" ];
      BindReadOnlyPaths = [ "/home/kirill/.claude.json" ];
      InaccessiblePaths = [
        "-/tank"
        "-/var/lib"
        "-/run/secrets"
        "-/run/secrets.d"
      ];
      ProtectSystem = "strict";
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictSUIDSGID = true;
      # One `claude` at a time, ~300 MB.
      MemoryHigh = "600M";
      MemoryMax = "1G";
    };
  };

  # The tailnet name must not appear in this public repo: rendered by sops,
  # like reel-api's list (reel-api.nix declares the secret).
  sops.templates."spin-api-hosts.env" = {
    content = "SPIN_API_ALLOWED_HOSTS=nas,amp.kirill.es,${
      config.sops.placeholder."reel-api/tailnet-host"
    }\n";
    restartUnits = [ "spin-api.service" ];
  };
  systemd.services.spin-api = {
    environment.TZ = "Europe/Berlin"; # the NAS is on UTC, but a day of listening ends at midnight here
    serviceConfig = {
      EnvironmentFile = [ config.sops.templates."spin-api-hosts.env".path ];
      Slice = "vibeamp.slice";
    };
  };

  nas.names.amp = {
    root = "${root}/current";
    locations = staticLocations // backends;
    extraConfig = server;
  };

  # From the internet (public.nix). At home the name has to stay the NAS's own
  # address: the TV gets its songs through it.
  nas.public.amp = {
    root = "${root}/current";
    locations = staticLocations;
    backend = "http://spin-api";
    # An import of lists or of a listening history.
    maxBody = "32m";
    calls = [
      "(GET|HEAD) /(Items|Artists|Playlists|[Aa]udio)(/|$)"
      "(GET|HEAD) /Users/(Me|[0-9a-f-]{32,36})$"
      "POST /Sessions/(Logout|Playing(/Progress|/Stopped)?)$"
      "(POST|DELETE) /UserFavoriteItems/[0-9a-f-]{32,36}$"
      "POST /Playlists(/[0-9a-f-]{32,36}(/Items(/[0-9a-f-]+/Move/[0-9]+)?)?)?$"
      "DELETE /Playlists/[0-9a-f-]{32,36}/Items$"
      # A playlist is an item, too. The library's files Jellyfin can't delete
      # (confine.nix).
      "DELETE /Items/[0-9a-f-]{32,36}$"
    ];
    jellyfinConfig = ''
      proxy_set_header Accept-Encoding "";
    '';
    pictureConfig = keptCovers;
    # Each list from a description is minutes of Claude. spin-api limits it per user.
    backendConfig = streamedPieces + ''
      limit_req zone=amp_prompts burst=3 nodelay;
      limit_req_status 429;
    '';
    extraConfig = server;
  };

  systemd.tmpfiles.rules = [
    "d ${root}          0755 kirill users -"
    "d ${root}/releases 0755 kirill users -"
  ];

  services.nginx = {
    additionalModules = [ pkgs.nginxModules.brotli ];
    # Connections stay open between requests.
    upstreams = {
      jellyfin = {
        servers."127.0.0.1:8096" = { };
        extraConfig = "keepalive 32;";
      };
      spin-api = {
        servers."127.0.0.1:${toString apiPort}" = { };
        extraConfig = "keepalive 32;";
      };
    };
    # In /var/cache/nginx, on the NVMe. prewarm-covers asks for each every day, so
    # only those go that are nobody's cover any more.
    proxyCachePath.covers = {
      enable = true;
      keysZoneName = "covers";
      keysZoneSize = "4m";
      inactive = "30d";
      maxSize = "2g";
    };
    commonHttpConfig = ''
      map $arg_format $cover_accept {
        "" $http_accept;
        default "";
      }

      # Lists from a description, asked for from outside (nas.public.amp above).
      map "$request_method $uri" $amp_prompt_from {
        default "";
        "POST /ml/api/prompts" $signin_from;
      }
      limit_req_zone $amp_prompt_from zone=amp_prompts:1m rate=1r/m;

      # The address with *** for the token, or for what a sign-in by Quick Connect waits
      # with. Were there a second one, the address would end before it.
      map $request_uri $logged_uri {
        default $request_uri;
        "~*^(.*?[?&](?:api_?key|secret)=)[^&]*((?:&(?!api_?key=|secret=)[^&]*)*)" "$1***$2";
      }
      # As usual, then in seconds: until all was sent, until the server behind began to
      # answer and until it was done; and whether the cache had it.
      log_format vibeamp '$remote_addr - $remote_user [$time_local] "$request_method $logged_uri $server_protocol" '
                         '$status $body_bytes_sent "-" "$http_user_agent" '
                         'took=$request_time began=$upstream_header_time done=$upstream_response_time cache=$upstream_cache_status';
      # Everyone's log, not only VibeAmp's: the addresses of films have the token in
      # them, too (vibereel-web.nix).
      access_log /var/log/nginx/access.log vibeamp;
    '';

    virtualHosts.vibespin-phone = {
      listen = [
        {
          addr = "127.0.0.1";
          port = staticPort;
        }
      ];
      root = "${root}/current";
      locations = staticLocations // covers; # prewarm-covers fills the cache through here
      extraConfig = logged;
    };
  };

  systemd.services.prewarm-covers = {
    description = "Have every cover made in the sizes VibeAmp shows before anyone opens a page";
    after = [
      "jellyfin.service"
      "nginx.service"
    ];
    environment.NGINX_URL = "http://127.0.0.1:${toString staticPort}";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe prewarmCovers;
      # JELLYFIN_TOKEN, shared with the subtitle jobs (subtitles.nix).
      EnvironmentFile = config.sops.secrets."nas/opensubtitles-env".path;
      StateDirectory = "prewarm-covers";
      # The whole library from nothing: 5,600 pictures.
      TimeoutStartSec = "1h";
      DynamicUser = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };

  systemd.timers.prewarm-covers = {
    description = "Look for covers to make";
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "*:5/15";
  };

  systemd.services.vibespin-tailscale-serve = {
    description = "Publish VibeAmp (+ /jf Jellyfin, /ml spin-api) on port ${toString httpsPort} via tailscale serve";
    after = [
      "tailscaled.service"
      "nginx.service"
    ];
    wants = [ "tailscaled.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = [
        "${serve} --bg --https=${toString httpsPort} --set-path=/ http://127.0.0.1:${toString staticPort}"
        "${serve} --bg --https=${toString httpsPort} --set-path=/jf http://127.0.0.1:8096"
        "${serve} --bg --https=${toString httpsPort} --set-path=/ml http://127.0.0.1:${toString apiPort}"
      ];
      ExecStop = "${serve} --https=${toString httpsPort} off";
    };
  };
}
