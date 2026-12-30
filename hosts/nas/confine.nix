#
# What the programs behind https://reel.kirill.es can reach on this box, should
# someone take one of them over. The address is open to the internet
# (vibereel-web.nix), and behind nginx's gate stand Jellyfin and reel-api, which
# also open files that strangers made: every download goes through ffmpeg.
#
#   Files    of the pool and of /var/lib only what each works with, the library
#            and the downloads read-only. The rest isn't forbidden but missing.
#   Network  the internet, and here only the services each one calls. Not the
#            other services of this box, the router, the TV, the PC, the tailnet.
#
# Not here: that they run without privileges, which their own units see to, and
# kirill.es, which has a VM of its own (kirill-es.nix). Jellyfin needs the GPU,
# so it stays on the host.
#
# nginx has to reach every service it has a name for, so it only loses files.
#
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (config.nas) downloadRoot mediaRoot;
  nft = lib.getExe pkgs.nftables;

  # Sockets that answer anyone on this box.
  sockets = [
    "-/nix/var/nix/daemon-socket"
    "-/run/dbus"
    "-/run/tailscale"
  ];

  # By user, not by cgroup: a rule finds a cgroup when it is loaded, and after a
  # restart of the service there is a new one that no rule knows.
  #
  # The subtitle jobs (subtitles.nix) are the user jellyfin too, but in the group
  # users, which Jellyfin itself isn't in and can't get into. They ask Sonarr and
  # Radarr.
  #
  # A table of its own, as in kirill-es.nix: a reject is final, whatever the
  # firewall's own rules accept. Loading it replaces the old one in one step.
  rules = pkgs.writeText "service-guard.nft" ''
    table inet service_guard
    delete table inet service_guard

    table inet service_guard {
      # This box, the home network, the VPN's namespace, VMs, the tailnet.
      set private4 {
        type ipv4_addr
        flags interval
        elements = {
          0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8,
          169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16,
          198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4
        }
      }
      set private6 {
        type ipv6_addr
        flags interval
        elements = { ::/127, ::ffff:0:0/96, fc00::/7, fe80::/10, ff00::/8 }
      }

      chain output {
        type filter hook output priority filter - 10; policy accept;
        meta skuid "jellyfin" meta skgid != "users" jump jellyfin
        meta skuid "reel-api" jump reel_api
      }

      chain jellyfin {
        ct state established,related accept
        # Itself: its ffmpeg and its plugins.
        ip daddr 127.0.0.1 tcp dport 8096 accept
        # The answer to "is there a Jellyfin here?" from an app at home.
        ip daddr 192.168.0.0/24 udp sport 7359 accept
        jump internet
      }

      chain reel_api {
        ct state established,related accept
        # Jellyfin, Sonarr, Radarr; qBittorrent in its namespace (vpn.nix).
        ip daddr 127.0.0.1 tcp dport { 8096, 8989, 7878 } accept
        ip daddr 192.168.15.1 tcp dport 8080 accept
        jump internet
      }

      chain internet {
        ip daddr @private4 counter reject with icmpx admin-prohibited
        ip6 daddr @private6 counter reject with icmpx admin-prohibited
        accept
      }
    }
  '';
in
{
  # A fixed user for the rules above. The unit's DynamicUser takes it over.
  users.users.reel-api = {
    isSystemUser = true;
    group = "reel-api";
  };
  users.groups.reel-api = { };

  # Without the rules neither starts.
  systemd.services.service-guard = {
    description = "What Jellyfin and reel-api may reach over the network";
    wantedBy = [ "multi-user.target" ];
    requiredBy = [
      "jellyfin.service"
      "reel-api.service"
    ];
    before = [
      "jellyfin.service"
      "reel-api.service"
    ];
    # A restart would take both services along.
    reloadIfChanged = true;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${nft} -f ${rules}";
      ExecReload = "${nft} -f ${rules}";
    };
  };

  systemd.services.jellyfin = {
    unitConfig.RequiresMountsFor = [ mediaRoot ];
    serviceConfig = {
      ProtectSystem = lib.mkForce "strict";
      ProtectHome = true;
      TemporaryFileSystem = [
        "/tank:ro"
        "/var/lib:ro"
      ];
      # Titles are deleted by Sonarr and Radarr, subtitles written by the jobs in
      # subtitles.nix. What Jellyfin's own plugins fetch goes to its state.
      BindReadOnlyPaths = [ mediaRoot ];
      BindPaths = [ "/var/lib/jellyfin" ];
      ReadWritePaths = [ "/var/cache/jellyfin" ];
      InaccessiblePaths = sockets ++ [
        "-/run/secrets"
        "-/run/secrets.d"
      ];
    };
  };

  systemd.services.reel-api = {
    unitConfig.RequiresMountsFor = [ downloadRoot ];
    serviceConfig = {
      TemporaryFileSystem = [
        "/tank:ro"
        "/var/lib:ro"
      ];
      BindReadOnlyPaths = [ downloadRoot ];
      InaccessiblePaths = sockets ++ [
        "-/run/secrets"
        "-/run/secrets.d"
      ];
    };
  };

  systemd.services.nginx.serviceConfig.InaccessiblePaths = [
    "-/tank"
    # Their API keys lie there readable for everyone.
    "-/var/lib/lidarr"
    "-/var/lib/radarr"
    "-/var/lib/sonarr"
  ];

  # The secrets put there by hand. It belonged to jellyfin until 2026-12-30: the
  # files were closed to it, but the owner of a directory can replace what's in it.
  systemd.tmpfiles.rules = [ "d ${config.nas.secretsDir} 0700 root root -" ];
}
