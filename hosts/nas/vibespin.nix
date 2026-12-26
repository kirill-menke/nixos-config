#
# VibeAmp (VibeSpin until 2026-12-26, which the paths and units still say) --
# music and podcasts on the iPhone: the PWA and its backend.
#
#   https://amp.kirill.es/     -> the built PWA (nginx, below)
#   https://amp.kirill.es/jf/  -> Jellyfin  127.0.0.1:8096
#   https://amp.kirill.es/ml/  -> spin-api  127.0.0.1:8795
#
# The name is a public DNS record for 192.168.0.176, a second address of this
# box that only this app uses. At home every device reaches it. Elsewhere a
# device on the tailnet does, through the route advertised below (approved once
# in the admin console: Machines, nas, Edit route settings). From the internet
# nobody does.
#
# Not .175: a phone with Tailscale on sends everything for a routed address
# through the tunnel, and .175 is also its DNS server at home. That would then
# stop whenever tailscaled does.
#
# The first address still serves the same app, through `tailscale serve`:
# https://nas.<tailnet>.ts.net:13443. To an iPhone the two are separate apps,
# each with its own sign-in and saved songs. vibereel-phone.nix explains why
# nginx serves the static part there.
#
# spin-api: discovery and recommendations (ListenBrainz, MusicBrainz, Deezer,
# Apple's charts), podcasts, and album requests to Lidarr (arr.nix). Every
# request needs a signed-in user's Jellyfin token.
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
  domain = "amp.kirill.es";
  address = "192.168.0.176"; # outside AdGuard's DHCP pool
  root = "/var/lib/vibespin-phone";
  apiPort = 8795;
  staticPort = 8796; # loopback only, behind tailscale serve
  httpsPort = 13443;

  serve = "${pkgs.tailscale}/bin/tailscale serve";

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

  # What `tailscale serve` does at the first address. Host is the browser's:
  # spin-api answers only to the names in its list.
  proxy = port: {
    proxyPass = "http://127.0.0.1:${toString port}/"; # trailing / strips the prefix
    extraConfig = ''
      proxy_buffering off;
      proxy_request_buffering off;
      proxy_read_timeout 1h;
      client_max_body_size 0;
      proxy_set_header Host $host;
      proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto https;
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
  };

  # The tailnet name must not appear in this public repo: rendered by sops,
  # like reel-api's list (reel-api.nix declares the secret).
  sops.templates."spin-api-hosts.env" = {
    content = "SPIN_API_ALLOWED_HOSTS=nas,${domain},${
      config.sops.placeholder."reel-api/tailnet-host"
    }\n";
    restartUnits = [ "spin-api.service" ];
  };
  systemd.services.spin-api.serviceConfig.EnvironmentFile = [
    config.sops.templates."spin-api-hosts.env".path
  ];

  #############################################################################
  # amp.kirill.es
  #############################################################################

  # On the loopback: Linux answers for it on the LAN port all the same, and
  # enp2s0 (DNS, DHCP, the default route) is not touched. Not through
  # networking.interfaces.lo, which also rewrites udev, dhcpcd and the initrd.
  systemd.services.vibespin-address = {
    description = "${address}, the address of ${domain}";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.iproute2}/bin/ip address replace ${address}/32 dev lo";
      ExecStop = "${pkgs.iproute2}/bin/ip address del ${address}/32 dev lo";
    };
  };
  # nginx doesn't start while an address it listens on is missing.
  systemd.services.nginx = {
    wants = [ "vibespin-address.service" ];
    after = [ "vibespin-address.service" ];
  };

  services.tailscale.extraSetFlags = [ "--advertise-routes=${address}/32" ];

  # Home DNS answers the name itself, so the app opens without internet too.
  services.adguardhome.settings.filtering.rewrites = [
    {
      inherit domain;
      answer = address;
      enabled = true;
    }
  ];

  # As for vr.kirill.es (vibereel-web.nix, which declares the token).
  security.acme.certs.${domain} = {
    inherit (config.security.acme.certs."vr.kirill.es")
      dnsProvider
      dnsResolver
      credentialFiles
      group
      ;
  };

  #############################################################################
  # nginx
  #############################################################################

  systemd.tmpfiles.rules = [
    "d ${root}          0755 kirill users -"
    "d ${root}/releases 0755 kirill users -"
  ];

  services.nginx.virtualHosts = {
    vibespin-phone = {
      listen = [
        {
          addr = "127.0.0.1";
          port = staticPort;
        }
      ];
      root = "${root}/current";
      locations = staticLocations;
    };

    vibespin-phone-amp = {
      serverName = domain;
      listen = [
        {
          addr = address;
          port = 443;
          ssl = true;
        }
      ];
      onlySSL = true;
      useACMEHost = domain;
      root = "${root}/current";
      locations = staticLocations // {
        "/jf/" = proxy 8096;
        "/ml/" = proxy apiPort;
      };
    };

    # A typed "amp.kirill.es" in some browsers.
    vibespin-phone-amp-http = {
      serverName = domain;
      listen = [
        {
          addr = address;
          port = 80;
        }
      ];
      locations."/".return = "301 https://${domain}$request_uri";
    };
  };

  #############################################################################
  # The first address
  #############################################################################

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
