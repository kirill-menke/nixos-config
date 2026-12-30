#
# What the programs that the internet gets at can reach on this box, should
# someone take one of them over.
#
# https://reel.kirill.es and https://amp.kirill.es are open to everyone
# (public.nix). Behind nginx's gate stand Jellyfin, reel-api and spin-api, which
# also open files that strangers made: every download goes through ffmpeg. The
# backends hold the keys of Sonarr, Radarr and Lidarr, and those run whatever
# program one sets there, so they and Prowlarr are in here as well, with
# FlareSolverr, which opens any address Prowlarr names.
#
#   Files    of the pool and of /var/lib only what each works with. The rest
#            isn't forbidden but missing, or for the *arrs, who link files from
#            the downloads into the library, closed (`arr` below).
#   Network  the internet, and here only the services each one calls. Not the
#            other services of this box, the router, the TV, the PC, the tailnet.
#
# Not here: that they run without privileges, which their own units see to;
# qBittorrent, which has a network of its own (vpn.nix) and its files in arr.nix;
# and kirill.es, which has a VM (kirill-es.nix). Jellyfin needs the GPU, so it
# stays on the host.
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

  # What each may call here, besides the internet: nftables rules.
  local = ports: "ip daddr 127.0.0.1 tcp dport { ${lib.concatMapStringsSep ", " toString ports} } accept";
  qbittorrent = "ip daddr 192.168.15.1 tcp dport 8080 accept"; # in its namespace, vpn.nix
  jellyfin = 8096;
  sonarr = 8989;
  radarr = 7878;
  lidarr = 8686;
  prowlarr = 9696;
  flaresolverr = 8191;
  claude = 8793; # vibespin.nix

  calls = {
    jellyfin = [
      # Itself: its ffmpeg and its plugins.
      (local [ jellyfin ])
      # The answer to "is there a Jellyfin here?" from an app at home.
      "ip daddr 192.168.0.0/24 udp sport 7359 accept"
    ];
    reel-api = [
      (local [
        jellyfin
        sonarr
        radarr
      ])
      qbittorrent
    ];
    # slskd it asks over a socket in /run/slskd.
    spin-api = [
      (local [
        jellyfin
        lidarr
        claude
      ])
    ];
    sonarr = [
      (local [ prowlarr ])
      qbittorrent
    ];
    radarr = [
      (local [ prowlarr ])
      qbittorrent
    ];
    lidarr = [
      (local [ prowlarr ])
      qbittorrent
    ];
    prowlarr = [
      (local [
        sonarr
        radarr
        lidarr
        flaresolverr
      ])
    ];
    # It steers its Chromium over ports it picks at random.
    flaresolverr = [ "ip daddr 127.0.0.1 tcp dport 32768-60999 accept" ];
  };
  units = map (name: "${name}.service") (lib.attrNames calls);

  # Sockets that answer anyone on this box, and other services' secrets.
  closed = [
    "-/nix/var/nix/daemon-socket"
    "-/run/dbus"
    "-/run/tailscale"
    "-/run/secrets"
    "-/run/secrets.d"
  ];

  # By user, not by cgroup: a rule finds a cgroup when it is loaded, and after a
  # restart of the service there is a new one that no rule knows.
  #
  # The subtitle jobs (subtitles.nix) are the user jellyfin too, but in the group
  # users, which Jellyfin itself isn't in and can't get into. They ask Sonarr and
  # Radarr.
  #
  # What counts is who opens a connection. A client can be gone for a minute before
  # the service closes its end, and by then the kernel has forgotten that they were
  # connected: hence every packet but the first of a connection passes.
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
        ${lib.concatMapStringsSep "\n    " (
          name:
          ''meta skuid "${name}" ${lib.optionalString (name == "jellyfin") ''meta skgid != "users" ''}jump ${chain name}''
        ) (lib.attrNames calls)}
      }

      ${lib.concatStrings (
        lib.mapAttrsToList (name: accepted: ''
          chain ${chain name} {
            ct state established,related accept
            tcp flags & (syn | ack) != syn accept
            ${lib.concatStringsSep "\n  " accepted}
            jump internet
          }
        '') calls
      )}
      chain internet {
        ip daddr @private4 counter reject with icmpx admin-prohibited
        ip6 daddr @private6 counter reject with icmpx admin-prohibited
        accept
      }
    }
  '';
  chain = lib.replaceStrings [ "-" ] [ "_" ];

  # Downloads become part of the library as hardlinks (arr.nix), and there are
  # none between two mounts. Handing in the two directories one by one would make
  # two, and every import a copy. So the *arrs get the dataset they are both in,
  # with everything else in it closed, and the others' part of the library
  # read-only.
  arr = name: library: {
    unitConfig.RequiresMountsFor = [ "/tank/data" ];
    serviceConfig = {
      ProtectSystem = lib.mkForce "strict";
      ProtectHome = lib.mkForce true;
      TemporaryFileSystem = [ "/var/lib:ro" ];
      BindPaths = [ "/var/lib/${name}" ];
      ReadWritePaths = [ "/tank/data" ];
      ReadOnlyPaths = map (d: "-${mediaRoot}/${d}") (
        lib.subtractLists [ library ] [
          "movies"
          "music/Library"
          "music/Music.Surround"
          "music/Songs"
          "shows"
        ]
      );
      InaccessiblePaths = closed ++ [
        "-/tank/data/backups"
        "-/tank/data/immich"
        "-/tank/data/pc-documents"
        "-/tank/data/photos"
        "-/tank/data/scans"
      ];
    };
  };

  # Users for the rules above. The units' DynamicUser takes them over.
  fixed = [
    "flaresolverr"
    "prowlarr"
    "reel-api"
    "spin-api"
  ];
