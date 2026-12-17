{ config, lib, options, ... }:
let
  inherit (lib) mkDefault mkIf mkOption types;
  cfg = config.machineBase.ingress;
  active = cfg.routes != { };
  hasSecrets = options.sops.defaultSopsFile.isDefined && builtins.pathExists config.sops.defaultSopsFile;
  certName = "lxc-apps";
  secretName = "cloudflare-dns-token";
  tokenPath = config.sops.secrets.${secretName}.path;
  aliasLib = import ../lib/ingress-alias.nix { inherit lib; };
  isLabel = name: builtins.match "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?" name != null;
  isHostname = host:
    lib.all isLabel (lib.splitString "." host) && builtins.stringLength host <= 253;
  hostname = label: "${label}.${cfg.domain}";
  routeHosts = map hostname (lib.attrNames cfg.routes);
  validAliases = lib.filter (alias: builtins.hasAttr alias.route cfg.routes) cfg.aliases;
  allAliasHosts = map (alias: alias.host) cfg.aliases;
  allHostCandidates = routeHosts ++ allAliasHosts;
  hosts = lib.unique (routeHosts ++ map (alias: alias.host) validAliases);
  aliasVhost = alias:
    let
      primaryHost = hostname alias.route;
      primary = config.services.caddy.virtualHosts.${primaryHost};
      defaultExtraConfig =
        if alias.mode == "proxy" then
          "reverse_proxy 127.0.0.1:${toString cfg.routes.${alias.route}}\n"
        else if alias.mode == "redirect" then
          "redir https://${primaryHost}{uri} 308\n"
        else
          primary.extraConfig;
    in
    {
      inherit (primary) useACMEHost logFormat;
      extraConfig = if alias.extraConfig != null then alias.extraConfig else defaultExtraConfig;
    };
in
{
  options.machineBase.ingress = {
    domain = mkOption {
      type = types.str;
      default = "";
      description = "DNS suffix for Caddy hostnames.";
    };
    routes = mkOption {
      type = types.attrsOf types.port;
      default = { };
      description = "DNS labels mapped to HTTP ports on guest loopback. Managed containers add their routes here too.";
    };
    aliases = mkOption {
      type = types.listOf (types.submodule {
        options = aliasLib.options // {
          route = mkOption {
            type = types.str;
            description = "Existing route label in machineBase.ingress.routes.";
          };
        };
      });
      default = [ ];
      description = ''
        Additional Caddy hostnames for existing ingress routes. The certificate
        for lxc-apps automatically includes all route and alias hostnames.
        Managed container apps normally declare aliases through proxy.aliases
        instead of setting this directly.
      '';
    };
  };

  config = mkIf active (lib.mkMerge [
    {
      assertions = [
        {
          assertion = lib.all isLabel (lib.splitString "." cfg.domain)
            && lib.all isLabel (lib.attrNames cfg.routes)
            && lib.all (host: builtins.stringLength host <= 253) routeHosts;
          message = "Caddy requires a valid lowercase machineBase.ingress.domain and valid route labels.";
        }
        {
          assertion = lib.all isHostname allAliasHosts;
          message = "Ingress alias hosts must be valid lowercase DNS hostnames no longer than 253 characters.";
        }
        {
          assertion = lib.all (alias: builtins.hasAttr alias.route cfg.routes) cfg.aliases;
          message = "Each ingress alias must refer to an existing route in machineBase.ingress.routes.";
        }
        {
          assertion = lib.length (lib.unique allHostCandidates) == lib.length allHostCandidates;
          message = "Ingress route and alias hostnames must be distinct.";
        }
        {
          assertion = lib.all (port: !(builtins.elem port [ 0 80 443 ])) (lib.attrValues cfg.routes);
          message = "Caddy upstream ports cannot be 0, 80 or 443.";
        }
        {
          assertion = hasSecrets;
          message = "HTTPS ingress requires an encrypted guest secrets.yaml with a top-level cloudflare_dns_token. Add the file to Git so the flake can see it and set sops.defaultSopsFile to it.";
        }
      ];
    }
    (mkIf hasSecrets {
      networking.firewall.allowedTCPPorts = [ 80 443 ];
      sops.secrets.${secretName} = {
        key = "cloudflare_dns_token";
        mode = "0400";
      };
      security.acme = {
        acceptTerms = true;
        certs.${certName} = {
          domain = builtins.head hosts;
          extraDomainNames = builtins.tail hosts;
          dnsProvider = "cloudflare";
          credentialFiles.CLOUDFLARE_DNS_API_TOKEN_FILE = tokenPath;
        };
      };
      services.caddy = {
        enable = true;
        globalConfig = ''
          servers {
            protocols h1 h2
          }
        '';
        virtualHosts =
          lib.mapAttrs' (label: port: lib.nameValuePair (hostname label) {
            useACMEHost = certName;
            logFormat = mkDefault ''
              output stderr
              format filter {
                wrap json
                fields {
                  request>uri regexp `[?].*$` ""
                  request>headers delete
                  resp_headers delete
                }
              }
            '';
            extraConfig = ''
              reverse_proxy 127.0.0.1:${toString port}
            '';
          }) cfg.routes
          // lib.listToAttrs (map (alias: lib.nameValuePair alias.host (aliasVhost alias)) validAliases);
      };
    })
  ]);
}
