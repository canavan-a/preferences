{ config, pkgs, lib, ... }:
{
	users.users."badger" = {
		isNormalUser = true;
		description = "badger";
		extraGroups = [ "networkmanager" "wheel" ];
		packages = with pkgs; [];
	};

	services.superbadger = {
		enable = true;
		mullvad.enable = true;
		# block everything off-tunnel, but keep the LAN reachable
		mullvad.lockdown = true;
		mullvad.allowLan = true;
		web.enable = true;
		# Per-reply output cap (plugin default 8192). Thinking tokens count
		# against it: a compaction summary of a ~167K session on the 35B used
		# all 8192 on reasoning and failed. 24K leaves room to think and still
		# write the summary; compaction starts ~16K tokens earlier in return.
		opencode.plugin.options.maxOutput = 24576;
	};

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

	# Run the relay outside the Mullvad tunnel (Mullvad's split tunneling):
	# through the tunnel every connection to it took a detour via the
	# Mullvad exit and was slow. Excluded processes still get out with
	# lockdown mode on.
	#
	# Joining Mullvad's net_cls cgroup takes root. The setuid wrapper can't
	# do it here: DynamicUser forces RestrictSUIDSGID, a seccomp filter, and
	# systemd sets NoNewPrivileges to apply that to a non-root service. So
	# "!" starts the command as root (the rest of the sandbox still applies),
	# mullvad-exclude joins the cgroup, and setpriv drops to the dynamic user
	# before the relay runs, keeping only the supermatrix-nix group (the Nix
	# agent's socket; --clear-groups would drop it). ProtectControlGroups and
	# ProtectKernelTunables would both leave /sys/fs/cgroup read-only.
	systemd.services.supermatrix-relay = {
		after = [ "mullvad-daemon.service" ];
		wants = [ "mullvad-daemon.service" ];
		serviceConfig = {
			ExecStart = lib.mkForce "!${pkgs.mullvad}/bin/mullvad-exclude ${pkgs.util-linux}/bin/setpriv --reuid=supermatrix-relay --regid=supermatrix-relay --groups=supermatrix-nix /var/lib/supermatrix-relay/bin/supermatrix-relay";
			# For setpriv's switch to the relay's user; dropped as it switches.
			CapabilityBoundingSet = lib.mkForce [ "CAP_SETUID" "CAP_SETGID" ];
			ProtectControlGroups = lib.mkForce false;
			ProtectKernelTunables = lib.mkForce false;
		};
	};

	# Keep the relay connected whatever Mullvad does. Restart=always (in the
	# relay module) only covers the process dying; when the tunnel comes up,
	# drops or changes relay, the relay can stay running with its upstream
	# connection gone and never dial back (seen on 2026-12-16). So:
	#  - supermatrix-relay-check restarts it when it has no established
	#    connection to port 443 off-box, or when it has fallen out of
	#    Mullvad's split-tunnel exclusions. Run every 30s by a timer, it
	#    restarts only after two misses in a row; run with "now" by the
	#    watcher below, it restarts on the first miss.
	#  - supermatrix-relay-mullvad-watch follows `mullvad status listen` and
	#    runs the check ~10s after the tunnel settles as Connected or
	#    Disconnected, so recovery takes seconds, not a minute.
	# Neither depends on mullvad-daemon running: with the daemon down the
	# exclusion test is skipped and the connection test still runs. The relay
	# is never stopped when Mullvad stops (no partOf/bindsTo on the daemon).
	systemd.services.supermatrix-relay-check = let
		check = pkgs.writeShellScript "supermatrix-relay-check" ''
			PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.gawk pkgs.iproute2 pkgs.systemd pkgs.mullvad ]}
			state=/run/supermatrix-relay-check/misses
			systemctl is-active -q supermatrix-relay || exit 0   # stopped or restarting: not ours to fix
			pid=$(systemctl show -p MainPID --value supermatrix-relay)
			[ "''${pid:-0}" -gt 0 ] || exit 0
			# Give a freshly started relay 45s to dial in.
			started=$(systemctl show -p ActiveEnterTimestampMonotonic --value supermatrix-relay)
			now=$(awk '{printf "%d", $1 * 1000000}' /proc/uptime)
			[ $(( (now - started) / 1000000 )) -ge 45 ] || exit 0

			problem=""
			if ! ss -tnpH state established '( dport = :443 )' | grep -v '127\.0\.0\.1\|\[::1\]' | grep -q "pid=$pid,"; then
				problem="no upstream connection"
			elif list=$(mullvad split-tunnel list 2>/dev/null) && ! printf '%s\n' "$list" | grep -qx "$pid"; then
				problem="not excluded from the Mullvad tunnel"
			fi

			if [ -z "$problem" ]; then echo 0 > "$state"; exit 0; fi
			misses=$(( $(cat "$state" 2>/dev/null || echo 0) + 1 ))
			echo "$misses" > "$state"
			if [ "''${1:-}" = now ] || [ "$misses" -ge 2 ]; then
				echo "supermatrix-relay: $problem (miss $misses), restarting"
				echo 0 > "$state"
				systemctl restart supermatrix-relay
			else
				echo "supermatrix-relay: $problem (miss $misses), checking again next run"
			fi
		'';
	in {
		description = "Restart supermatrix-relay if it lost its upstream or its Mullvad exclusion";
		serviceConfig = {
			Type = "oneshot";
			ExecStart = "${check}";
			RuntimeDirectory = "supermatrix-relay-check";
			RuntimeDirectoryPreserve = true;
		};
	};
	systemd.services."supermatrix-relay-check-now" = {
		description = "supermatrix-relay check, restarting on the first miss";
		serviceConfig = {
			Type = "oneshot";
			ExecStart = "${config.systemd.services.supermatrix-relay-check.serviceConfig.ExecStart} now";
			RuntimeDirectory = "supermatrix-relay-check";
			RuntimeDirectoryPreserve = true;
		};
	};
	systemd.timers.supermatrix-relay-check = {
		wantedBy = [ "timers.target" ];
		timerConfig = {
			OnBootSec = "2min";
			OnUnitActiveSec = "30s";
			AccuracySec = "5s";
		};
	};
	systemd.services.supermatrix-relay-mullvad-watch = {
		description = "Check supermatrix-relay whenever the Mullvad tunnel changes state";
		wantedBy = [ "multi-user.target" ];
		after = [ "mullvad-daemon.service" ];
		path = [ pkgs.mullvad pkgs.systemd pkgs.coreutils ];
		script = ''
			last=""
			mullvad status listen | while IFS= read -r line; do
				case "$line" in
					Connected*) cur=Connected ;;
					Disconnected*) cur=Disconnected ;;
					*) continue ;;
				esac
				[ "$cur" = "$last" ] && continue
				first=$([ -z "$last" ] && echo y)
				last=$cur
				[ -n "$first" ] && continue   # the state at start, not a change
				echo "tunnel now $cur, checking the relay in 10s"
				( sleep 10; systemctl start --no-block supermatrix-relay-check-now ) &
			done
		'';
		# Exits when mullvad-daemon stops; keep retrying until it is back.
		serviceConfig = {
			Restart = "always";
			RestartSec = 5;
		};
		startLimitIntervalSec = 0;
	};

	# Resolve the relay's server without DNS. Lookups go through
	# systemd-resolved (the Mullvad module turns it on), which is not excluded
	# from the tunnel, so with lockdown on and the tunnel down the relay could
	# not resolve its server even though its own traffic is let out. Pinning
	# the name in /etc/hosts needs no network and sends no query to any third
	# party. The A record is DNS-only (see modules/supermatrix.nix); if that
	# server's IP changes, update it here too or the relay will not connect.
	networking.hosts."13.184.85.196" = [ "aidan.supermatrix.io" ];

	# If no link has DNS, resolved uses FallbackDNS, which left unset means
	# systemd's built-in list (Cloudflare, Google, Quad9). Use only Quad9.
	# With the tunnel up Mullvad's own DNS on wg0-mullvad takes priority, and
	# with it down lockdown blocks these, so they only answer if lockdown is
	# ever turned off.
	services.resolved.settings.Resolve.FallbackDNS = [
		"9.9.9.9#dns.quad9.net"
		"149.112.112.112#dns.quad9.net"
		"2620:fe::fe#dns.quad9.net"
	];

	# services.superbadger.web's static web-client port (default listenAddr
	# ":8081" — see super-badger's module.nix).
	networking.firewall.allowedTCPPorts = [ 8081 ];

	# opencode-serve (from super-badger's module) has no User set, so it runs
	# as root and reads /root/.config/opencode/opencode.json - not the
	# home-manager-managed config below, which lives under badger's home.
	# Run it as badger so it actually picks up these providers.
	systemd.services.opencode-serve.serviceConfig.User = "badger";

	# Root access for the agent stack: opencode-serve (runs as badger, above)
	# and superbadger (super-badger's module runs it as the superbadger system
	# user) can both `sudo` anything without a password. NixOS services get a
	# minimal PATH, so put the setuid wrappers dir (/run/wrappers/bin, where
	# sudo lives) on it explicitly.
	security.sudo.extraRules = [{
		users = [ "badger" "superbadger" ];
		commands = [{ command = "ALL"; options = [ "NOPASSWD" ]; }];
	}];
	systemd.services.opencode-serve.path = [ "/run/wrappers" ];
	systemd.services.superbadger.path = [ "/run/wrappers" ];

	home-manager.users.badger = {
		home.stateVersion = "25.11";
		programs.opencode = {
			enable = true;
			# The same opencode 2 opencode-serve runs (super-badger pins it): a
			# 1.x CLI on this account would share ~/.local/share/opencode with it.
			package = config.services.superbadger.opencode.package;
			settings = {
				permission = {
					edit = "ask";
					# opencode 2 lets the agent touch paths outside the station's
					# directory without asking; this account has passwordless sudo.
					external_directory = "ask";
				};
				provider.nixllm = {
					npm = "@ai-sdk/openai-compatible";
					name = "nixllm (llama.cpp)";
					options.baseURL = "https://llm.acanavan.com/v1";
					models."Qwen3.8-27B-Q4_K_M.gguf" = { name = "Qwen3 27B"; attachment = false; modalities = { input = [ "text" ]; output = [ "text" ]; }; };
				};
				provider."home-nixllm" = {
					npm = "@ai-sdk/openai-compatible";
					name = "nixllm (local)";
					options.baseURL = "http://nixllm:8080/v1";
					models."Qwen3.8-27B-Q4_K_M.gguf" = { name = "Local Qwen"; attachment = false; modalities = { input = [ "text" ]; output = [ "text" ]; }; };
				};
				provider."home-nixllm-ip" = {
					npm = "@ai-sdk/openai-compatible";
					name = "nixllm (local IP)";
					options.baseURL = "http://192.168.2.149:8080/v1";
					models."Qwen3.8-27B-Q4_K_M.gguf" = { name = "Local Qwen (IP)"; attachment = false; modalities = { input = [ "text" ]; output = [ "text" ]; }; };
				};
				provider."home-nixllm-a" = {
					npm = "@ai-sdk/openai-compatible";
					name = "nixllm (double A / GPU 0)";
					options.baseURL = "http://nixllm:8091/v1";
					models."Qwen3.8-27B-Q4_K_M.gguf" = { name = "Local Qwen (GPU A)"; attachment = false; modalities = { input = [ "text" ]; output = [ "text" ]; }; };
				};
				provider."home-nixllm-b" = {
					npm = "@ai-sdk/openai-compatible";
					name = "nixllm (double B / GPU 1)";
					options.baseURL = "http://nixllm:8092/v1";
					models."Qwen3.8-27B-Q4_K_M.gguf" = { name = "Local Qwen (GPU B)"; attachment = false; modalities = { input = [ "text" ]; output = [ "text" ]; }; };
				};
				provider."home-nixllm-ip-a" = {
					npm = "@ai-sdk/openai-compatible";
					name = "nixllm (double A / GPU 0, IP)";
					options.baseURL = "http://192.168.2.149:8091/v1";
					models."Qwen3.8-27B-Q4_K_M.gguf" = { name = "Local Qwen (IP A)"; attachment = false; modalities = { input = [ "text" ]; output = [ "text" ]; }; };
				};
				provider."home-nixllm-ip-b" = {
					npm = "@ai-sdk/openai-compatible";
					name = "nixllm (double B / GPU 1, IP)";
					options.baseURL = "http://192.168.2.149:8092/v1";
					models."Qwen3.8-27B-Q4_K_M.gguf" = { name = "Local Qwen (IP B)"; attachment = false; modalities = { input = [ "text" ]; output = [ "text" ]; }; };
				};
				# Image INPUT: the VLM of nixllm-profiles.nix's qwen3-vl-8b / imaging-zimage-qwen3vl, put on
				# gpu-a (port 8091) in 'nixllm ui' - the same entries as desktop.nix. The Qwen3.8 entries
				# above stay text-only: that model has no vision projector.
				provider."home-nixllm-vision" = {
					npm = "@ai-sdk/openai-compatible";
					name = "nixllm vision (GPU A)";
					options.baseURL = "http://nixllm:8091/v1";
					models."qwen3-vl-8b" = { name = "Qwen3-VL 8B (vision)"; attachment = true; modalities = { input = [ "text" "image" ]; output = [ "text" ]; }; };
				};
				provider."home-nixllm-vision-ip" = {
					npm = "@ai-sdk/openai-compatible";
					name = "nixllm vision (GPU A, IP)";
					options.baseURL = "http://192.168.2.149:8091/v1";
					models."qwen3-vl-8b" = { name = "Qwen3-VL 8B (vision, IP)"; attachment = true; modalities = { input = [ "text" "image" ]; output = [ "text" ]; }; };
				};
				# The other layout: a VL model as the main chat model on gpu-b (port 8092), the
				# qwen3-vl-30b-a3b profile. Same port as home-nixllm-b; use this entry when gpu-b runs it
				# (same as desktop.nix).
				provider."home-nixllm-vl-b" = {
					npm = "@ai-sdk/openai-compatible";
					name = "nixllm VL main (GPU B)";
					options.baseURL = "http://nixllm:8092/v1";
					models."qwen3-vl-30b-a3b" = { name = "Qwen3-VL 30B-A3B (main, vision)"; attachment = true; modalities = { input = [ "text" "image" ]; output = [ "text" ]; }; };
				};
				# Image OUTPUT: opencode 2's experimental_image_generate tool (offered to every agent while an
				# image model exists) renders through wrx's comfy-images bridge (imagegen.nix: OpenAI Images
				# API -> 'nixllm img gen' on whatever ComfyUI profile is loaded; 503 when none is). The tool
				# saves the PNG on this box and posts an "Image generation" notice that super-badger turns
				# into an image in the chat. Image models only exist in opencode 2's own provider format
				# (`providers`, plural - the v1 `provider` entries above can't say type = "image").
				# The bridge has no auth; the key only keeps the SDK from refusing a keyless provider.
				providers."wrx-comfy" = {
					name = "ComfyUI (wrx)";
					package = "@opencode/ai/providers/openai-compatible/images";
					settings = { baseURL = "http://nixllm:8195/v1"; apiKey = "unused"; };
					models.comfy = {
						type = "image";
						name = "ComfyUI on wrx (loaded profile)";
						capabilities = { input = [ "text" ]; output = [ "image" ]; };
					};
				};
				experimental.image_generate.model = "wrx-comfy/comfy";
			};
		};
	};
}
