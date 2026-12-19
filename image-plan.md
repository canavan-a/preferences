# Plan: human realism + image editing on the nixllm image stack

## Priority (user, 2026-12-19)
1. **Generation — people/photorealism first.** Z-Image Turbo + realism LoRA; free win found 2026-12-19:
   **shift 2 instead of 3** brings pores back and costs nothing (robertcreative.com tested). LoRA candidates:
   Realistic Snapshot (civitai 2268008 v3.5, 162 MB, best framing/hands), PhotorealTouch Z-IMAGE (civitai
   1464286, 446 MB, pores without imposing identity, str 0.6), Radiant Realism Pro (civitai 2395852, glam
   beauty), JosephMinchala/JosephMinchala-skin-texture-zturbo-v45 (HF, easiest auto-fetch). FaceDetailer
   (impact-pack) after that; flux2-dev T3 swap-in stays the best-skin option for sessions.
2. **Edit** — Qwen-Image-Edit-2509 Q4_K_M + Lightning LoRA (8 steps, cfg 1, committed 473afab). Then kill
   the ~10-min per-job load tax: drop --disable-smart-memory so consecutive edits cache in VRAM (card a
   peaked at only 17.87/25.75 GiB), and/or swap the 9.4 GB fp8 text encoder for a GGUF Q4_K_M (~4.7 GB) so
   TE + UNet (16.9 GB) fit beside the resident VLM and stay cached. Target: first edit ~5 min, later edits ~1-2 min.
3. **Image input encoding (VLM)** — lowest priority. qwen3-vl-8b stays; trim (mmproj F16->Q8_0, -0.6 GiB)
   or step down to 4B only if VRAM pressure demands it for 1+2.
**All three resident at once (imaging-all, no swaps), "reasonable time": gen seconds, edit ~1-2 min, decode_image instant.**

## Requirements (added)
1. The whole image stack — realism LoRAs, FaceDetailer, image editing — is runnable from `nixllm ui`
   on wrx as **profiles/engines** (pick a profile on a card, see it, edit it, download its files),
   not just `nixllm img` CLI flags.
2. It runs **side-by-side with the Qwen4-35B-A3B chat LLM on the OTHER GPU**: wrx has 2× RX 7900 XTX
   24 GB. 35B on one card via llama.cpp, the ComfyUI image stack on the other, with a real VRAM budget
   and no contention (VRAM, host RAM, ports, systemd conflicts).

## Current setup (facts, don't re-derive)

**Box layout**
- `galleon` (this box, "nixos", formerly named `badger` in the flake): runs super-badger app + opencode-serve. No AMD GPU. Does no image work itself.
- `wrx` ("nixllm"): the image box. 2× RX 7900 XTX (24 GB each, gfx1100), built from the same
  `/etc/nixos` flake via `comfyui-nix`. Cards (imagegen.nix `cardInstances`): **gpu-a = HIP/KFD index 0,
  port 8091; gpu-b = index 1, port 8092**.
- Card layout convention already baked into the files: **gpu-a = vision/imaging, gpu-b = main chat**
  (nixllm-profiles.nix comments; galleon.nix `home-nixllm-vision` → 8091, `home-nixllm-vl-b` → 8092).
  This plan keeps it: **Qwen4-35B-A3B on gpu-b (8092), image stack on gpu-a (8091).**

**Ports / units on wrx** (verified in staged imagegen.nix + nixllm-profiles.nix)
| what | unit | bind | port |
|---|---|---|---|
| chat 35B (llama.cpp, `llama` engine) | `nixcard-llama-b` | LAN | 8092 |
| VLM sidecar (`imaging` engine) | `nixcard-vision-a` | LAN (0.0.0.0) | 8091 |
| ComfyUI under `imaging` | `nixcard-comfy-a` | 127.0.0.1 | **8189** (`cards/a/comfy.port`) |
| ComfyUI under plain `comfy` engine | `nixcard-comfy-a` | 127.0.0.1 | **8091** (the card port; no VLM then) |
| OpenAI Images bridge | `comfy-images` | LAN, no auth | 8195 |
| standalone ComfyUI (both GPUs) | `comfyui` | 127.0.0.1 | 8188 — **maintenance only, see below** |
(8190 is `nixcard-comfy-b` under `imaging` — not used in this layout.)
Correction to the old note: 8189/8190 are only the *imaging* ports; a plain `comfy` profile serves on the card port.

**Image output path (chat → picture)**
- super-badger app Settings → Tools → Image generation → URL `http://nixllm:8195/v1`, model `comfy`.
- `comfy-images` Go bridge on wrx (:8195) → shells out to `nixllm-img gen` against whatever
  ComfyUI is up (`find_server`: first card that is active, a then b, then standalone; no card pin).
  Model field ignored; 503 when none loaded; clamps size to 256–2048, multiples of 16; jobs serialize
  (one mutex, one GPU). With chat on b and ComfyUI only ever on a, "first card up" is always a — fine.
- OpenCode's `experimental_image_generate` sends NO size → the profile's `width`/`height`
  defaults in `nixllm-profiles.nix` are the only resolution lever.

