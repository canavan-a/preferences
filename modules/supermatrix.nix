{ ... }:
{
	# Super Matrix on the matrix host. DNS (grey cloud / DNS only, not
	# proxied): aidan.supermatrix.io A 13.184.85.196, plus an A record per
	# domain added in the app (*.example.com or an exact host) to the same IP.
	#
	# The root password (the app login), put on the box once:
	#   sudo install -D -m 600 /dev/stdin /etc/supermatrix/root-password
	# It's read via LoadCredential, so it never enters the Nix store.
	services.supermatrix = {
		enable = true;
		adminHost = "aidan.supermatrix.io";
		acmeEmail = "aidan@lunargen.com";
		# Real Let's Encrypt certs (staging was only for the first run). To go
		# back to staging, set true, `sudo rm -rf /var/lib/supermatrix/data/certs`
		# and rebuild.
		acmeStaging = false;
		rootPasswordFile = "/etc/supermatrix/root-password";
		# SMTP for email-code sign-in, put on the box once:
		#   sudo install -D -m 600 /dev/stdin /etc/supermatrix/env
		# with SUPERMATRIX_SMTP_HOST/_PORT/_EMAIL/_APP_PASSWORD lines.
		environmentFile = "/etc/supermatrix/env";
		# Ports public bridges may use (opened in the firewall too; the EC2
		# security group must match). For sippy-cup (modules/sippycup.nix):
		# app audio 10200, TURN 5349. Not 10000-10018: sippy listens there itself.
		publicBridges.ports = [ 10200 5349 ];
	};

	# Keep the old server up while a rebuild compiles the new one (minutes on
	# this box), then restart it at the end, rather than stop it first.
	systemd.services.supermatrix.stopIfChanged = false;

	# A relay on the server's own box, for services that run here (sippy-cup):
	# bridges to it reach 127.0.0.1 with no hop off the machine. Pinned to
	# QUIC so call audio never rides inside TCP. Add the relay in the app,
	# then put its token (smr_…) on the box once:
	#   sudo install -Dm600 /dev/stdin /etc/supermatrix/relay-token
	services.supermatrix-relay = {
		enable = true;
		serverUrl = "https://aidan.supermatrix.io";
		transport = "quic";
		tokenFile = "/etc/supermatrix/relay-token";
	};
}
