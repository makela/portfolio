# Example NixOS host configuration using the portfolio module.
#
# In the server's flake:
#   inputs.portfolio.url = "github:makela/portfolio";
#   ...
#   nixosConfigurations.myserver = nixpkgs.lib.nixosSystem {
#     specialArgs = { inherit inputs; };
#     modules = [ ./configuration.nix ./portfolio.nix ];   # this file as portfolio.nix
#   };
{ inputs, ... }:
{
  imports = [ inputs.portfolio.nixosModules.default ];

  services.portfolio = {
    enable = true;
    domain = "example.com"; # nginx + Let's Encrypt for this domain

    # Public URL for the canonical link, link previews, robots.txt and the
    # sitemap. Defaults to "https://<domain>", here "https://example.com".
    # siteUrl = "https://example.com";

    # Address the app listens on; passed to the app as ADDR, and nginx
    # proxies to it automatically. Defaults to "127.0.0.1:3000".
    # Change the port if 3000 is taken, e.g. by another site on this host.
    # Keep it on 127.0.0.1 so the app is only reachable through nginx.
    address = "127.0.0.1:3001";

    # RUST_LOG filter. The default "info" logs every request (method, path,
    # status, latency; the charts' polls of /status.json only with "debug")
    # to the journal: `journalctl -u portfolio`. nginx keeps
    # its own access log too, so "warn" is enough if you don't need both.
    # logLevel = "warn";

    # Sites on this host, shown on /status (memory, CPU, uptime) and summed
    # up in the footer. Found by themselves: the instances of the bosco,
    # tccry, taichichuan-mobi, tungtaichi and taichiwayfarer modules and this
    # site, named by their addresses, and PostgreSQL ("Database") and nginx
    # ("Web server"). Add others here, each with the systemd units that serve it.
    status.sites = {
      "My blog" = [ "blog" "blog-admin" ];
    };
    # status.detect = false; # show only status.sites
  };

  # Optional: send www.example.com to example.com, so search engines see one
  # address (needs a DNS record for www.example.com pointing to this host).
  # services.nginx.virtualHosts."www.example.com" = {
  #   enableACME = true;
  #   forceSSL = true;
  #   globalRedirect = "example.com";
  # };

  # Required once per host for Let's Encrypt certificates.
  security.acme = {
    acceptTerms = true;
    defaults.email = "you@example.com";
  };
}
