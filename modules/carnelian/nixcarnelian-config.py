"""Write a card's Carnelian server config (card-<n>.json) from the profile 'nixllm ui' put on it.

Runs before every start (ExecStartPre). The Qwen4 arguments are docs/AGENT_SETUP.md's for the RX 7900 XTX (MTP
variant); the NemoChonk ones come from Carnelian's own launch plan for a community GGUF, or for a GSQ-RCO one from
its README's run command.

usage: nixcarnelian-config.py <state-dir> <catalog.json> <carnelian-package> <cards-dir> <apikey-file> <card> <gpu> <port>
"""
import json
import os
import sys
from pathlib import Path

state, catalog_f, pkg, cards, apikey_f = (Path(a) for a in sys.argv[1:6])
card, gpu, port = sys.argv[6], int(sys.argv[7]), int(sys.argv[8])
terminal = pkg / "share" / "carnelian" / "terminal"


def fail(msg):
    print(f"nixcarnelian: {msg}", file=sys.stderr)
    sys.exit(1)


def hipblaslt_version():
    """hipBLASLt's version as the engine reads it (1.2.2 -> 100202), from the header of the ROCm it links."""
    v = {}
    try:
        lines = Path(os.environ["NIXCARNELIAN_HIPBLASLT_HEADER"]).read_text().splitlines()
    except (KeyError, OSError):
        return None
    for line in lines:
        p = line.split()
        if len(p) == 3 and p[0] == "#define" and p[1].startswith("HIPBLASLT_VERSION_") and p[2].isdigit():
            v[p[1].rsplit("_", 1)[1]] = int(p[2])
    if not all(k in v for k in ("MAJOR", "MINOR", "PATCH")):
        return None
    return v["MAJOR"] * 100000 + v["MINOR"] * 100 + v["PATCH"]


try:
    spec = json.loads((cards / card / "carnelian.json").read_text())
except (OSError, ValueError) as e:
    fail(f"no Carnelian profile on gpu-{card}: apply one in 'nixllm ui' ({e})")
try:
    port = int((cards / card / "port").read_text().strip())
except (OSError, ValueError):
    pass

catalog = json.loads(catalog_f.read_text())
key = spec.get("model", "")
if key not in catalog:
    fail(f"unknown model '{key}' (catalog: {', '.join(catalog)})")
m = catalog[key]
files = [Path(m["dir"]) / f["name"] for f in m["files"]]
missing = [f.name for f in files if not f.exists()]
if missing or not Path(m["ready"]).exists():
    fail(f"{key}: not downloaded and prepared yet - run 'nixcarnelian pull {key}'")
pack = Path(m["pack"])
ctx = int(spec.get("ctx") or m["maxCtx"])
if ctx > m["maxCtx"]:
    fail(f"{key}: context {ctx} is over this model's limit on a 24 GB card ({m['maxCtx']})")
effort = spec.get("effort") or "high"
if effort not in ("none", "low", "high", "max"):
    fail(f"bad effort '{effort}' (none|low|high|max)")

out = {
    "model_name": key,
    "cwd": str(state),
    "log": str(state / f"card-{card}.log"),
    "lib_dirs": [],
    "backend": "hip",
    # HIP's number of the card: the server hands the engine only this one, as GPU 0
    "gpu": gpu,
    "gpus_asked": True,
    "host": "0.0.0.0",
    "port": port,
    "open_browser": False,
    # a max_tokens that doesn't fit the context is shortened instead of refused, and a turn that ends inside its
    # thinking is continued: the same choices as nixstrata-config.py, for the same agent clients
    "fit_max_tokens": True,
    "reasoning_close_retry": True,
}

