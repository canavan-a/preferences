# desktop packages here

{ inputs, config, pkgs, lib, open-lock, unstable, ... }:
let
	# Brave was dropped from nixpkgs channels on 2026-11-03 and re-added on
	# release-26.05 (nixpkgs#584546). Pull only Brave from there until the
	# nixos-26.05 channel catches up, then drop this and the nixpkgs-brave input.
	bravePkgs = import inputs.nixpkgs-brave {
		system = "x86_64-linux";
		config.allowUnfree = true;
	};
	# VA-API encode on the 780M fails (vaMapBuffer) and aborts the GPU process
	# mid-call (Teams video jumps/lags). Keep HW decode, drop HW encode. The full
	# disable list is repeated in case Chromium keeps only the last switch.
	# The wrapper passes its own --enable-features first and Chromium keeps only
	# the last one, so this list repeats the wrapper's AcceleratedVideoDecodeLinuxGL
	# to leave that feature as it was. HW decode itself is still off: the profile
	# sets disable-accelerated-video-decode in brave://flags (for Teams), a switch
	# that overrides this feature.
	# No WebGPU here: --enable-unsafe-webgpu got everyday Brave blocked on some
	# sites. WebGPU lives in `bravegpu` below.
	brave = bravePkgs.brave.override {
		commandLineArgs = lib.concatStringsSep " " [
			"--enable-features=AcceleratedVideoDecodeLinuxGL"
			"--disable-features=AcceleratedVideoEncoder,OutdatedBuildDetector,UseChromeOSDirectVideoDecoder"
		];
	};
	# bravegpu: Brave with WebGPU for game testing, on its own profile dir.
	# The separate --user-data-dir is required: launching brave while another
	# Brave is open just hands off to the running process and drops these flags.
	# These args land after the wrapper's, so this --enable-features wins (it
	# repeats AcceleratedVideoDecodeLinuxGL); --disable-features (the video
	# encode settings) comes from the wrapper unchanged.
	# --enable-unsafe-webgpu: WebGPU is still behind a flag on Linux Chromium;
	# Dawn drives the 780M through RADV (Vulkan) for it.
	# Vulkan compositing (Vulkan + ANGLE on Vulkan): on the default GL compositor
	# every WebGPU frame is copied through the CPU, capping WebGPU canvases at
	# ~75 fps on the 165 Hz panel and making them lag.
	bravegpu = pkgs.writeShellScriptBin "bravegpu" ''
		exec ${brave}/bin/brave \
			--user-data-dir="$HOME/.config/BraveSoftware/Brave-Browser-GPU" \
			--class=bravegpu \
			--enable-unsafe-webgpu \
			--enable-features=AcceleratedVideoDecodeLinuxGL,Vulkan,VulkanFromANGLE,DefaultANGLEVulkan \
			--use-angle=vulkan \
			"$@"
	'';
	bravegpuDesktop = pkgs.makeDesktopItem {
		name = "bravegpu";
		desktopName = "Brave (WebGPU)";
		exec = "bravegpu %U";
		icon = "brave-browser";
		categories = [ "Network" "WebBrowser" ];
	};
	androidComposition = pkgs.androidenv.composeAndroidPackages {
		# 34 / 34.0.0 / 26.1.10909125 added for super-badger's app (RN 0.75's
		# usual pins — see ~/canavan-a/super-badger/app/android/build.gradle);
		# without them, both assembleDebug and assembleRelease failed there
		# with "SDK directory is not writable" since this SDK is read-only
		# and can't auto-download what's missing.
		platformVersions = [ "36" "35" "34" ];
		buildToolsVersions = [ "36.0.0" "35.0.0" "34.0.0" ];
		includeEmulator = false;
		includeSystemImages = false;
		includeNDK = true;
		ndkVersions = [ "27.1.12297006" "26.1.10909125" ];
		cmakeVersions = [ "3.22.1" ];
	};
