#
# Names open to the internet: https://<name>.kirill.es through Cloudflare.
#
#   browser -> Cloudflare (proxied) -> tunnel "vibereel-web" -> cloudflared
#           (vibereel-web.nix) -> nginx 127.0.0.1:8798 (loopback, plain http)
#
# At home the same names go straight to nginx (names.nix), without any of this.
#
# Each is an app in front of Jellyfin (/jf) and a backend of its own (/ml), with
# Jellyfin's sign-in as the only one. Jellyfin alone isn't enough on the
# internet: it hands out films, songs, subtitles and pictures to whoever knows an
# item's id. So nginx asks for a signed-in user's token before anything of
# Jellyfin's but the sign-in itself, and lets through only what the app calls.
# Managing the server is not part of that, not even for an admin: that is for the
# home network and the tailnet. The backends ask for a token by themselves.
#
# To open another name: `nas.public.<name>` in its file, the services behind it
# into confine.nix, and by hand in Cloudflare's dashboard a route of the tunnel,
# <name>.kirill.es -> http://127.0.0.1:8798 (its record 192.168.0.176 has to go
# first).
#
{ config, lib, ... }:
let
  inherit (config.nas) public;
  port = 8798;

  forwarded = ''
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Forwarded-Proto https;
  '';
  # Range passes through untouched; no buffering for video, sound and events.
  proxied = forwarded + ''
    proxy_buffering off;
    proxy_request_buffering off;
    proxy_read_timeout 1h;
    proxy_send_timeout 1h;
  '';

  signedIn = ''
    auth_request /_signed-in;
    # With Jellyfin down the question fails, which nginx calls a 500. The apps take
    # 502 for "server not reachable".
    error_page 500 =502 @jellyfin-down;
  '';

  # Jellyfin's paths ignore upper and lower case, so what isn't listed is refused,
  # rather than the other way round.
  gate = name: site: {
    "/jf/" = {
      proxyPass = "http://jellyfin/";
      extraConfig =
        proxied
        + signedIn
        + ''
          if ($jf_allowed_${name} = 0) { return 403; }
          if ($jf_token = "") { return 401; }
          set $jf_ask $jf_token;
          add_header Set-Cookie $jf_picture_cookie;
        ''
        + site.jellyfinConfig;
    };
    # An <img> sends no token and has none in its address. It sends the cookie that
    # the app's first answer came with, which counts for nothing else.
    "~ ^/jf/(Items/[0-9A-Fa-f-]+/Images/|UserImage$|System/Info/Public$)" = {
      proxyPass = "http://jellyfin";
      extraConfig =
        forwarded
        + signedIn
        + ''
          if ($request_method !~ ^(GET|HEAD)$) { return 403; }
          if ($jf_picture_token = "") { return 401; }
          set $jf_ask $jf_picture_token;
          rewrite ^/jf(/.*) $1 break;
        ''
        + site.pictureConfig;
    };
    # The one thing open to everyone. Slow enough that guessing gets nowhere: per
    # address, and for all together, or many addresses would do. A lockout by
    # account is no answer: a stranger could then lock the owner out.
    "= /jf/Users/AuthenticateByName" = {
      proxyPass = "http://jellyfin/Users/AuthenticateByName";
      extraConfig = forwarded + ''
        client_max_body_size 8k;
        limit_except POST { deny all; }
        limit_req zone=signin_each burst=5 nodelay;
        limit_req zone=signin_all burst=20 nodelay;
        limit_req_status 429;
      '';
    };
    # Codes are for home. 401 is Jellyfin's own answer when they are switched off,
    # and the apps say so.
    "^~ /jf/QuickConnect/".return = "401";
    # A yes counts for a minute: 15 ms each, and a page asks for a hundred pictures.
    # A no is not kept.
    "= /_signed-in" = {
      proxyPass = "http://jellyfin/Users/Me";
      extraConfig = ''
        internal;
        proxy_method GET;
        proxy_pass_request_body off;
        proxy_pass_request_headers off;
        proxy_set_header Content-Length "";
        proxy_set_header Host $host;
        proxy_set_header Authorization 'MediaBrowser Token="$jf_ask"';
        proxy_connect_timeout 5s;
        proxy_read_timeout 10s;
        proxy_cache signins;
        proxy_cache_key $jf_ask;
        proxy_cache_methods GET HEAD;
        proxy_cache_valid 200 1m;
        proxy_cache_lock on;
        proxy_ignore_headers Cache-Control Expires Set-Cookie Vary;
      '';
    };
    "@jellyfin-down".return = "502";

    "/ml/" = {
      proxyPass = "${site.backend}/";
      # A page can come from here alone, before anything of /jf: the cookie, too.
      # Whether the token in it is any good is asked when a picture is.
      extraConfig = proxied + ''
        client_max_body_size ${site.maxBody};
        add_header Set-Cookie $jf_picture_cookie;
      '' + site.backendConfig;
    };
  };

  lines = lib.mkOption {
    type = lib.types.lines;
    default = "";
  };
