#
# VibeAmp (VibeSpin until 2026-12-26, which the paths and units still say) --
# music and podcasts on the iPhone: the PWA and its backend.
#
#   https://amp.kirill.es/     -> the built PWA (nginx, below)
#   https://amp.kirill.es/jf/  -> Jellyfin  127.0.0.1:8096
#   https://amp.kirill.es/ml/  -> spin-api  127.0.0.1:8795
#
# At home, or anywhere on the tailnet (names.nix). The first address still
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
{
  inputs,
  config,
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
    proxy_buffer_size 64k;
    proxy_buffers 4 64k;
  '';

  backends = {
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
      proxyPass = "http://127.0.0.1:${toString apiPort}/";
      extraConfig = forwarded + streamed;
    };
  };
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
      User = "kirill"; # his Claude login; `claude` runs without tools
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
    serviceConfig.EnvironmentFile = [ config.sops.templates."spin-api-hosts.env".path ];
  };

  nas.names.amp = {
    root = "${root}/current";
    locations = staticLocations // backends;
    extraConfig = ''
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
  };

  systemd.tmpfiles.rules = [
    "d ${root}          0755 kirill users -"
    "d ${root}/releases 0755 kirill users -"
  ];

  services.nginx = {
    additionalModules = [ pkgs.nginxModules.brotli ];
    # Connections stay open between requests.
    upstreams.jellyfin = {
      servers."127.0.0.1:8096" = { };
      extraConfig = "keepalive 32;";
    };
    virtualHosts.vibespin-phone = {
      listen = [
        {
          addr = "127.0.0.1";
          port = staticPort;
        }
      ];
      root = "${root}/current";
      locations = staticLocations;
    };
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
