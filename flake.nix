{
  description = "Portfolio site (Rust + Axum + Maud)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    crane.url = "github:ipetkov/crane/v0.24.0";
    # The Rust of rust-toolchain.toml, for crane and the dev shell
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, crane, rust-overlay, ... }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f (import nixpkgs {
        inherit system;
        overlays = [ rust-overlay.overlays.default ];
      }));

      # rust-toolchain.toml's Rust: rustc, cargo, clippy, rustfmt and
      # rust-analyzer, the same version as the other projects
      rustOf = pkgs: pkgs.rust-bin.fromRustupToolchainFile ./rust-toolchain.toml;

      # Crane builds the dependencies in their own derivations, so changing the
      # site's code or assets only rebuilds the site itself.
      build = pkgs:
        let
          inherit (pkgs) lib;
          craneLib = (crane.mkLib pkgs).overrideToolchain rustOf;

          # Only what the build needs: editing the justfile, hooks or deploy
          # example doesn't trigger a rebuild. build.rs reads static/.
          src = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [
              (craneLib.fileset.commonCargoSources ./.)
              ./static
            ];
          };

          commonArgs = {
            inherit src;
            strictDeps = true;
          };

          # Release dependencies (default features) for the package.
          releaseDeps = craneLib.buildDepsOnly commonArgs;

          # Dev-profile dependencies with all features for clippy and tests,
          # matching the pre-commit hook (debug assertions on, no LTO link).
          devArgs = commonArgs // {
            CARGO_PROFILE = "dev";
            cargoExtraArgs = "--locked --all-features";
          };
          devDeps = craneLib.buildDepsOnly (devArgs // { pname = "portfolio-dev"; });
        in
        {
          package = craneLib.buildPackage (commonArgs // {
            cargoArtifacts = releaseDeps;
            doCheck = false; # tests run in checks.test
            # The static files, and nginx's cache policy for them with their
            # hashes as compiled in (see nginx_cache_map in src/assets.rs).
            postInstall = ''
              mkdir -p $out/share/portfolio
              cp -r static $out/share/portfolio/
              $out/bin/portfolio --nginx-cache-map > $out/share/portfolio/nginx-cache.map
            '';
            meta.mainProgram = "portfolio";
          });

          checks = {
            clippy = craneLib.cargoClippy (devArgs // {
              cargoArtifacts = devDeps;
              cargoClippyExtraArgs = "--all-targets -- -D warnings";
            });
            test = craneLib.cargoTest (devArgs // { cargoArtifacts = devDeps; });
            fmt = craneLib.cargoFmt { inherit src; };
          };
        };
    in
    {
      packages = forAll (pkgs: { default = (build pkgs).package; });

      # `nix flake check`: clippy (warnings as errors), tests, rustfmt and the
      # release build, all reusing the cached dependency builds.
      checks = forAll (pkgs: (build pkgs).checks // { build = (build pkgs).package; });

      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [ (rustOf pkgs) just cargo-audit watchexec librsvg ];
          # Use the versioned hooks in .githooks/ (pre-commit: fmt, clippy, flake eval).
          shellHook = ''
            if [ -d .git ] && [ "$(git config --get core.hooksPath)" != .githooks ]; then
              git config core.hooksPath .githooks
              echo "git hooks enabled (.githooks/)"
            fi
          '';
        };
      });

      nixosModules.default = { config, lib, pkgs, ... }:
        let
          cfg = config.services.portfolio;

          # Security headers for every response. nginx drops the server's
          # add_header lines in a location with its own, so /static/ repeats
          # them. The CSP allows only this site's own files: the scripts are
          # all files (the JSON-LD block isn't run), but the pages have an
          # inline <style> (the fonts) and style attributes (the colours on
          # /status), hence 'unsafe-inline' for styles. HSTS leaves out
          # subdomains, which may be other sites.
          securityHeaders = ''
            add_header Content-Security-Policy "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self'; font-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'" always;
            add_header Strict-Transport-Security "max-age=31536000" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header Referrer-Policy "strict-origin-when-cross-origin" always;
          '';

          # A site's name on /status: its address without the scheme, a
          # leading "www." or a path, "https://www.example.fi/" → "example.fi".
          hostOf = url: lib.head (lib.splitString "/" (lib.last (lib.splitString "://" url)));
          siteName = url: lib.removePrefix "www." (hostOf url);

          # The enabled instances of one of the other sites' modules, if the
          # host imports it.
          instancesOf = service:
            lib.filterAttrs (_: instance: instance.enable or true)
              (config.services.${service}.instances or { });

          # The other modules on this host as one site each, with the
          # long-running units of all their instances (not the one-off jobs
          # such as migrations), and the services they share. A module's site
          # is named by the address of one of its instances: one on a www.
          # address, or else one under this site's own domain (siteUrl
          # without "www."), and among those the one with the fewest parts
          # in its host ("bosco.example.fi" before "demo.bosco.example.fi"),
          # then the shortest host ("bosco.example.fi" before
          # "bosco-fr.example.fi"), then the first alphabetically.
          ownDomain = if cfg.siteUrl != null then siteName cfg.siteUrl else null;
          detectedList =
            let
              parts = u: lib.length (lib.splitString "." (hostOf u));
              len = u: lib.stringLength (hostOf u);
              fewestParts = lib.sort (a: b:
                if parts a != parts b then parts a < parts b
                else if len a != len b then len a < len b
                else hostOf a < hostOf b);
              underOwnDomain = u:
                ownDomain != null && (hostOf u == ownDomain || lib.hasSuffix ".${ownDomain}" (hostOf u));
              sites = service: url: units:
                let
                  instances = instancesOf service;
                  urls = fewestParts (lib.mapAttrsToList (_: url) instances);
                  www = lib.filter (u: lib.hasPrefix "www." (hostOf u)) urls;
                  own = lib.filter underOwnDomain urls;
                in
                lib.optional (instances != { }) {
                  name = siteName (lib.head (www ++ own ++ urls));
                  value = lib.concatLists (lib.mapAttrsToList units instances);
                };
            in
            lib.concatLists [
              (sites "bosco" (i: i.baseUrl) (name: _: [ "bosco-${name}" "bosco-${name}-worker" ]))
              (sites "tccry" (i: i.baseUrl) (name: _: [ "tccry-${name}" "tccry-${name}-worker" ]))
              (sites "taichichuan-mobi" (i: i.siteUrl) (name: _: [ "taichichuan-mobi-${name}" ]))
              # Not its admin, whose CPU would show when someone logs in
              (sites "tungtaichi" (i: i.siteUrl) (name: _: [ "tungtaichi-${name}" ]))
              (sites "taichiwayfarer" (i: i.siteUrl) (name: _: [ "taichiwayfarer-${name}" ]))
              (lib.optional (cfg.siteUrl != null) { name = siteName cfg.siteUrl; value = [ "portfolio" ]; })
            ];
          # Two modules named by the same address would keep only the first's
          # units: an assertion below tells of it.
          detectedNames = map (site: site.name) detectedList;
          detectedSites =
            lib.listToAttrs detectedList
            // lib.optionalAttrs config.services.postgresql.enable { Database = [ "postgresql" ]; }
            // lib.optionalAttrs config.services.nginx.enable { "Web server" = [ "nginx" ]; };

          statusSites = (lib.optionalAttrs cfg.status.detect detectedSites) // cfg.status.sites;

          # Whether the app listens on this host only, e.g. 127.0.0.1:3000
          loopback = address:
            lib.hasPrefix "127." address || lib.hasPrefix "[::1]:" address;
        in
        {
          options.services.portfolio = {
            enable = lib.mkEnableOption "the portfolio site";

            package = lib.mkOption {
              type = lib.types.package;
              # Built with the host's nixpkgs, not this flake's locked one, so
              # the site gets its security updates (e.g. glibc's) with the
              # rest of the host, also when the host imports this flake with
              # builtins.getFlake, where inputs can't follow the host's.
              default = (build (pkgs.extend rust-overlay.overlays.default)).package;
              defaultText = lib.literalMD "this flake's package, built with the host's nixpkgs";
              description = "The portfolio package to run.";
            };

            address = lib.mkOption {
              type = lib.types.str;
              default = "127.0.0.1:3000";
              description = ''
                Address the app listens on (behind nginx), as an IP address
                and port: the service can't look up host names. On this host
                only (127.0.0.1, [::1]), the service may talk with this host
                only.
              '';
            };

            memoryMax = lib.mkOption {
              type = lib.types.strMatching "[1-9][0-9]*[KMGT]|infinity";
              default = "256M";
              example = "infinity";
              description = ''
                The most memory the app may use (MemoryMax).
                One that needs more is killed and started again, so a fault in it can't take
                the memory of the server's other services. It uses some tens of megabytes. infinity is no limit.
              '';
            };

            logLevel = lib.mkOption {
              type = lib.types.str;
              default = "info";
              example = "warn,portfolio=info";
              description = ''
                `RUST_LOG` filter for the app. `info` logs every request
                (method, path, status, latency) but the charts' polls of
                /status.json, which `debug` adds; use `warn` if nginx's
                access log is enough.
              '';
            };

            domain = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              example = "portfolio.example.com";
              description = ''
                Domain to serve through nginx with a Let's Encrypt certificate.
                Leave null to configure the reverse proxy yourself.
              '';
            };

            status.sites = lib.mkOption {
              type = lib.types.attrsOf (lib.types.nonEmptyListOf lib.types.str);
              default = { };
              example = lib.literalExpression ''
                {
                  "Portfolio" = [ "portfolio" ];
                  "My blog" = [ "blog" "blog-worker" ];
                  "Database" = [ "postgresql" ];
                }
              '';
              description = ''
                Sites (or any other services) shown on /status and summed up
                in the footer, by name, each with the systemd units that serve
                it. Units are system services; ".service" may be left out.
                Their memory and CPU time are read from the units' cgroups, so
                every service on the host can be listed. Sites are shown, and
                take their colours, in alphabetical order, so adding one may
                change the colours of those after it. Added to the detected
                ones (see status.detect), replacing one of the same name.
              '';
            };

            status.detect = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = ''
                Show on /status, without listing them in status.sites, the
                bosco, tccry, taichichuan-mobi, tungtaichi and taichiwayfarer
                modules on this host, each as one site with all its enabled
                instances, and this site. A site is named by an address
                ("https://www.example.fi" → "example.fi"): its instance's on a
                www. address, or else one's under this site's own domain
                (siteUrl without "www."), and among those the one with the
                fewest parts in its host ("bosco.example.fi" before
                "demo.bosco.example.fi"), then the shortest host
                ("bosco.example.fi" before "bosco-fr.example.fi"), then the
                first alphabetically. PostgreSQL
                is "Database" and nginx "Web server" when they are enabled. With neither detected sites nor
                status.sites, /status only shows the host.
              '';
            };

            siteUrl = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = if cfg.domain != null then "https://${cfg.domain}" else null;
              defaultText = lib.literalExpression ''"https://''${domain}" when domain is set'';
              example = "https://portfolio.example.com";
              description = ''
                Public URL of the site (SITE_URL), used for the canonical URL,
                link previews, robots.txt and sitemap.xml.
              '';
            };
          };

          config = lib.mkIf cfg.enable (lib.mkMerge [
            {
              assertions = [
                {
                  assertion = !cfg.status.detect || lib.length detectedNames == lib.length (lib.unique detectedNames);
                  message = "services.portfolio.status.detect: two sites would both be named ${lib.concatStringsSep ", " (lib.filter (name: lib.count (n: n == name) detectedNames > 1) (lib.unique detectedNames))}: turn detect off and list the sites in status.sites.";
                }
              ] ++ lib.flatten (lib.mapAttrsToList (name: units: [
                {
                  assertion = builtins.match ".*[;=].*" name == null;
                  message = "services.portfolio.status.sites: the name \"${name}\" can't contain ';' or '='.";
                }
                {
                  assertion = lib.all (unit: builtins.match "[A-Za-z0-9@_:-][A-Za-z0-9@._:-]*" unit != null) units;
                  message = "services.portfolio.status.sites.\"${name}\": ${lib.concatStringsSep ", " units} must be systemd unit names.";
                }
              ]) statusSites);

              systemd.services.portfolio = {
                description = "Portfolio site";
                wantedBy = [ "multi-user.target" ];
                after = [ "network.target" ];
                environment = {
                  ADDR = cfg.address;
                  RUST_LOG = cfg.logLevel;
                } // lib.optionalAttrs (cfg.siteUrl != null) {
                  SITE_URL = cfg.siteUrl;
                } // lib.optionalAttrs (statusSites != { }) {
                  # Name=unit,unit;Name=unit, read by src/status.rs
                  STATUS_SITES = lib.concatStringsSep ";" (lib.mapAttrsToList
                    (name: units: "${name}=${lib.concatStringsSep "," units}") statusSites);
                };
                serviceConfig = {
                  ExecStart = lib.getExe cfg.package;
                  # The app serves ./static relative to its working directory.
                  WorkingDirectory = "${cfg.package}/share/portfolio";
                  Restart = "on-failure";

                  # Hardening. /status reads /proc and the services' cgroups
                  # under /sys/fs/cgroup, so ProtectProc and ProcSubset stay
                  # at their defaults: "invisible" or "pid" would hide them.
                  DynamicUser = true;
                  ProtectSystem = "strict";
                  ProtectHome = true;
                  PrivateTmp = true;
                  PrivateDevices = true;
                  NoNewPrivileges = true;
                  ProtectKernelTunables = true;
                  ProtectKernelModules = true;
                  ProtectControlGroups = true;
                  RestrictNamespaces = true;
                  LockPersonality = true;
                  MemoryDenyWriteExecute = true;
                  MemoryMax = cfg.memoryMax;
                  RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
                  CapabilityBoundingSet = "";
                  SystemCallFilter = [ "@system-service" "~@privileged" ];
                  SystemCallArchitectures = "native";
                  ProtectClock = true;
                  ProtectKernelLogs = true;
                  ProtectHostname = true;
                  RestrictRealtime = true;
                  RestrictSUIDSGID = true;
                  PrivateIPC = true;
                  # The files it reads in /proc and the cgroups are readable by all
                  PrivateUsers = true;
                  UMask = "0077";
                } // lib.optionalAttrs (loopback cfg.address) {
                  # It connects nowhere, and only nginx on this host connects to it
                  IPAddressDeny = "any";
                  IPAddressAllow = "localhost";
                };
              };
            }

            (lib.mkIf (cfg.domain != null) {
              services.nginx = {
                enable = true;
                recommendedProxySettings = true;
                recommendedTlsSettings = true;
                recommendedGzipSettings = true;
                recommendedOptimisation = true;

                virtualHosts.${cfg.domain} = {
                  enableACME = true;
                  forceSSL = true;
                  extraConfig = securityHeaders;

                  locations."/".proxyPass = "http://${cfg.address}";
                  # The charts poll it every 5 seconds while a page is open:
                  # a line each in the access log would be one log of the
                  # visitor's every moment on the site.
                  locations."= /status.json" = {
                    proxyPass = "http://${cfg.address}";
                    extraConfig = "access_log off;";
                  };

                  # nginx serves static files straight from the Nix store.
                  # Same policy as the app: the current version's URL
                  # (?v=<its content hash>) is cached forever, anything else,
                  # an old or made-up hash too, must be revalidated.
                  # ETag/Last-Modified are off because every file in the Nix
                  # store has the same mtime, so they can't detect changes.
                  locations."/static/" = {
                    alias = "${cfg.package}/share/portfolio/static/";
                    extraConfig = ''
                      etag off;
                      if_modified_since off;
                      add_header Cache-Control $portfolio_static_cache_control;
                    '' + securityHeaders;
                  };
                };

                # The map's keys, path and hash, are up to 64 characters (the
                # fonts), longer than the default buckets hold: nginx wouldn't
                # start.
                mapHashBucketSize = lib.mkDefault 128;

                appendHttpConfig = ''
                  map "$uri:$arg_v" $portfolio_static_cache_control {
                    default "no-cache";
                    include ${cfg.package}/share/portfolio/nginx-cache.map;
                  }
                '';
              };

              networking.firewall.allowedTCPPorts = [ 80 443 ];
            })
          ]);
        };
    };
}
