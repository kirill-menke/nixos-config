#
# Names for the web services on this box: https://<name>.kirill.es.
#
# Every name is a public DNS record for 192.168.0.176, a second address of this
# box that exists only for them. At home every device reaches it. Elsewhere a
# device on the tailnet does, through the route advertised below (approved once
# in the admin console: Machines, nas, Edit subnet routes). From the internet
# nobody does. Linux clients take the route only with `--accept-routes`.
#
# Not .175: a phone with Tailscale on sends everything for a routed address
# through the tunnel, and .175 is also its DNS server at home. That would then
# stop whenever tailscaled does.
#
# A service gets its name in its own file:
#
#   nas.names.sonarr = {
#     proxy."/" = 8989;
#     tailnetOnly = true;
#   };
#
# and, by hand, its record at Cloudflare (A, not proxied).
#
# A service that brings its own web server can't share port 443 with nginx. It
# gets an address like .176 to itself (`nas.ownAddresses`, only Kirifin so far),
# with a route to approve of its own.
#
# The ports `tailscale serve` publishes on nas.<tailnet>.ts.net (list: gatus.nix)
# came first and stay. To an iPhone, a web app at its port and at its name are
# two apps, each with its own sign-in and data.
#
{
  config,
  lib,
  pkgs,
  ...
}:
let
  domain = "kirill.es";
  address = "192.168.0.176"; # outside AdGuard's DHCP pool
  cert = "names.${domain}"; # only what the certificate is called here
  inherit (config.nas) names ownAddresses;
  addresses = [ address ] ++ lib.attrValues ownAddresses;

  # What `tailscale serve` does at the ports. Host is the browser's: some
  # services answer only to names they know.
  proxyTo = path: upstream: {
    # With a slash at the end nginx strips the path, but also decodes the rest,
    # which "/" doesn't need.
    proxyPass = "http://${if lib.isInt upstream then "127.0.0.1:${toString upstream}" else upstream}${
      lib.optionalString (path != "/") "/"
    }";
    proxyWebsockets = true;
    extraConfig = ''
      proxy_buffering off;
      proxy_request_buffering off;
      proxy_read_timeout 1h;
      client_max_body_size 0;
      proxy_set_header Host $host;
      # Replaces what the client sent: Vaultwarden limits sign-ins by it.
      proxy_set_header X-Forwarded-For $remote_addr;
      proxy_set_header X-Forwarded-Proto https;
    '';
  };
in
{
  options.nas.names = lib.mkOption {
    default = { };
    description = "Web services with a name of their own, https://<name>.${domain}.";
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = {
          proxy = lib.mkOption {
            type = lib.types.attrsOf (lib.types.either lib.types.port lib.types.str);
            default = { };
            example = {
              "/" = 8989;
            };
            description = ''
              What is behind a path: a loopback port, or `address:port`. The
              service doesn't see the path.
            '';
          };
          root = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Directory with the app's files, for `locations`.";
          };
          locations = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = { };
            description = "nginx locations besides `proxy`.";
          };
          tailnetOnly = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Refuse devices that come over the home network. For services
              whose port only the tailnet reaches either: they have no login,
              or it guards more than the home network should be offered.
            '';
          };
        };
      }
    );
  };

  options.nas.ownAddresses = lib.mkOption {
    default = { };
    example = {
      finance = "192.168.0.177";
    };
    description = "Names under ${domain} with an address and a web server of their own.";
    type = lib.types.attrsOf lib.types.str;
  };

  config = {
    # On the loopback: Linux answers for it on the LAN port all the same, and
    # enp2s0 (DNS, DHCP, the default route) is not touched. Not through
    # networking.interfaces.lo, which also rewrites udev, dhcpcd and the initrd.
    systemd.services.names-address = {
      description = "The addresses of the names under ${domain}";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = map (a: "${pkgs.iproute2}/bin/ip address replace ${a}/32 dev lo") addresses;
        ExecStop = map (a: "${pkgs.iproute2}/bin/ip address del ${a}/32 dev lo") addresses;
      };
    };
    # nginx doesn't start while an address it listens on is missing.
    systemd.services.nginx = {
      wants = [ "names-address.service" ];
      after = [ "names-address.service" ];
    };

    services.tailscale.extraSetFlags = [
      "--advertise-routes=${lib.concatMapStringsSep "," (a: "${a}/32") addresses}"
    ];
    # nixpkgs runs these flags only when tailscaled starts, so a new address would
    # wait for the next reboot. With the target, every switch applies them.
    systemd.services.tailscaled-set.wantedBy = [ "multi-user.target" ];

    # Home DNS answers the names itself, so they work without internet too.
    services.adguardhome.settings.filtering.rewrites = lib.mapAttrsToList (name: answer: {
      domain = "${name}.${domain}";
      inherit answer;
      enabled = true;
    }) (lib.mapAttrs (_: _: address) names // ownAddresses);

    # One certificate for all, over DNS-01 as for vr.kirill.es (vibereel-web.nix,
    # which declares the token). Gatus watches it at amp.kirill.es.
    security.acme.certs.${cert} = {
      domain = "*.${domain}";
      inherit (config.security.acme.certs."vr.${domain}")
        dnsProvider
        dnsResolver
        credentialFiles
        group
        ;
    };

    services.nginx.virtualHosts =
      lib.mapAttrs' (
        name: service:
        lib.nameValuePair "name-${name}" {
          serverName = "${name}.${domain}";
          listen = [
            {
              addr = address;
              port = 443;
              ssl = true;
            }
          ];
          onlySSL = true;
          useACMEHost = cert;
          inherit (service) root;
          locations = service.locations // lib.mapAttrs proxyTo service.proxy;
          # A tailnet device arrives with its tailnet address; tailscaled drops
          # such addresses from anywhere but the tunnel.
          extraConfig = lib.optionalString service.tailnetOnly ''
            allow 100.64.0.0/10;
            deny all;
          '';
        }
      ) names
      // {
        # A record whose service got no name here fails, instead of showing
        # whichever comes first above.
        names-unknown = {
          default = true;
          serverName = "_";
          listen = [
            {
              addr = address;
              port = 443;
              ssl = true;
            }
          ];
          rejectSSL = true;
        };
        # A name typed without https in some browsers.
        names-http = {
          serverName = "_";
          listen = [
            {
              addr = address;
              port = 80;
            }
          ];
          locations."/".return = "301 https://$host$request_uri";
        };
      };
  };
}
