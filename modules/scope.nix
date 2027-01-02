{ config, pkgs, lib, ... }:
{
	# Scope's server: an AWS Lightsail instance named "scope" (us-east-2, the
	# $12 plan: 2 GB, 3 TB a month), static IP 3.132.105.114.
	#
	# Doesn't use serverBase, for matrix.nix's reasons: Mullvad would route the
	# game's replies out through the VPN, systemd-boot doesn't fit this machine,
	# and the desktop tooling is too much for a 2 GB box.
	#
	# Deploy from the desktop (builds there, copies the closure over):
	#   NIX_SSHOPTS="-i ~/.ssh/nixos-key.pem" nixos-rebuild switch \
	#     --flake /etc/nixos#scope --target-host admin@3.132.105.114 --sudo
	# Log in with ~/run/scope.sh.
	imports = [ ./nix-helpers.nix ./scope-redirect.nix ];

	nix.settings = {
		experimental-features = [ "nix-command" "flakes" ];
		trusted-users = [ "root" "@wheel" ]; # takes what the desktop built
	};
	nix.gc = {
		automatic = true;
		dates = "weekly";
		options = "--delete-older-than 14d";
	};

	networking.hostName = "scope";
	time.timeZone = "America/New_York";

	# Key-only SSH.
	services.openssh = {
		enable = true;
		settings = {
			PasswordAuthentication = false;
			KbdInteractiveAuthentication = false;
			PermitRootLogin = "no";
		};
	};
	users.mutableUsers = false;
	users.users.admin = {
		isNormalUser = true;
		extraGroups = [ "wheel" ];
		openssh.authorizedKeys.keys = [ "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQCgsN/1R8ejvua2hCH1etp0mnQltmEKwML/CIMTlSs6Yl7CGH7krFI6WRqUMA2XL/dcuqiwG2MAfEXvkhjyNFqZK7DZmNbBHt9QXb9q9feP1IOq4XKnXm+ppNk3E2P3maPAIB/6X6K1zW/dle8QWKwIqijat2Dx8DGmB670EFzpmofXT3C6zZR/L2SDFuObGIF/qwlxMLKZfUiTCYCqnHoVw05b/RHKeol+NxgcuspRIsI6WFvczvAcBOCL+F+mccYxaUPL5q0UtKoAJDrX+tibyCrI2YRTU3d4N6o2aCeRK0fQBKZ9rPLES3nhNv/JWkJJJGyl+KZGeK2Yc5V0baet" ];
	};
	# admin has no password (key-only), so sudo can't ask for one.
	security.sudo.wheelNeedsPassword = false;

	# Networking. Lightsail has a firewall of its own, which must match:
	#   22/tcp     SSH
	#   30000/udp  the game (WebRTC, every player on the one port), straight to
	#              players. The server finds its public address by STUN.
	# The page, the game's WebSocket (8200, 8201) and accounts (8203) listen on
	# 127.0.0.1 only: Super Matrix reaches them through the relay, which dials
	# out and needs nothing open.
	networking.useDHCP = lib.mkDefault true;
	networking.firewall = {
		enable = true;
		allowedTCPPorts = [ 22 ];
		allowedUDPPorts = [ 30000 ];
	};
	# Room for bursts of UDP (the game's, and the relay's QUIC), and BBR for the relay's TCP.
	boot.kernelModules = [ "tcp_bbr" ];
	boot.kernel.sysctl = {
		"net.core.rmem_max" = 7500000;
		"net.core.wmem_max" = 7500000;
		"net.core.default_qdisc" = "fq";
		"net.ipv4.tcp_congestion_control" = "bbr";
	};

	# Super Matrix relay. Add it in the app, which shows its token (smr_…)
	# once; put that on the box, and start it:
	#   sudo install -Dm600 /dev/stdin /etc/supermatrix/relay-token
	#   sudo systemctl start supermatrix-relay
	services.supermatrix-relay = {
		enable = true;
		serverUrl = "https://aidan.supermatrix.io";
		tokenFile = "/etc/supermatrix/relay-token";
	};

	# The game, at scope.lunargen.com. Super Matrix sends that address to
	# 127.0.0.1:8200, which passes on what's for the game server and accounts.
	# What runs is a bundle the scope repo's `make deploy` copies here and
	# switches the "scope" profile to (that repo is private; this one isn't).
	#
	# Accounts mail their sign-in codes with the SCOPE_SMTP_… settings in
	# /etc/scope/smtp.env (root only, put there by hand).
	users.users.scope = {
		isSystemUser = true;
		group = "scope";
	};
	users.groups.scope = { };
	systemd.services = let
		live = "/nix/var/nix/profiles/scope";
		service = description: exec: extra: {
			inherit description;
			wantedBy = [ "multi-user.target" ];
			after = [ "network-online.target" ];
			wants = [ "network-online.target" ];
			unitConfig.ConditionPathExists = live; # nothing deployed yet: not started
			serviceConfig = {
				ExecStart = exec;
				User = "scope";
				Group = "scope";
				StateDirectory = "scope";
				StateDirectoryMode = "0700";
				Restart = "always";
				RestartSec = 2;
				NoNewPrivileges = true;
				ProtectSystem = "strict";
				ProtectHome = true;
				PrivateTmp = true;
				PrivateDevices = true;
				ProtectKernelTunables = true;
				ProtectKernelModules = true;
				ProtectControlGroups = true;
				RestrictSUIDSGID = true;
				LockPersonality = true;
			} // extra;
		};
	in {
		# No token yet: the relay's not started, rather than failing over and over.
		supermatrix-relay.unitConfig.ConditionPathExists = "/etc/supermatrix/relay-token";

		scope-game = service "Scope: the game server"
			"${live}/bin/scope-server --models ${live}/share/assets/models --arenas ${live}/share/engine/arenas --phrases ${live}/share/engine/phrases.txt --reports /var/lib/scope/reports"
			{ ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p /var/lib/scope/reports"; };
		scope-accounts = service "Scope: accounts"
			"${live}/bin/scope-accounts -addr 127.0.0.1:8203 -data /var/lib/scope"
			{ EnvironmentFile = "-/etc/scope/smtp.env"; };
		# The admin page only at the admin address, which has Super Matrix's sign-in in front of it.
		scope-web = service "Scope: the web server"
			"${live}/bin/scope-web -addr 127.0.0.1:8200 -static ${live}/share/web -game http://127.0.0.1:8201 -accounts http://127.0.0.1:8203 -admin-hosts game-admin.lunargen.net"
			{ };
	};

	# The old address, game.lunargen.net, sends everyone on to the new one (the
	# same page there). Super Matrix sends that address to 127.0.0.1:8210.
	services.scope-redirect = {
		enable = true;
		to = "https://scope.lunargen.com";
	};

	environment.systemPackages = with pkgs; [ git gh htop sqlite curl ];

	# git signs in to github.com with gh: `gh auth login` once (as admin), and private repos work.
	programs.git = {
		enable = true;
		config.credential."https://github.com".helper = "!${pkgs.gh}/bin/gh auth git-credential";
	};

	system.stateVersion = "26.11";
}
