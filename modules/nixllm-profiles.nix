# Built-in profiles for 'nixllm ui': one engine + model + settings each, put on a card as a unit.
# Written to /etc/nixllm/profiles.json. Profiles saved from the UI ('e' in the card view) live in
# /var/lib/nixllm/profiles/<name>.json beside these; promote a good one by copying it in here.
#
#   engine = "llama":  llama.model is the GGUF the server loads (shard 1 of a split model; llama.cpp
#                      finds the rest beside it). The other llama fields are the NIXLLM_* settings of
#                      wrx80-local-ai.nix's launch script.
#   engine = "strata": strata.model is a key of nixstrata.nix's catalog.
#   engine = "carnelian": carnelian.model is a key of carnelian.nix's catalog (a Strata fork tuned for the
#                      RX 7900 XTX, ROCm). 'd' downloads the model and converts it (nixcarnelian pull).
#   engine = "comfy":  ComfyUI on one card for image generation (comfy.* = model files + sampler settings;
#                      see imagegen.nix). comfy.files lists what to fetch and into which models/ folder.
#   engine = "imaging": image gen + image recognition on ONE card: a llama.cpp VLM (llama.*, with
#                      llama.mmproj) on the card's port - the one OpenCode calls - plus ComfyUI (comfy.*)
#                      on 127.0.0.1:8189 (gpu-a) / 8190 (gpu-b). Units nixcard-vision-<n> + nixcard-comfy-<n>.
#                      comfy.edit (optional, a second ComfyUI spec: family qwen-image-edit + its own files) is the
#                      instruction-edit model of 'nixllm img edit'; gen/remix use the main comfy.* spec.
#                      comfy.files and comfy.edit.files are downloaded together (see "imaging-all").
#   download:          what 'd' in the UI pulls when the model is missing (repo + files in it; also = files from
#                      other repos).
{ modelsDir }:
let
	# DFlash2, the small model that drafts for Qwen4-35B-A3B under Citri (0.8 GB).
	qwen4Drafter = "Qwen4-35B-A3B-DFlash2-BF16.gguf";
	qwen4DrafterDownload = { repo = "gufo-org/Qwen4-35B-A3B-DFlash2-GGUF"; files = [ qwen4Drafter ]; };
	qwen4Mmproj = "mmproj-Qwen4-35B-A3B-BF16.gguf";
	# Citri (Vulkan, Enigma LABZ's build): one request at a time. ngl, flashAttn and sampleArgs are
	# llama.cpp's and do nothing here.
	citri = {
		backend = "citri";
		ngl = 999;
		flashAttn = "on";
		parallel = 1;
		reasoning = "full";
		sampleArgs = "";
		apiKey = "off";
	};
	# Qwen4 on it, with images. super-badger's image decode model asks gpu-a for "qwen3-vl-8b" and caps the answer at
	# 1024 tokens, so requests by that name don't think.
	citriQwen4 = citri // { mmproj = "${modelsDir}/${qwen4Mmproj}"; };
	citriQwen4Args = "--draft ${modelsDir}/${qwen4Drafter} --plain-model qwen3-vl-8b";

	# Qwen's thinking-mode sampling, the same as Strata's default for Flash-Next.
	qwenThinking = "--temp 1.0 --top-p 0.95 --top-k 20 --min-p 0 --presence-penalty 0";

	# Qwen3-VL 8B Instruct (official GGUF; Qwen3VL-*.gguf names checked 2026-12-18). Q4_K_M ~5 GB + F16
	# mmproj ~1.2 GB + 16K q8_0 KV ~1.2 GB + vision compute buffer ~1 GB = ~8.5-9 GB on the card.
	qwen3vl8b = {
		model  = "${modelsDir}/Qwen3VL-8B-Instruct-Q4_K_M.gguf";
		mmproj = "${modelsDir}/mmproj-Qwen3VL-8B-Instruct-F16.gguf";
		backend = "vulkan";
		ctx = 16384;
		ngl = 999;
		flashAttn = "on";
		parallel = 1;
		reasoning = "off";
		sampleArgs = "--temp 0.7 --top-p 0.8 --top-k 20 --min-p 0 --presence-penalty 1.5";
		extraArgs = "--cache-type-k q8_0 --cache-type-v q8_0";
		# No API key on its card (like qwen4-heretic-v3): super-badger's image decode calls it with none.
		apiKey = "off";
	};
	qwen3vl8bDownload = {
		repo = "Qwen/Qwen3-VL-8B-Instruct-GGUF";
		files = [ "Qwen3VL-8B-Instruct-Q4_K_M.gguf" "mmproj-Qwen3VL-8B-Instruct-F16.gguf" ];
	};

	# Z-Image Turbo's ComfyUI spec (the zimage-turbo profile; imaging reuses it with other flags).
	zimageTurbo = {
		family = "zimage"; loader = "unet"; clipType = "lumina2";
		unet = "z_image_turbo_bf16.safetensors";
		clip = "qwen_3_4b.safetensors";
		vae = "ae.safetensors";
		steps = 8; cfg = 1.0; sampler = "res_multistep"; scheduler = "simple"; shift = 3.0;
		# OpenCode's image tool sends no size, so this default is what it gets: 1328 is still
		# cheap for the 8-step turbo (and 'nixllm img gen -U 2' doubles it afterwards anyway).
		width = 1328; height = 1328;
		extraArgs = "";
		files = [
			{ repo = "Comfy-Org/Z-Image-Turbo"; file = "split_files/diffusion_models/z_image_turbo_bf16.safetensors"; dir = "diffusion_models"; }
			{ repo = "Comfy-Org/Z-Image-Turbo"; file = "split_files/text_encoders/qwen_3_4b.safetensors"; dir = "text_encoders"; }
			{ repo = "Comfy-Org/Z-Image-Turbo"; file = "split_files/vae/ae.safetensors"; dir = "vae"; }
		];
	};

	# Qwen-Image-Edit-2509 as a GGUF quant (QuantStack, checked 2026-12-19): Q4_K_M 13065746976 B = 12.2 GiB
	# (Q4_K_S 12204309024 B, Q5_K_M 14934899232 B = 13.9 GiB). Loader "gguf" = UnetLoaderGGUF; the file goes
	# in models/unet. Encoder + VAE are the Comfy-Org/Qwen-Image ones the 2512 profiles use.
	# Defaults are the LIGHTNING path (measured 2026-12-19: the stock 40-step cfg-4 template took 17 min on
	# wrx with the UNet partly CPU-offloaded; lightx2v's distilled LoRA cuts that to ~1-2 min):
	# LoraLoaderModelOnly (editQwen graph, node "0") + 8 steps, cfg 1.0 (Lightning runs at cfg 1; the
	# negative encode is then inert). Drop lora = "" for the stock 40-step/cfg-4 path (set steps/cfg back).
	# 'megapixels' is the input scale of the edit graph (width/height are unused there: the output follows
	# the scaled input).
	qwenEditQ4km = {
		family = "qwen-image-edit"; loader = "gguf"; clipType = "qwen_image";
		unet = "Qwen-Image-Edit-2509-Q4_K_M.gguf";
		clip = "qwen_2.5_vl_7b_fp8_scaled.safetensors";
		vae = "qwen_image_vae.safetensors";
		lora = "Qwen-Image-Edit-2509-Lightning-4steps-V1.0-bf16.safetensors";
		loraStrength = 1.0;
		steps = 8; cfg = 1.0; sampler = "euler"; scheduler = "simple"; shift = 3.0;
		megapixels = 1.0;
		width = 1328; height = 1328;
		# ROOT CAUSE of the cold-edit "hang" (2026-12-19, wrx): ComfyUI mmaps the 9.4 GB fp8 text encoder and
		# hands the mapping to the GPU; the amdkfd SVM ioctl (/dev/kfd, nr 0x20) then migrates it page by
		# page, answering EAGAIN for 1 s at a time (strace: one thread pegged in-kernel, ~9.7M page faults,
		# VRAM creeping at a few MB/s -> 200+ s to 15+ min, and nixllm-img gave up on /system_stats). It is
		# NOT disk (NVMe reads 3.2 GB/s), pinned memory (--disable-pinned-memory: no help), fast-disk or
		# smart-memory. --disable-mmap reads the file into ordinary RAM instead: TE load 200+ s -> 1 s,
		# cold edit after a forced restart 69 s wall, peak 15.9 GiB.
		extraArgs = "--disable-mmap";
		files = [
			{ repo = "QuantStack/Qwen-Image-Edit-2509-GGUF"; file = "Qwen-Image-Edit-2509-Q4_K_M.gguf"; dir = "unet"; }
			{ repo = "Comfy-Org/Qwen-Image"; file = "split_files/text_encoders/qwen_2.5_vl_7b_fp8_scaled.safetensors"; dir = "text_encoders"; }
			{ repo = "Comfy-Org/Qwen-Image"; file = "split_files/vae/qwen_image_vae.safetensors"; dir = "vae"; }
			{ repo = "lightx2v/Qwen-Image-Lightning"; file = "Qwen-Image-Edit-2509/Qwen-Image-Edit-2509-Lightning-4steps-V1.0-bf16.safetensors"; dir = "loras"; }
		];
	};
