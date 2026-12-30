#
# slskd, a Soulseek client: single songs for VibeAmp's library (spin-api's
# soulseek.py), which Lidarr can't get because it only knows whole releases.
#
# It exits through ProtonVPN like qBittorrent (vpn.nix) and has no other way
# out. It shares nothing, so it never uploads. Proton forwards one port and
# qBittorrent has it: people who can't be reached themselves can't send us
# anything, which cost nothing in the first tests (2026-12-30). Nor did sharing
# nothing: 42 people were asked with and without 75 free files on offer, and 35
# to 37 of them sent either way (2026-12-31).
#
# Only spin-api talks to it, over a socket in /run/slskd that its group may
# open. There is no web page and no login: the port slskd insists on is bound
# to the loopback of the VPN's namespace.
#
# The Soulseek account is hand-provisioned: ${secretsDir}/slskd.env with
# SLSKD_SLSK_USERNAME and SLSKD_SLSK_PASSWORD.
#
{ config, ... }:
let
  inherit (config.nas) mediaRoot secretsDir;
  state = "/var/lib/slskd";
  songs = "${mediaRoot}/music/Songs";
in
{
  services.slskd = {
    enable = true;
    environmentFile = "${secretsDir}/slskd.env";
    settings = {
      headless = true;
      web = {
        socket = "/run/slskd/api.sock";
        ip_address = "127.0.0.1";
        https.disabled = true;
        authentication.disabled = true;
      };
      shares.directories = [ ];
      directories = {
        downloads = "${state}/downloads";
        incomplete = "${state}/incomplete";
      };
      transfers.download.slots = 4;
      flags = {
        no_logo = true;
        no_config_watch = true;
      };
    };
  };

  systemd.services.slskd = {
    vpnConfinement = {
      enable = true;
      vpnNamespace = "proton";
    };
    serviceConfig = {
      # Started in / it watches the whole file system and never gets ready.
      WorkingDirectory = state;
      RuntimeDirectory = "slskd";
      RuntimeDirectoryMode = "0750";
      UMask = "0007"; # spin-api takes the songs out of the folder
      MemoryMax = "512M"; # 420M at most with 13 searches at once; the NAS has 8 GB
      InaccessiblePaths = [ "-/tank" ];
    };
  };

  systemd.tmpfiles.rules = [
    "d ${state}/downloads  2770 slskd slskd -"
    "d ${state}/incomplete 2770 slskd slskd -"
    # Beside Lidarr's Library, a second folder of Jellyfin's library "Music"
    # (added there by hand). Flat on purpose: a folder would be an album.
    # The group is for spin-api, which gets no other way to write to the library:
    # slskd itself can't see /tank.
    "d ${songs} 2775 jellyfin slskd -"
  ];

  services.spin-api.soulseek = {
    enable = true;
    socket = "/run/slskd/api.sock";
    downloads = "${state}/downloads";
    inherit songs;
    groups = [ "slskd" ];
  };
}
