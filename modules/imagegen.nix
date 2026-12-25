# Image generation on wrx (2x 7900 XTX, gfx1100): ComfyUI, stable-diffusion.cpp, musubi-tuner.
#
# Choices, and why:
#  - ComfyUI comes from utensils/comfyui-nix (flake input `comfyui-nix`, NixOS module imported in
#    flake.nix). Its `gpuSupport = "rocm"` runs PyTorch from the pre-built pytorch.org ROCm wheels (ROCm
#    7.1 bundled, gfx1100 is the arch upstream validated) inside a Nix-patched Python env, and ships
#    ComfyUI-GGUF. So there is NO torchWithRocm source compile here (nixpkgs' torch+ROCm is hours of
#    build and no cache hit); the cost is ~2 GB of wheels fetched at build time.
#  - stable-diffusion.cpp is nixpkgs' package with the Vulkan backend (RADV already drives llama.cpp on
#    this box). The ROCm/hipblas build would compile for gfx1100 from source with no cache; flip
#    `rocmSupport = true` below if you want it anyway.
#  - musubi-tuner (LoRA training) is NOT packaged: it is a fast-moving Python repo that wants its own
#    torch. `musubi-setup` makes a uv venv with the ROCm torch wheels inside a buildFHSEnv
#    (`musubi-shell`), because manylinux wheels need a /lib64 loader and system-path libs. nix-ld would
#    work too; the FHS env keeps that out of the rest of the system.
#
# Runtime layout:
#   /var/lib/comfyui/models/{checkpoints,diffusion_models,unet,text_encoders,vae,loras}  (group wheel can write)
#   /var/lib/comfyui/{workflows,nixllm}  workflow overrides, the standalone unit's active.json (wheel-writable)
#   /var/lib/comfyui/output/card-<n>, card-<n>/temp   per-card outputs/temp (shared would race)
#   comfyui.service          standalone, 127.0.0.1:8188, both GPUs visible, never started at boot
#   nixcard-comfy-{a,b}      one ComfyUI pinned to one card, 127.0.0.1:<card port>; the 'comfy' engine of
#                            'nixllm ui' / 'nixllm img start' (profiles in nixllm-profiles.nix)
#   nixllm-img               the CLI behind 'nixllm img ...'
{ config, lib, pkgs, ... }:
let
	comfyDir  = "/var/lib/comfyui";
	modelsDir = "${comfyDir}/models";
	comfyPort = 8188;

	# Keep in step with cardInstances in wrx80-local-ai.nix (card -> HIP GPU index, default port).
	cardsDir = "/var/lib/nixllm/cards";
	cardInstances = {
		a = { gpu = 0; port = 8091; };
		b = { gpu = 1; port = 8092; };
	};
	uiProfiles = "/var/lib/nixllm/profiles";

	modelDirs = [ "checkpoints" "diffusion_models" "unet" "text_encoders" "vae" "loras" ];

	# ROCm/PyTorch knobs the task asks for, shared by every ComfyUI unit.
	rocmEnv = {
		TORCH_ROCM_AOTRITON_ENABLE_EXPERIMENTAL = "1";
		PYTORCH_HIP_ALLOC_CONF = "expandable_segments:True";
	};

	comfyPkg = config.services.comfyui.package;

	# PyTorch's own SDPA attention, never xformers: the ROCm env's xformers has no gfx1100 kernels built
	# ("memory_efficient_attention_forward ... ckF is not supported because: operator wasn't built"), and
	# ComfyUI picks xformers whenever it imports, so every KSampler died. Attention flags are one exclusive
	# group in ComfyUI: a profile's extraArgs must not add another (--use-split-cross-attention, ...).
	comfyAttnArgs = [ "--use-pytorch-cross-attention" ];

	# comfy-images (./comfy-images): the OpenAI Images API the galleon box's OpenCode renders through.
	comfyImagesPort = 8195;
	comfyImages = pkgs.callPackage ./comfy-images/package.nix { };

	# A nixllm-ui card, 'comfy' engine: the same ComfyUI, pinned to one GPU, on the card's port.
	# Reads cards/<n>/port (written by the UI / 'nixllm img start') and cards/<n>/comfy.args. Under the
	# 'imaging' engine the card port belongs to the VLM (nixcard-vision-<n>, wrx80-local-ai.nix) and the UI
	# writes cards/<n>/comfy.port (8189 gpu-a / 8190 gpu-b, loopback): that one wins when present.
	mkCardLaunch = n: let i = cardInstances.${n}; in pkgs.writeShellScript "nixcard-comfy-${n}-launch" ''
		set -euo pipefail
		PORT="${toString i.port}"
		if [ -s "${cardsDir}/${n}/port" ]; then PORT="$(tr -dc 0-9 < "${cardsDir}/${n}/port")"; fi
		if [ -s "${cardsDir}/${n}/comfy.port" ]; then PORT="$(tr -dc 0-9 < "${cardsDir}/${n}/comfy.port")"; fi
		ARGS=""
		if [ -f "${cardsDir}/${n}/comfy.args" ]; then ARGS="$(cat "${cardsDir}/${n}/comfy.args")"; fi
		echo "nixllm: starting ComfyUI on GPU ${toString i.gpu}, 127.0.0.1:$PORT"
		# Own temp/ and output/ per card: ComfyUI wipes temp/ at every start and numbers output files by
		# scanning the folder, so two cards sharing them would clobber each other. Models, custom_nodes
		# and user/ stay shared (the asset DB and its lock are off by default in this ComfyUI).
		# shellcheck disable=SC2086
		exec ${comfyPkg}/bin/comfy-ui --listen 127.0.0.1 --port "$PORT" --base-directory ${comfyDir} \
			--temp-directory ${comfyDir}/card-${n} --output-directory ${comfyDir}/output/card-${n} \
			${lib.escapeShellArgs comfyAttnArgs} $ARGS
	'';

	# Every other server that wants this card's VRAM (and the standalone ComfyUI, which sees both).
	# nixcard-vision-<n> is left out on purpose: it is the VLM that shares the card under 'imaging'.
	mkCardConflicts = n: [
		"nixcard-llama-${n}.service" "nixcard-carnelian-${n}.service" "nixstrata-${n}.service" "comfyui.service"
		"nixllm.service" "nixllm-single-a.service" "nixllm-single-b.service"
		"nixllm-double-${n}.service" "nixllm-split-${n}.service" "nixstrata.service"
	];

	mkCardUnit = n: let i = cardInstances.${n}; in {
		description = "ComfyUI (nixllm ui, GPU ${toString i.gpu})";
		conflicts = mkCardConflicts n;
		after = mkCardConflicts n;
		# Pin with ROCR_VISIBLE_DEVICES only (HIP index = KFD node order, as in wrx80-local-ai.nix). Setting
		# HIP_VISIBLE_DEVICES to the same number as well would break card b: ROCr leaves one GPU, HIP
		# renumbers it 0, and HIP_VISIBLE_DEVICES=1 then hides it.
		environment = rocmEnv // {
			ROCR_VISIBLE_DEVICES = toString i.gpu;
			HOME = comfyDir;
		};
		path = [ pkgs.rocmPackages.rocminfo ];
		serviceConfig = {
			Type = "simple";
			ExecStart = mkCardLaunch n;
			User = "comfyui";
			Group = "comfyui";
			WorkingDirectory = comfyDir;
			Restart = "on-failure";
			RestartSec = 5;
			TimeoutStopSec = 20;
			SupplementaryGroups = [ "video" "render" ];
			NoNewPrivileges = true;
			PrivateTmp = true;
			ProtectSystem = "strict";
			ProtectHome = true;
			ReadWritePaths = [ comfyDir ];
		};
	};

	# ---- nixllm-img: 'nixllm img ...' -------------------------------------------------------------
	# Workflow graphs (ComfyUI "API format"), one jq program per model family. $s is the profile's comfy
	# spec, $prompt/$neg/$seed/$w/$h the job. They match the node graphs of the pinned ComfyUI's own
	# blueprints (blueprints/Text to Image (Z-Image-Turbo|Qwen-Image 2512|Flux.2 Dev).json, v0.49.0),
	# minus their optional LoRA switches, but were not run on this box: if a node drifts in an update, export the
	# working graph from the UI with "Save (API format)" to ${comfyDir}/workflows/<family>.json - 'gen'
	# prefers that file (placeholders: %PROMPT% %NEG% %SEED% %WIDTH% %HEIGHT%).
	loaderJq = ''
		(if $s.loader == "gguf"
		 then {class_type: "UnetLoaderGGUF", inputs: {unet_name: $s.unet}}
		 else {class_type: "UNETLoader", inputs: {unet_name: $s.unet, weight_dtype: "default"}} end)
	'';
	# Z-Image Turbo and Qwen-Image: AuraFlow-shifted flow model, a CFG sampler, an LLM text encoder.
	wfSimple = clipTypeJq: negJq: ''
		{
		  "1": ${loaderJq},
		  "2": {class_type: "ModelSamplingAuraFlow", inputs: {model: (if ($s.lora // "") == "" then ["1", 0] else ["0", 0] end), shift: ($s.shift // 3)}},
		  "3": {class_type: "CLIPLoader", inputs: {clip_name: $s.clip, type: ${clipTypeJq}, device: "default"}},
		  "4": {class_type: "VAELoader", inputs: {vae_name: $s.vae}},
		  "5": {class_type: "CLIPTextEncode", inputs: {clip: ["3", 0], text: $prompt}},
		  "6": ${negJq},
		  "7": {class_type: "EmptySD3LatentImage", inputs: {width: $w, height: $h, batch_size: 1}},
		  "8": {class_type: "KSampler", inputs: {model: ["2", 0], positive: ["5", 0], negative: ["6", 0],
		        latent_image: ["7", 0], seed: $seed, steps: $s.steps, cfg: $s.cfg,
		        sampler_name: $s.sampler, scheduler: $s.scheduler, denoise: 1}},
		  "9": {class_type: "VAEDecode", inputs: {samples: ["8", 0], vae: ["4", 0]}},
		  "10": {class_type: "SaveImage", inputs: {images: ["9", 0], filename_prefix: "nixllm"}}
		} + (if ($s.lora // "") == "" then {} else {
		  "0": {class_type: "LoraLoaderModelOnly", inputs: {model: ["1", 0], lora_name: $s.lora, strength_model: ($s.loraStrength // 1)}}
		} end)
	'';
	workflows = {
		# Z-Image Turbo: 8 steps, cfg 1, the negative is a zeroed conditioning.
		zimage = wfSimple ''($s.clipType // "lumina2")''
			''{class_type: "ConditioningZeroOut", inputs: {conditioning: ["5", 0]}}'';
		qwen-image = wfSimple ''($s.clipType // "qwen_image")''
			''{class_type: "CLIPTextEncode", inputs: {clip: ["3", 0], text: $neg}}'';
		# FLUX.2 dev: guidance-distilled; custom-sampler graph with its own scheduler and latent node.
		flux2 = ''
			{
			  "1": ${loaderJq},
			  "3": {class_type: "CLIPLoader", inputs: {clip_name: $s.clip, type: ($s.clipType // "flux2"), device: "default"}},
			  "4": {class_type: "VAELoader", inputs: {vae_name: $s.vae}},
			  "5": {class_type: "CLIPTextEncode", inputs: {clip: ["3", 0], text: $prompt}},
			  "6": {class_type: "FluxGuidance", inputs: {conditioning: ["5", 0], guidance: ($s.guidance // 4)}},
			  "7": {class_type: "EmptyFlux2LatentImage", inputs: {width: $w, height: $h, batch_size: 1}},
			  "8": {class_type: "Flux2Scheduler", inputs: {steps: $s.steps, width: $w, height: $h}},
			  "9": {class_type: "KSamplerSelect", inputs: {sampler_name: $s.sampler}},
			  "10": {class_type: "RandomNoise", inputs: {noise_seed: $seed}},
			  "11": {class_type: "BasicGuider", inputs: {model: (if ($s.lora // "") == "" then ["1", 0] else ["0", 0] end), conditioning: ["6", 0]}},
			  "12": {class_type: "SamplerCustomAdvanced", inputs: {noise: ["10", 0], guider: ["11", 0],
			         sampler: ["9", 0], sigmas: ["8", 0], latent_image: ["7", 0]}},
			  "13": {class_type: "VAEDecode", inputs: {samples: ["12", 0], vae: ["4", 0]}},
			  "14": {class_type: "SaveImage", inputs: {images: ["13", 0], filename_prefix: "nixllm"}}
			} + (if ($s.lora // "") == "" then {} else {
			  "0": {class_type: "LoraLoaderModelOnly", inputs: {model: ["1", 0], lora_name: $s.lora, strength_model: ($s.loraStrength // 1)}}
			} end)
		'';
	};
	workflowFiles = lib.mapAttrs (name: body: pkgs.writeText "wf-${name}.jq" body) workflows;
	workflowDir = pkgs.linkFarm "nixllm-img-workflows"
		(lib.mapAttrsToList (name: path: { name = "${name}.jq"; inherit path; }) workflowFiles);

	# ---- edit / upscale graphs ------------------------------------------------------------------
	# $img / $mask are uploaded file names for LoadImage ($mask "" = none), $d the denoise,
	# $imgw / $imgh the input's pixel size (flux2's scheduler needs them), $w / $h the upscale
	# target. The img2img families re-noise the encoded input; qwen-image-edit scales it to ~1 MP and
	# conditions on it through TextEncodeQwenImageEditPlus (ComfyUI's 2509 template), re-synthesizing the frame.
	# MASKS: white = keep, black = regenerate (what 'nixllm img help' says). ComfyUI's native convention is
	# the opposite (SetLatentNoiseMask resamples where the mask is 1), so every graph reads the mask file
	# with LoadImageMask (red channel) -> InvertMask before SetLatentNoiseMask.
	editSimple = clipTypeJq: negJq: ''
		{
		  "1": ${loaderJq},
		  "2": {class_type: "ModelSamplingAuraFlow", inputs: {model: ["1", 0], shift: ($s.shift // 3)}},
		  "3": {class_type: "CLIPLoader", inputs: {clip_name: $s.clip, type: ${clipTypeJq}, device: "default"}},
		  "4": {class_type: "VAELoader", inputs: {vae_name: $s.vae}},
		  "5": {class_type: "CLIPTextEncode", inputs: {clip: ["3", 0], text: $prompt}},
		  "6": ${negJq},
		  "7": {class_type: "LoadImage", inputs: {image: $img}},
		  "8": {class_type: "VAEEncode", inputs: {pixels: ["7", 0], vae: ["4", 0]}},
		  "9": {class_type: "KSampler", inputs: {model: ["2", 0], positive: ["5", 0], negative: ["6", 0],
		        latent_image: (if $mask == "" then ["8", 0] else ["12", 0] end), seed: $seed, steps: $s.steps, cfg: $s.cfg,
		        sampler_name: $s.sampler, scheduler: $s.scheduler, denoise: $d}},
		  "10": {class_type: "VAEDecode", inputs: {samples: ["9", 0], vae: ["4", 0]}},
		  "11": {class_type: "SaveImage", inputs: {images: ["10", 0], filename_prefix: "nixllm"}}
		} + (if $mask == "" then {} else {
		  "12": {class_type: "SetLatentNoiseMask", inputs: {samples: ["8", 0], mask: ["14", 0]}},
		  "13": {class_type: "LoadImageMask", inputs: {image: $mask, channel: "red"}},
		  "14": {class_type: "InvertMask", inputs: {mask: ["13", 0]}}
		} end)
	'';
	editQwen = ''
		{
		  "1": ${loaderJq},
		  "2": {class_type: "ModelSamplingAuraFlow", inputs: {model: (if ($s.lora // "") == "" then ["1", 0] else ["0", 0] end), shift: ($s.shift // 3)}},
		  "3": {class_type: "CFGNorm", inputs: {model: ["2", 0], strength: 1}},
		  "4": {class_type: "CLIPLoader", inputs: {clip_name: $s.clip, type: ($s.clipType // "qwen_image"), device: "default"}},
		  "5": {class_type: "VAELoader", inputs: {vae_name: $s.vae}},
		  "6": {class_type: "LoadImage", inputs: {image: $img}},
		  "7": {class_type: "ImageScaleToTotalPixels", inputs: {image: ["6", 0], upscale_method: "lanczos", megapixels: ($s.megapixels // 1), resolution_steps: 64}},
		  "8": {class_type: "TextEncodeQwenImageEditPlus", inputs: {clip: ["4", 0], prompt: $prompt, vae: ["5", 0], image1: ["7", 0]}},
		  "9": {class_type: "TextEncodeQwenImageEditPlus", inputs: {clip: ["4", 0], prompt: $neg, vae: ["5", 0], image1: ["7", 0]}},
		  "10": {class_type: "VAEEncode", inputs: {pixels: ["7", 0], vae: ["5", 0]}},
		  "11": {class_type: "KSampler", inputs: {model: ["3", 0], positive: ["8", 0], negative: ["9", 0],
		        latent_image: (if $mask == "" then ["10", 0] else ["14", 0] end), seed: $seed, steps: $s.steps, cfg: $s.cfg,
		        sampler_name: $s.sampler, scheduler: $s.scheduler, denoise: $d}},
		  "12": {class_type: "VAEDecode", inputs: {samples: ["11", 0], vae: ["5", 0]}},
		  "13": {class_type: "SaveImage", inputs: {images: ["12", 0], filename_prefix: "nixllm"}}
		} + (if ($s.lora // "") == "" then {} else {
		  "0": {class_type: "LoraLoaderModelOnly", inputs: {model: ["1", 0], lora_name: $s.lora, strength_model: ($s.loraStrength // 1)}}
		} end) + (if $mask == "" then {} else {
		  "14": {class_type: "SetLatentNoiseMask", inputs: {samples: ["10", 0], mask: ["16", 0]}},
		  "15": {class_type: "LoadImageMask", inputs: {image: $mask, channel: "red"}},
		  "16": {class_type: "InvertMask", inputs: {mask: ["15", 0]}}
		} end)
	'';
	editFlux2 = ''
		{
		  "1": ${loaderJq},
		  "3": {class_type: "CLIPLoader", inputs: {clip_name: $s.clip, type: ($s.clipType // "flux2"), device: "default"}},
		  "4": {class_type: "VAELoader", inputs: {vae_name: $s.vae}},
		  "5": {class_type: "CLIPTextEncode", inputs: {clip: ["3", 0], text: $prompt}},
		  "6": {class_type: "FluxGuidance", inputs: {conditioning: ["5", 0], guidance: ($s.guidance // 4)}},
		  "7": {class_type: "LoadImage", inputs: {image: $img}},
		  "8": {class_type: "VAEEncode", inputs: {pixels: ["7", 0], vae: ["4", 0]}},
		  "9": {class_type: "KSamplerSelect", inputs: {sampler_name: $s.sampler}},
		  "10": {class_type: "RandomNoise", inputs: {noise_seed: $seed}},
		  "11": {class_type: "BasicGuider", inputs: {model: ["1", 0], conditioning: ["6", 0]}},
		  "12": {class_type: "SamplerCustomAdvanced", inputs: {noise: ["10", 0], guider: ["11", 0],
			sampler: ["9", 0], sigmas: ["14", 0], latent_image: (if $mask == "" then ["8", 0] else ["15", 0] end)}},
		  "13": {class_type: "VAEDecode", inputs: {samples: ["12", 0], vae: ["4", 0]}},
		  "14": {class_type: "Flux2Scheduler", inputs: {steps: $s.steps, width: $imgw, height: $imgh}},
		  "18": {class_type: "SaveImage", inputs: {images: ["13", 0], filename_prefix: "nixllm"}}
		} + (if $mask == "" then {} else {
		  "15": {class_type: "SetLatentNoiseMask", inputs: {samples: ["8", 0], mask: ["17", 0]}},
		  "16": {class_type: "LoadImageMask", inputs: {image: $mask, channel: "red"}},
		  "17": {class_type: "InvertMask", inputs: {mask: ["16", 0]}}
		} end)
	'';
	upscaleSimple = clipTypeJq: negJq: ''
		{
		  "1": ${loaderJq},
		  "2": {class_type: "ModelSamplingAuraFlow", inputs: {model: ["1", 0], shift: ($s.shift // 3)}},
		  "3": {class_type: "CLIPLoader", inputs: {clip_name: $s.clip, type: ${clipTypeJq}, device: "default"}},
		  "4": {class_type: "VAELoader", inputs: {vae_name: $s.vae}},
		  "5": {class_type: "CLIPTextEncode", inputs: {clip: ["3", 0], text: $prompt}},
		  "6": ${negJq},
		  "7": {class_type: "LoadImage", inputs: {image: $img}},
		  "8": {class_type: "VAEEncode", inputs: {pixels: ["7", 0], vae: ["4", 0]}},
		  "9": {class_type: "LatentUpscale", inputs: {samples: ["8", 0], width: $w, height: $h, upscale_method: "bislerp"}},
		  "10": {class_type: "KSampler", inputs: {model: ["2", 0], positive: ["5", 0], negative: ["6", 0],
		        latent_image: ["9", 0], seed: $seed, steps: $s.steps, cfg: $s.cfg,
		        sampler_name: $s.sampler, scheduler: $s.scheduler, denoise: 0.35}},
		  "11": {class_type: "VAEDecode", inputs: {samples: ["10", 0], vae: ["4", 0]}},
		  "12": {class_type: "SaveImage", inputs: {images: ["11", 0], filename_prefix: "nixllm"}}
		}
	'';
	upscaleFlux2 = ''
		{
		  "1": ${loaderJq},
		  "3": {class_type: "CLIPLoader", inputs: {clip_name: $s.clip, type: ($s.clipType // "flux2"), device: "default"}},
		  "4": {class_type: "VAELoader", inputs: {vae_name: $s.vae}},
		  "5": {class_type: "CLIPTextEncode", inputs: {clip: ["3", 0], text: $prompt}},
		  "6": {class_type: "FluxGuidance", inputs: {conditioning: ["5", 0], guidance: ($s.guidance // 4)}},
		  "7": {class_type: "LoadImage", inputs: {image: $img}},
		  "8": {class_type: "VAEEncode", inputs: {pixels: ["7", 0], vae: ["4", 0]}},
		  "9": {class_type: "LatentUpscale", inputs: {samples: ["8", 0], width: $w, height: $h, upscale_method: "bislerp"}},
		  "10": {class_type: "KSamplerSelect", inputs: {sampler_name: $s.sampler}},
		  "11": {class_type: "RandomNoise", inputs: {noise_seed: $seed}},
		  "12": {class_type: "BasicGuider", inputs: {model: ["1", 0], conditioning: ["6", 0]}},
		  "13": {class_type: "SamplerCustomAdvanced", inputs: {noise: ["11", 0], guider: ["12", 0],
			sampler: ["10", 0], sigmas: ["14", 0], latent_image: ["9", 0]}},
		  "14": {class_type: "Flux2Scheduler", inputs: {steps: $s.steps, width: $w, height: $h}},
		  "15": {class_type: "VAEDecode", inputs: {samples: ["13", 0], vae: ["4", 0]}},
		  "16": {class_type: "SaveImage", inputs: {images: ["15", 0], filename_prefix: "nixllm"}}
		}
	'';
	editWorkflows = {
		"edit-zimage"          = editSimple ''($s.clipType // "lumina2")''
			''{class_type: "ConditioningZeroOut", inputs: {conditioning: ["5", 0]}}'';
		"edit-qwen-image"      = editSimple ''($s.clipType // "qwen_image")''
			''{class_type: "CLIPTextEncode", inputs: {clip: ["3", 0], text: $neg}}'';
		"edit-qwen-image-edit" = editQwen;
		"edit-flux2"           = editFlux2;
		"upscale-zimage"       = upscaleSimple ''($s.clipType // "lumina2")''
			''{class_type: "ConditioningZeroOut", inputs: {conditioning: ["5", 0]}}'';
		"upscale-qwen-image"   = upscaleSimple ''($s.clipType // "qwen_image")''
			''{class_type: "CLIPTextEncode", inputs: {clip: ["3", 0], text: $neg}}'';
		"upscale-flux2"        = upscaleFlux2;
	};
	editWorkflowFiles = lib.mapAttrs (name: body: pkgs.writeText "wfe-${name}.jq" body) editWorkflows;
	editWorkflowDir = pkgs.linkFarm "nixllm-img-edit-workflows"
		(lib.mapAttrsToList (name: path: { name = "${name}.jq"; inherit path; }) editWorkflowFiles);

	nixllmImg = pkgs.writeShellApplication {
		name = "nixllm-img";
		runtimeInputs = with pkgs; [ curl coreutils gnugrep gnused jq systemd imagemagick ];
		text = ''
			COMFY_DIR="${comfyDir}"
			ACTIVE_F="${comfyDir}/nixllm/active.json"   # the standalone unit's profile (wheel-writable dir)
			MODELS="${modelsDir}"
			CARDS="${cardsDir}"
			PROFILES_NIX=/etc/nixllm/profiles.json
			PROFILES_LOCAL="${uiProfiles}"
			STANDALONE_PORT=${toString comfyPort}
			SYSTEMCTL=/run/current-system/sw/bin/systemctl
			NIXLLM=/run/current-system/sw/bin/nixllm   # 'pull' for the VLM's GGUFs, 'ui -apply' for imaging
			TOKEN_F="''${XDG_CONFIG_HOME:-$HOME/.config}/nixllm/token"

			usage() {
				cat <<-'EOF'
			nixllm img - image-generation models on ComfyUI (nixllm-img)

			  nixllm img list                      image-gen profiles and whether their files are on disk
			  nixllm img pull <profile>            download every file of a profile into ${modelsDir}
			  nixllm img fetch <repo> <file> <dir> download one HF file into ${modelsDir}/<dir>
			  nixllm img start <profile> [a|b|all] load it: a|b = ComfyUI on that card (127.0.0.1:<card port>),
			                                       all (default) = standalone ComfyUI on 127.0.0.1:${toString comfyPort}, both cards
			                                       (stops whatever llama.cpp/Strata runs there first)
			                                       an "imaging" profile (VLM + ComfyUI on one card) needs a|b:
			                                       the VLM takes the card port, ComfyUI 127.0.0.1:8189 (a) / 8190 (b)
			  nixllm img stop [a|b|all]            stop it (default: all ComfyUI units; a card's VLM too)
			  nixllm img status                    which ComfyUI (and imaging VLM) runs, with which profile
			  nixllm img gen "<prompt>" [-o out.png] [-n "<negative>"] [-s seed] [-W px] [-H px] [-U n] [-c a|b]
			                                       one image through the loaded model's workflow
			                                       (-c: that card's ComfyUI; default: first card up, else standalone;
			                                       -U: latent-upscale the result n times (default 2, max 4) with a
			                                       light refine pass, e.g. 1024 -> 2048)
			  nixllm img edit "<prompt>" -i in.png [-o out.png] [-n "<negative>"] [-d denoise] [-s seed] [-m mask.png] [-M edit|remix] [-c a|b]
			                                       edit in.png through the loaded model: the qwen-image-edit family
			                                       does instruction edits ("remove the hat", input scaled to ~1 MP),
			                                       the other families img2img-remix it (-d defaults: 1 for
			                                       qwen-image-edit, 0.6 else).
			                                       A profile with an "edit" sub-spec (imaging-all) does instruction
			                                       edits with it; -M remix (or giving -d) remixes with the main
			                                       model instead (Z-Image img2img); -M edit insists on the edit model.
			                                       -m mask.png: white = keep, black = regenerate (any image; its
			                                       red channel counts - the graphs invert it for ComfyUI).

			The same profiles are in 'nixllm ui' (engines "comfy" and "imaging"; 'nixllm imaging' is the
			preset that also puts the chat LLM on gpu-b). Downloads send HF_TOKEN or the
			'nixllm login' token when there is one (needed only for gated repos). Workflow override:
			${comfyDir}/workflows/<family>.json (ComfyUI "Save (API format)" with %PROMPT% %NEG%
			%SEED% %WIDTH% %HEIGHT% placeholders).
			EOF
			}

			die() { echo "nixllm img: $*" >&2; exit 1; }

			# write a file by rename: card files may belong to another wheel user (the UI runs as llm)
			put() { local f="$1" t; t="$(mktemp "$f.XXXXXX")"; cat > "$t"; chmod 0664 "$t"; mv -f "$t" "$f"; }

			is_num() { case "$1" in "" | *[!0-9]*) return 1 ;; esac; }

			card_port() {
				local p=""
				if [ -s "$CARDS/$1/port" ]; then p="$(tr -dc 0-9 < "$CARDS/$1/port")"; fi
				if [ -z "$p" ]; then
					if [ "$1" = a ]; then p=${toString cardInstances.a.port}; else p=${toString cardInstances.b.port}; fi
				fi
				echo "$p"
			}

			# where the card's ComfyUI listens: comfy.port under 'imaging' (the VLM has the card port)
			comfy_port() {
				if [ -s "$CARDS/$1/comfy.port" ]; then tr -dc 0-9 < "$CARDS/$1/comfy.port"; echo; else card_port "$1"; fi
			}

			hf_token() {
				if [ -n "''${HF_TOKEN:-}" ]; then printf '%s' "$HF_TOKEN"
				elif [ -s "$TOKEN_F" ]; then cat "$TOKEN_F"
				elif [ -s "$HOME/.cache/huggingface/token" ]; then cat "$HOME/.cache/huggingface/token"
				fi
			}

			# profile name -> the comfy- or imaging-engine Profile JSON (Nix profiles win, as in the UI)
			profile_json() {
				local n="$1" j=""
				if [ -f "$PROFILES_NIX" ]; then
					j="$(jq -c --arg n "$n" 'if has($n) then .[$n] + {name: $n} else empty end' "$PROFILES_NIX")"
				fi
				if [ -z "$j" ] && [ -f "$PROFILES_LOCAL/$n.json" ]; then
					j="$(jq -c --arg n "$n" '. + {name: $n}' "$PROFILES_LOCAL/$n.json")"
				fi
				[ -n "$j" ] || die "no profile '$n' (nixllm img list)"
				case "$(printf '%s' "$j" | jq -r .engine)" in
					comfy|imaging) ;;
					*) die "profile '$n' is not an image-gen (comfy or imaging) profile" ;;
				esac
				printf '%s' "$j"
			}

			is_imaging() { [ "$(printf '%s' "$1" | jq -r .engine)" = imaging ]; }

			fetch() {
				local repo="$1" file="$2" dir="$3" out auth=() tok
				case "$dir" in checkpoints|diffusion_models|unet|text_encoders|vae|loras) ;; *) die "bad models dir '$dir'" ;; esac
				tok="$(hf_token)"
				[ -n "$tok" ] && auth=(-H "Authorization: Bearer $tok")
				out="$MODELS/$dir/$(basename "$file")"
				mkdir -p "$MODELS/$dir"
				if [ -s "$out" ]; then echo "nixllm img: have $out"; return 0; fi
				echo "nixllm img: $repo/$file -> $out"
				curl -fL -C - --progress-bar "''${auth[@]}" -o "$out.part" "https://huggingface.co/$repo/resolve/main/$file"
				mv "$out.part" "$out"
			}

			# every file of the profile: the main spec's, plus the edit sub-spec's (imaging-all)
			spec_files() { jq -r '((.comfy.files // []) + (.comfy.edit.files // []))[] | [.repo, .file, .dir] | @tsv' ; }

			# the VLM's GGUFs of an imaging profile: download.files land next to llama.model (as 'nixllm pull' does)
			vlm_downloads() {
				jq -r 'select(.engine == "imaging") | (.llama.model | sub("/[^/]*$"; "")) as $d
					| .download as $dl | ($dl.files // [])[] | [$dl.repo, ., "\($d)/\(split("/") | last)"] | @tsv'
			}

			# ComfyUI files (models/<dir>/<file>), then for imaging the VLM's (absolute paths)
			missing_files() {
				local j; j="$(cat)"
				printf '%s' "$j" | jq -r '((.comfy.files // []) + (.comfy.edit.files // []))[] | [.dir, (.file | split("/") | last)] | @tsv' | sort -u | while IFS=$'\t' read -r d f; do
					[ -s "$MODELS/$d/$f" ] || echo "$d/$f"
				done
				{
					printf '%s' "$j" | jq -r 'select(.engine == "imaging") | .llama.model, (.llama.mmproj // empty)'
					printf '%s' "$j" | vlm_downloads | cut -f3
				} | sort -u | while read -r f; do
					[ -s "$f" ] || echo "$f"
				done
			}

			card_unit() { echo "nixcard-comfy-$1"; }

			stop_card_engines() {
				local n="$1" u
				for u in "nixcard-llama-$n" "nixcard-carnelian-$n" "nixcard-vision-$n" "nixstrata-$n" "nixcard-comfy-$n"; do
					sudo "$SYSTEMCTL" stop "$u" || true
				done
			}

			# Which ComfyUI to talk to: -c a|b pins a card, else the first card that is up, else
			# the standalone unit. Sets SPEC_F / PORT / UNIT; fails when nothing runs.
			find_server() {
				local card="$1" n
				SPEC_F=""; PORT=""; UNIT=""
				for n in ''${card:-a b}; do
					if [ "$(systemctl is-active "$(card_unit "$n")")" = active ]; then
						SPEC_F="$CARDS/$n/comfy.json"; PORT="$(comfy_port "$n")"; UNIT="$(card_unit "$n")"; return 0
					fi
				done
				if [ -z "$card" ] && [ "$(systemctl is-active comfyui)" = active ]; then
					SPEC_F="$ACTIVE_F"; PORT="$STANDALONE_PORT"; UNIT=comfyui; return 0
				fi
				return 1
			}

			# Submit one graph, wait for it, save its first output image to $3.
			run_job() {
				local base="$1" wf="$2" out="$3" resp id hist st img fn sub ty
				# no -f: a 400 carries the node errors, which are the useful part
				resp="$(jq -n --argjson p "$wf" '{prompt: $p}' | curl -sS -H 'Content-Type: application/json' -d @- "$base/prompt")" \
					|| die "cannot reach $base/prompt"
				id="$(printf '%s' "$resp" | jq -r '.prompt_id // empty' 2>/dev/null || true)"
				[ -n "$id" ] || die "ComfyUI rejected the workflow: $(printf '%s' "$resp" | head -c 2000)"
				echo "nixllm img: queued $id on $UNIT ..." >&2
				# A busy ComfyUI (cold model load) can miss a 10 s probe without being dead: only give up when the
				# unit is no longer active, or after 150 consecutive missed probes (10 s timeout each).
				local stall=0
				while :; do
					hist="$(curl -fsS --max-time 10 "$base/history/$id" || true)"
					if [ -n "$hist" ] && [ "$(printf '%s' "$hist" | jq --arg i "$id" 'has($i)' 2>/dev/null)" = true ]; then break; fi
					if curl -fsS --max-time 10 "$base/system_stats" >/dev/null 2>&1; then
						stall=0
					else
						[ "$(systemctl is-active "$UNIT")" = active ] || die "ComfyUI stopped while rendering (journalctl -u $UNIT)"
						stall=$((stall+1))
						[ "$stall" -lt 150 ] || die "ComfyUI stopped answering (150 missed probes) while rendering (journalctl -u $UNIT)"
					fi
					sleep 2
				done
				st="$(printf '%s' "$hist" | jq -r --arg i "$id" '.[$i].status.status_str // "?"')"
				[ "$st" = success ] || die "job ended: $st $(printf '%s' "$hist" | jq -c --arg i "$id" '.[$i].status.messages // empty' | head -c 1500)"
				# The three fields one at a time: read on a tab-separated line collapses the empty subfolder (tab is
				# IFS whitespace), shifting "output" into it and leaving type empty, which /view answers with 400.
				img="$(printf '%s' "$hist" | jq -c --arg i "$id" '[.[$i].outputs[]?.images[]?][0] // empty')"
				[ -n "$img" ] || die "job finished without an image"
				fn="$(jq -r '.filename // ""' <<<"$img")"
				sub="$(jq -r '.subfolder // ""' <<<"$img")"
				ty="$(jq -r '.type // "output"' <<<"$img")"
				curl -fsS -G --data-urlencode "filename=$fn" --data-urlencode "subfolder=$sub" --data-urlencode "type=$ty" \
					"$base/view" -o "$out"
			}

			# Upload a local file into ComfyUI's input dir; echoes the name LoadImage wants.
			upload() {
				local base="$1" f="$2" resp
				resp="$(curl -fsS -F "image=@$f" -F "type=input" -F "overwrite=true" "$base/upload/image")" \
					|| die "cannot upload $f to $base"
				jq -r '.name' <<<"$resp"
			}

			cmd="''${1:-help}"; [ "$#" -gt 0 ] && shift
			case "$cmd" in
				help|-h|--help) usage ;;

				list)
					{
						[ -f "$PROFILES_NIX" ] && jq -r 'to_entries[] | select(.value.engine == "comfy" or .value.engine == "imaging") | .key' "$PROFILES_NIX"
						for f in "$PROFILES_LOCAL"/*.json; do
							if [ -f "$f" ]; then
								case "$(jq -r .engine "$f")" in comfy|imaging) basename "$f" .json ;; esac
							fi
						done
						true
					} 2>/dev/null | sort -u | while read -r n; do
						p="$(profile_json "$n")"
						miss="$(printf '%s' "$p" | missing_files | wc -l)"
						loader="$(printf '%s' "$p" | jq -r .comfy.loader)"
						is_imaging "$p" && loader="$loader+vlm"
						[ "$(printf '%s' "$p" | jq -r '.comfy.edit.family // empty')" = "" ] || loader="$loader+edit"
						printf '%-26s %-10s %-9s %s%s\n' "$n" "$(printf '%s' "$p" | jq -r .comfy.family)" \
							"$loader" "$(printf '%s' "$p" | jq -r .description)" \
							"$([ "$miss" -gt 0 ] && echo "  [$miss file(s) missing: nixllm img pull $n]")"
					done
					;;

				fetch)
					[ "$#" -eq 3 ] || die "usage: nixllm img fetch <repo> <file> <dir>"
					fetch "$1" "$2" "$3"
					;;

				pull)
					[ "$#" -eq 1 ] || die "usage: nixllm img pull <profile>"
					p="$(profile_json "$1")"
					printf '%s' "$p" | spec_files | while IFS=$'\t' read -r r f d; do fetch "$r" "$f" "$d"; done
					# imaging: the VLM's GGUFs into nixllm's models dir ('nixllm pull' re-fetches whole files: skip what is there)
					printf '%s' "$p" | vlm_downloads | while IFS=$'\t' read -r r f out; do
						if [ -s "$out" ]; then echo "nixllm img: have $out"; else "$NIXLLM" pull "$r" "$f"; fi
					done
					;;

				start)
					[ "$#" -ge 1 ] || die "usage: nixllm img start <profile> [a|b|all]"
					name="$1"; target="''${2:-all}"
					p="$(profile_json "$name")"
					miss="$(printf '%s' "$p" | missing_files)"
					[ -z "$miss" ] || die "missing model files (nixllm img pull $name): $(printf '%s' "$miss" | tr '\n' ' ')"
					if is_imaging "$p"; then
						# two units, card files, station map: the UI's apply does all of it the same way
						case "$target" in a|b) ;; *) die "an imaging profile goes on one card: nixllm img start $name a|b" ;; esac
						exec "$NIXLLM" ui -apply "$target=$name"
					fi
					spec="$(printf '%s' "$p" | jq '.comfy')"
					args="$(printf '%s' "$spec" | jq -r '.extraArgs // ""')"
					case "$target" in
						a|b)
							d="$CARDS/$target"
							mkdir -p "$d"
							port="$(card_port "$target")"
							printf '%s\n' "$p" | put "$d/profile.json"
							printf '%s\n' "$spec" | put "$d/comfy.json"
							printf '%s\n' "$args" | put "$d/comfy.args"
							printf '%s\n' "$port" | put "$d/port"
							rm -f "$d/comfy.port"   # a plain comfy profile serves on the card port
							stop_card_engines "$target"
							sudo "$SYSTEMCTL" reset-failed "$(card_unit "$target")" 2>/dev/null || true
							sudo "$SYSTEMCTL" --no-block restart "$(card_unit "$target")"
							echo "nixllm img: $name loading on gpu-$target -> http://127.0.0.1:$port  (nixllm img status)"
							;;
						all)
							printf '%s' "$spec" | jq --arg n "$name" '. + {name: $n}' | put "$ACTIVE_F" \
								|| die "cannot write $ACTIVE_F (is this user in wheel? rebuilt yet?)"
							for n in a b; do stop_card_engines "$n"; done
							sudo "$SYSTEMCTL" --no-block restart comfyui
							echo "nixllm img: $name loading, standalone ComfyUI -> http://127.0.0.1:$STANDALONE_PORT"
							;;
						*) die "target must be a, b or all" ;;
					esac
					;;

				stop)
					t="''${1:-all}"
					for n in a b; do
						if [ "$t" = all ] || [ "$t" = "$n" ]; then
							sudo "$SYSTEMCTL" stop "$(card_unit "$n")" || true
							# an imaging card's VLM goes with it
							if [ "$(systemctl is-active "nixcard-vision-$n")" != inactive ]; then sudo "$SYSTEMCTL" stop "nixcard-vision-$n" || true; fi
						fi
					done
					[ "$t" != all ] || sudo "$SYSTEMCTL" stop comfyui || true
					;;

				status)
					found=0
					for n in a b; do
						u="$(card_unit "$n")"
						if [ "$(systemctl is-active "$u")" = active ]; then
							found=1
							port="$(comfy_port "$n")"
							printf 'gpu-%s  %-10s 127.0.0.1:%s  %s\n' "$n" active "$port" \
								"$(jq -r '.name // "?"' "$CARDS/$n/profile.json" 2>/dev/null)"
						fi
						vs="$(systemctl is-active "nixcard-vision-$n" || true)"
						if [ "$vs" != inactive ]; then
							found=1
							printf 'gpu-%s  %-10s 0.0.0.0:%s    VLM %s (%s)\n' "$n" "$vs" "$(card_port "$n")" \
								"$(basename "$(cat "$CARDS/$n/vision/model" 2>/dev/null || echo '?')")" \
								"$(jq -r '.name // "?"' "$CARDS/$n/profile.json" 2>/dev/null)"
						fi
					done
					if [ "$(systemctl is-active comfyui)" = active ]; then
						found=1
						printf 'all    %-10s 127.0.0.1:%s  %s\n' active "$STANDALONE_PORT" "$(jq -r '.name // .unet // "?"' "$ACTIVE_F" 2>/dev/null)"
					fi
					[ "$found" = 1 ] || echo "nixllm img: no ComfyUI running"
					;;

				gen)
					[ "$#" -ge 1 ] || die "usage: nixllm img gen \"<prompt>\" [-o out.png] [-n neg] [-s seed] [-W px] [-H px] [-U n] [-c a|b]"
					prompt="$1"; shift
					out="./nixllm-$(date +%Y%m%d-%H%M%S).png"; neg=""; seed="$(( (RANDOM << 15) | RANDOM ))"; w=""; h=""; card=""; up=""
					while [ "$#" -gt 0 ]; do
						case "$1" in
							-o) out="$2"; shift 2 ;;
							-n) neg="$2"; shift 2 ;;
							-s) seed="$2"; shift 2 ;;
							-W) w="$2"; shift 2 ;;
							-H) h="$2"; shift 2 ;;
							-U) up="2"; if [ -n "''${2:-}" ] && [ "''${2#-}" = "$2" ]; then up="$2"; shift 2; else shift; fi ;;
							-c) card="$2"; shift 2 ;;
							*) die "unknown option $1" ;;
						esac
					done
					case "$card" in ""|a|b) ;; *) die "-c takes a or b" ;; esac
					is_num "$seed" || die "seed must be a non-negative integer"
					find_server "$card" || die "no ComfyUI is running (nixllm img start <profile>)"
					[ -s "$SPEC_F" ] || die "no model spec at $SPEC_F (start it with nixllm img start / nixllm ui)"
					base="http://127.0.0.1:$PORT"
					curl -fsS --max-time 3 "$base/system_stats" >/dev/null || die "ComfyUI at $base is not answering yet"

					fam="$(jq -r .family "$SPEC_F")"
					[ -n "$w" ] || w="$(jq -r .width "$SPEC_F")"
					[ -n "$h" ] || h="$(jq -r .height "$SPEC_F")"
					{ is_num "$w" && is_num "$h"; } || die "width/height must be integers (got $w x $h)"
					if [ -s "$COMFY_DIR/workflows/$fam.json" ]; then
						wf="$(sed -e "s|%SEED%|$seed|g" -e "s|%WIDTH%|$w|g" -e "s|%HEIGHT%|$h|g" "$COMFY_DIR/workflows/$fam.json" \
							| jq --arg p "$prompt" --arg n "$neg" 'walk(if type == "string" then gsub("%PROMPT%"; $p) | gsub("%NEG%"; $n) else . end)')"
					else
						jqf="${workflowDir}/$fam.jq"
						[ -f "$jqf" ] || die "no workflow for family '$fam'"
						wf="$(jq -n --argjson s "$(jq -c . "$SPEC_F")" --arg prompt "$prompt" --arg neg "$neg" \
							--argjson seed "$seed" --argjson w "$w" --argjson h "$h" \
							"$(cat "$jqf")")"
					fi
					run_job "$base" "$wf" "$out"
					if [ -n "$up" ]; then
						is_num "$up" || die "-U takes an integer 1-4"
						{ [ "$up" -ge 1 ] && [ "$up" -le 4 ]; } || die "-U takes an integer 1-4"
						nw=$(( w * up )); nh=$(( h * up ))
						{ [ "$nw" -le 4096 ] && [ "$nh" -le 4096 ]; } || die "upscaled ''${nw}x$nh exceeds 4096"
						case "$fam" in
							flux2) wfj=upscale-flux2 ;;
							zimage|qwen-image) wfj="upscale-$fam" ;;
							*) die "no upscale workflow for family '$fam'" ;;
						esac
						imgname="$(upload "$base" "$out")"
						wf="$(jq -n --argjson s "$(jq -c . "$SPEC_F")" --arg prompt "$prompt" --arg neg "$neg" \
							--argjson seed "$(( seed + 1 ))" --argjson w "$nw" --argjson h "$nh" --arg img "$imgname" \
							"$(cat "${editWorkflowDir}/$wfj.jq")")"
						run_job "$base" "$wf" "$out"
						echo "nixllm img: upscaled ''${up}x -> ''${nw}x$nh" >&2
					fi
					echo "$out"
					;;

				edit)
					[ "$#" -ge 1 ] || die "usage: nixllm img edit \"<prompt>\" -i in.png [-o out.png] [-n neg] [-d denoise] [-s seed] [-m mask.png] [-M edit|remix] [-c a|b]"
					prompt="$1"; shift
					img=""; out=""; neg=""; seed="$(( (RANDOM << 15) | RANDOM ))"; d=""; mask=""; card=""; mode=""
					while [ "$#" -gt 0 ]; do
						case "$1" in
							-i) img="$2"; shift 2 ;;
							-o) out="$2"; shift 2 ;;
							-n) neg="$2"; shift 2 ;;
							-d) d="$2"; shift 2 ;;
							-s) seed="$2"; shift 2 ;;
							-m) mask="$2"; shift 2 ;;
							-M) mode="$2"; shift 2 ;;
							-c) card="$2"; shift 2 ;;
							*) die "unknown option $1" ;;
						esac
					done
					case "$card" in ""|a|b) ;; *) die "-c takes a or b" ;; esac
					{ [ -n "$img" ] && [ -s "$img" ]; } || die "-i needs an existing image file"
					{ [ -z "$mask" ] || [ -s "$mask" ]; } || die "-m needs an existing mask file"
					is_num "$seed" || die "seed must be a non-negative integer"
					find_server "$card" || die "no ComfyUI is running (nixllm img start <profile>)"
					[ -s "$SPEC_F" ] || die "no model spec at $SPEC_F (start it with nixllm img start / nixllm ui)"
					base="http://127.0.0.1:$PORT"
					curl -fsS --max-time 3 "$base/system_stats" >/dev/null || die "ComfyUI at $base is not answering yet"
					case "$mode" in ""|edit|remix) ;; *) die "-M takes edit or remix" ;; esac
					# Which model edits: a profile's "edit" sub-spec (imaging-all: Qwen-Image-Edit beside Z-Image) wins
					# unless the user asks for a remix (-M remix, or -d: a denoise strength is an img2img notion).
					espec="$(jq -c . "$SPEC_F")"
					if [ "$mode" != remix ] && { [ "$mode" = edit ] || [ -z "$d" ]; } && jq -e '.edit.unet' "$SPEC_F" >/dev/null 2>&1; then
						espec="$(jq -c '.edit' "$SPEC_F")"
					fi
					fam="$(jq -r .family <<<"$espec")"
					if [ "$mode" = edit ] && [ "$fam" != qwen-image-edit ]; then
						die "the loaded profile cannot instruction-edit (family $fam): load imaging-all or qwen-image-edit-q4km (nixllm ui)"
					fi
					[ -n "$out" ] || out="./nixllm-edit-$(date +%Y%m%d-%H%M%S).png"
					# Denoise defaults: the edit model re-synthesizes the whole frame (1); the other
					# families remix the input, where 0.6 keeps the composition and changes the look.
					if [ -z "$d" ]; then
						case "$fam" in qwen-image-edit) d="1" ;; *) d="0.6" ;; esac
					fi
					case "$d" in *[!0-9.]*) die "denoise must be a number between 0 and 1" ;; esac
					case "$fam" in
						qwen-image-edit) wfj=edit-qwen-image-edit ;;
						zimage) wfj=edit-zimage ;;
						qwen-image) wfj=edit-qwen-image ;;
						flux2) wfj=edit-flux2 ;;
						*) die "no edit workflow for family '$fam'" ;;
					esac
					imgname="$(upload "$base" "$img")"
					maskname=""
					[ -z "$mask" ] || maskname="$(upload "$base" "$mask")"
					# flux2's scheduler needs the input's pixel size; the other families take it from the image.
					imgw=0; imgh=0
					if [ "$fam" = flux2 ]; then read -r imgw imgh <<<"$(identify -format '%w %h' "$img")"; fi
					wf="$(jq -n --argjson s "$espec" --arg prompt "$prompt" --arg neg "$neg" \
						--argjson seed "$seed" --arg img "$imgname" --arg mask "$maskname" --argjson d "$d" \
						--argjson imgw "$imgw" --argjson imgh "$imgh" --argjson w 0 --argjson h 0 \
						"$(cat "${editWorkflowDir}/$wfj.jq")")"
					run_job "$base" "$wf" "$out"
					echo "$out"
					;;

				*) usage >&2; exit 1 ;;
			esac
		'';
	};

	# ---- musubi-tuner: uv venv inside an FHS env -----------------------------------------------------
	musubiHome = "/var/lib/musubi-tuner";
	torchIndex = "https://download.pytorch.org/whl/rocm7.1"; # same ROCm line comfyui-nix's wheels use
	musubiFhs = pkgs.buildFHSEnv {
		name = "musubi-shell";
		targetPkgs = p: with p; [
			uv git gcc gnumake python312 zlib stdenv.cc.cc.lib libdrm numactl elfutils ncurses openssl
			libGL glib curl which
		];
		profile = ''
			export TORCH_ROCM_AOTRITON_ENABLE_EXPERIMENTAL=1
			export PYTORCH_HIP_ALLOC_CONF=expandable_segments:True
			export UV_PYTHON_PREFERENCE=only-system
			export UV_CACHE_DIR=${musubiHome}/.uv-cache
			[ -f ${musubiHome}/.venv/bin/activate ] && . ${musubiHome}/.venv/bin/activate
			cd ${musubiHome}/musubi-tuner 2>/dev/null || cd ${musubiHome}
		'';
		runScript = "bash";
	};
	musubiSetup = pkgs.writeShellApplication {
		name = "musubi-setup";
		runtimeInputs = [ musubiFhs pkgs.coreutils ];
		text = ''
			# One-time (re-runnable) install of kohya-ss/musubi-tuner into ${musubiHome}.
			# Training: 'musubi-shell', then e.g. 'accelerate launch src/musubi_tuner/zimage_train_network.py ...'
			cd ${musubiHome} || { echo "musubi-setup: ${musubiHome} missing (rebuild first)" >&2; exit 1; }
			musubi-shell -c '
				set -e
				cd ${musubiHome}
				[ -d musubi-tuner/.git ] || git clone https://github.com/kohya-ss/musubi-tuner
				[ -d .venv ] || uv venv --python 3.12 .venv
				. .venv/bin/activate
				# ROCm torch first: musubi-tuner'"'"'s requirement is satisfied by it, so uv never pulls the CUDA wheel
				uv pip install torch torchvision --index-url ${torchIndex}
				uv pip install -e ./musubi-tuner
				python -c "import torch; print(\"torch\", torch.__version__, \"hip\", torch.version.hip, \"gpu\", torch.cuda.is_available())"
			'
		'';
	};
in
{
	# ComfyUI: comfyui-nix's module (imported in flake.nix) with the ROCm wheel runtime. Listens on
	# 127.0.0.1 only; reach it with an ssh/Super Matrix forward. Started on demand, like the nixllm units.
	services.comfyui = {
		enable = true;
		gpuSupport = "rocm";
		listenAddress = "127.0.0.1";
		port = comfyPort;
		dataDir = comfyDir;
		openFirewall = false;
		environment = rocmEnv;
		# Per-model flags (--lowvram ...) reach the card units through the profile's extraArgs (comfy.args);
		# the standalone unit takes none: add them here if you want them.
		extraArgs = comfyAttnArgs;
	};
	systemd.services.comfyui = {
		wantedBy = lib.mkForce [ ];
		# the standalone unit sees both cards, so it excludes every llama.cpp/Strata server and the card units
		conflicts = [
			"nixcard-comfy-a.service" "nixcard-comfy-b.service"
			"nixcard-llama-a.service" "nixcard-llama-b.service" "nixstrata-a.service" "nixstrata-b.service"
			"nixcard-vision-a.service" "nixcard-vision-b.service"
			"nixcard-carnelian-a.service" "nixcard-carnelian-b.service"
			"nixllm.service" "nixllm-single-a.service" "nixllm-single-b.service"
			"nixllm-double-a.service" "nixllm-double-b.service" "nixllm-split-a.service" "nixllm-split-b.service"
			"nixstrata.service"
		];
	};

	systemd.services.nixcard-comfy-a = mkCardUnit "a";
	systemd.services.nixcard-comfy-b = mkCardUnit "b";

	# OpenAI Images API (POST /v1/images/generations, model "comfy") for OpenCode's image tool on the
	# galleon box: each request is one 'nixllm-img gen' on whatever ComfyUI is loaded (503 when none).
	# LAN, no auth - the same exposure as the llama.cpp card ports. It never starts or stops a model.
	systemd.services.comfy-images = {
		description = "OpenAI Images API -> ComfyUI (nixllm img gen)";
		wantedBy = [ "multi-user.target" ];
		after = [ "network.target" ];
		environment.HOME = comfyDir; # nixllm-img reads $HOME under set -u
		serviceConfig = {
			ExecStart = "${lib.getExe comfyImages} -listen :${toString comfyImagesPort} -nixllm-img ${lib.getExe nixllmImg}";
			# comfyui: reads cards/<n>/* and the standalone unit's active.json (comfyDir is 0750 comfyui)
			User = "comfyui";
			Group = "comfyui";
			Restart = "on-failure";
			RestartSec = 5;
			PrivateTmp = true;
			NoNewPrivileges = true;
			ProtectSystem = "strict";
			ProtectHome = true;
		};
	};
	networking.firewall.allowedTCPPorts = [ comfyImagesPort ];

	# Model folders. The comfyui user owns them, group wheel (which includes llm) may write, so
	# 'nixllm img pull' needs no sudo. The ACL lets wheel traverse the 0750 data dir the module creates.
	systemd.tmpfiles.rules = [
		"a+ ${comfyDir} - - - - g:wheel:--x"
		"d ${modelsDir} 2775 comfyui wheel -"
		"d ${comfyDir}/workflows 2775 comfyui wheel -"
		"d ${comfyDir}/nixllm 2775 comfyui wheel -"
		"d ${musubiHome} 2775 root wheel -"
	] ++ map (d: "d ${modelsDir}/${d} 2775 comfyui wheel -") modelDirs;

	# 'nixllm ui' and 'nixllm img' run as llm / a wheel user: exactly these systemctl calls, no password.
	security.sudo.extraRules = [{
		users = [ "llm" ];
		commands = map (command: { inherit command; options = [ "NOPASSWD" ]; })
			(lib.concatMap (u: map (a: "/run/current-system/sw/bin/systemctl ${a} ${u}") [
				"stop" "--no-block stop" "--no-block restart" "reset-failed"
			]) [ "nixcard-comfy-a" "nixcard-comfy-b" "comfyui" ]);
	}];

	environment.systemPackages = [
		nixllmImg
		musubiFhs
		musubiSetup
		(pkgs.stable-diffusion-cpp.override { vulkanSupport = true; })
		pkgs.rocmPackages.rocminfo
		pkgs.rocmPackages.rocm-smi
		pkgs.uv
	];

	# ROCm userspace for the tools above (Vulkan/RADV is already enabled by wrx80-local-ai.nix).
	hardware.graphics.enable = true;
	hardware.graphics.extraPackages = [ pkgs.rocmPackages.clr.icd ];
	# /dev/kfd and /dev/dri need video/render; the comfyui user gets them through the units'
	# SupplementaryGroups, the interactive tools through the login user's groups (llm already has both).
	users.users.comfyui.extraGroups = [ "video" "render" ];
}