in
{
	# ---- Vision (image recognition): OpenCode's home-nixllm-vision provider points at gpu-a's port. -----
	# Alone on a card: put it on gpu-a (8091) with the chat LLM on gpu-b.
	"qwen3-vl-8b" = {
		description = "Qwen3-VL 8B Instruct Q4_K_M + mmproj F16 (vision), 16K context";
		engine = "llama";
		llama = qwen3vl8b;
		download = qwen3vl8bDownload;
	};

	# Image gen + recognition on one card (the chat LLM gets the other card to itself). The VLM stays
	# resident (~9 GB); ComfyUI unloads its models after every job (--disable-smart-memory) and keeps
	# 9 GB clear for the VLM (--reserve-vram), so Z-Image's ~13-15 GB peak fits beside it on 24 GB.
	"imaging-zimage-qwen3vl" = {
		description = "gpu image card: Qwen3-VL 8B (card port) + ComfyUI Z-Image Turbo (127.0.0.1)";
		engine = "imaging";
		llama = qwen3vl8b;
		download = qwen3vl8bDownload;
		comfy = zimageTurbo // { extraArgs = "--disable-smart-memory --reserve-vram 9 --disable-mmap"; };
	};

	# THE gpu-a profile (target end-state): read + generate + edit with no swap-ins. Only the VLM stays in
	# VRAM; ComfyUI (one job at a time, --disable-smart-memory) loads that job's UNet and drops it after, so
	# Z-Image (gen / img2img remix) and Qwen-Image-Edit Q4_K_M (comfy.edit, instruction edits) never coexist:
	# (tried dropping --disable-smart-memory 2026-12-19 to cache models between jobs; it broke the edit
	# path instead - cold TE loads hung/crept at ~3 MB/s with the GGUF unet+LoRA combo. Reverted. The
	# real lever for a faster edit path is the FP8 text encoder's slow load, not smart-memory.)
	# budget = VLM + the biggest single UNet + its activations. VLM trimmed to 8K context (-0.6 GiB KV;
	# decode_image needs little); mmproj stays F16 for now (the Q8_0 trim, -0.6 GiB, is a later lever).
	# Peak estimate ~22-22.7 of ~23.5 GiB: Phase 2 measures it (rocm-smi) and sets --reserve-vram from the
	# measured VLM peak + 0.5 instead of the fixed 9. Edit input is scaled to ~1 MP in the graph.
	# 'nixllm img edit' uses comfy.edit unless -M remix / -d is given; 'gen' and remix use comfy (Z-Image).
	"imaging-all" = {
		description = "gpu image card: Qwen3-VL 8B (8K ctx, card port) + Z-Image Turbo gen + Qwen-Image-Edit-2509 Q4_K_M edit";
		engine = "imaging";
		llama = qwen3vl8b // { ctx = 8192; };
		download = qwen3vl8bDownload;
		comfy = zimageTurbo // {
			extraArgs = "--disable-smart-memory --reserve-vram 9 --disable-mmap";
			# People realism (A/B 2026-12-19, fixed seed, "freckled woman, hard late-afternoon sun, 85mm,
			# full body, hands visible"; hands were clean in every variant): shift 2 over 3 = denser, crisper
			# skin/freckle texture at zero cost; of the LoRAs at 0.6, realgen_v2 gave the most pore/freckle detail
			# while keeping the base identity+framing (RealisticSnapshot-Zimage-Turbov5 re-rolls the scene and
			# drops the freckles; skin_texture_v45 is ~stock). Gen only: the edit sub-spec has its own LoRA.
			# These LoRA files are civitai/manual downloads (no HF repo, so not in `files`): place them in
			# /var/lib/comfyui/models/loras (curl -L "https://civitai.com/api/download/models/<versionId>?fileId=<id>"
			# -o <name>.safetensors, as the llm user). Missing file => ComfyUI rejects the gen graph.
			shift = 2.0;
			lora = "realgen_v2.safetensors";
			loraStrength = 0.6;
			edit = qwenEditQ4km;
		};
	};

	# The other layout: a VL model AS the main chat model (native image input, no sidecar handoff), alone
	# on its card. Qwen3-VL-30B-A3B (MoE, 3B active: fast like Qwen4-35B-A3B). Official Q4_K_M 18.55 GB +
	# F16 mmproj 1.08 GB (Qwen's repo, not unsloth's: unsloth names it plain mmproj-F16.gguf, which would
	# clash in the shared models dir). KV at q8_0: 48 layers x 4 KV heads x 128 = ~52 KB/token -> 48K is
	# ~2.5 GB; with ~1-1.5 GB of compute + vision buffers that is ~23.5 of the card's 25.7 GB. Raise ctx if
	# the VRAM bar has room (64K ~ +0.9 GB). OpenCode: home-nixllm-vl-b (desktop.nix) when it runs on gpu-b.
	# Weaker at agentic coding than the Qwen3.8 / Qwen4 text models - that is the trade for native vision.
	"qwen3-vl-30b-a3b" = {
		description = "Qwen3-VL 30B-A3B Instruct Q4_K_M + mmproj F16 (vision, main chat), 48K context";
		engine = "llama";
		llama = {
			model  = "${modelsDir}/Qwen3VL-30B-A3B-Instruct-Q4_K_M.gguf";
			mmproj = "${modelsDir}/mmproj-Qwen3VL-30B-A3B-Instruct-F16.gguf";
			backend = "vulkan";
			ctx = 49152;
			ngl = 999;
			flashAttn = "on";
			parallel = 1;
			reasoning = "off";
			sampleArgs = "--temp 0.7 --top-p 0.8 --top-k 20 --min-p 0 --presence-penalty 1.5";
			extraArgs = "--cache-type-k q8_0 --cache-type-v q8_0";
		};
		download = {
			repo = "Qwen/Qwen3-VL-30B-A3B-Instruct-GGUF";
			files = [ "Qwen3VL-30B-A3B-Instruct-Q4_K_M.gguf" "mmproj-Qwen3VL-30B-A3B-Instruct-F16.gguf" ];
		};
	};

	# The strong image reader, alone on a card (gpu-a; no room for ComfyUI beside it): the qwen3.8-27b model
	# with its vision projector. 17.4 GB + 0.9 GB mmproj, 32K context. Thinking is off, as for the 8B.
	# --image-min-tokens 2048 scales small images up to ~2 MP (one token = 32x32 px), which helps small text
	# and detail; lower it if decoding is too slow. No API key, like qwen3-vl-8b: super-badger sends none.
	"qwen3.8-27b-vision" = {
		description = "Qwen3.8 27B abliterated (Huihui UD-Q4_K_XL) + mmproj BF16 (vision), 32K context, no API key";
		engine = "llama";
		llama = {
			model  = "${modelsDir}/Huihui-Qwen3.8-27B-abliterated-UD-Q4_K_XL.gguf";
			mmproj = "${modelsDir}/mmproj-model-bf16.gguf";
			backend = "vulkan";
			ctx = 32768;
			ngl = 999;
			flashAttn = "on";
			parallel = 1;
			reasoning = "off";
			sampleArgs = "--temp 0.7 --top-p 0.8 --top-k 20 --min-p 0 --presence-penalty 1.5";
			extraArgs = "--cache-type-k q8_0 --cache-type-v q8_0 --image-min-tokens 2048";
			apiKey = "off";
		};
		download = {
			repo = "huihui-ai/Huihui-Qwen3.8-27B-abliterated-GGUF";
			files = [ "Huihui-Qwen3.8-27B-abliterated-UD-Q4_K_XL.gguf" "mmproj-model-bf16.gguf" ];
		};
	};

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

	# OS-Software Heretic v3 (the v2 repo was renamed; its files are gone): refusals judged by an LLM,
	# the most credible measurement. Shard 1 is the weights (20.5 GB, all on the GPU); shard 2 is the PLE
	# table (11.5 GB), read from disk on demand (llama.cpp --lazy-mode auto), not in VRAM. Context is 192K, down from 256K to leave room for MTP:
	# 128K left 3.1 GiB of VRAM free. Per token, 10 attention layers keep a q8_0 KV cache (~10.9 KB) plus
	# indexer keys (~2.5 KB at f16); the other 30 layers are recurrent, fixed size. Worst case 256K adds
	# ~1.9 GiB (attention mask included), leaving ~1.2 GiB; 320K would leave ~0.25 GiB. The MTP head
	# (blk.40.nextn) is included and turned on (--spec-type draft-mtp, 2 draft tokens), as on satellite.
	# --cache-reuse is left out: llama.cpp disables it for this model. No API key on its card.
	"qwen4-heretic-v3" = {
		description = "Qwen4-35B-A3B Uncensored Heretic v3 (OS-Software UD-IQ4_XS), MTP on, 192K context, no API key";
		engine = "llama";
		llama = {
			model = "${modelsDir}/Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-IQ4_XS-00001-of-00002.gguf";
			backend = "vulkan";
			ctx = 196608;
			ngl = 999;
			flashAttn = "on";
			parallel = 1;
			reasoning = "full";
			sampleArgs = qwenThinking;
			extraArgs = "--cache-type-k q8_0 --cache-type-v q8_0 --spec-type draft-mtp --spec-draft-n-max 2 -ub 1024";
			apiKey = "off";
		};
		download = {
			repo = "OS-Software/Qwen4-35B-A3B-Uncensored-Heretic-v3-GGUF";
			files = [
				"Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-IQ4_XS-00001-of-00002.gguf"
				"Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-IQ4_XS-00002-of-00002.gguf"
			];
		};
	};

	# NemoChonk Nano 95B-A7B (Mistral, 2026-12-17), uncensored by synthetic0x with Heretic. MXFP4_MOE keeps
	# Mistral's own 4-bit experts. backend "vulkan-next": the released llama.cpp can't load it. 55 GB, so blocks
	# 0-31 keep their experts in RAM (--n-cpu-moe 32); the rest is ~16 GB on the card plus context (estimate:
	# lower the 32 if the VRAM bar has room). The same files serve nemochonk-heretic-carnelian.
	"nemochonk-heretic" = {
		description = "NemoChonk Nano 95B-A7B Heretic (synthetic0x MXFP4), experts in RAM, MTP on, 64K context";
		engine = "llama";
		llama = {
			model = "${modelsDir}/NemoChonk-Nano-95B-A7B-Heretic-MXFP4_MOE-00001-of-00002.gguf";
			backend = "vulkan-next";
			ctx = 65536;
			ngl = 999;
			flashAttn = "on";
			parallel = 1;
			reasoning = "full";
			sampleArgs = "--temp 1.0 --top-p 1.0 --min-p 0.005";
			extraArgs = "--n-cpu-moe 32 --spec-type draft-mtp --spec-draft-n-max 2";
			ramGB = 45;
		};
		download = {
			repo = "synthetic0x/NemoChonk-Nano-95B-A7B-Heretic-GGUF";
			files = [
				"MXFP4_MOE/NemoChonk-Nano-95B-A7B-Heretic-MXFP4_MOE-00001-of-00002.gguf"
				"MXFP4_MOE/NemoChonk-Nano-95B-A7B-Heretic-MXFP4_MOE-00002-of-00002.gguf"
			];
		};
	};

	# ---- Carnelian (engine = "carnelian", modules/carnelian.nix): an RX 7900 XTX engine. ----------------
	# <name>-carnelian is the Carnelian version of the llama.cpp profile <name>: same model files, pick either.
	# The same Qwen4 files as qwen4-heretic-v3, drafting with their own MTP layer. Upstream measured ~205-215
	# tok/s in chat with this quant on a 7900 XTX (its ~300 headline is another, smaller quant). 128K is
	# upstream's limit for it on 24 GB; keep qwen4-heretic-v3 for 192K.
	"qwen4-heretic-v3-carnelian" = {
		description = "Qwen4-35B-A3B Uncensored Heretic v3 (UD-IQ4_XS) on Carnelian, MTP on, 128K context, no API key";
		engine = "carnelian";
		carnelian = { model = "qwen4-heretic-v3"; ctx = 131072; effort = "high"; apiKey = "off"; };
	};

	# The same model in a smaller quant (3.5 bits), the one Carnelian is tuned for: faster, a bit less precise,
	# and 256K fits. Reported on a 7900 XTX for the original model: ~290-310 tok/s on upstream's fixed prompts,
	# ~208 from another user.
	"qwen4-heretic-v3-iq3s-carnelian" = {
		description = "Qwen4-35B-A3B Uncensored Heretic v3 (GSQ-RCO IQ3_S, smaller) on Carnelian, MTP on, 256K context, no API key";
		engine = "carnelian";
		carnelian = { model = "qwen4-heretic-v3-iq3s"; ctx = 262144; effort = "high"; apiKey = "off"; };
	};

	# The same file on Citri. Measured on this box (2026-12-26): code 422-491 tok/s, prose 285-363 without
	# thinking, reading ~4,800-5,700; Carnelian does ~245-275, ~191-209 and ~4,900. The n-gram table is the UD-IQ4_XS quant's second file.
	"qwen4-heretic-v3-iq3s-citri" = {
		description = "Qwen4-35B-A3B Uncensored Heretic v3 (GSQ-RCO IQ3_S, smaller) on Citri/Enigma, fastest, images, 256K context, no API key";
		engine = "llama";
		llama = citriQwen4 // {
			model = "${modelsDir}/Qwen4-35B-A3B-Uncensored-Heretic-v3-GSQ-RCO-IQ3_S-00001-of-00002.gguf";
			ctx = 262144;
			extraArgs = "${citriQwen4Args} --ngram-table ${modelsDir}/Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-IQ4_XS-00002-of-00002.gguf";
		};
		download = {
			repo = "OS-Software/Qwen4-35B-A3B-Uncensored-Heretic-v3-GGUF";
			files = [
				"Qwen4-35B-A3B-Uncensored-Heretic-v3-GSQ-RCO-IQ3_S-00001-of-00002.gguf"
				"Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-IQ4_XS-00002-of-00002.gguf"
				qwen4Mmproj
			];
			also = [ qwen4DrafterDownload ];
		};
	};

	"qwen4-heretic-v3-citri" = {
		description = "Qwen4-35B-A3B Uncensored Heretic v3 (UD-IQ4_XS) on Citri/Enigma, images, 128K context, no API key";
		engine = "llama";
		llama = citriQwen4 // {
			model = "${modelsDir}/Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-IQ4_XS-00001-of-00002.gguf";
			ctx = 131072;
			extraArgs = "${citriQwen4Args}";
		};
		download = {
			repo = "OS-Software/Qwen4-35B-A3B-Uncensored-Heretic-v3-GGUF";
			files = [
				"Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-IQ4_XS-00001-of-00002.gguf"
				"Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-IQ4_XS-00002-of-00002.gguf"
				qwen4Mmproj
			];
			also = [ qwen4DrafterDownload ];
		};
	};

	# The model Enigma LABZ tuned this engine for: another uncensored version, in a still smaller quant. Their
	# figures at temperature 0: code 465 tok/s, prose 283. Uses Heretic's n-gram table, which is the base model's.
	"qwen4-sc117-iq3xxs-citri" = {
		description = "Qwen4-35B-A3B abliterated (SC117 GSQ-RCO IQ3_XXS) on Citri/Enigma, images, 256K context, no API key";
		engine = "llama";
		llama = citriQwen4 // {
			model = "${modelsDir}/Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-abliterated-00001-of-00002.gguf";
			ctx = 262144;
			extraArgs = "${citriQwen4Args} --ngram-table ${modelsDir}/Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-IQ4_XS-00002-of-00002.gguf";
		};
		download = {
			repo = "SC117/Qwen4-35B-A3B-abliterated-GSQ-RCO-GGUF";
			files = [ "Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-abliterated-00001-of-00002.gguf" ];
			also = [
				{ repo = "OS-Software/Qwen4-35B-A3B-Uncensored-Heretic-v3-GGUF"; files = [ "Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-IQ4_XS-00002-of-00002.gguf" qwen4Mmproj ]; }
				qwen4DrafterDownload
			];
		};
	};

	# Not uncensored. Enigma's figures: code 287 tok/s, prose 140, reading ~1,000-1,200.
	"muse-glimmer-30b-citri" = {
		description = "Muse Glimmer 1.5 30B (Unsloth UD-Q4_K_XL) on Citri/Enigma, 500K context, no API key";
		engine = "llama";
		llama = citri // {
			backend = "citri-glimmer";
			model = "${modelsDir}/Muse-Glimmer-1.5-30B-UD-Q4_K_XL.gguf";
			ctx = 500000;
			extraArgs = "--draft ${modelsDir}/dflash-Muse-Glimmer-1.5-30B-Q4_K_M.gguf --cache-mib 4096";
		};
		download = {
			repo = "unsloth/Muse-Glimmer-1.5-30B-GGUF";
			files = [ "Muse-Glimmer-1.5-30B-UD-Q4_K_XL.gguf" "dflash-Muse-Glimmer-1.5-30B-Q4_K_M.gguf" ];
		};
	};

	# The uncensored version of the same quant (Meta's INT4 weights, 44 tensors edited with their scales kept, which
	# Citri's fast Q4_K kernels need; ordinary Q4_K_M files don't load). Drafts with the original model's drafter.
	"muse-glimmer-30b-heretic-citri" = {
		description = "Muse Glimmer 1.5 30B Uncensored Heretic (INT4 Q4_K) on Citri/Enigma, 500K context, no API key";
		engine = "llama";
		llama = citri // {
			backend = "citri-glimmer";
			model = "${modelsDir}/Muse-Glimmer-1.5-30B-Uncensored-Heretic-INT4-Q4_K.gguf";
			ctx = 500000;
			extraArgs = "--draft ${modelsDir}/dflash-Muse-Glimmer-1.5-30B-Q4_K_M.gguf --cache-mib 4096";
		};
		download = {
			repo = "OS-Software/Muse-Glimmer-1.5-30B-Uncensored-Heretic-GGUF";
			files = [ "Muse-Glimmer-1.5-30B-Uncensored-Heretic-INT4-Q4_K.gguf" ];
			also = [ { repo = "unsloth/Muse-Glimmer-1.5-30B-GGUF"; files = [ "dflash-Muse-Glimmer-1.5-30B-Q4_K_M.gguf" ]; } ];
		};
	};

	# The same with images, encoded on the GPU. 360K context: by the engine's own memory plan, ~21.2 of 24 GiB with the
	# drafter and the image encoder both loaded (256K: 20.8, 768K: 23.0). If the encoder doesn't fit, Citri starts with
	# images off (a warning in the log).
	"muse-glimmer-30b-heretic-vision-citri" = {
		description = "Muse Glimmer 1.5 30B Uncensored Heretic (INT4 Q4_K) on Citri/Enigma, images, 360K context, no API key";
		engine = "llama";
		llama = citri // {
			backend = "citri-glimmer";
			model = "${modelsDir}/Muse-Glimmer-1.5-30B-Uncensored-Heretic-INT4-Q4_K.gguf";
			mmproj = "${modelsDir}/mmproj-Muse-Glimmer-1.5-30B-INT4.gguf";
			ctx = 360448;
			extraArgs = "--draft ${modelsDir}/dflash-Muse-Glimmer-1.5-30B-Q4_K_M.gguf --cache-mib 4096";
		};
		download = {
			repo = "OS-Software/Muse-Glimmer-1.5-30B-Uncensored-Heretic-GGUF";
			files = [ "Muse-Glimmer-1.5-30B-Uncensored-Heretic-INT4-Q4_K.gguf" "mmproj-Muse-Glimmer-1.5-30B-INT4.gguf" ];
			also = [ { repo = "unsloth/Muse-Glimmer-1.5-30B-GGUF"; files = [ "dflash-Muse-Glimmer-1.5-30B-Q4_K_M.gguf" ]; } ];
		};
	};

	# The qwen3.8-27b file on Enigma's llama.cpp (ROCm). Text only; their figures: ~120 tok/s, against ~60 for stock.
	"qwen3.8-27b-enigma" = {
		description = "Qwen3.8 27B abliterated (Huihui UD-Q4_K_XL) on Enigma's llama.cpp, MTP on, 256K context, no API key";
		engine = "llama";
		llama = {
			model = "${modelsDir}/Huihui-Qwen3.8-27B-abliterated-UD-Q4_K_XL.gguf";
			backend = "enigma-rocm";
			ctx = 262144;
			ngl = 999;
			flashAttn = "on";
			parallel = 1;
			reasoning = "full";
			sampleArgs = "--temp 1.0 --top-p 0.95 --top-k 20 --min-p 0";
			extraArgs = "-ctk q4_0 -ctv q4_0 -ctkd q4_0 -ctvd q4_0 --cache-ram 8192";
			apiKey = "off";
		};
		download = {
			repo = "huihui-ai/Huihui-Qwen3.8-27B-abliterated-GGUF";
			files = [ "Huihui-Qwen3.8-27B-abliterated-UD-Q4_K_XL.gguf" ];
		};
	};

	# Enigma LABZ's "Mistral 5 Nano 95B": the original NemoChonk (not uncensored) on Pyroclast, their settings except
	# the threads (theirs: 6 of 8 cores). Text only, NONCOMMERCIAL license. Their figures on a 7900 XTX: code 201
	# tok/s, prose 139, reading ~4,400. ngl, flashAttn, parallel, reasoning and sampleArgs do nothing here.
	"mistral-5-nano-95b-pyroclast" = {
		description = "Mistral 5 Nano 95B (NemoChonk, Unsloth UD-Q4_K_XL) on Pyroclast/Enigma, experts in RAM, 500K context, no API key";
		engine = "llama";
		llama = {
			model = "${modelsDir}/NemoChonk-Nano-95B-A7B-Preview-UD-Q4_K_XL-00001-of-00002.gguf";
			backend = "pyroclast";
			ctx = 500000;
			ngl = 999;
			flashAttn = "on";
			parallel = 1;
			reasoning = "low";
			sampleArgs = "";
			extraArgs = "--draft ${modelsDir}/mtp-NemoChonk-Nano-95B-A7B-Preview-Q8_0.gguf --eyes off --threads 12 --ram 50 --park 2 --reserve 0.75 --swaps 32";
			apiKey = "off";
			ramGB = 52;
		};
		download = {
			repo = "unsloth/NemoChonk-Nano-95B-A7B-Preview-GGUF";
			files = [
				"UD-Q4_K_XL/NemoChonk-Nano-95B-A7B-Preview-UD-Q4_K_XL-00001-of-00002.gguf"
				"UD-Q4_K_XL/NemoChonk-Nano-95B-A7B-Preview-UD-Q4_K_XL-00002-of-00002.gguf"
				"mtp-NemoChonk-Nano-95B-A7B-Preview-Q8_0.gguf"
			];
		};
	};

	# Its experts take ~52 GiB of RAM, so not beside Strata (the UI refuses).
	# EXPERIMENTAL: upstream has published no 7900 XTX figures for GGUFs of this model; its fast path is for
	# Strata's own .strata packs, which have no widely used uncensored version yet.
	"nemochonk-heretic-carnelian" = {
		description = "NemoChonk Nano 95B-A7B Heretic (MXFP4) on Carnelian, experts in RAM, MTP on, 128K context (experimental)";
		engine = "carnelian";
		carnelian = { model = "nemochonk-heretic"; ctx = 131072; effort = "high"; };
	};

	# Another uncensored NemoChonk in a smaller quant (3 bits), one upstream tunes for: ~28 GB of RAM instead of ~60.
	# Upstream's figures on a 7900 XTX at 32K context: ~183 tok/s drafting, ~116 without, reading ~1,900-2,000.
	"nemochonk-uncensored-iq3xxs-carnelian" = {
		description = "NemoChonk Nano 95B-A7B Uncensored (GSQ-RCO IQ3_XXS, smaller) on Carnelian, experts in RAM, MTP on, 128K context";
		engine = "carnelian";
		carnelian = { model = "nemochonk-uncensored-iq3xxs"; ctx = 131072; effort = "high"; };
	};

	# ---- Image generation (engine = "comfy"): ComfyUI on one card, 127.0.0.1 only. ---------------------
	# 'nixllm img start <name> [a|b|all]' or pick it in 'nixllm ui'; 'nixllm img gen "<prompt>"' renders.
	# comfy.files are fetched into /var/lib/comfyui/models/<dir>/ ('d' in the UI, 'nixllm img pull <name>');
	# comfy.unet / clip / vae are those files' names. Loader "gguf" = UnetLoaderGGUF (ComfyUI-GGUF, bundled
	# by comfyui-nix), whose files live in models/unet. Sizes are on-disk; a 24 GB card offloads the rest
	# to RAM. ComfyUI runs the text encoder first, then swaps it out for the diffusion model, so encoder +
	# model need not fit together. All repos below are ungated (checked 2026-12-18; Comfy-Org mirrors).

	# Z-Image Turbo: 6B, 8 steps, cfg 1. Fits the card with room to spare (12 GB model, 8 GB encoder).
	"zimage-turbo" = {
		description = "Z-Image Turbo bf16, 8 steps, 1024x1024";
		engine = "comfy";
		comfy = zimageTurbo;
	};

	# Qwen-Image-2512: 20B. fp8 (20 GB) is the one that sits in VRAM (settings = ComfyUI's own 2512
	# blueprint: euler/simple, 50 steps, cfg 4, shift 3.1). The bf16 file (40 GB) runs through RAM offload.
	"qwen-image-2512" = {
		description = "Qwen-Image-2512 fp8 (20 GB), 50 steps cfg 4, 1328x1328";
		engine = "comfy";
		comfy = {
			family = "qwen-image"; loader = "unet"; clipType = "qwen_image";
			unet = "qwen_image_2512_fp8_e4m3fn.safetensors";
			clip = "qwen_2.5_vl_7b_fp8_scaled.safetensors";
			vae = "qwen_image_vae.safetensors";
			steps = 50; cfg = 4.0; sampler = "euler"; scheduler = "simple"; shift = 3.1;
			width = 1328; height = 1328;
			extraArgs = "";
			files = [
				{ repo = "Comfy-Org/Qwen-Image"; file = "split_files/diffusion_models/qwen_image_2512_fp8_e4m3fn.safetensors"; dir = "diffusion_models"; }
				{ repo = "Comfy-Org/Qwen-Image"; file = "split_files/text_encoders/qwen_2.5_vl_7b_fp8_scaled.safetensors"; dir = "text_encoders"; }
				{ repo = "Comfy-Org/Qwen-Image"; file = "split_files/vae/qwen_image_vae.safetensors"; dir = "vae"; }
			];
		};
	};
	"qwen-image-2512-bf16" = {
		description = "Qwen-Image-2512 bf16 (40 GB, offloads to RAM), 50 steps cfg 4";
		engine = "comfy";
		comfy = {
			family = "qwen-image"; loader = "unet"; clipType = "qwen_image";
			unet = "qwen_image_2512_bf16.safetensors";
			clip = "qwen_2.5_vl_7b_fp8_scaled.safetensors";
			vae = "qwen_image_vae.safetensors";
			steps = 50; cfg = 4.0; sampler = "euler"; scheduler = "simple"; shift = 3.1;
			width = 1328; height = 1328;
			extraArgs = "--lowvram";
			files = [
				{ repo = "Comfy-Org/Qwen-Image"; file = "split_files/diffusion_models/qwen_image_2512_bf16.safetensors"; dir = "diffusion_models"; }
				{ repo = "Comfy-Org/Qwen-Image"; file = "split_files/text_encoders/qwen_2.5_vl_7b_fp8_scaled.safetensors"; dir = "text_encoders"; }
				{ repo = "Comfy-Org/Qwen-Image"; file = "split_files/vae/qwen_image_vae.safetensors"; dir = "vae"; }
			];
		};
	};

	# Qwen-Image-Edit-2509: instruction-based editing of an existing image ("remove the hat",
	# "make it night", "swap the background") instead of a pure img2img remix. Same text encoder
	# and VAE as qwen-image-2512. The edit model is the Q4_K_M GGUF (12.2 GiB: with the 9 GB encoder
	# swapped out it sits in VRAM with room, and it is what imaging-all carries beside the VLM).
	# Output size follows the input, scaled to ~1 MP; 'nixllm img edit' feeds it through
	# TextEncodeQwenImageEditPlus (ComfyUI's 2509 template). qwen-image-edit-q4km is the same profile
	# under the name the plan uses; qwen-image-edit-fp8 (~20 GB) is the optional full-size variant.
	"qwen-image-edit" = {
		description = "Qwen-Image-Edit-2509 GGUF Q4_K_M (12.2 GiB), instruction image editing, 40 steps cfg 4";
		engine = "comfy";
		comfy = qwenEditQ4km;
	};
	"qwen-image-edit-q4km" = {
		description = "Qwen-Image-Edit-2509 GGUF Q4_K_M (12.2 GiB), instruction image editing, 40 steps cfg 4";
		engine = "comfy";
		comfy = qwenEditQ4km;
	};
	"qwen-image-edit-fp8" = {
		description = "Qwen-Image-Edit-2509 fp8 (20 GB, too big beside the VLM), instruction image editing, 40 steps cfg 4";
		engine = "comfy";
		comfy = {
			family = "qwen-image-edit"; loader = "unet"; clipType = "qwen_image";
			unet = "qwen_image_edit_2509_fp8_e4m3fn.safetensors";
			clip = "qwen_2.5_vl_7b_fp8_scaled.safetensors";
			vae = "qwen_image_vae.safetensors";
			steps = 40; cfg = 4.0; sampler = "euler"; scheduler = "simple"; shift = 3.1;
			width = 1328; height = 1328;
			extraArgs = "";
			files = [
				{ repo = "Comfy-Org/Qwen-Image-Edit"; file = "split_files/diffusion_models/qwen_image_edit_2509_fp8_e4m3fn.safetensors"; dir = "diffusion_models"; }
				{ repo = "Comfy-Org/Qwen-Image"; file = "split_files/text_encoders/qwen_2.5_vl_7b_fp8_scaled.safetensors"; dir = "text_encoders"; }
				{ repo = "Comfy-Org/Qwen-Image"; file = "split_files/vae/qwen_image_vae.safetensors"; dir = "vae"; }
			];
		};
	};

	# FLUX.2 dev: 32B, guidance-distilled. GGUF from city96 (Q4_K_M 20 GB fits the card once the 18 GB fp8
	# Mistral encoder has run and been offloaded; Q8_0 is 35 GB, so ComfyUI streams part of it from RAM).
	# Stays at 1024 native (20 GB model + 1536^2 activations are tight on 24 GB); 'nixllm img gen -U 2'
	# renders 1024 then latent-upscales + refines to 2048.
	"flux2-dev-q4km" = {
		description = "FLUX.2 dev GGUF Q4_K_M (20 GB), 28 steps, guidance 4, 1024x1024";
		engine = "comfy";
		comfy = {
			family = "flux2"; loader = "gguf"; clipType = "flux2";
			unet = "flux2-dev-Q4_K_M.gguf";
			clip = "mistral_3_small_flux2_fp8.safetensors";
			vae = "flux2-vae.safetensors";
			steps = 28; cfg = 1.0; guidance = 4.0; sampler = "euler"; scheduler = "simple";
			width = 1024; height = 1024;
			extraArgs = "";
			files = [
				{ repo = "city96/FLUX.2-dev-gguf"; file = "flux2-dev-Q4_K_M.gguf"; dir = "unet"; }
				{ repo = "Comfy-Org/Flux-2-Dev"; file = "split_files/text_encoders/mistral_3_small_flux2_fp8.safetensors"; dir = "text_encoders"; }
				{ repo = "Comfy-Org/Flux-2-Dev"; file = "split_files/vae/flux2-vae.safetensors"; dir = "vae"; }
			];
		};
	};
	"flux2-dev-q8" = {
		description = "FLUX.2 dev GGUF Q8_0 (35 GB, RAM offload), 28 steps, guidance 4";
		engine = "comfy";
		comfy = {
			family = "flux2"; loader = "gguf"; clipType = "flux2";
			unet = "flux2-dev-Q8_0.gguf";
			clip = "mistral_3_small_flux2_fp8.safetensors";
			vae = "flux2-vae.safetensors";
			steps = 28; cfg = 1.0; guidance = 4.0; sampler = "euler"; scheduler = "simple";
			width = 1024; height = 1024;
			extraArgs = "--lowvram";
			files = [
				{ repo = "city96/FLUX.2-dev-gguf"; file = "flux2-dev-Q8_0.gguf"; dir = "unet"; }
				{ repo = "Comfy-Org/Flux-2-Dev"; file = "split_files/text_encoders/mistral_3_small_flux2_fp8.safetensors"; dir = "text_encoders"; }
				{ repo = "Comfy-Org/Flux-2-Dev"; file = "split_files/vae/flux2-vae.safetensors"; dir = "vae"; }
			];
		};
	};
}