in
{
  options.nas.public = lib.mkOption {
    default = { };
    description = "Apps in front of Jellyfin that are open to the internet as https://<name>.kirill.es.";
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = {
          root = lib.mkOption {
            type = lib.types.str;
            description = "Directory with the app's files. May contain nginx variables.";
          };
          locations = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            description = "nginx locations for them.";
          };
          backend = lib.mkOption {
            type = lib.types.str;
            example = "http://127.0.0.1:8790";
            description = "What answers at /ml. It checks the token itself.";
          };
          maxBody = lib.mkOption {
            type = lib.types.str;
            default = "1m";
            description = "The most that may be sent to /ml in one request.";
          };
          calls = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            example = [ "(GET|HEAD) /Items(/|$)" ];
            description = ''
              What the app calls of Jellyfin: regular expressions of method and
              path, from its start. A new call in the app has to be added here, or
              it works at home and gets a 403 elsewhere.
            '';
          };
          jellyfinConfig = lines // { description = "More for /jf."; };
          pictureConfig = lines // { description = "More for Jellyfin's pictures."; };
          backendConfig = lines // { description = "More for /ml."; };
          extraConfig = lines // { description = "More for the name's nginx server."; };
        };
      }
    );
  };

  config.services.nginx = {
    commonHttpConfig = ''
      # The token as the apps send it: in a header, or in the address of a video, a
      # song, a subtitle or a preview picture.
      map $http_authorization $jf_sent {
        default "$arg_api_key$arg_apikey";
        "~*[ ,]Token=\"([0-9a-z]+)\"" $1;
      }
      map $jf_sent $jf_token {
        default "";
        "~*^[0-9a-z]{16,128}$" $jf_sent;
      }
      map $cookie_vr_pictures $jf_cookie_token {
        default "";
        "~*^[0-9a-z]{16,128}$" $cookie_vr_pictures;
      }
      map $jf_token $jf_picture_token {
        default $jf_token;
        "" $jf_cookie_token;
      }
      # Only sent when the browser doesn't have it yet.
      map "$cookie_vr_pictures:$jf_token" $jf_picture_cookie {
        default "vr_pictures=$jf_token; Path=/jf/; Max-Age=31536000; Secure; HttpOnly; SameSite=Strict";
        "~:$" "";
        "~^(.+):\1$" "";
      }

      ${lib.concatStrings (
        lib.mapAttrsToList (name: site: ''
          map "$request_method $uri" $jf_allowed_${name} {
            default 0;
            ${lib.concatMapStringsSep "\n  " (
              call: ''"~^${lib.replaceStrings [ " /" ] [ " /jf/" ] call}" 1;''
            ) site.calls}
          }
        '') public
      )}
      # One household's IPv6 addresses count as one.
      map $remote_addr $signin_from {
        default $remote_addr;
        "~^([0-9a-f]*:[0-9a-f]*:[0-9a-f]*:[0-9a-f]*):" $1;
      }
      limit_req_zone $signin_from zone=signin_each:1m rate=6r/m;
      limit_req_zone "all" zone=signin_all:64k rate=30r/m;
    '';
    proxyCachePath.signins = {
      enable = true;
      keysZoneName = "signins";
      keysZoneSize = "1m";
      inactive = "5m";
      maxSize = "16m";
    };

    virtualHosts = lib.mapAttrs' (
      name: site:
      lib.nameValuePair "public-${name}" {
        serverName = "${name}.kirill.es";
        listen = [
          {
            addr = "127.0.0.1";
            inherit port;
          }
        ];
        inherit (site) root;
        # Only cloudflared reaches this port, and Cloudflare's edge overwrites
        # CF-Connecting-IP, so the client address in logs and X-Forwarded-For is the
        # real one rather than 127.0.0.1. The edge also takes plain http, and a
        # password must not travel like that. It keeps nothing: by itself it stores
        # whatever ends in .js, .jpg or .mp4, for every device alike.
        extraConfig = ''
          set_real_ip_from 127.0.0.1;
          real_ip_header CF-Connecting-IP;
          if ($http_x_forwarded_proto = "http") { return 301 https://${name}.kirill.es$request_uri; }
          add_header Strict-Transport-Security "max-age=31536000" always;
          add_header CDN-Cache-Control no-store always;
          add_header_inherit merge;
        ''
        + site.extraConfig;
        locations = site.locations // gate name site;
      }
    ) public
    // {
      # A name that isn't opened here gets nothing, instead of whichever comes first.
      public-unknown = {
        default = true;
        serverName = "_";
        listen = [
          {
            addr = "127.0.0.1";
            inherit port;
          }
        ];
        locations."/".return = "404";
      };
    };
  };
}