**Image input path (picture → chat)**
- The Qwen4-35B-A3B profiles have **no mmproj → text-only**. Image input therefore needs the VLM sidecar:
  `qwen3-vl-8b` on gpu-a's port 8091 (OpenCode provider `home-nixllm-vision`). `decode_image` reads
  through it. This is why the image card normally runs the `imaging` engine (VLM + ComfyUI), not bare `comfy`.
- `imaging-zimage-qwen3vl` packs VLM + ComfyUI zimage on ONE card: VLM resident, ComfyUI
  `--disable-smart-memory --reserve-vram 9`. Designed for exactly this layout (chat gets the other card).

**nixllm ui today** (what the staged files prove; the ui source itself is NOT in /home/badger/plan-src — see Phase 0)
- Engines already in the ui: `llama`, `strata`, `comfy`, `imaging`. Built-in profiles = `nixllm-profiles.nix`
  → `/etc/nixllm/profiles.json`; ui-saved profiles ('e' in card view) → `/var/lib/nixllm/profiles/<name>.json`;
  'd' downloads a profile's files; `nixllm ui -apply <card>=<profile>` is the scripted path (what
  `nixllm img start` uses for `imaging`).
- Per-card state lives in `/var/lib/nixllm/cards/<n>/`: `profile.json`, `comfy.json` (the spec `nixllm-img`
  reads), `comfy.args` (profile `extraArgs`), `port`, `comfy.port`, `vision/model`.
  **Consequence: any new field added to a profile's `comfy` spec reaches `nixllm-img` with no extra plumbing.**
- `nixllm img fetch <repo> <file> <dir>` already works for `loras` (the allowlist at imagegen.nix:394 and
  `modelDirs` include it); other dirs (e.g. `ultralytics/bbox`) are rejected today.

**Model profiles today** (`/etc/nixos/modules/nixllm-profiles.nix`)
- `zimage-turbo`: Z-Image Turbo bf16, 8 steps, 1024², cfg 1 (turbo, no negatives worth).
- `qwen-image-2512` fp8 (50 steps, cfg 4, 1328²) and bf16 variant (40 GB, RAM-offload, `--lowvram`).
- `flux2-dev-q4km` (20 GB, 28 steps, guidance 4, 1024²) + `flux2-dev-q8` (35 GB, streams from RAM, `--lowvram`).
- Chat: `qwen4-abl-satellite` (IQ4_XS, 64K, MTP), `qwen4-heretic-v3` (UD-IQ4_XS 20.5 GB on GPU + 11.5 GB PLE
  table read from disk, 192K, MTP, no API key) — either is "the 35B".
- Workflows: jq graphs in `imagegen.nix` per family (zimage/qwen-image/flux2), `%PROMPT%`/`%NEG%`
  substitution, spec JSON drives sampler/size. The graphs are modelled on ComfyUI v0.49.0's blueprints
  and per the file's own comment **have not been run on this box** (fallback: export "Save (API format)"
  to `/var/lib/comfyui/workflows/<family>.json`).

**Staged, validated, NOT installed** (`/tmp/joi/nixedit/`; copy at `/home/badger/plan-src/nixedit/`):
- `imagegen.nix` (43489 B): adds `nixllm img edit` (img2img per family; qwen-image-edit via
  ReferenceLatent), `gen -U n` latent-upscale + refine (denoise 0.35, 1024→2048), `-m mask.png`
  via SetLatentNoiseMask, upload/run_job helpers. Sizes match. Treat "all 7 jq graphs tested" as
  *jq-valid*, not GPU-run (see mask bug below).