in
{

	nixpkgs.config.android_sdk.accept_license = true;

	environment.variables = {
		ANDROID_HOME = "${androidComposition.androidsdk}/libexec/android-sdk";
		ANDROID_SDK_ROOT = "${androidComposition.androidsdk}/libexec/android-sdk";
		EDITOR = "micro";
		VISUAL = "micro";
	};

	environment.systemPackages = with pkgs; [
		# Re-pair the MX Anywhere 3 Mac after it forgets this laptop (alias: mouseconnect)
		(writeShellApplication {
			name = "mx-mouse-repair";
			runtimeInputs = [ config.hardware.bluetooth.package util-linux gnugrep gawk coreutils ];
			bashOptions = [ "nounset" ];
			text = builtins.readFile ../scripts/mouseconnect.sh;
		})
		android-tools
		androidComposition.androidsdk
		jdk17
		kitty
		hyprcursor
		adwaita-icon-theme
		brave
		bravegpu
		bravegpuDesktop
		terraform
		pulsemixer
		hyprpaper
		hypridle
		brightnessctl
		wev
		wl-clipboard
		nerd-fonts.jetbrains-mono
		networkmanagerapplet
		libnotify
		glow
		cura-appimage
		orca-slicer
		(google-cloud-sdk.withExtraComponents [ google-cloud-sdk.components.gke-gcloud-auth-plugin ])
		kubectl
		k9s
		kubernetes-helm
		azure-cli
		grimblast
		bruno
		kicad
		glib
		jira-cli-go
		unstable.claude-code
		awscli2
		unstable.pi-coding-agent
		inputs.fleetman.packages.x86_64-linux.fleetman
		inputs.spinnyfetch.packages.x86_64-linux.default
		goose
		ungoogled-chromium
		stripe-cli
		antigravity-cli
	]
	# The super-badger terminal client (`superbadger`). Guarded so a flake.lock
	# still pinned to a super-badger rev from before the TUI existed evaluates
	# without it instead of failing the whole rebuild; it shows up after
	# `nix flake update super-badger`. (It go-builds itself on first run and
	# caches the binary under ~/.cache/superbadger; its settings live in
	# ~/.config/superbadger and are never touched by updates.)
	++ lib.optional (inputs.super-badger ? packages)
		inputs.super-badger.packages.x86_64-linux.default;
	# expo stuff
	programs.nix-ld.enable = true;
	programs.nix-ld.libraries = with pkgs; [
		glib
		nspr
		nss
		gtk3
		gdk-pixbuf
		cairo
		pango
		atk
		at-spi2-atk
		at-spi2-core
		dbus
		alsa-lib
		cups
		expat
		libdrm
		mesa
		libx11
		libxcomposite
		libxdamage
		libxext
		libxfixes
		libxrandr
		libxcb
		libxshmfence
		libxkbfile
		libxkbcommon
		udev
	];
	networking.firewall.allowedTCPPorts = [ 8081 19000 19001 8090 5173 8889 8189 ];
	# 8189: horus-33 dev WebRTC ICE (mediamtx). 30000: scope's game server
	# (WebRTC data channels, every connection on this one port), so LAN
	# clients reach it directly, as on superchat (modules/superchat.nix).
	networking.firewall.allowedUDPPorts = [ 8189 30000 ];

	# SSH only on loopback: the Super Matrix relay dials out and forwards to
	# localhost:22, so no LAN device can reach sshd directly.
	services.openssh.openFirewall = false;
	services.openssh.listenAddresses = [
		{ addr = "127.0.0.1"; port = 22; }
		{ addr = "[::1]"; port = 22; }
	];

	# services."open-lock" = {
	# 	          enable       = true;
	# 	          httpAddr     = ":8080";
	# 	          mqttPort     = 1883;
	# 	          pollInterval = "2s";
	# 	          manageBroker = false;
	# 	        };
	
	# micro.desktop otherwise wins text/html, so xdg-open (e.g. nixos-help) launched
	# micro with no terminal, where it spun at 100% CPU unseen.
	xdg.mime.defaultApplications = {
		"text/html" = "brave-browser.desktop";
		"application/xhtml+xml" = "brave-browser.desktop";
		"x-scheme-handler/http" = "brave-browser.desktop";
		"x-scheme-handler/https" = "brave-browser.desktop";
	};

	users.users.nixos.extraGroups = [ "video" "dialout" ];

		
	home-manager.users.nixos = {
			systemd.user.tmpfiles.rules = [
				"d %h/screenshots 0755 - - -"
			];

			# Brave's "Use Google services for push messaging" (brave://settings/privacy)
			# is off by default, so every site's web push subscription fails with
			# "Registration failed - push service error" (e.g. UUP Chat's
			# notifications). There's no policy for it, only the profile pref
			# brave.gcm.channel_status, so set it in both profiles' Preferences.
			# Brave rewrites that file on exit, so a profile is skipped while Brave
			# runs; the next rebuild with Brave closed picks it up.
			imports = [
				({ lib, ... }: {
					home.activation.bravePushMessaging = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
						if ${pkgs.procps}/bin/pgrep -x brave >/dev/null; then
							echo "brave is running: skipping the push messaging pref (rebuild with Brave closed to apply)"
						else
							for prefs in "$HOME"/.config/BraveSoftware/Brave-Browser/Default/Preferences \
							             "$HOME"/.config/BraveSoftware/Brave-Browser-GPU/Default/Preferences; do
								[ -f "$prefs" ] || continue
								if [ "$(${pkgs.jq}/bin/jq '.brave.gcm.channel_status // false' "$prefs")" != true ]; then
									tmp="$(mktemp)"
									${pkgs.jq}/bin/jq '.brave.gcm.channel_status = true' "$prefs" > "$tmp" \
										&& run mv "$tmp" "$prefs"
								fi
							done
						fi
					'';
				})
			];

			programs.opencode = {
				enable = true;
				package = unstable.opencode; # 2.x; stable 26.05 is still on 1.15
				settings = {
					permission = {
						edit = "ask";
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
					# gpu-a / gpu-b run Qwen4-35B-A3B on Citri with images (nixllm-profiles.nix, *-citri). The model id is
					# the old one because stations are saved with it; the server answers to any name.
					provider."home-nixllm-a" = {
						npm = "@ai-sdk/openai-compatible";
						name = "nixllm (double A / GPU 0)";
						options.baseURL = "http://nixllm:8091/v1";
						models."Qwen3.8-27B-Q4_K_M.gguf" = { name = "Qwen4 35B (GPU A)"; attachment = true; modalities = { input = [ "text" "image" ]; output = [ "text" ]; }; };
					};
					provider."home-nixllm-b" = {
						npm = "@ai-sdk/openai-compatible";
						name = "nixllm (double B / GPU 1)";
						options.baseURL = "http://nixllm:8092/v1";
						models."Qwen3.8-27B-Q4_K_M.gguf" = { name = "Qwen4 35B (GPU B)"; attachment = true; modalities = { input = [ "text" "image" ]; output = [ "text" ]; }; };
					};
					provider."home-nixllm-ip-a" = {
						npm = "@ai-sdk/openai-compatible";
						name = "nixllm (double A / GPU 0, IP)";
						options.baseURL = "http://192.168.2.149:8091/v1";
						models."Qwen3.8-27B-Q4_K_M.gguf" = { name = "Qwen4 35B (IP A)"; attachment = true; modalities = { input = [ "text" "image" ]; output = [ "text" ]; }; };
					};
					provider."home-nixllm-ip-b" = {
						npm = "@ai-sdk/openai-compatible";
						name = "nixllm (double B / GPU 1, IP)";
						options.baseURL = "http://192.168.2.149:8092/v1";
						models."Qwen3.8-27B-Q4_K_M.gguf" = { name = "Qwen4 35B (IP B)"; attachment = true; modalities = { input = [ "text" "image" ]; output = [ "text" ]; }; };
					};
					# Image recognition: the VLM of nixllm-profiles.nix's qwen3-vl-8b / imaging-zimage-qwen3vl,
					# put on gpu-a (port 8091) in 'nixllm ui'. One model per port, so the name is cosmetic.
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
					# qwen3-vl-30b-a3b profile. Same port as home-nixllm-b; use this entry when gpu-b runs it.
					provider."home-nixllm-vl-b" = {
						npm = "@ai-sdk/openai-compatible";
						name = "nixllm VL main (GPU B)";
						options.baseURL = "http://nixllm:8092/v1";
						models."qwen3-vl-30b-a3b" = { name = "Qwen3-VL 30B-A3B (main, vision)"; attachment = true; modalities = { input = [ "text" "image" ]; output = [ "text" ]; }; };
					};
				};
			};
		};
			
	services.blueman.enable = true;

	# MT7921 BT goes deaf to bonded devices after s2idle resume; reset the BT stack on wake.
	systemd.services.bluetooth-resume-restart = lib.mkIf config.hardware.bluetooth.enable {
		description = "Restart Bluetooth after resume";
		after = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];
		wantedBy = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];
		serviceConfig.Type = "oneshot";
		path = [ pkgs.util-linux config.hardware.bluetooth.package pkgs.gnugrep pkgs.gawk ];
		script = ''
			sleep 2
			# Light touch: no bluetoothd restart / driver reload (those raced with blueman and
			# didn't help). Just make sure the adapter is on, then nudge input devices.
			# Make sure the adapter didn't come back powered off / rfkill soft-blocked.
			for i in $(seq 1 20); do
				sleep 1
				rfkill unblock bluetooth || true
				bluetoothctl power on >/dev/null 2>&1 || true
				if bluetoothctl show | grep -q 'Powered: yes' && ! rfkill list bluetooth | grep -q 'Soft blocked: yes'; then
					stable=$(( ''${stable:-0} + 1 ))
					[ "$stable" -ge 5 ] && break
				else
					stable=0
				fi
			done

			# Nudge trusted input devices (MX Anywhere, Keychron) to reconnect.
			# Input only, so resume doesn't grab the Bose headphones.
			for dev in $(bluetoothctl devices Trusted | awk '{print $2}'); do
				bluetoothctl info "$dev" | grep -q 'Icon: input-' || continue
				timeout 10 bluetoothctl connect "$dev" >/dev/null 2>&1 &
			done
			wait
		'';
	};
	# services.logind.lidSwitch = "sudo systemctl suspend";
	security.sudo.extraRules = [{
	  commands = [{
	    command = "/run/current-system/sw/bin/systemctl suspend";
	    options = [ "NOPASSWD" ];
	  }
	  {
	  	command = "/run/current-system/sw/bin/brightnessctl";
	  	options = [ "NOPASSWD" ];
	  }];
	  users = [ "nixos" ];
	}];
	
	stylix.enable = true;
	stylix.enableReleaseChecks = false;
	stylix.polarity = "dark";
	stylix.image = ./wall/w8.jpg;
	stylix.fonts.sansSerif = {
		package = pkgs.nerd-fonts.jetbrains-mono;
		name = "JetBrainsMono Nerd Font Mono";	
	};
	stylix.opacity.terminal = 0.8;
	stylix.targets.chromium.enable = true;
	stylix.base16Scheme = "${pkgs.base16-schemes}/share/themes/hardhacker.yaml";

	# networking.firewall.allowedTCPPorts = [ ];
	programs.bash.interactiveShellInit = ''
	  tput rmam
	  export ANDROID_HOME="${androidComposition.androidsdk}/libexec/android-sdk"
	  export ANDROID_SDK_ROOT="${androidComposition.androidsdk}/libexec/android-sdk"
	  export PATH="$PATH:$ANDROID_HOME/platform-tools"
	'';

	home-manager.users.nixos = {
		stylix.enableReleaseChecks = false;
		programs.neovim.enable = true;
		programs.neovim.withRuby = true;
		programs.neovim.withPython3 = true;
		stylix.targets.neovim.enable = true;
		programs.fuzzel.enable = true;
		programs.swayimg.enable = true;
		programs.mpv.enable = true;
		services.hyprpaper.enable = true;
		services.mako = {
			enable = true;
			settings = {
				default-timeout = 4000;	
			};
		};
		services.hyprsunset.enable = true;

		home.file.".config/fastfetch/config.jsonc".text = ''
				{
					"modules": [
					 "Title",
					 "Separator",
					 "OS",
					 "Host",
					 "Kernel",
					 "Uptime",
					 "Packages",
					 "Shell",
					 "Display",
					 "WM",
					 "Terminal",
					 "CPU",
					 "GPU",
					 "Memory",
					 "Swap",
					 "Disk",
					 "LocalIP",
					 "Battery",
					 "Locale"
					]
				}
		'';
		programs.waybar = {
			enable = true;
			systemd = {
				enable = true;
				targets = [ "hyprland-session.target" ];
			};
			style = ''
				#custom-nix {
					font-size: 25px;
					padding: 1px 8px 1px 10px;
				}
				#tray {
					padding-right: 10px;
				}
				tooltip {
					opacity: 1;
				}
				* {
					transition: none;
				}
				#workspaces button {
				    padding: 0 8px;
				    border-bottom: 2px solid transparent;
				    border-radius: 0;
				}
				
				#workspaces button.active {
				    border-bottom: 2px solid;
				}
			'';
			settings = [{
				# spacing = 10;

				modules-left = [ "custom/nix" "clock" ];
				modules-center = [ "hyprland/workspaces" ];
				modules-right = [ "bluetooth" "pulseaudio" "battery" "tray" ];

				"hyprland/workspaces" = {
					format = "{icon}";
					persistent-workspaces = {
						"*" = 5;
					};
				};
				
				"clock" = {
					format = "{:%I:%M %p}";
					tooltip-format = "<tt>{calendar}</tt>";
					  calendar = {
					    mode = "month";
					    on-scroll = 1;
					    format = {
					      today = "<span color='#cf6a4c'><b>{}</b></span>";
					    };
					};
				};

				"custom/nix" = {
					format = "󱄅";
					tooltip = false;
				};

				"bluetooth" = {
				  on-click = "blueman-manager";
				  format = " 󰂯 {num_connections} ";
				  format-disabled = "󰂲";
				  format-off = "󰂲";
				  tooltip-format = "{controller_alias}\n{num_connections} connected";
				  tooltip-format-connected = "{device_enumerate}";
				  tooltip-format-enumerate-connected = "{device_alias}";
				};

				"battery" = {
				  format = " {icon} {capacity}% ";
				  format-charging =  " 󰂄 {capacity}% ";
				  format-icons = [ "󰁺" "󰁻" "󰁼" "󰁽" "󰁾" "󰁿" "󰂀" "󰂁" "󰂂" "󰁹" ];
				};

				"pulseaudio" = {
				  format = "{icon} {volume}%";
				  format-muted = "󰝟 muted";
				  format-icons = { default = [ "󰕿" "󰖀" "󰕾" ]; };
				  scroll-step = 5;
				};

				"tray" = {
				  spacing = 10;
				};
			}];	
		};
		stylix.targets.waybar = {
			enable = true;
		};

		systemd.user.services.waybar = {
			Unit.StartLimitIntervalSec = 0;
			Service = {
				Restart = lib.mkForce "always";
				RestartSec = 2;
			};
		};

		# programs.waybar.settings.mainBar.modules-left = [ "hyprland/workspaces" ];

		

		programs.kitty = {
			enable = true;
			settings = {
				confirm_os_window_close = 0;
				remember_window_size = "no";
				allow_remote_control = "yes";
				listen_on = "unix:/tmp/kitty-{kitty_pid}";
				# Plain-click links wait this long to rule out a double-click; we don't use double-click.
				# Too low (e.g. 0.05) and a normal press/release no longer counts as a click.
				click_interval = "0.2";
				# Terminal bell (e.g. superbadger alerts): a high ping instead of the default droplet
				# (bell.oga) — freedesktop's message-new-instant pitched up a fifth (1.5x), same length.
				bell_path = "${pkgs.runCommand "bell-ping-high.oga" { nativeBuildInputs = [ pkgs.ffmpeg-headless ]; } ''
					ffmpeg -loglevel error -i ${pkgs.sound-theme-freedesktop}/share/sounds/freedesktop/stereo/message-new-instant.oga \
						-af "asetrate=48000*1.5,aresample=48000,atempo=1/1.5" -c:a libvorbis $out.oga
					mv $out.oga $out
				''}";
			};
			keybindings = {
				"ctrl+shift+left" = "no_op";
				"ctrl+shift+right" = "no_op";
				"ctrl+backspace" = "send_text all \\x17";
				# Copy the mouse selection if there is one; otherwise pass ctrl+shift+c on to the
				# program (as CSI 99;6u), so TUIs like superbadger can copy their own selection.
				"ctrl+shift+c" = "copy_or_noop";
			};
			# Alt+click opens links on press, skipping the click_interval wait (also works inside TUIs).
			extraConfig = ''
				mouse_map alt+left press ungrabbed,grabbed mouse_click_url
			'';
		};
		
		systemd.user.services.sentry-mode = {
			Unit = {
				Description = "Sentry mode - inhibit idle lock/suspend and lid-switch suspend";
			};
			Service = {
				Type = "simple";
				ExecStart = "${pkgs.systemd}/bin/systemd-inhibit --what=sleep:handle-lid-switch --who=sentry-mode --why=Sentry-mode-active --mode=block ${pkgs.coreutils}/bin/sleep infinity";
			};
		};

		services.hypridle = {
			enable = true;
			settings = {
				general = {
					ignore_dbus_inhibit = true;
				};
				listener = [
					{
						timeout = 2000;
						on-timeout = "sentry-exec sudo systemctl suspend";
					}
					{
						timeout = 1800;
						on-timeout = "hyprlock";
					}
				];
			};
		};


		programs.hyprlock = {
			enable = true;
			settings = {
				general	= {
					ignore_empty_input = true;
				};


				input-field = lib.mkForce [{
					monitor = "";
					size = "300, 50";
					outline_thickness = 2;
					dots_size = 0.3;
					dots_spacing = 0.2;
					fade_on_empty = true;
					placeholder_text = "password";
					halign = "center";
					valign = "center";
				}];

				label = [
					{
						monitor = "";
						text = "$TIME";
						font_size = 64;
						halign = "center";
						valign = "top";
						position = "0, -100";
					}
					{
						monitor = "";
						position = "0, -200";
						text = "cmd[update:1000] date '+%A, %B %d'";
						font_size = 24;
						halign = "center";
						valign = "top";
						# position = "0, -100";
					}
				];

			};
		};

		programs.hyprlock.settings = {};

			stylix.targets.vscodium.enable = true;
			programs.vscodium.enable = true;
			home.packages = [
				unstable.pi-coding-agent
				(pkgs.writeShellScriptBin "sentry-exec" ''
					if systemctl --user is-active --quiet sentry-mode.service; then
						exit 0
					fi
					exec "$@"
				'')
				(pkgs.writeShellScriptBin "sentry" ''
					case "$1" in
						on) systemctl --user start sentry-mode.service ;;
						off) systemctl --user stop sentry-mode.service ;;
						status) systemctl --user status sentry-mode.service --no-pager ;;
						*) echo "usage: sentry {on|off|status}"; exit 1 ;;
					esac
				'')
				(pkgs.writeShellScriptBin "kitty-cwd" ''
					set -euo pipefail
					pid=$(hyprctl activewindow -j | jq -r 'select(.class == "kitty") | .pid')
					if [ -z "''${pid:-}" ]; then
						exec kitty
					fi
					socket="unix:/tmp/kitty-$pid"
					cwd=$(kitty @ --to "$socket" ls 2>/dev/null \
						| jq -r '.[0].tabs[] | select(.is_focused) | .windows[] | select(.is_focused) | .cwd' \
						|| true)
					if [ -z "''${cwd:-}" ]; then
						exec kitty
					fi
					exec kitty --directory "$cwd"
				'')
				(pkgs.writeShellScriptBin "screenshot" ''
					set -euo pipefail
					dir="$HOME/screenshots"
					mkdir -p "$dir"

					adjectives=(happy sleepy fuzzy jolly snappy breezy sunny bouncy cozy peppy witty zippy mellow spunky cheery)
					animals=(doggy kitty otter panda ferret bunny moose gecko finch koala llama walrus hedgy narwhal puffin)

					slug="''${adjectives[RANDOM % ''${#adjectives[@]}]}-''${animals[RANDOM % ''${#animals[@]}]}"
					name="''${slug}-$(date +%Y%m%d_%H%M%S).png"
					path="$dir/$name"

					grimblast copysave area "$path"

					kitty --directory "$dir" -- bash -c '
						name="'"$name"'"
						trap ":" INT
						echo "screenshot saved: $name"
						echo
						echo "running: swayimg $name"
						echo
						swayimg "$name" || true
						trap - INT
						exec bash
					'
				'')
			];

		


		wayland.windowManager.hyprland = {
			enable = true;
			# Hyprland 0.57+ only reads Lua configs (hyprland.lua). Stylix writes its
			# colors into settings.config (hl.config); everything else is below.
			configType = "lua";
			# same nixpkgs package the system installs; keeps onChange auto-reload working.
			# portal stays with the NixOS programs.hyprland module.
			package = pkgs.hyprland;
			portalPackage = null;
			extraConfig = ''
				hl.monitor({ output = "", mode = "preferred", position = "auto", scale = 1 })

				hl.env("XCURSOR_SIZE", "12")
				hl.env("WLR_NO_HARDWARE_CURSORS", "1")
				hl.env("XCURSOR_THEME", "Adwaita")

				hl.on("hyprland.start", function()
					hl.exec_cmd("dbus-update-activation-environment --systemd WAYLAND_DISPLAY XDG_CURRENT_DESKTOP")
					hl.exec_cmd("hyprpaper")
					hl.exec_cmd("nm-applet --indicator")
					hl.exec_cmd("blueman-applet")
					hl.exec_cmd("hypridle > /tmp/hypridle.log 2>&1")
					hl.exec_cmd("hyprsunset")
					hl.exec_cmd("mako")
				end)

				hl.config({
					debug = { disable_logs = false },
					input = { accel_profile = "flat" },
					decoration = { rounding = 2 },
					-- border colors are managed by stylix
					general = { border_size = 2 },
					animations = { enabled = true },
				})

				-- "minimal-2" preset (HyDE animation collection), sped up from 6 to 3
				hl.curve("quart", { type = "bezier", points = { {0.25, 1}, {0.5, 1} } })
				hl.animation({ leaf = "windows",     enabled = true, speed = 3, bezier = "quart", style = "slide" })
				hl.animation({ leaf = "border",      enabled = true, speed = 3, bezier = "quart" })
				hl.animation({ leaf = "borderangle", enabled = true, speed = 3, bezier = "quart" })
				hl.animation({ leaf = "fade",        enabled = true, speed = 3, bezier = "quart" })
				hl.animation({ leaf = "workspaces",  enabled = true, speed = 3, bezier = "quart" })

				local mod = "ALT_R"
				local function exec(keys, cmd, opts) hl.bind(keys, hl.dsp.exec_cmd(cmd), opts) end

				exec(mod .. " + T", "kitty")
				exec(mod .. " + SHIFT + T", "kitty-cwd")
				exec(mod .. " + B", "brave")
				exec(mod .. " + C", "grimblast copysave area ~/screenshots/$(date +%Y%m%d_%H%M%S).png")
				exec(mod .. " + SHIFT + C", "screenshot")
				exec(mod .. " + SHIFT + E", "hyprlock")
				exec(mod .. " + R", "fuzzel")
				hl.bind(mod .. " + SHIFT + Q", hl.dsp.window.close())

				for key, dir in pairs({ H = "left", L = "right", K = "up", J = "down" }) do
					hl.bind(mod .. " + " .. key, hl.dsp.focus({ direction = dir }))
					hl.bind(mod .. " + SHIFT + " .. key, hl.dsp.window.move({ direction = dir }))
				end

				for i, key in ipairs({ "A", "S", "D", "F", "G" }) do
					hl.bind(mod .. " + " .. key, hl.dsp.focus({ workspace = i }))
					hl.bind(mod .. " + SHIFT + " .. key, hl.dsp.window.move({ workspace = i }))
				end

				hl.bind(mod .. " + Space", hl.dsp.window.float({ action = "toggle" }))
				hl.bind(mod .. " + Tab", hl.dsp.window.pin())
				hl.bind(mod .. " + Return", hl.dsp.window.fullscreen({ mode = "maximized" }))
				hl.bind(mod .. " + M", hl.dsp.window.cycle_next())
				hl.bind(mod .. " + N", hl.dsp.window.cycle_next({ next = false }))

				hl.bind(mod .. " + O", hl.dsp.window.resize({ x = -50, y = 0, relative = true }), { repeating = true })
				hl.bind(mod .. " + P", hl.dsp.window.resize({ x = 50, y = 0, relative = true }), { repeating = true })
				hl.bind(mod .. " + SHIFT + O", hl.dsp.window.resize({ x = 0, y = -50, relative = true }), { repeating = true })
				hl.bind(mod .. " + SHIFT + P", hl.dsp.window.resize({ x = 0, y = 50, relative = true }), { repeating = true })

				exec("XF86AudioRaiseVolume", "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%+")
				exec("XF86AudioLowerVolume", "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-")
				exec("XF86AudioMute", "wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle")
				exec("SHIFT + XF86AudioRaiseVolume", "brightnessctl set 5%+")
				exec("SHIFT + XF86AudioLowerVolume", "brightnessctl set 5%-")
				exec("SHIFT + XF86AudioMute", "pgrep hyprsunset && pkill hyprsunset || hyprsunset -t 2000")
				exec("CTRL + XF86AudioRaiseVolume", "t=$(cat /tmp/hyprsunset_temp 2>/dev/null || echo 6000); t=$((t+200)); [ $t -gt 20000 ] && t=20000; echo $t > /tmp/hyprsunset_temp; hyprctl hyprsunset temperature $t")
				exec("CTRL + XF86AudioLowerVolume", "t=$(cat /tmp/hyprsunset_temp 2>/dev/null || echo 6000); t=$((t-200)); [ $t -lt 1000 ] && t=1000; echo $t > /tmp/hyprsunset_temp; hyprctl hyprsunset temperature $t")

				exec("switch:on:Lid Switch", "hyprlock & sentry-exec sudo systemctl suspend", { locked = true })
			'';
		};
	};

	services.greetd = {
		enable = true;
		settings.default_session = {
			command = "${pkgs.hyprland}/bin/start-hyprland";
			user = "nixos";
		};
	};
	environment.sessionVariables.WAYLAND_DISPLAY = "wayland-1";

	programs.hyprland.enable = true;

	programs.bash.shellAliases = {
		sunset = "pkill hyprsunset; sleep 0.5 && setsid hyprsunset -t 2000 $1 & echo";
		daylight = "pkill hyprsunset; echo;";
		bup = "sudo brightnessctl set 10%+"; 
		bdown = "sudo brightnessctl set 10%-";
		mouseconnect = "mx-mouse-repair";
	};
}