if m["family"] == "qwen4":
    trunk = pack / "trunk40.gguf"
    out |= {
        "exe": str(pkg / "libexec/carnelian/strata-qwen4"),
        "arch": "qwen4exp_q4_lite",
        "tokenizer": str(pack / "pack" / "tokenizer"),
        "drafting": "mtp",
        "effort_position": "end",
        "reasoning_effort": {"none": "none", "max": "xhigh"}.get(effort, effort),
        "sampling": {"temperature": 1.0, "top_p": 0.95, "top_k": 20, "min_p": 0.0},
        "args": [
            "--pack", str(pack / "pack"), "--native", str(trunk), "--native-dense-gguf", str(trunk),
            "--ple-gguf", str(files[1]), "--expert-profile", str(pack / "expert-profile-40x256.bin"),
            "--expert-cache", "auto", "--prefill", "auto", "--max-context", str(ctx), "--kv", "int8",
            "--vram-reserve-mib", "768", "--conversation-cache-mib", "4096", "--conversation-cache-slots", "4",
            "--conversation-cache-min-free-mib", "3072",
            "--spec", "5", "--spec-min-p", "0.5", "--mtp", str(pack / "mtp-rt"),
            "--mtp-draft-vocab", str(terminal / "data" / "draft_vocab_en.bin"),
        ],
    }
    # The engine's gfx11 default STRATA_PF_F16=2 (half-precision expert kernels for reading prompts) makes the
    # IQ3_S quant answer "the model's output became non-finite" on many prompts with ~8K+ new tokens. 0 = the int8
    # kernels: no failures, same writing speed.
    out["env"] = {"STRATA_PF_F16": "0"}
    # The prompt GEMM tuning table must match the hipBLASLt the engine links; the Qwen4 one is preferred.
    ver = hipblaslt_version()
    for name in (f"gfx1100-hipblaslt-{ver}-qwen4.txt", f"gfx1100-hipblaslt-{ver}.txt"):
        table = terminal / "tools" / "hip" / name
        if ver is not None and table.exists():
            out["env"]["STRATA_HIPBLASLT_TUNING"] = str(table)
            break
    print(f"nixcarnelian: hipBLASLt {ver}, tuning table {out['env'].get('STRATA_HIPBLASLT_TUNING', 'none')}")
elif m["family"] == "nemochonk":
    sys.path.insert(0, str(terminal))
    from strata_control import nemochonk_fit
    ram_gb = os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30
    plan = nemochonk_fit.plan_nemochonk([{"index": 0}], ram_gb, ctx=ctx, mtp=True, gguf=True, gguf_has_mtp=True)
    if not plan["ram_ok"]:
        fail(f"{key} needs about {plan['ram_needed_gb']} GiB of RAM, this machine has {ram_gb:.0f}")
    out |= {
        "exe": str(pkg / "libexec/carnelian/strata-nemochonk-pr"),
        "arch": "nemochonk",
        "family": "nemochonk",
        "tokenizer": str(pack / "tokenizer"),
        "drafting": "off",   # the server's drafter flags are for the other engines; this one drafts through --mtp
        "reasoning_effort": effort,
        "sampling": {"temperature": 1.0, "top_p": 1.0, "min_p": 0.005},
        "args": ["--model", str(files[0]), *plan["args"]],
    }
elif m["family"] == "nemochonk-gsq":
    out |= {
        "exe": str(pkg / "libexec/carnelian/strata-nemochonk"),
        "arch": "nemochonk",
        "family": "nemochonk",
        "tokenizer": str(pack / "tokenizer"),
        "reasoning_effort": effort,
        "sampling": {"temperature": 1.0, "top_p": 1.0, "min_p": 0.005},
        "args": ["--model", str(files[0]), "--ctx", str(ctx)],
        # the drafter: the server makes --dmtp5 from this key and drops one written in args
        "nemochonk_dmtp5": str(files[1]),
        # Page-locked RAM for the experts the card doesn't hold, upstream's figure for this file. Not left to the
        # server: it doesn't know this file's name and would size it as the 47 GiB model.
        "user_args": ["--ram-gib", "26"],
        "env": {"NCX_PAGEABLE_RAM_GIB": "0"},
    }
else:
    fail(f"{key}: unknown family {m['family']}")

# The box key, as on the llama.cpp cards; "none" is how this server is told to serve the LAN without one.
key_text = apikey_f.read_text().strip() if apikey_f.exists() else ""
out["api_key"] = key_text if key_text and spec.get("apiKey") != "off" else "none"

target = state / f"card-{card}.json"
tmp = target.with_suffix(".json.tmp")
tmp.write_text(json.dumps(out, indent=1))
os.chmod(tmp, 0o640)
tmp.replace(target)
print(f"nixcarnelian: gpu-{card}: {key}, context {ctx}, GPU {gpu}, port {port}, args: {' '.join(out['args'])}")
