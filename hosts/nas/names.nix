#
# Names for the web services on this box: https://<name>.kirill.es.
#
# Every name is a public DNS record for 192.168.0.176, a second address of this
# box that exists only for them. At home every device reaches it. Elsewhere a
# device on the tailnet does, through the route advertised below (approved once
# in the admin console: Machines, nas, Edit subnet routes). From the internet
# nobody does. Except the names in public.nix: their public record is a Cloudflare
# tunnel, open to everyone, and only home DNS says 192.168.0.176. Linux clients take the route only with `--accept-routes`.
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
  ip = "${pkgs.iproute2}/bin/ip";
  tailnet = "sys-subsystem-net-devices-tailscale0.device";
  lanIf = "enp2s0"; # adguard.nix
  table = "176"; # of routes, and the priority of the rule that leads there: before Tailscale's own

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
          extraConfig = lib.mkOption {
            type = lib.types.lines;
            default = "";
            description = "More of what goes into the name's nginx server.";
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
        ExecStart = map (a: "${ip} address replace ${a}/32 dev lo") addresses;
        ExecStop = map (a: "${ip} address del ${a}/32 dev lo") addresses;
      };
    };
    # nginx doesn't start while an address it listens on is missing.
    systemd.services.nginx = {
      wants = [ "names-address.service" ];
      after = [ "names-address.service" ];
    };

    # How nginx's answers leave. Away from home the way back is mobile data: 60 ms
    # there and back, and now and then a lost packet.
    #  - The first 60 KB go out at once. After the usual 12 KB, 24 KB and so on the
    #    other side has to be heard first, each time anew after a pause.
    #  - BBR goes by how fast packets arrive and not by which are lost, and lets no
    #    queue grow in front of the phone. A tap waited behind the song that was
    #    loading, 0.7 s and at home 0.1 s; now it takes 0.1 s and 0.03 s.
    # Said in a routing table of their own that only this address looks at, so
    # films to the TV, NFS and backups are sent as before. While tailscale0 is gone
    # there is no such table, and it goes the usual way.
    boot.kernelModules = [ "tcp_bbr" ];
    systemd.services.names-routes = {
      description = "How answers from ${address} leave";
      wantedBy = [
        "multi-user.target" # or a switch wouldn't start it: the device is there already
        tailnet
      ];
      bindsTo = [ tailnet ];
      after = [
        tailnet
        "network-addresses-${lanIf}.service"
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = [
          "${ip} route replace 100.64.0.0/10 dev tailscale0 table ${table} initcwnd 48 congctl bbr"
          "${ip} route replace 192.168.0.0/24 dev ${lanIf} table ${table} initcwnd 48 congctl bbr"
          "${ip} rule add from ${address} lookup ${table} priority ${table}"
        ];
        ExecStopPost = [
          "-${ip} rule del priority ${table}"
          "-${ip} route flush table ${table}"
        ];
      };
    };

    # What the kernel has taken from nginx can't be overtaken any more, and by itself
    # it takes megabytes: the other half of that 0.7 s.
    boot.kernel.sysctl."net.ipv4.tcp_notsent_lowat" = 131072;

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

    # One certificate for all, over DNS-01, so nothing has to be reachable from the
    # internet. vibereel-web.nix declares the token. Gatus watches it at amp.kirill.es.
    security.acme.acceptTerms = true;
    security.acme.defaults.email = "kirill.menke@outlook.de";
    security.acme.certs.${cert} = {
      domain = "*.${domain}";
      dnsProvider = "cloudflare";
      # Ask Cloudflare directly whether the TXT record is visible, rather than
      # whatever the host's resolvers cache.
      dnsResolver = "1.1.1.1:53";
      # lego reads CF_DNS_API_TOKEN_FILE; the module loads it as a credential.
      credentialFiles.CF_DNS_API_TOKEN_FILE =
        config.sops.secrets."vibereel-web/cloudflare-dns-token".path;
      group = "nginx";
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
          extraConfig =
            lib.optionalString service.tailnetOnly ''
              allow 100.64.0.0/10;
              deny all;
            ''
            + service.extraConfig;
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
          # Goes for every name here: TLS looks for an earlier session before it knows
          # which one is asked for. After more than five minutes there was none.
          extraConfig = ''
            ssl_session_cache shared:names:1m;
            ssl_session_timeout 1d;
          '';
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
