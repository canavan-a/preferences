{ config, pkgs, lib, ... }:
{
	# This is the old stealth-operation box (hardware-configuration-superchat.nix
	# is its generated hardware config). It was installed with legacy BIOS GRUB
	# on the NVMe disk and has no EFI partition, while common.nix assumes
	# systemd-boot on EFI like every other host, so boot the way it was
	# installed.
	boot.loader.systemd-boot.enable = lib.mkForce false;
	boot.loader.efi.canTouchEfiVariables = lib.mkForce false;
	boot.loader.grub = {
		enable = true;
		device = "/dev/nvme0n1";
	};

	# Installed at 26.05 (common.nix says 25.11 for the older hosts).
	system.stateVersion = lib.mkForce "26.05";

	# Logins: the box's existing `nixos` user (from common.nix, password SSH,
	# wheel) is unchanged. Users are mutable, so its current password carries
	# over and the rebuild can't lock anyone out.

	services.superchat = {
		enable = true;
		# Loopback only.
		listenAddr = "127.0.0.1:8080";
		publicOrigin = "https://chat.superbadger.io";
		# Play's app signing key SHA-256 (Play Console → App integrity → App
		# signing), so invite links open the Google Play build directly.
		androidCertSha256 = [
			"43:DE:46:B6:30:53:13:CF:9A:A0:A1:F0:E7:FB:8C:50:C7:13:5B:7E:8C:CA:46:8D:FA:98:0B:DA:77:59:6A:93"
		];
		# The iOS app (Team ID.bundle ID), served in
		# /.well-known/apple-app-site-association so invite links open the
		# iPhone app directly.
		appleAppIds = [ "4W9H62B6C2.com.superchatapp" ];
		web.enable = true;
		web.listenAddr = "127.0.0.1:8081";
		# FCM wake-ups for the Google Play build of the app: the Firebase
		# service account key (Firebase console → Project settings → Service
		# accounts → Generate new private key), put on the box once with
		# `sudo install -D -m 600 -o root <key>.json /etc/superchat/fcm.json`.
		# Not in the Nix store; the service reads it via LoadCredential.
		fcmCredentialsFile = "/etc/superchat/fcm.json";
	};

	services.superatlas = {
		enable = true;
		# Loopback only, next to Super Chat's 8080/8081; the Super Matrix
		# relay publishes it as superatlas.lunargen.com. The web client is
		# served from the same port, at /.
		listenAddr = "127.0.0.1:8090";
		publicOrigin = "https://superatlas.lunargen.com";
		# Signing key SHA-256s, so invite links open the app directly: the
		# release key (sideload builds; super-atlas/release/gen-keystore.sh
		# prints it), and once the first bundle is uploaded, Play's app signing
		# key (Play Console → App integrity → App signing). The other three
		# are the ones Play Console's generated assetlinks.json lists.
		androidCertSha256 = [
			"C7:B6:A9:20:2F:A5:17:1F:6D:5D:DE:7A:0F:35:BD:22:3B:90:1B:62:D7:7A:59:75:2D:EB:A8:F4:AE:FD:B5:AC"
			"37:5D:A7:AC:3B:48:5C:0D:7D:AC:EF:D5:8A:30:56:37:7C:75:4E:23:54:4D:9A:D8:86:29:B3:70:6E:3A:EA:5D"
			"23:AC:43:3A:25:84:A6:E7:F4:64:02:94:DA:69:A6:A7:8A:E4:C1:70:BE:EE:C4:39:82:1D:92:7E:A5:54:C5:C9"
			"3A:E8:5B:80:BA:A2:02:24:86:1A:51:BF:70:F0:EF:B8:13:43:85:55:1D:AA:5A:1E:B0:F2:2E:2E:4D:59:71:67"
		];
		web.enable = true;
		# The Gmail account sign-in codes are sent from, put on the box once:
		#   sudo install -D -m 600 -o root /dev/stdin /etc/superatlas/env <<EOF
		#   SUPERATLAS_SMTP_EMAIL=...
		#   SUPERATLAS_SMTP_APP_PASSWORD=...
		#   EOF
		# The service won't start until this file exists.
		environmentFile = "/etc/superatlas/env";
		# Google Play build notifications (Firebase service account key),
		# put on the box once with
		# `sudo install -D -m 600 -o root <key>.json /etc/superatlas/fcm.json`
		# (the service won't start until it exists).
		fcmCredentialsFile = "/etc/superatlas/fcm.json";
		# App store review sign-in: this email always takes this code, isn't
		# emailed, and needs no `superatlas-admin allow`.
		reviewAccount = {
			email = "tester@lunargen.com";
			code = "222222";
		};
	};

	services.superpages = {
		enable = true;
		# Loopback only, next to Super Chat's 8080/8081 and Super Atlas's
		# 8090. The web app is served from the same port, at /, with the API
		# under /v1. Published as pages.superbadger.io by the Super Matrix
		# relay below (add it as a service in the app). The edge passes the
		# client's IP in X-Forwarded-For, which trustProxy (default on) uses
		# for the email rate limits.
		listenAddr = "127.0.0.1:8100";
		publicOrigin = "https://pages.superbadger.io";
		web.enable = true;
		# The Zoho account sign-in codes are sent from, and the pre-release
		# invite code a new account needs before one is emailed (existing
		# accounts don't; remove the line to open sign-ups). Put on the box
		# once:
		#   sudo install -D -m 600 -o root /dev/stdin /etc/superpages/env <<EOF
		#   SUPERPAGES_SMTP_HOST=smtp.zoho.com
		#   SUPERPAGES_SMTP_EMAIL=...
		#   SUPERPAGES_SMTP_APP_PASSWORD=...
		#   SUPERPAGES_PRERELEASE_CODE=...
		#   EOF
		# The service won't start until this file exists.
		environmentFile = "/etc/superpages/env";
		# Once super-pages/release/gen-keystore.sh has made the release key,
		# add its SHA-256 here so share links open the sideloaded app.
		androidCertSha256 = [ ];
	};

	services.supercalendar = {
		enable = true;
		# Loopback only, next to Super Chat's 8080/8081, Super Atlas's 8090
		# and Super Pages's 8100. Published as supercalendar.lunargen.com by
		# the Super Matrix relay below (add it as a service in the app); the
		# app's release builds are made for that address
		# (super-calendar/release/app.env). The edge passes the client's IP in
		# X-Forwarded-For, which trustProxy (default on) uses for rate limits.
		listenAddr = "127.0.0.1:8110";
		# The Gmail account sign-in codes and calendar invites are sent from,
		# and the invite code a new account needs (remove that line to open
		# sign-ups up to the account cap). Put on the box once:
		#   sudo install -D -m 600 -o root /dev/stdin /etc/supercalendar/env <<EOF
		#   SUPERCALENDAR_SMTP_EMAIL=...
		#   SUPERCALENDAR_SMTP_APP_PASSWORD=...
		#   SUPERCALENDAR_INVITE_CODE=...
		#   EOF
		# The service won't start until this file exists.
		environmentFile = "/etc/supercalendar/env";
	};

	services.superpush = {
		enable = true;
		# Loopback only, next to Super Chat's 8080/8081, Super Atlas's 8090,
		# Super Pages's 8100 and Super Calendar's 8110. Published by the Super
		# Matrix relay below: add it as an HTTP service in the app with auth
		# Public (phones and senders bring their own keys). Phones stay
		# connected over a WebSocket on the same port, so nothing else is
		# needed.
		listenAddr = "127.0.0.1:8095";
		# The master password (8 characters or more), the only thing that can
		# make topics and profiles. Put on the box once:
		#   sudo install -D -m 600 -o root /dev/stdin /etc/superpush/root-password
		# The service won't start until this file exists.
		rootPasswordFile = "/etc/superpush/root-password";
	};

	# The Super Chat music bot (github:canavan-a/music-bot-super-chat): tag it
	# in a chat with `play <YouTube, SoundCloud or Spotify link, or a search>`
	# and it plays in that chat's voice. It talks to chat.superbadger.io like
	# any client, so it needs no ports. Its admin password (for `login` in
	# chat), put on the box once:
	#   sudo install -D -m 600 -o root /dev/stdin /etc/music-bot/password
	# The first start makes its account (the recovery phrase is written to
	# /var/lib/music-bot/init-output.txt). Then add it to a chat with
	# `music-bot join <invite link>` on the box, or from a chat it's in:
	# `login <password>`, then `join <invite link>`.
	services.music-bot = {
		enable = true;
		passwordFile = "/etc/music-bot/password";
		# Leave a chat's voice after this long with nobody else in it, or with
		# nothing playing or queued.
		idle = "30s";
	};

	# Scope (github:canavan-a/scope) game traffic: WebRTC data channels
	# straight to this box, not through Super Matrix (which only carries the
	# page, sign-in and connection setup). The game server puts every
	# connection on this one UDP port. Players on the internet come in
	# through the router's forward of the same port to this box (and get
	# through without one from most networks); players on the LAN reach it
	# directly, which needs the port open here.
	networking.firewall.allowedUDPPorts = [ 30000 ];

	# Super Matrix relay, as on neo. It dials out to the server, so it needs
	# no open ports; which services it forwards is set in the app. Add this
	# box as its own relay in the app and put its token (smr_…) here, out of
	# the store:
	#   sudo install -Dm600 /dev/stdin /etc/supermatrix/relay-token
	services.supermatrix-relay = {
		enable = true;
		serverUrl = "https://aidan.supermatrix.io";
		tokenFile = "/etc/supermatrix/relay-token";
		# The Nix agent, so Super Matrix can build and run Nix services here.
		nixServices.enable = true;
	};
}
