{ ... }:
{
	# sippy-cup (github:canavan-a/sippy-cup) on the matrix box, behind the
	# Super Matrix relay on this same machine (modules/supermatrix.nix).
	# What the apps reach is a Super Matrix bridge to the relay "matrix", with
	# sippy on ports the bridges don't own. VoIP.ms's call audio is direct:
	# through a bridge sippy can't send first, and a call where VoIP.ms waits
	# for that is silent.
	#
	#   app + API   HTTPS route sippy.<domain>      -> 127.0.0.1:8090
	#   app audio   public UDP 10200                -> 127.0.0.1:20200
	#   VoIP.ms     UDP 10000-10018, sippy itself (no bridge may use these)
	#   (TURN)      public TCP 5349, Terminate TLS  -> 127.0.0.1:15349
	#
	# SUPERMATRIX_PUBLIC_PORTS must allow 10200 (and 5349), and the EC2
	# security group must open those and 10000-10018 (UDP; TCP for 5349).
	# SIP goes straight out to VoIP.ms over TLS: nothing to open for it.
	#
	# Secrets, put on the box once (never in this repo):
	#   sudo install -Dm600 /dev/stdin /etc/sippycup/root-password   # the app sign-in
	#   sudo install -Dm600 /dev/stdin /etc/sippycup/sip-password    # the sub account's SIP password
	#   /etc/sippycup/sip-password-florida (same way)
	#   /etc/sippycup/voipms-api-user, voipms-api-password, webhook-secret (same way)
	services.sippycup = {
		enable = true;
		rootPasswordFile = "/etc/sippycup/root-password";
		sip = {
			name = "New York";
			server = "newyork3.voip.ms";
			user = "592487_monkey";
			did = "+15185953475";
			passwordFile = "/etc/sippycup/sip-password";
			# Encrypted SIP Traffic is on for the sub account: TLS + SRTP.
			transport = "tls";
		};
		# Same POP and TLS as above; its sub account has Encrypted SIP on too.
		extraLines = [
			{
				name = "Florida";
				user = "592487_florida";
				did = "+17864653840";
				passwordFile = "/etc/sippycup/sip-password-florida";
			}
		];
		media = {
			publicIP = "13.184.85.196";
			stun = "none"; # the public address is known; a STUN one would be wrong here
			webrtcPort = 20200;
			webrtcPublicPort = 10200;
			rtpPorts = "10000-10018"; # opened below
			# TURN, for apps on networks that block UDP: needs a DNS name on a
			# Super Matrix domain for the TLS bridge. Then:
			#   turn.host = "turn.<domain>";
			#   turn.listenPort = 15349;
		};
		# Picture messages (MMS): the VoIP.ms REST API (allow 13.184.85.196 in
		# the portal's API settings) and the DID's webhook, whose URL ends in
		# the webhook secret. All three files live only on the box.
		voipms = {
			apiUserFile = "/etc/sippycup/voipms-api-user";
			apiPasswordFile = "/etc/sippycup/voipms-api-password";
			webhookSecretFile = "/etc/sippycup/webhook-secret";
		};
		openFirewall = false; # Super Matrix owns the apps' public ports
	};
	# Stay up while a rebuild compiles, then restart (as in supermatrix.nix).
	systemd.services.sippycup.stopIfChanged = false;
	networking.firewall.allowedUDPPortRanges = [ { from = 10000; to = 10018; } ]; # media.rtpPorts
}
