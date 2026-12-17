{ lib }:
let
  inherit (lib) mkOption types;
  options = {
    host = mkOption {
      type = types.str;
      description = "Additional lowercase DNS hostname served by this route.";
    };
    mode = mkOption {
      type = types.enum [ "copy" "proxy" "redirect" ];
      default = "copy";
      description = ''
        How the alias virtual host is generated from its primary route host:
        `copy` copies the primary host's effective `extraConfig`; `proxy`
        reverse-proxies directly to the route's loopback port; `redirect`
        redirects to the primary host with HTTP 308.
      '';
    };
    extraConfig = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Explicit Caddy extraConfig for the alias; overrides the selected mode's config.";
    };
  };
in
{
  inherit options;
  type = types.coercedTo types.str (host: { inherit host; }) (types.submodule { inherit options; });
}
