{ config, lib, ... }:
let
	cfg = config.services.scope-redirect;
in
{
	# Sends every visitor to the same path at another address: for a site that's
	# moved. Loopback only, for Super Matrix's relay to reach.
	options.services.scope-redirect = {
		enable = lib.mkEnableOption "a redirect from an old address to a new one";
		to = lib.mkOption {
			type = lib.types.strMatching "https?://[^/]+";
			example = "https://scope.lunargen.com";
			description = "Where to send visitors (no slash at the end: the path they came to is added).";
		};
		port = lib.mkOption {
			type = lib.types.port;
			default = 8210;
			description = "The port on 127.0.0.1 it listens on.";
		};
	};

	config = lib.mkIf cfg.enable {
		services.nginx = {
			enable = true;
			virtualHosts.scope-redirect = {
				default = true;
				listen = [ { addr = "127.0.0.1"; port = cfg.port; } ];
				# 302, not 301: browsers keep a 301 for good, and this could be undone.
				# No caching, so a browser with the old page's service worker asks again.
				extraConfig = ''
					add_header Cache-Control "no-store" always;
					return 302 ${cfg.to}$request_uri;
				'';
			};
		};
	};
}
