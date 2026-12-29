#
# VibeTweet (Tweet until 2026-12-29) -- a reader for X that ends: the web app and its backend.
#
#   https://tweet.kirill.es/      -> the built app (nginx, ${root}/current)
#   https://tweet.kirill.es/api/  -> tweet-api  127.0.0.1:8799
#
# Tailnet devices only: it shows an X account (its feed, bookmarks and likes) and has no
# login of its own. It only reads: tweet-api can't send X anything but queries.
#
# tweet-api needs the cookies of a browser signed in to X. They end or are revoked now and
# then and are renewed by hand, so they are a file in secretsDir and no sops secret
# (the repo's tools/renew-session writes it; the service picks it up by itself).
#
# The briefing and what is explained come from Claude Code, through the bridge VibeAmp has
# (vibespin.nix), on the Claude plan. It gets the posts, and no tools.
#
# The app: the repo's web/deploy.sh rsyncs a release into ${root}/releases as kirill and
# swaps `current`, without root. The backend: commit there, `nix flake update tweet-api`
# here, rebuild.
#
# Its memory (every post that came through, what was read, what was kept) is in the nightly
# backup (backup.nix).
#
{ inputs, config, ... }:
let
  root = "/var/lib/tweet";
  port = config.services.tweet-api.port;

  # Posts are strangers' words, so the page may load nothing but itself and X's pictures
  # and videos. Without a Referer, or X refuses the videos (403).
  guard = ''
    add_header Referrer-Policy "no-referrer" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Content-Security-Policy "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob: https://pbs.twimg.com https://abs.twimg.com; media-src 'self' blob: https://video.twimg.com; font-src 'self'; connect-src 'self' https://pbs.twimg.com; manifest-src 'self'; worker-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'" always;
  '';
in
{
  imports = [ inputs.tweet-api.nixosModules.default ];

  services.tweet-api = {
    enable = true;
    allowedHosts = [ "tweet.kirill.es" ];
    cookiesFile = "${config.nas.secretsDir}/x-session.json";
    claudeUrl = "http://127.0.0.1:8793/v1";
  };

  nas.names.tweet = {
    tailnetOnly = true;
    root = "${root}/current";
    locations = {
      "/" = {
        tryFiles = "$uri /index.html";
        # No log, here and for /api/: the addresses say what I read and search for.
        extraConfig = ''
          access_log off;
          add_header Cache-Control "no-cache" always;
          ${guard}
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
        ${guard}
      '';
      "= /manifest.webmanifest".extraConfig = ''
        default_type application/manifest+json;
        add_header Cache-Control "no-cache" always;
      '';
      # Not through `proxy`, which strips the path. Claude may think for minutes.
      "/api/" = {
        proxyPass = "http://127.0.0.1:${toString port}";
        extraConfig = ''
          access_log off;
          proxy_read_timeout 5m;
          proxy_set_header Host $host;
          proxy_set_header X-Forwarded-Proto https;
        '';
      };
    };
  };

  systemd.tmpfiles.rules = [
    "d ${root}          0755 kirill users -"
    "d ${root}/releases 0755 kirill users -"
  ];
}
