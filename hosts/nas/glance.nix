#
# Glance: the start page for everything on this box. Links to every app,
# Gatus's verdict (gatus.nix) and the box's CPU, memory and disks on one page.
#
# https://home.kirill.es (names.nix) or https://nas.<tailnet>.ts.net:1443
# (tailscale serve), both tailnet only. On the phone: Safari, Share, Add to Home
# Screen; it installs as "NAS".
#
# Links to services without a name of their own need the tailnet name, which
# stays out of this public repo: it comes from sops as NAS_HOST, and Glance
# fills in ${NAS_HOST} at start.
#
{
  config,
  pkgs,
  ...
}:
let
  port = 8099; # loopback
  # Tailnet, via tailscale serve. Port list: gatus.nix.
  httpsPort = 1443;
  gatusPort = config.services.gatus.settings.web.port;
  gatus = "https://status.kirill.es";
  serve = "${pkgs.tailscale}/bin/tailscale serve";

  link = title: url: icon: { inherit title url icon; };
  host = "\${NAS_HOST}";
in
{
  services.glance = {
    enable = true;
    environmentFile = config.sops.templates."glance.env".path;
    settings = {
      server = {
        host = "127.0.0.1";
        inherit port;
        # nginx and tailscale serve set X-Forwarded-For.
        proxied = true;
      };
      branding = {
        app-name = "NAS";
        hide-footer = true;
      };
      pages = [
        {
          name = "NAS";
          columns = [
            {
              size = "small";
              widgets = [
                {
                  type = "server-stats";
                  servers = [
                    {
                      type = "local";
                      name = "NAS";
                      hide-mountpoints-by-default = true;
                      mountpoints = {
                        "/" = {
                          name = "System (NVMe)";
                          hide = false;
                        };
                        "/tank/data" = {
                          name = "Data (8 TB disk)";
                          hide = false;
                        };
                      };
                    }
                  ];
                }
                # The Claude plan's weekly limit and what the clients logged
                # against it since it began (claude-usage.nix).
                {
                  type = "custom-api";
                  title = "Claude usage";
                  url = "http://127.0.0.1:${toString config.nas.claudeUsagePort}/usage.json";
                  cache = "5m";
                  template = ''
                    {{ if .JSON.Bool "ok" }}
                      {{ $used := .JSON.Int "limit.used_percent" }}
                      <div class="size-h1 {{ if ge $used 80 }}color-negative{{ else if ge $used 60 }}color-primary{{ else }}color-positive{{ end }}">{{ $used }}%</div>
                      <div class="size-h5">of the weekly limit used</div>
                      <div class="size-h5 margin-top-5">resets {{ .JSON.String "limit.resets" }}{{ range .JSON.Array "meters" }} · {{ .String "name" }} {{ .Int "used_percent" }}%{{ end }}</div>
                      {{ if gt (.JSON.Int "resets_available") 0 }}
                        <div class="size-h6 color-subdue">{{ .JSON.Int "resets_available" }} limit reset available</div>
                      {{ end }}
                      <ul class="list list-gap-10 margin-top-15">
                        {{ range .JSON.Array "sources" }}
                          <li class="flex justify-between gap-10"><span class="text-truncate">{{ .String "name" }}</span><span class="shrink-0">{{ .String "usd" }}</span></li>
                        {{ end }}
                        <li class="flex justify-between gap-10 color-highlight"><span>Since {{ .JSON.String "since" }}</span><span class="shrink-0">{{ .JSON.String "total" }}</span></li>
                      </ul>
                      <div class="size-h6 color-subdue margin-top-10">API prices, not charged · {{ .JSON.String "pc" }} · updated {{ .JSON.String "updated" }}</div>
                    {{ else }}
                      <div class="color-negative">No usage data</div>
                      <div class="size-h6 color-subdue margin-top-5">{{ .JSON.String "error" }} · {{ .JSON.String "updated" }}</div>
                    {{ end }}
                  '';
                }
              ];
            }
            {
              size = "full";
              widgets = [
                # Gatus's latest result per check: one line when all pass,
                # else the failing ones, each linking to its history.
                {
                  type = "custom-api";
                  title = "Status";
                  title-url = gatus;
                  url = "http://127.0.0.1:${toString gatusPort}/api/v1/endpoints/statuses?page=1&pageSize=1";
                  cache = "1m";
                  template = ''
                    {{ $all := .JSON.Array "" }}
                    {{ $down := .JSON.Array "#(results.0.success==false)#" }}
                    {{ if eq (len $down) 0 }}
                      <a class="color-positive size-h3" href="${gatus}" target="_blank">All {{ len $all }} checks healthy</a>
                    {{ else }}
                      <a class="color-negative size-h3" href="${gatus}" target="_blank">{{ len $down }} of {{ len $all }} checks failing</a>
                      <ul class="list list-gap-10 margin-top-10">
                        {{ range $down }}
                          <li><a class="color-negative" href="${gatus}/endpoints/{{ .String "key" }}" target="_blank">{{ .String "group" }} · {{ .String "name" }}</a></li>
                        {{ end }}
                      </ul>
                    {{ end }}
                  '';
                }
                {
                  type = "bookmarks";
                  title = "Apps";
                  groups = [
                    {
                      title = "Media";
                      links = [
                        (link "Jellyfin" "https://jellyfin.kirill.es" "di:jellyfin")
                        (link "Immich" "https://photos.kirill.es" "di:immich")
                        (link "VibeReel" "https://reel.kirill.es" "mdi:movie-open-play")
                        (link "VibeAmp" "https://amp.kirill.es" "mdi:music-circle")
                      ];
                    }
                    {
                      title = "Documents";
                      links = [
                        (link "Paperless" "https://paper.kirill.es" "di:paperless-ngx")
                        (link "Vaultwarden" "https://vault.kirill.es" "di:vaultwarden")
                        (link "Calendars (Radicale)" "https://cal.kirill.es/.web/" "di:radicale")
                      ];
                    }
                    {
                      title = "Apps";
                      links = [
                        (link "Kirifin" "https://finance.kirill.es" "mdi:finance")
                        (link "T3 Code" "https://${host}:7443" "mdi:robot-outline")
                        (link "VibeTweet" "https://tweet.kirill.es" "mdi:message-text-outline")
                        (link "ntfy" "https://push.kirill.es" "di:ntfy")
                      ];
                    }
                    {
                      title = "Admin";
                      links = [
                        (link "Gatus" gatus "di:gatus")
                        (link "AdGuard Home" "https://adguard.kirill.es" "di:adguard-home")
                        (link "Radarr" "https://radarr.kirill.es" "di:radarr")
                        (link "Lidarr" "https://lidarr.kirill.es" "di:lidarr")
                        (link "Sonarr" "https://sonarr.kirill.es" "di:sonarr")
                        (link "Prowlarr" "https://prowlarr.kirill.es" "di:prowlarr")
                        (link "qBittorrent" "https://qbittorrent.kirill.es" "di:qbittorrent")
                      ];
                    }
                  ];
                }
              ];
            }
          ];
        }
      ];
    };
  };

  nas.names.home = {
    proxy."/" = port;
    tailnetOnly = true;
  };

  sops.templates."glance.env" = {
    content = ''
      NAS_HOST=${config.sops.placeholder."reel-api/tailnet-host"}
    '';
    restartUnits = [ "glance.service" ];
  };

  systemd.services = {
    glance.serviceConfig.MemoryMax = "128M";

    # Same pattern as radicale.nix; `off` on stop clears only this port.
    glance-tailscale-serve = {
      description = "Publish Glance on port ${toString httpsPort} via tailscale serve";
      after = [
        "tailscaled.service"
        "glance.service"
      ];
      wants = [ "tailscaled.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # Concurrent serve changes fail with "etag mismatch"; see gatus.nix.
        Restart = "on-failure";
        RestartSec = 3;
        ExecStart = "${serve} --bg --https=${toString httpsPort} http://127.0.0.1:${toString port}";
        ExecStop = "${serve} --https=${toString httpsPort} off";
      };
    };
  };
}