- `nixllm-profiles.nix` (15587 B): adds `qwen-image-edit` profile (Qwen-Image-Edit-2509 fp8
  ~20 GB from Comfy-Org/Qwen-Image-Edit; reuses qwen-image's encoder+VAE), zimage default 1328².
- `comfy-images/main.go` (12526 B): `/v1/images/edits` — multipart (image/image[]/mask) and
  JSON (image_b64/images_b64/mask_b64), n images × n variants, b64_json out. Passes the mask file
  through untouched. Goes to `modules/comfy-images/main.go`; imagegen.nix does
  `callPackage ./comfy-images/package.nix` — `package.nix` is not in the staged dir, so it must already
  exist in /etc/nixos (check before `cp`; the binary in the staged dir is not what gets installed).
- **Known gap in the staged mask path:** the mask nodes wire `LoadImage` slot 0 (an IMAGE) into
  `SetLatentNoiseMask.mask` (needs a MASK). ComfyUI should reject that on validation, and even when
  accepted, `LoadImage`'s mask output comes from the alpha channel, not luminance. Fix in Phase 1:
  use `LoadImageMask` (channel red) → MASK, whose native semantic is **white = regenerate**; if the
  documented "white = keep, black = regenerate" is wanted, add `InvertMask`. Pick one, make help +
  bridge agree (OpenAI's own convention is transparent = edit; decide whether the bridge converts alpha).
- Also note (mask-less flux2 edit): nodes 15/16 are always emitted but unreferenced when `$mask == ""` — harmless.

## Design: card split, VRAM budget, contention

**Rule: the chat card is never touched by image work, and the image card never holds chat.**
- gpu-b: `qwen4-heretic-v3` or `qwen4-abl-satellite`, alone. It is already full — heretic: 19.1 GiB
  weights + KV leaves only ~1.2–3 GiB free depending on ctx (its own comments: 128K left 3.1 GiB;
  256K would leave ~1.2 GiB). **No image component may ever land on gpu-b**, not even a small one.
- gpu-a: image stack. 24 GiB card ≈ 24576 MiB; assume ~0.5 GiB of ROCm/Vulkan context overhead per
  process → ~23.5 GiB usable. The `imaging` engine keeps the VLM resident; the target is the single
  `imaging-all` profile below.

**TARGET END-STATE (gpu-a): ONE `imaging` profile, `imaging-all`, with all three capabilities and no swap-ins:**
- *read* — `qwen3-vl-8b` (llama.cpp, resident, port 8091) for `decode_image`;
- *generate* — Z-Image Turbo (+ realism LoRA, FaceDetailer, `-U`);
- *edit* — **both** Z-Image img2img remix (`-d 0.6`) **and** true instruction editing via Qwen-Image-Edit-2509
  as a **GGUF quant** (`loader = "gguf"`), in the same ComfyUI process.
No T3 swap-in and no `--lowvram` RAM-offload crawling for any of the three. The T3 swap story below survives only
as the fallback (Phase 2 fails its VRAM gate) and for the big profiles (flux2, qwen-image-2512/bf16).

**What "all resident" really means (the key to the math):** only the **VLM** is permanently in VRAM. ComfyUI runs
one job at a time (bridge mutex) with `--disable-smart-memory`: it loads *that job's* UNet, runs, unloads (reload
comes from the 128 GB host page cache, seconds). The Z-Image UNet and the edit UNet therefore **never coexist**:
the ComfyUI budget is `max(zimage, edit) + activations`, **not the sum**. Same for text encoders (Z-Image
`qwen_3_4b` ≈ 8 GB, edit `qwen_2.5_vl_7b_fp8` ≈ 9 GB each swap out before their UNet loads; transient VLM 8.5 + 9 =
17.5, fine). The candidate's "8.5 + 12 + 11–12" over-counts; the real constraint is
**VLM + the biggest single UNet + that job's activations ≤ ~23.5 GiB.**

**Findings behind the choice** (the planning session had no web access — items marked UNVERIFIED are from
recall and are re-checked in Phase 0):
- *Stack support (verified in source):* `loaderJq` (imagegen.nix:126) selects `UnetLoaderGGUF` vs `UNETLoader` on
  `comfy.loader`, independent of `family`. `editQwen` does `loaderJq` → `CLIPLoader(type = clipType // "qwen_image")`
  → `ReferenceLatent`. So `family = "qwen-image-edit"; loader = "gguf"; clipType = "qwen_image"; unet = "<quant>.gguf"`
  runs through the existing graph with **no change to loading** (ComfyUI-GGUF is already bundled for flux2; GGUF
  files go in `models/unet`, `dir = "unet"` as the flux2 entries do). Text encoder and VAE stay the safetensors ones
  from the fp8 profile. ComfyUI-GGUF supports the Qwen-Image architecture (UNVERIFIED for the installed pin: check
  the bundled version loads one).
- *Quants that exist (UNVERIFIED):* **QuantStack/Qwen-Image-Edit-2509-GGUF** (and QuantStack/Qwen-Image-Edit-GGUF for
  the original); city96 made the *base* `Qwen-Image-gguf`, probably not the edit models. Expected sizes for the 20B DiT
  (as city96's Qwen-Image quants): Q3_K_M ≈ 9.7 GB, Q4_K_S ≈ 12.1, **Q4_K_M ≈ 13.1 GB (12.2 GiB)**, Q5_K_S ≈ 14.1,
  Q5_K_M ≈ 15 GB (14 GiB), Q6_K ≈ 16.8, Q8_0 ≈ 21.8; fp8 ≈ 20.4 GB = 19 GiB. **So "Q4_K_M ~11–12 GB" is ~1 GB too
  low and Q5 is ~14 GiB.** Exact filenames: Phase 0.
- *Quality/speed:* Q4_K_M is close to fp8 for edit/instruction following; Q4_K_S/Q3 start losing fine detail. GGUF
  dequantizes per layer: expect ~10–25 % slower per step than fp8 on gfx1100. A Qwen-Image-Edit **Lightning**
  4/8-step LoRA (works on GGUF UNets in current ComfyUI-GGUF) is the big UX win vs 40 steps — evaluate in Phase 3.
- *Z-Image Turbo bf16 really is ~12.3 GB (11.5 GiB).* fp8 (≈ 6 GB) and GGUF (Q8 ≈ 7 GB) exist only as community
  uploads (not in Comfy-Org/Z-Image-Turbo; names UNVERIFIED) and cost fidelity on a model sold on crispness.
  **Not needed**: Z-Image is not the max in `max(...)`; the edit UNet is. Keep bf16; fp8 only as a late headroom trick.
- *4B VL alternative:* `Qwen/Qwen3-VL-4B-Instruct-GGUF` should exist upstream (Q4_K_M ≈ 2.5 GB + mmproj ≈ 0.8 + 8K KV
  ≈ 0.5 + vision buf ≈ 0.7 → **≈ 4.5–5 GiB**; UNVERIFIED) but is **not in `nixllm-profiles.nix`** (only `qwen3-vl-8b` /
  `-30b-a3b`). 4B + edit **fp8 (19 GiB)** = ~24 GiB before activations: **does not fit, rejected.** 4B + Q5_K_M works
  but weakens `decode_image`, the card's only "read" path — a late fallback.
- *Staged edit-graph gap (settle in Phase 1):* `editQwen` uses plain `CLIPTextEncode` + `ReferenceLatent`, has **no
  `ModelSamplingAuraFlow`** (the spec's `shift = 3.1` is unused there) and no input rescale. ComfyUI's Qwen-Image-Edit-2509
  template (to be diffed against the v0.49 blueprint) uses `TextEncodeQwenImageEditPlus` (feeds the picture to the VL
  encoder so the instruction is grounded in it) + `ImageScaleToTotalPixels` (~1 MP) + `ModelSamplingAuraFlow` + `CFGNorm`.
  Without that, edits may ignore the picture. Port it (or export "Save (API format)" to
  `workflows/qwen-image-edit.json`) **before** judging any quant. Scaling to ~1 MP also shrinks edit activations.

**gpu-a budget (GiB, GB→GiB ≈ ÷1.07; model sizes from profile comments/recall, activations estimated — all to be
re-measured with `rocm-smi --showmeminfo vram`):**
| job (VLM always resident) | VLM | UNet | activations + VAE | total | fits 23.5? |
|---|---|---|---|---|---|
| Z-Image Turbo bf16, 1328² (gen / remix / `-U`, LoRA ≤ 1) | 8.5 | 11.5 (+0.5–1 LoRA) | ≈ 1.5–2.5 (2048² VAE under `-U 2`: tiled fallback) | **≈ 22–23.5** | yes (today's T1) |
| **Qwen-Image-Edit-2509 Q4_K_M** (12.2), input scaled to ~1 MP (≈ 4.1k + 4.1k tokens), cfg 4 (batch 2) | 8.5 | 12.2 | ≈ 2 (DiT ≈ 1.3, VAE enc+dec ≈ 0.7) | **≈ 22.7** | **yes, ≈ 0.8 GiB headroom — chosen** |
| same at 1328² ref (6.9k + 6.9k tokens) | 8.5 | 12.2 | ≈ 3–3.5 | ≈ 24 | **no**: partial-load of a few 100 MB to RAM, works, slower → cap edit input at ~1 MP |
| Q4_K_S (11.3) at 1328² | 8.5 | 11.3 | ≈ 3–3.5 | ≈ 23.3 | borderline; the step-down if Q4_K_M @ 1 MP spills |
| Q5_K_M (14) | 8.5 | 14 | ≈ 2 | ≈ 24.5 | no (partial-loads ≥ 1 GiB every job) |
| edit fp8 (19) | 8.5 | 19 | ≈ 2 | ≈ 29.5 | no (this was T2) |
| alt: 4B VL (≈ 5) + Q5_K_M (14) | 5 | 14 | ≈ 2.5 | ≈ 21.5 | yes |
| alt: 4B VL + fp8 (19) | 5 | 19 | ≈ 2.5 | ≈ 26.5 | no |

Margin levers, cheapest first: (1) VLM trim — ctx 16K → 8K (KV −0.6) and mmproj F16 → Q8_0 (−0.6) ≈ **−1.2 GiB**;
(2) set `--reserve-vram` from the *measured* VLM peak + 0.5 instead of the fixed 9 (never below the VLM's real use);
(3) Q4_K_S; (4) 4B VL. The text-encoder pass (≈ 9 GB) precedes the UNet load so it never adds to the peak.

**Chosen combo: `qwen3-vl-8b` (trimmed) + Z-Image Turbo bf16 + Qwen-Image-Edit-2509 Q4_K_M, edit input ≈ 1 MP.**
Peak ≈ 22.7 GiB (edit job) / ≈ 22–23 (Z-Image job) of ~23.5, ~0.8 GiB headroom (~2 GiB after the VLM trim).
Gate (Phase 2): measured peak ≤ 23.0 GiB for every job type, no ComfyUI "loaded partially" line; if it fails, step down the margin levers in order.

**Profile plumbing this needs (new work, Phase 2):** a profile's `comfy` spec carries **one** UNet today. `imaging-all`
needs `comfy` (gen/remix: Z-Image) **plus** an `edit` sub-spec (`family = "qwen-image-edit"; loader = "gguf"; unet/clip/
vae/steps/cfg…`). `nixllm img edit` uses `edit` unless told to remix (`-M zimage`/`-d`), `gen` and remix use `comfy`;
`files` lists are unioned for download ('d' / `nixllm img pull`); the ui shows both models. `comfy.json` is the spec, so
the sub-spec reaches `nixllm-img` with no extra plumbing, but its spec selection and the ui edit view must learn the
`edit` key. The bridge maps `/v1/images/generations` → `gen`, `/v1/images/edits` → **instruction edit by default**,
`mode=remix`/`denoise` → Z-Image img2img (see 2b).

**Fallback tiers (use only if the Phase 2 gate fails, or for the big models):**
| tier | resident | ComfyUI gets | fits? |
|---|---|---|---|
| T1 `imaging-zimage-qwen3vl` (VLM + Z-Image only; today) | VLM 8.5 | `--reserve-vram 9` → ≈ 14–15 | fits, ≤ 1–2 GiB headroom. Detector (YOLO ~0.1) and SAM-B (~0.4) are small. |
| T1 + `-U 2` (1024→2048 latent refine) | same | same | **risk:** 2048² VAE decode transient is several GiB; tiled-VAE fallback expected. If it OOMs, cap `-U` at 1.5 under imaging. |
| T2 `imaging` + edit fp8 (18.6 GiB) | VLM 8.5 | ≈ 15 | does not fit: partial-load/streaming. Not used. |
| T3 swap-in `comfy` alone (VLM stopped): edit (fp8 or GGUF), flux2-q4km (20 GB), qwen-image-2512 fp8 | 0 | ≈ 23 | fits. `decode_image` is down on 8091 meanwhile. **Fallback for edit** if no GGUF quant clears the gate. |
| T3 `comfy` alone: flux2-q8 (35 GB), qwen-image bf16 (40 GB) | 0 | ≈ 23 + RAM stream | works via `--lowvram`; see host-RAM below. **Always a T3 swap-in** (too big to be resident). |

So: **default for the card = `imaging-all`.** flux2 and the big qwen-image profiles stay T3 swap-ins in the ui (they
replace `imaging-all`; the VLM goes down with them via `stop_card_engines`; the card returns to `imaging-all` afterward).

**Other contention, not just VRAM**
- *Host RAM + page cache:* wrx has **128 GB** (confirmed by user). heretic's 11.5 GB PLE shard reads
  from page cache while flux2-q8 (35 GB) / qwen-bf16 (40 GB) offload into RAM: 11.5 + 40 + OS/llama
  overhead ≈ 55–60 GB worst case — **comfortable, both T3 big-offload profiles are fine in normal use**,
  no `MemoryHigh=` needed unless monitoring shows eviction. Still verify actual free RAM (`free -g`)
  in Phase 0 in case something else eats it.
- *GPU index mapping:* llama.cpp runs on Vulkan, ComfyUI on ROCm pinned via `ROCR_VISIBLE_DEVICES=0` (only —
  not HIP_VISIBLE_DEVICES, see imagegen.nix:92). Verify once that physical card 0 is the same device
  for both (rocm-smi vs vulkaninfo) so "gpu-b chat / gpu-a image" is really two physical cards.
- *CPU:* ComfyUI CPU-offload vs llama-server threads. Optional `CPUWeight=` / `Nice=` on the comfy unit.
- *Conflicts that would kill chat (verify before relying on the split):* `mkCardConflicts n` for
  `nixcard-comfy-a` lists `nixllm-single-a`, **`nixllm-single-b`**, `nixllm.service`, `nixstrata.service` and
  `comfyui.service`. If the 35B is hosted by any legacy `nixllm-single-b`/`nixllm.service` unit instead of
  `nixcard-llama-b`, starting ComfyUI on gpu-a stops the chat. Same for `nixllm img start <p> all` and the
  standalone `comfyui` unit, which conflict with *every* llama unit on both cards. Rules: (a) the 35B
  must run as `nixcard-llama-b`; (b) the ui/CLI must never use `all` / 8188 while chat is up; (c) trim
  single-b / nixllm.service out of gpu-a's conflicts in the staged imagegen.nix if they bite.
- *Sudo:* the `llm` user may only stop/restart `nixcard-comfy-{a,b}` + `comfyui` (imagegen.nix:825); the
  ui must reach `nixcard-vision-a` through whatever wrx80-local-ai.nix already grants.

## Part 1 — human realism

Ranked by cost/benefit; do in order, stop when satisfied.

### 1a. LoRA support (biggest win per GB)
Z-Image Turbo and FLUX.2 both take LoRAs; the photoreal LoRA ecosystem (civitai) is deep for
both. Nothing in the stack supports LoRAs today (no `lora` handling in imagegen.nix/profiles).
- Spec field in the comfy profile: `loras = [ { file = "x.safetensors"; strength = 0.8; } ]` (list =
  stacking). Because the card's `comfy.json` is the spec, **the field needs no new plumbing** to reach
  `nixllm-img`; only the jq graphs consume it.
- jq graphs: insert `LoraLoaderModelOnly` (comfy core, no custom nodes) between UNETLoader/loader and
  ModelSamplingAuraFlow/FluxGuidance; chain for multiples. Apply the same insertion in the edit and
  upscale graphs, not only text-to-image. (ComfyUI's blueprints have optional LoRA switches to copy from.)
- Download: LoRAs go in the profile's `comfy.files` with `dir = "loras"` — **'d' in the ui and
  `nixllm img pull <profile>` then fetch them with no new code**. `nixllm img fetch <repo> <file> loras`
  already works for ad-hoc pulls. (Ensure the `files` entries for LoRAs from non-HF sources have a repo.)
- Profiles: the realism LoRA is a field of **`imaging-all`'s** gen spec (on top of the all-resident profile; edit
  model untouched), with an A/B twin without it (`loras = []`); stock `imaging-zimage-qwen3vl` stays as the T1
  fallback. A flux2 realism LoRA goes on a **T3** `flux2-dev-q4km-real` (comfy engine, VLM
  stopped) since 20 GB + VLM doesn't fit.
- **nixllm ui:** edit view ('e') must expose per-LoRA file + strength rows (or at minimum round-trip the
  `loras` list untouched when saving a user profile); card view shows loaded LoRAs + strengths; missing LoRA
  file shows in the missing-files list with 'd'. Saved variants live in `/var/lib/nixllm/profiles/`;
  promote winners into nixllm-profiles.nix.
- VRAM: LoRA adds ~0.1–1 GiB on the Z-Image UNet, whose job has ≈ 0–1 GiB headroom in the `imaging-all` table: re-measure
  with each added LoRA (VLM-trim levers apply). It doesn't touch the edit job.
- Candidates to fetch and A/B: a z-image photoreal/skin-detail LoRA and a flux2 dev realism LoRA.
  Verify license + that they're actually trained for these bases (z-image LoRAs are new; test).

### 1b. Base-model choice for people
- flux2-dev Q8 (`flux2-dev-q8`) is the current best skin/textures base; 35 GB streams from RAM,
  slower but fine for single images. It is a **T3 swap-in profile** on gpu-a (VLM down while it runs), not
  an `imaging` one. Make it the default "people" profile in the ui's list.
- Optional add: SDXL-realism checkpoint (Juggernaut XL / epicrealism) — ancient architecture but
  the single best LoRA+FaceDetailer combo exists there. ~7 GB: unlike the big ones it **fits beside the VLM**
  (could join `imaging-all` as a third gen spec), which makes it the cheap always-on people profile if Z-Image + LoRA disappoints. Needs a new
  `sdxl` family in the jq graphs. Only if 1a/1c aren't enough.

### 1c. Face-detailer pass (the actual "uncanny valley" fix)
Hands/faces are where turbo models fall apart. ComfyUI impact-pack's FaceDetailer: detect face →
crop → upscale → re-denoise → paste back.
- Add `comfyui-impact-pack` (+ its ultralytics dependency) to the wrx comfyui-nix build (check
  comfyui-nix's plugin list first). Packaging gotchas: the card units run `ProtectSystem=strict` with only
  `/var/lib/comfyui` writable and custom nodes baked in the Nix store, so impact-pack's runtime
  pip/model auto-download must be disabled and detector models pre-fetched.
- Detector/SAM files need new model dirs: add `ultralytics/bbox` (and `sams` if SAM is used) to
  `modelDirs`, the tmpfiles rules (imagegen.nix:816) and the `fetch` allowlist (imagegen.nix:394).
  Then they ride in the profile's `comfy.files` like any other file ('d' / `nixllm img pull`).
- Spec field: `faceDetail = { enable = true; model = "face_yolov8m.pt"; denoise = 0.4; hands = false; }`.
  `nixllm img gen/edit ... -f` / `--no-face` overrides per call; default on for profiles with `faces = true`
  (the ui profile's toggle). Chains a second job or a combined graph node.
- Bonus pass for hands: impact-pack has hand detect too; same pattern.
- VRAM: detector + crop pass fit inside the `imaging-all` Z-Image job's budget (≈0.1–0.5 GiB extra; no second UNet load).
  Everything runs on gpu-a; ComfyUI's own memory manager, not a second process, so no new contention
  with the chat card.
- **nixllm ui:** profile edit view gets a face-detail on/off (+ denoise); card view shows "FaceDetailer on".
  `comfy-images` bridge and OpenCode get it for free via the profile default (OpenCode's tool has no flags).

### 1d. Free wins already staged
- `gen -U 2`: 1024 → 2048 latent refine adds real texture detail vs direct 2048 gen. (Mind the Z-Image-row
  2048² VAE-decode risk in the budget table.)
- zimage default 1328² (staged).
- Prompt-side: ship a default negative for non-turbo families ("plastic skin, airbrushed, ...")
  in the spec (`neg` field) so chat-generated images stop looking like vinyl.

### 1e. Closed loop with the VLM (optional, later)
qwen3-vl can critique its own output ("hands wrong, skin waxy") and feed a refine prompt.
In the new layout this is cheap: the VLM is already resident on gpu-a beside ComfyUI under `imaging`
(`imaging-all`), so no VRAM dance — only worth wiring if the loop quality justifies it. Doesn't work in T3 profiles
(VLM down). The 35B chat on gpu-b stays out of it (text-only).

## Part 2 — image editing

### 2a. Install the staged work (phase 1)
Stage in /tmp, `sudo cp` the three files from /tmp/joi/nixedit into /etc/nixos/modules
(`main.go` → `modules/comfy-images/`; confirm `package.nix` is there), rebuild wrx, then test **with the
35B running on gpu-b the whole time** (see Phase 1 acceptance):
- `nixllm img edit` on zimage + qwen-image (img2img remix, -d 0.6) and flux2 (SamplerCustomAdvanced).
- Add a `qwen-image-edit-q4km` profile (comfy engine, `loader = "gguf"`, Q4_K_M from QuantStack — confirm repo/filename
  in Phase 0) and test it **instead of the 20 GB fp8** (the fp8 profile may stay defined, unpulled). First port the 2509
  graph fixes (Design: `TextEncodeQwenImageEditPlus`, ~1 MP scale, `ModelSamplingAuraFlow`). Then instruction edits
  ("remove the hat", "make it night") as a T3 profile on gpu-a. Check wrx free disk first (~13 GB quant + ~9 GB encoder
  if absent; galleon's disk was just cleaned to ~48 G free, wrx unknown).
- `-m` mask path on each family — **after fixing the LoadImage→MASK wiring** (see staged gap above).
- Bridge: curl /v1/images/edits multipart + JSON shapes.
- Commit + push to github.com/canavan-a/preferences (gh already authed as canavan-a, root).

### 2b. Make editing reachable from chat
OpenCode's built-in image tool only ever POSTs /v1/images/generations — it cannot send an image.
Options, pick one:
1. **Bridge hack (simplest):** extend `/v1/images/generations` to accept optional `image_b64` /
   `images_b64` in the JSON body; when present, route to `nixllm img edit` instead of `gen`.
   Then a tiny super-badger-side tool (or prompt convention: "attach image + say what to change")
   can hit it. Doesn't fight OpenCode's tool schema. (`/v1/images/edits` already exists in the staged
   main.go; this just aliases it.)
2. **Custom opencode tool:** a plugin exposing `image_edit(prompt, image_path, mask?)` that calls
   the bridge directly. Cleaner API, more surface area in super-badger.
3. Do nothing in chat; editing is a wrx-CLI / curl feature only.

Recommendation: 1 now, 2 if editing becomes a daily driver.
Bridge note: it edits with the loaded profile's models (it never swaps profiles). **Under `imaging-all` (target) the
bridge defaults `/v1/images/edits` to Qwen instruction edit and does Z-Image remix when `mode=remix`/`denoise` is sent**,
so both always work. Under the fallback T1 profile only the remix exists: return a clear 400 ("loaded profile cannot
instruction-edit: load imaging-all or qwen-image-edit in nixllm ui") rather than silently remixing. Optional hardening: pin the bridge to
`-c a` (small main.go flag / env) so a stray ComfyUI on b can never be chosen.

### 2c. Edit UX details
- Output size follows input (qwen-image-edit); bridge size clamp only applies to gen.
- Multiple images in → n edits each, seeds seed..seed+n-1 (already staged).
- Mask semantics: decide after the Phase 1 fix (native LoadImageMask + SetLatentNoiseMask is
  white = regenerate; staged help text says white = keep). Document the chosen one in `nixllm img help`.
- VRAM: the edit job runs beside the resident VLM with the **Q4_K_M GGUF** (≈ 22.7 GiB peak, Design table); the fp8
  beside the VLM (T2) would churn and is not used. The old advice "prefer card B for edit sessions" is **reversed**:
  gpu-b is the chat card and must stay untouched. Edit input is scaled to ~1 MP in the graph (output follows that,
  unless the bridge upsamples afterward). Only if the all-resident gate fails do edit sessions fall back to a T3
  swap-in on gpu-a (VLM off), with the ui's "back to imaging" restoring the VLM.

## What `nixllm ui` must show / control (acceptance checklist for Requirement 1)
Show, per card:
- engine + profile name + state of its units (`nixcard-llama-b`; `nixcard-vision-a` + `nixcard-comfy-a`),
  ports (8092 / 8091 / 8189) and which are LAN vs loopback.
- a VRAM bar vs the budget above (the ui already has one per the profile comments) so `imaging-all` headroom (≈ 0.8 GiB at the edit peak) is visible.
- for comfy/imaging profiles: family, LoRA list + strengths, FaceDetailer on/off, default size, missing files.
Control:
- apply a profile to **one card without touching the other** (chat on b keeps running while a switches
  `imaging-all` ↔ T3). Verify `-apply` / ui handles a single `a=<profile>` target; if it can't, add it.
- profile list groups: chat (llama/strata) → card b only, image (comfy/imaging) → card a only; applying an image engine
  to the chat card, or "all"/standalone while chat is up, requires an explicit confirm because the
  systemd conflicts stop the chat unit by design.
- edit + save user profiles (LoRA strength, faceDetail, steps, size), 'd' to download missing files
  (models, LoRAs, detector), promote to nixllm-profiles.nix.
- built-in profiles to ship: **`imaging-all`** (default: VLM + Z-Image + realism LoRA + Q4_K_M edit sub-spec; ui shows
  both models), `imaging-zimage-qwen3vl` (T1 fallback / stock A/B), `qwen-image-edit-q4km` (T3 comfy-only: Phase 1
  validation + fallback), `qwen-image-edit` (fp8, optional T3), `flux2-dev-q4km-real`, `flux2-dev-q8` (T3).

## Phase order for Claude Code

0. Preflight (read-only). Read the nixllm ui source (wrx80-local-ai.nix — not in plan-src): which comfy.* fields
   the edit view exposes, whether `-apply` takes a single card, whether it guards the chat card, **and how
   `nixllm-img` picks a profile's `comfy` spec (needed for the `edit` sub-spec)**. Check wrx
   free disk and free RAM (128 GB total, confirmed), which unit hosts the 35B, and Vulkan/ROCm
   device-index mapping. **With network:** list `QuantStack/Qwen-Image-Edit-2509-GGUF` (+ city96, Comfy-Org) for real
   filenames/sizes, and look for `Qwen/Qwen3-VL-4B-Instruct-GGUF` and any Z-Image-Turbo fp8/GGUF — replace the
   UNVERIFIED sizes in the Design section. Findings amend the Design section.
1. Install + validate staged stack (2a), fix the mask wiring, port the 2509 edit-graph fixes, push. Validate instruction
   edit with the **Q4_K_M GGUF** as a T3 comfy profile (no 20 GB fp8 pull). **Layout test:** 35B on gpu-b via the ui,
   `imaging-zimage-qwen3vl` on gpu-a via the ui. Acceptance: all four families edit via CLI and
   bridge; `qwen-image-edit-q4km` instruction edit works and follows the picture's content; masks work; nothing 503s
   when a profile is up; **starting/stopping/switching ComfyUI on gpu-a leaves the chat unit on gpu-b active and
   its tokens/s within ~5% of baseline while gpu-a renders; `rocm-smi` shows gpu-b VRAM flat and gpu-a
   peak ≤ ~23 GiB with no OOM.** Record the GGUF's step time.
2. **Land the all-resident `imaging-all` profile (the target end-state).** Add the `edit` sub-spec plumbing (spec
   selection in `nixllm-img`, ui edit/card view, unioned `files`, bridge default = instruction edit, `mode=remix`), apply
   the VLM trim (ctx 8K, mmproj Q8_0 — re-check `decode_image` quality) and set `--reserve-vram` from the measured VLM
   peak. Acceptance: with the 35B running on gpu-b, in **one gpu-a profile with no swap or restart between**: `decode_image`
   answers; `gen` (Z-Image 1328², `-U 2`); `edit -d 0.6` remix; Qwen instruction edit at ~1 MP — alternated back-to-back
   20×. **VRAM gate: measured gpu-a peak ≤ 23.0 GiB for every job type, no ComfyUI "loaded partially"/spill line, no VLM
   OOM, no job > ~2× its Phase 1 time.** Gate fails → margin levers in order (Q4_K_S, then 4B VL + Q5_K_M); only if all
   fail drop to the fallback (T1 + T3 swap-in profiles).
3. LoRA support (1a) on top of `imaging-all` + fetch 2 realism LoRAs, A/B against stock; evaluate a Qwen-Image-Edit
   Lightning LoRA on the GGUF. Acceptance: `lora` spec field works on zimage and flux2 graphs (gen, edit, -U); visible
   skin-detail difference on a test prompt set; LoRAs show/edit/download from `nixllm ui` and `imaging-all`+LoRA **still
   passes the Phase 2 VRAM gate** with a measured Z-Image-job headroom.
4. FaceDetailer (1c) behind `-f` and the profile toggle. Acceptance: faces at 1024²/turbo measurably better
   (side-by-side), no regression when off; impact-pack runs under `ProtectSystem=strict` (no runtime
   downloads); ui shows/toggles it; `imaging-all` VRAM peak re-measured with chat running on gpu-b.
5. Chat-reachable edits (2b option 1). Acceptance: super-badger chat can send an attached image +
   instruction and get the edit back, with the 35B chat on gpu-b answering normally; remix vs instruction edit
   selectable; under the fallback T1 profile a clear 400 instead of a silent remix.
6. Soak: 35B chat generating continuously + back-to-back mixed jobs on `imaging-all` (gen+face, `-U 2`, remix,
   instruction edit, interleaved `decode_image`; plus one T3 flux2 swap and back) for ~1 h. Acceptance: no OOM on
   either card, no unit flapping, chat tokens/s stable, host RAM not swapping (watch `free -g` on wrx).
7. Only then: SDXL checkpoint (1b), VLM critique loop (1e).

## Constraints to respect
- 24 GB cards: bf16 40 GB models must stay RAM-offload; watch `--reserve-vram` on imaging profiles
  (9 for the 8.5 GiB VLM; under `imaging-all` derive it from the *measured* VLM peak + 0.5; revisit if a bigger VLM/ctx is used). Never put image components on the chat card.
- Standalone `comfyui` (8188) and `img start ... all` stop every llama unit on both cards: maintenance only,
  never while chat is up.
- Disk: check wrx free space before any pull (badger nearly died at 100% recently). Realism LoRAs + detector
  files are small; the edit GGUF (~13 GB; fp8 would be ~20 GB) and flux2 files are not.
- /etc/nixos is root-owned, no backups — stage in /tmp, `sudo cp`, verify sizes, commit to git
  (push works) so history is the backup.
- Don't declare an image model in galleon.nix provider config (see its comments) — app Settings owns it.
  galleon.nix needs no change for this plan: `home-nixllm-vision` (8091), `home-nixllm-b`/`-vl-b` (8092)
  and the comfy-images URL (:8195) already match the card layout.