in
{
  users.users = lib.genAttrs fixed (name: {
    isSystemUser = true;
    group = name;
  });
  users.groups = lib.genAttrs fixed (_: { });

  systemd.services = {
    # Without the rules none of them starts.
    service-guard = {
      description = "What the services the internet gets at may reach over the network";
      wantedBy = [ "multi-user.target" ];
      requiredBy = units;
      before = units;
      # A restart would take them all along.
      reloadIfChanged = true;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${nft} -f ${rules}";
        ExecReload = "${nft} -f ${rules}";
      };
    };

    jellyfin = {
      unitConfig.RequiresMountsFor = [ mediaRoot ];
      serviceConfig = {
        ProtectSystem = lib.mkForce "strict";
        ProtectHome = true;
        TemporaryFileSystem = [
          "/tank:ro"
          "/var/lib:ro"
        ];
        # Titles are deleted by Sonarr and Radarr, subtitles written by the jobs
        # in subtitles.nix. What Jellyfin's own plugins fetch goes to its state.
        BindReadOnlyPaths = [ mediaRoot ];
        BindPaths = [ "/var/lib/jellyfin" ];
        ReadWritePaths = [ "/var/cache/jellyfin" ];
        InaccessiblePaths = closed;
      };
    };

    reel-api = {
      unitConfig.RequiresMountsFor = [ downloadRoot ];
      serviceConfig = {
        TemporaryFileSystem = [
          "/tank:ro"
          "/var/lib:ro"
        ];
        BindReadOnlyPaths = [ downloadRoot ];
        InaccessiblePaths = closed;
      };
    };

    spin-api =
      let
        inherit (config.services.spin-api) soulseek;
        added = [
          soulseek.songs
          soulseek.downloads
        ];
        # Songs are joined and converted from the files (runs.py), which it can't
        # get to in another way: it may not call itself.
        library = "${mediaRoot}/music";
      in
      {
        unitConfig.RequiresMountsFor = added ++ [ library ];
        serviceConfig = {
          TemporaryFileSystem = [
            "/tank:ro"
            "/var/lib:ro"
          ];
          BindReadOnlyPaths = [ library ];
          BindPaths = added;
          InaccessiblePaths = closed;
          ProtectHostname = true;
          ProtectProc = "invisible";
          RemoveIPC = true;
          RestrictSUIDSGID = true;
          SystemCallErrorNumber = "EPERM";
          SystemCallFilter = [
            "@system-service"
            "~@privileged"
          ];
        };
      };

    sonarr = arr "sonarr" "shows";
    radarr = arr "radarr" "movies";
    lidarr = lib.mkMerge [
      (arr "lidarr" "music/Library")
      {
        # Its module has none of what Sonarr's and Radarr's have.
        serviceConfig = {
          CapabilityBoundingSet = "";
          LockPersonality = true;
          NoNewPrivileges = true;
          PrivateDevices = true;
          PrivateTmp = true;
          ProtectClock = true;
          ProtectControlGroups = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectKernelTunables = true;
          ProtectProc = "invisible";
          RemoveIPC = true;
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_NETLINK"
            "AF_UNIX"
          ];
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          SystemCallArchitectures = "native";
          SystemCallErrorNumber = "EPERM";
          SystemCallFilter = [
            "@system-service"
            "~@privileged"
          ];
        };
      }
    ];

    prowlarr.serviceConfig = {
      TemporaryFileSystem = [ "/var/lib:ro" ];
      InaccessiblePaths = closed ++ [ "-/tank" ];
    };
    flaresolverr.serviceConfig = {
      TemporaryFileSystem = [ "/var/lib:ro" ];
      InaccessiblePaths = closed ++ [ "-/tank" ];
    };

    nginx.serviceConfig.InaccessiblePaths = [
      "-/tank"
      # Their API keys lie there readable for everyone.
      "-/var/lib/lidarr"
      "-/var/lib/radarr"
      "-/var/lib/sonarr"
    ];
  };

  # The secrets put there by hand. It belonged to jellyfin until 2026-12-30: the
  # files were closed to it, but the owner of a directory can replace what's in it.
  systemd.tmpfiles.rules = [ "d ${config.nas.secretsDir} 0700 root root -" ];
}
