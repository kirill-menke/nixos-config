#
# VibeSpin -- music and podcasts on the iPhone: the PWA and its backend.
#
# One HTTPS origin on the tailnet, the same shape as vibereel-phone.nix (which
# explains why nginx serves the static part):
#
#   https://nas.<tailnet>.ts.net:13443/     -> the built PWA (nginx, below)
#   https://nas.<tailnet>.ts.net:13443/jf/  -> Jellyfin  127.0.0.1:8096
#   https://nas.<tailnet>.ts.net:13443/ml/  -> spin-api  127.0.0.1:8795
#
# spin-api: discovery and recommendations (ListenBrainz, MusicBrainz, Deezer,
# Apple's charts), podcasts, and album requests to Lidarr (arr.nix). Every
# request needs a signed-in user's Jellyfin token.
#
# vibe-spin's `phone/deploy.sh` rsyncs a release into ${root}/releases as
# kirill and swaps `current`, without root.
#
{ inputs, config, pkgs, ... }:
let
  root = "/var/lib/vibespin-phone";
  apiPort = 8795;
  staticPort = 8796; # loopback only, behind tailscale serve
  httpsPort = 13443;

  serve = "${pkgs.tailscale}/bin/tailscale serve";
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
  };

  # The tailnet name must not appear in this public repo: rendered by sops,
  # like reel-api's list (reel-api.nix declares the secret).
  sops.templates."spin-api-hosts.env" = {
    content = "SPIN_API_ALLOWED_HOSTS=nas,${config.sops.placeholder."reel-api/tailnet-host"}\n";
    restartUnits = [ "spin-api.service" ];
  };
  systemd.services.spin-api.serviceConfig.EnvironmentFile = [
    config.sops.templates."spin-api-hosts.env".path
  ];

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
    locations = {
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
  };

  systemd.services.vibespin-tailscale-serve = {
    description = "Publish VibeSpin (+ /jf Jellyfin, /ml spin-api) on port ${toString httpsPort} via tailscale serve";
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
