# Built-in profiles for 'nixllm ui': one engine + model + settings each, put on a card as a unit.
# Written to /etc/nixllm/profiles.json. Profiles saved from the UI ('e' in the card view) live in
# /var/lib/nixllm/profiles/<name>.json beside these; promote a good one by copying it in here.
#
#   engine = "llama":  llama.model is the GGUF the server loads (shard 1 of a split model; llama.cpp
#                      finds the rest beside it). The other llama fields are the NIXLLM_* settings of
#                      wrx80-local-ai.nix's launch script.
#   engine = "strata": strata.model is a key of nixstrata.nix's catalog.
#   download:          what 'd' in the UI pulls when the model is missing (repo + files in it).
{ modelsDir }:
let
	# Qwen's thinking-mode sampling, the same as Strata's default for Flash-Next.
	qwenThinking = "--temp 1.0 --top-p 0.95 --top-k 20 --min-p 0 --presence-penalty 0";
in
{
	# What runs on the llama.cpp card of 'nixllm split' today (/var/lib/nixllm/config, 2026-12-08).
	"qwen3.8-27b" = {
		description = "Qwen3.8 27B dense, abliterated (Huihui UD-Q4_K_XL), 220K context";
		engine = "llama";
		llama = {
			model = "${modelsDir}/Huihui-Qwen3.8-27B-abliterated-UD-Q4_K_XL.gguf";
			backend = "vulkan";
			ctx = 225280;
			ngl = 999;
			flashAttn = "on";
			parallel = 1;
			reasoning = "full";
			sampleArgs = "--temp 1.0 --top-p 0.95 --top-k 20 --min-p 0 --presence-penalty 1.5 --repeat-last-n 512";
			extraArgs = "--cache-type-k q8_0 --cache-type-v q8_0";
		};
	};

	# What runs on the Strata card of 'nixllm split' today (/var/lib/nixstrata/config, 2026-12-08).
	"strata-flashnext" = {
		description = "Qwen3.8-Flash-Next on Strata (GSQ-RCO IQ3_S, experts in RAM), 128K context";
		engine = "strata";
		strata = {
			model = "gsq-iq3_s";
			ctx = 131072;
			effort = "medium";
			apiMonitor = true;
		};
	};

	# Qwen4-35B-A3B, abliterated. ~19-22 GB of each file goes on the card; the rest is the PLE n-gram
	# table, which llama.cpp >= 1.1.1 reads from disk on demand (--lazy-mode auto, its default).
	# Needs llama.cpp >= 1.1.1 (arch qwen4exp). Context starts at 64K: only a few GB are left beside the
	# weights; raise it if the card's VRAM bar has room.

	# satellitedown v3: lowest KL divergence (0.013) and refusals (0.9-2.1%) reported; the MTP layer is built in.
	"qwen4-abl-satellite" = {
		description = "Qwen4-35B-A3B abliterated v3 (satellitedown IQ4_XS), MTP on, 64K context";
		engine = "llama";
		llama = {
			model = "${modelsDir}/Qwen4-35B-A3B-Abliterated-IQ4_XS.gguf";
			backend = "vulkan";
			ctx = 65536;
			ngl = 999;
			flashAttn = "on";
			parallel = 1;
			reasoning = "full";
			sampleArgs = qwenThinking;
			extraArgs = "--cache-type-k q8_0 --cache-type-v q8_0 --spec-type draft-mtp --spec-draft-n-max 2 -ub 1024 --cache-reuse 256";
		};
		download = {
			repo = "satellitedown/Qwen4-35B-A3B-Abliterated-GGUF";
			files = [ "Qwen4-35B-A3B-Abliterated-IQ4_XS.gguf" ];
		};
	};

	# OS-Software Heretic v2: refusals judged by an LLM (17/208), the most credible measurement. Shard 2
	# is the PLE table. No MTP flags: its model card doesn't say the MTP head is included.
	"qwen4-abl-heretic" = {
		description = "Qwen4-35B-A3B Uncensored Heretic v2 (OS-Software UD-IQ4_XS), 64K context";
		engine = "llama";
		llama = {
			model = "${modelsDir}/Qwen4-35B-A3B-Uncensored-Heretic-v2-UD-IQ4_XS-00001-of-00002.gguf";
			backend = "vulkan";
			ctx = 65536;
			ngl = 999;
			flashAttn = "on";
			parallel = 1;
			reasoning = "full";
			sampleArgs = qwenThinking;
			extraArgs = "--cache-type-k q8_0 --cache-type-v q8_0 -ub 1024 --cache-reuse 256";
		};
		download = {
			repo = "OS-Software/Qwen4-35B-A3B-Uncensored-Heretic-v2-GGUF";
			files = [
				"Qwen4-35B-A3B-Uncensored-Heretic-v2-UD-IQ4_XS-00001-of-00002.gguf"
				"Qwen4-35B-A3B-Uncensored-Heretic-v2-UD-IQ4_XS-00002-of-00002.gguf"
			];
		};
	};
}
