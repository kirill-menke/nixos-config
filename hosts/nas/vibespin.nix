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
# vibe-spin's `phone/deploy.sh` rsyncs a release into ${root}/releases as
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
    locations = staticLocations;
    proxy = {
      "/jf/" = 8096;
      "/ml/" = apiPort;
    };
  };

  systemd.tmpfiles.rules = [
    "d ${root}          0755 kirill users -"
    "d ${root}/releases 0755 kirill users -"
  ];

  services.nginx.virtualHosts.vibespin-phone = {
    listen = [
      {
        addr = "127.0.0.1";
        port = staticPort;
      }
    ];
    root = "${root}/current";
    locations = staticLocations;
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
