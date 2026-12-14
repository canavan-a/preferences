# nixllm / nixstrata: performance backlog

Ideas for getting more speed out of the 7900 XTXs (gfx1100) on wrx. **Nothing here is applied yet.**
It is parked until the current work settles. Researched 2026-12-13, against:

- Strata `a0116b2` (v0.1.43.1), `strata/package.nix`
- llama.cpp v1.1.1 (Vulkan), `wrx80-local-ai.nix`

Numbers below come from upstream PRs, docs and fork READMEs. None were measured on wrx. Re-check them
before acting, since both projects move fast.

## Where the limits are

- **llama.cpp decode** reads every weight once per token, so memory bandwidth caps it. The 7900 XTX has
  ~960 GB/s and Qwen3.8-27B UD-Q4_K_XL is ~17 GB, so the ceiling is about 55 t/s. Measure current t/s
  first: that gap is the most any kernel can win. Smaller weights help more than cleverer kernels.
- **Strata decode** keeps the experts in system RAM. Cache misses over PCIe are the likely limit, so
  GPU kernels matter less than expert caching and placement.
- **Prefill** is compute-bound, and RDNA3's matrix units (WMMA) go largely unused by default. Most of the
  available gains are here.

## 1. Strata: opt-in gfx11 kernels already in the pinned build (lowest effort)

All are off by default. They would go in the `env` block that `strata/nixstrata-config.py` writes
(today it only sets `STRATA_HIPBLASLT_TUNING`, around line 200).

| Switch | What it does | Reported on a 7900 XTX |
|---|---|---|
| `STRATA_HIP_WMMA=1` | Prompt attention on the matrix units (`src/kernels/cuda/qsa_prompt_attn.cu`) | Prefill +18% at 32K, +23% at 128K; independent reports +17% / +29%. Decode flat. Not bit-identical: greedy text diverges after ~50 tokens. |
| `STRATA_PF_FUSED=1` + `STRATA_PF_GEMM=1` + `STRATA_PF_SWITCH_MIN_T=4096` | Prompt experts on int8 matrix-unit kernels (`src/prefill/moe_fused_iq.cu`) | 925 → 1,092 tok/s prefill (one user's report, not re-measured upstream) |
| `STRATA_SELECT_WMMA=1` | QSA top-k scoring on the matrix units | Small, only at very long context |

**gfx1151 (Strix Halo, RDNA 3.5) defaults.** `src/core/arch_defaults.cpp` turns on a tuned set for
gfx1151 that gfx1100 never gets. Mostly decode work: `STRATA_Q8_PACKED`, `STRATA_Q6_PACKED`,
`STRATA_EXPERT_V2`, `STRATA_LFUSE`, `STRATA_SH_STREAM` (+1.8–6.7% decode there), `STRATA_QFUSE`,
`STRATA_TSUM`, `STRATA_MMVF_ROWS`, `STRATA_ATTN_LANECELL`, `STRATA_GDN_*`, `STRATA_CVEC_FUSE`.
Same ISA family as gfx1100, but measured on a very different memory system. Try them one at a time.

**Check correctness, not just speed.** The source notes one kernel option that gives wrong results on
gfx1100 every run (#1180, disabled there). Compare outputs against the default path for each switch.

## 2. llama.cpp side

- **Mainline:** the big 2026 AMD gains were RDNA4. The one RDNA3 item, int8 coopmat1 MMQ on Vulkan
  (#27952, merged 2026-09-24), should already be in v1.1.1.
- **ROCmFPx weights** via [SelfRef/llama.cpp-rdna](https://github.com/SelfRef/llama.cpp-rdna) (Vulkan,
  tuned on a 7900 XTX): reported 33–38% faster decode than Q4_K_M on Qwen3.8-27B, 2.4 GiB less VRAM,
  ~4% worse perplexity. Stock llama.cpp can't load these files, so it means a second llama.cpp build.
  The fork's own patches add only 1–3%.
- **[freriadoc/Avalon](https://github.com/freriadoc/Avalon):** llama.cpp fork with experts in RAM, like
  Strata. Claims 98 t/s on Flash-Next on a 7900 **XT**. Worth benchmarking against Strata.
- **[stew675/llama-cpp-rdna-boosts](https://github.com/stew675/llama-cpp-rdna-boosts):** big patch set
  (MTP, WMMA flash attention, fused MoE). HIP only, no gfx1100 numbers published; we run Vulkan.
- Others seen: [hipfire](https://github.com/warpfront/hipfire),
  [Arcan](https://github.com/Azcar15/Arcan) (single model),
  [LeXwDeX/7900XTX-INFRA-PATCH](https://github.com/LeXwDeX/7900XTX-INFRA-PATCH) (dual XTX; its 2.2×
  is mostly MTP speculative decoding, not kernels).

## 3. Writing our own kernels (last resort)

- **Small** (a fused GEMV for one quant type, one fused op): a weekend. Profile with `rocprofv3`, rewrite
  the hottest kernel, add a test that compares its output with the original.
- **Competitive** flash attention or quantized matmul on RDNA3: weeks to months. WMMA is 16×16×16 per
  instruction and its wave32 fragment layout differs from RDNA4's (both Strata PRs had to fix that);
  LDS and occupancy need hand tuning.
- **Real cost is upkeep:** every Strata or llama.cpp bump means rebasing the patch. Packaging is easy
  (`overrideAttrs { patches = [ ... ]; }`).

## Suggested order

1. `STRATA_HIP_WMMA=1`, then check output quality.
2. gfx1151 decode switches and `STRATA_PF_FUSED=1`, one at a time, each with a correctness check.
3. ROCmFPx build for the dense 27B; Avalon vs Strata on Flash-Next.
4. Only then profile with `rocprofv3` and write a kernel for whatever dominates.

All builds and benchmarks run on wrx, not the laptop.

## Sources

- Strata: [PR #786](https://github.com/Niko1221/Strata/pull/786) (gfx1100 WMMA prompt attention,
  superseded by 0.1.40), [PR #313](https://github.com/Niko1221/Strata/pull/313) (WMMA GEMMs, landed
  via the gfx1151 branch), [docs/AMD_HIP.md](https://github.com/Niko1221/Strata/blob/a0116b2782a5b82622358c04a06496485d12b2d6/docs/AMD_HIP.md)
  (note: this doc still says `STRATA_HIP_WMMA` is gfx12 only; the source at this commit has the gfx11 path)
- [SelfRef/llama.cpp-rdna](https://github.com/SelfRef/llama.cpp-rdna),
  [stew675/llama-cpp-rdna-boosts](https://github.com/stew675/llama-cpp-rdna-boosts),
  [freriadoc/Avalon](https://github.com/freriadoc/Avalon)
