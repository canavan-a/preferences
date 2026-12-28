{ pkgs, lib, ... }:
let
	# Carnelian: the engine = "carnelian" half of 'nixllm ui' (nixllm-profiles.nix). One server per card,
	# nixcard-carnelian-<n>, started by the UI like nixcard-llama-<n>. 'nixcarnelian pull <model>' downloads a
	# model and converts it to what the engine reads (the UI's 'd' runs it).
	carnelian = pkgs.callPackage ./carnelian/package.nix { };
	python   = "${carnelian.python}/bin/python";
	terminal = "${carnelian}/share/carnelian/terminal";

	stateDir   = "/var/lib/nixcarnelian";
	modelsRoot = "/var/lib/nixllm/models";
	cardsDir   = "/var/lib/nixllm/cards";
	apiKeyF    = "/var/lib/nixllm/apikey";
	# Keep in step with cardInstances in wrx80-local-ai.nix (card -> HIP GPU index, default port).
	cardInstances = {
		a = { gpu = 0; port = 8091; };
		b = { gpu = 1; port = 8092; };
	};

	# Part of the "ready" marker's name: change it when a model must be converted again (a new pack format).
	recipe = "1";

	# files: rev-pinned with SHA-256, since uploaders replace files in place. name: where it lands in dir.
	# ramGB: what the engine holds in system RAM; the UI refuses two cards that don't fit together.
	mkModel = key: m: m // {
		pack = "${stateDir}/packs/${key}";
		ready = "${stateDir}/packs/${key}/ready-${recipe}";
	};
	catalog = lib.mapAttrs mkModel {
		# The same two files as the llama.cpp profile qwen4-heretic-v3, so nothing is downloaded twice. The engine
		# wants the 40-layer trunk as its own GGUF: ~20 GB more on disk.
		"qwen4-heretic-v3" = {
			about = "Qwen4-35B-A3B Uncensored Heretic v3 (OS-Software UD-IQ4_XS)";
			family = "qwen4";
			dir = modelsRoot;
			# upstream's cap for UD-IQ4_XS on 24 GB: every expert is in VRAM (16.25 GiB)
			maxCtx = 131072;
			ramGB = 20;
			files = let
				repo = "OS-Software/Qwen4-35B-A3B-Uncensored-Heretic-v3-GGUF";
				rev = "a31d2884817f3a887bf3df014d9ac4106a287b18";
			in [
				rec {
					inherit repo rev; path = name;
					name = "Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-IQ4_XS-00001-of-00002.gguf";
					size = 20516282464;
					sha256 = "40c7bdd2fd62becb73f69e1a2b921892047deff976376091ceba6419f8064e01";
				}
				rec {
					inherit repo rev; path = name;
					name = "Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-IQ4_XS-00002-of-00002.gguf";
					size = 11520258240;
					sha256 = "419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4";
				}
			];
		};
		# The same uncensored v3 in ISTA-DASLab's 3.5-bit mix, the quant Carnelian is tuned for. The second file is
		# the n-gram table, byte-identical to the IQ4_XS one's, so that copy is used: 16.6 GB to download, plus
		# ~16 GB for the trunk.
		"qwen4-heretic-v3-iq3s" = {
			about = "Qwen4-35B-A3B Uncensored Heretic v3 (OS-Software GSQ-RCO IQ3_S), smaller and faster";
			family = "qwen4";
			dir = modelsRoot;
			# upstream runs 256K in VRAM with this one, ~5 GiB to spare
			maxCtx = 262144;
			ramGB = 20;
			files = let
				repo = "OS-Software/Qwen4-35B-A3B-Uncensored-Heretic-v3-GGUF";
				rev = "a31d2884817f3a887bf3df014d9ac4106a287b18";
			in [
				rec {
					inherit repo rev; path = name;
					name = "Qwen4-35B-A3B-Uncensored-Heretic-v3-GSQ-RCO-IQ3_S-00001-of-00002.gguf";
					size = 16613949728;
					sha256 = "4cceb1c7df15d71fb6246a1f0330aad2e2bb323bdae1d5989252f045db42c116";
				}
				rec {
					inherit repo rev; path = name;
					name = "Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-IQ4_XS-00002-of-00002.gguf";
					size = 11520258240;
					sha256 = "419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4";
				}
			];
		};
		# MXFP4_MOE keeps Mistral's own 4-bit experts byte for byte. They sit in RAM (~52 GiB), the busiest ones on
		# the card. tekken.json is the tokenizer: this engine's server does not read the GGUF's.
		"nemochonk-heretic" = {
			about = "NemoChonk Nano 95B-A7B Heretic (synthetic0x MXFP4_MOE), 55 GB";
			family = "nemochonk";
			dir = modelsRoot;   # shared with the llama.cpp profile nemochonk-heretic
			maxCtx = 131072;
			ramGB = 60;
			files = let
				repo = "synthetic0x/NemoChonk-Nano-95B-A7B-Heretic-GGUF";
				rev = "94088afb2daffec819dabacb361a96c1e4bbcb08";
			in [
				rec {
					inherit repo rev; path = "MXFP4_MOE/${name}";
					name = "NemoChonk-Nano-95B-A7B-Heretic-MXFP4_MOE-00001-of-00002.gguf";
					size = 44928325216;
					sha256 = "d6c682387ebdcec7df2e7b5bc19e1949bf217282da51a8d5955a0afd87f70aa9";
				}
				rec {
					inherit repo rev; path = "MXFP4_MOE/${name}";
					name = "NemoChonk-Nano-95B-A7B-Heretic-MXFP4_MOE-00002-of-00002.gguf";
					size = 10254215520;
					sha256 = "2f6f81587b3905b2f7aae23d52ca77183eb0455f08cfe9fb1d18611bd0335160";
				}
				{
					repo = "synthetic0x/NemoChonk-Nano-95B-A7B-Heretic";
					rev = "10de1c683c072e9aa50965cd629faad8e1e76a1c";
					path = "tekken.json"; name = "NemoChonk-Nano-95B-A7B-Heretic-tekken.json";
					size = 33528416;
					sha256 = "27aeaa4a09f008272de4fb4636d39e11822ac0fe6b6c7431344a191d8f1bb70c";
				}
			];
		};
		# ISTA-DASLab's 3-bit mix with the refusals edited out, the uncensored NemoChonk upstream tunes for. It runs on
		# the other NemoChonk engine (family "nemochonk-gsq"), which drafts with Strata's DMTP5 file. The last file is
		# the tokenizer, the same one nemochonk-heretic uses.
		"nemochonk-uncensored-iq3xxs" = {
			about = "NemoChonk Nano 95B-A7B Uncensored (Abiray GSQ-RCO IQ3_XXS), 37 GB";
			family = "nemochonk-gsq";
			dir = modelsRoot;
			maxCtx = 131072;
			ramGB = 28;   # 26 GiB of experts (nixcarnelian-config.py) and the 1.5 GiB embedding
			files = [
				rec {
					repo = "Abiray/NemoChonk-Nano-95B-A7B-Preview-Uncensored-GSQ-RCO-GGUF";
					rev = "f6c90266dd2b4d1124bef0f4a921accab38e2edb";
					path = name; name = "NemoChonk-Nano-95B-A7B-Preview-Uncensored-GSQ-RCO-IQ3_XXS.gguf";
					size = 37211627104;
					sha256 = "984210d68ac0537b1e1a7c1ef5efe07e54124b26650b60ffa9a6e624167b20b9";
				}
				rec {
					repo = "strata-engine/NemoChonk-Nano-95B-A7B-Preview-Strata";
					rev = "d3b310494081437ae27c6617e733d733ce43a098";
					path = name; name = "NemoChonk-Nano-95B-A7B-DMTP5.strata";
					size = 1075544064;
					sha256 = "af6e03223b72cf7533fee38bd378751f35c94bb081b6051ea75d68ab227aa86a";
				}
				{
					repo = "synthetic0x/NemoChonk-Nano-95B-A7B-Heretic";
					rev = "10de1c683c072e9aa50965cd629faad8e1e76a1c";
					path = "tekken.json"; name = "NemoChonk-Nano-95B-A7B-Heretic-tekken.json";
					size = 33528416;
					sha256 = "27aeaa4a09f008272de4fb4636d39e11822ac0fe6b6c7431344a191d8f1bb70c";
				}
			];
		};
	};
	catalogJson = pkgs.writeText "nixcarnelian-catalog.json" (builtins.toJSON catalog);

	nixcarnelianCli = pkgs.writeShellApplication {
		name = "nixcarnelian";
		runtimeInputs = with pkgs; [ coreutils curl jq ];
		text = ''
			CATALOG="${catalogJson}"
			TERMINAL="${terminal}"
			PY="${python}"
			${builtins.readFile ./carnelian/nixcarnelian.sh}
		'';
	};

	# Everything else that wants this card, and the servers that use both. After= them too, so the old one has
	# freed the VRAM and the port before this starts.
	others = n: [
		"nixcard-llama-${n}.service" "nixcard-vision-${n}.service" "nixcard-comfy-${n}.service"
		"nixstrata-${n}.service" "nixstrata.service" "comfyui.service"
		"nixllm.service" "nixllm-single-a.service" "nixllm-single-b.service"
		"nixllm-double-a.service" "nixllm-double-b.service" "nixllm-split-${n}.service"
	];

	mkCardUnit = n: let
		i = cardInstances.${n};
		config = "${stateDir}/card-${n}.json";
	in {
		description = "Carnelian server (nixllm ui, GPU ${toString i.gpu})";
		conflicts = others n;
		after = others n;
		# a crash at start gives up after 3 tries instead of reloading ~50 GB forever
		startLimitIntervalSec = 600;
		startLimitBurst = 3;
		environment = {
			HOME = stateDir;
			PYTHONDONTWRITEBYTECODE = "1";
			STRATA_UPDATE_CHECK = "0";
			NIXCARNELIAN_HIPBLASLT_HEADER = "${pkgs.rocmPackages.hipblaslt}/include/hipblaslt/hipblaslt-version.h";
		};
		serviceConfig = {
			ExecStartPre = "${python} ${./carnelian/nixcarnelian-config.py} ${stateDir} ${catalogJson} ${carnelian} ${cardsDir} ${apiKeyF} ${n} ${toString i.gpu} ${toString i.port}";
			ExecStart = pkgs.writeShellScript "nixcard-carnelian-${n}-start" ''
				exec ${python} -m serve.server --engine strata --config ${config} \
					--port "$(${pkgs.jq}/bin/jq -r .port ${config})"
			'';
			WorkingDirectory = terminal;
			User = "llm";
			Group = "llm";
			SupplementaryGroups = [ "video" "render" ];
			LimitMEMLOCK = "infinity";   # the experts are pinned (page-locked) RAM
			Restart = "on-failure";
			RestartSec = 5;
			TimeoutStartSec = "15min";
			TimeoutStopSec = 30;
			# A young project with one main developer: it gets the GPUs, its models read-only and its own state
			# dir, and can talk to this machine, the LAN and the tailnet but not the internet.
			NoNewPrivileges = true;
			ProtectSystem = "strict";
			ReadWritePaths = [ stateDir ];
			ProtectHome = true;
			PrivateTmp = true;
			ProtectKernelModules = true;
			ProtectKernelTunables = true;
			ProtectControlGroups = true;
			RestrictSUIDSGID = true;
			CapabilityBoundingSet = "";
			RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" ];
			IPAddressDeny = "any";
			IPAddressAllow = [ "localhost" "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "100.64.0.0/10" "fe80::/10" "fc00::/7" ];
		};
	};
in
{
	environment.systemPackages = [ nixcarnelianCli ];
	# nixllm ui reads it to tell whether a profile's model is downloaded and prepared
	environment.etc."nixcarnelian/catalog.json".source = catalogJson;

	systemd.tmpfiles.rules = [
		"d ${stateDir} 0775 llm wheel -"
		"d ${stateDir}/packs 0775 llm wheel -"
	];

	systemd.services = lib.mapAttrs' (n: _: lib.nameValuePair "nixcard-carnelian-${n}" (mkCardUnit n)) cardInstances;

	# the calls nixllm ui makes (see its rules in wrx80-local-ai.nix)
	security.sudo.extraRules = [{
		users = [ "llm" ];
		commands = map (command: { inherit command; options = [ "NOPASSWD" ]; })
			(lib.concatMap (n: map (a: "/run/current-system/sw/bin/systemctl ${a} nixcard-carnelian-${n}") [
				"stop" "--no-block stop" "--no-block restart" "reset-failed"
			]) (lib.attrNames cardInstances));
	}];
}
