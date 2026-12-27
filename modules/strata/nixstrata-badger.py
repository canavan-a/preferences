"""Super Badger Station Standard API for nixstrata: GET (any path) -> {"<station>": {"<key>": <number>, ...}}.

The box's one metrics adapter, always on (it replaced nixllm's socat adapter), so llama.cpp cards (nixllm ui,
nixllm split) get the same full stats as Strata ones. Stations come from nixllm's station map (one
"NAME=PORT[:GPUINDEX]" per line, 'nixllm badger map ...'), so Super Badger sees gpu-a / gpu-b / ... whichever
engine serves them. A station whose port a running Strata server serves gets that server's stats; a station
where a llama-server answers gets its /metrics + /slots numbers; any other is reported with "up": 0.
Each Strata station gathers:
  - its server's GET /metrics (speed, expert cache hits/misses, drafts, totals)
  - its GPU (the map's GPUINDEX), or every GPU for a station without one, from amdgpu sysfs through Strata's own
    reader (serve/telemetry.py), numbered as HIP numbers them
  - system RAM, and its engine process's proportional memory (PSS: the shared expert arena split between the
    engines that map it)
Every value is a number or null. No auth, like the nixllm badger endpoint.

usage: nixstrata-badger.py <listen-port> <state-dir> <strata-share-dir> <engine-exe> <station-map> <server>...
  server: PORT=UNIT:CONFIG   one per Strata server unit
"""
import json
import os
import subprocess
import sys
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port, state, share, engine_exe, station_map = (int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4],
                                               sys.argv[5])
# nixllm's API key ('nixllm apikey'), next to its station map, for a llama-server's /metrics (nixllm split)
nixllm_apikey = os.path.join(os.path.dirname(station_map), "apikey")
servers = []                                   # {"port", "unit", "config"}; two units can share a port (one runs)
for spec in sys.argv[6:]:
    sport, rest = spec.split("=", 1)
    unit, config = rest.split(":", 1)
    servers.append({"port": int(sport), "unit": unit, "config": config})


def mapped_stations():
    """nixllm's station map, read on every request so 'nixllm badger map set' applies at once."""
    out = []
    try:
        with open(station_map, encoding="utf-8") as f:
            lines = f.read().splitlines()
    except OSError:
        return out
    for line in lines:
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        name, rest = line.split("=", 1)
        p, _, g = rest.partition(":")
        try:
            out.append({"name": name, "port": int(p), "gpu": int(g) if g.strip() else None})
        except ValueError:
            continue
    return out
sys.path.insert(0, share)
from serve.telemetry import gpu_reader  # noqa: E402  (Strata's amdgpu sysfs reader, HIP-ordered)

GIB = 1024 ** 3


def r1(x):
    return None if x is None else round(x, 1)


def pct(x):
    return None if x is None else round(x * 100, 1)


def active(unit):
    return subprocess.run(["systemctl", "is-active", "--quiet", unit]).returncode == 0


def strata_metrics(sport, config):
    req = urllib.request.Request(f"http://127.0.0.1:{sport}/metrics")
    try:
        with open(config, encoding="utf-8") as f:
            key = json.load(f).get("api_key") or ""   # "none": how a Carnelian card says it has no key
        if key == "none":
            key = ""
        if key:
            req.add_header("Authorization", f"Bearer {key}")
    except (OSError, ValueError):
        pass
    try:
        with urllib.request.urlopen(req, timeout=2) as r:
            return json.load(r)
    except Exception:
        return None


def read_int(path):
    try:
        with open(path, encoding="utf-8") as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return None


def all_gpus():
    out, i = [], 0
    while True:
        g = gpu_reader(i, amd=True)
        if not g.ok():
            return out
        d = g.read()
        # junction and memory temperatures, which Strata's reader leaves out (temp2 / temp3, m°C)
        junction = memory = None
        if g.hwmon:
            t2, t3 = read_int(os.path.join(g.hwmon, "temp2_input")), read_int(os.path.join(g.hwmon, "temp3_input"))
            junction = t2 / 1000 if t2 is not None else None
            memory = t3 / 1000 if t3 is not None else None
        used, total = d.get("mem_used"), d.get("mem_total")
        out.append({"temp_c": r1(d.get("temp")), "temp_junction_c": r1(junction), "temp_memory_c": r1(memory),
                    "util_pct": d.get("util"), "power_w": r1(d.get("power")),
                    "vram_used_gib": r1(used / GIB) if used is not None else None,
                    "vram_total_gib": r1(total / GIB) if total else None,
                    "vram_used_pct": r1(used * 100 / total) if used is not None and total else None})
        i += 1


def meminfo():
    kb = {}
    with open("/proc/meminfo", encoding="utf-8") as f:
        for line in f:
            k, v = line.split(":", 1)
            kb[k] = int(v.split()[0])
    total, avail = kb["MemTotal"], kb["MemAvailable"]
    return {"ram_used_gib": r1((total - avail) / 1024 ** 2), "ram_total_gib": r1(total / 1024 ** 2),
            "ram_used_pct": r1((total - avail) * 100 / total)}


def engine_pss_gib(config):
    """The memory of the engine this station's server started: the process running its engine (engine_exe, or the
    "exe" its config names: a Carnelian card) whose parent's
    command line names this station's config. PSS, so a shared arena is split between the engines mapping it."""
    exes = {engine_exe}
    try:
        with open(config, encoding="utf-8") as f:
            exes.add(os.path.realpath(json.load(f)["exe"]))
    except (OSError, ValueError, KeyError):
        pass
    procs = {}
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            with open(f"/proc/{pid}/cmdline", "rb") as f:
                cmd = f.read().split(b"\0")
            with open(f"/proc/{pid}/stat", encoding="utf-8") as f:
                ppid = f.read().rsplit(")", 1)[1].split()[1]
            procs[pid] = (cmd, ppid)
        except OSError:
            continue
    servers = {pid for pid, (cmd, _) in procs.items() if config.encode() in cmd}
    for pid, (_, ppid) in procs.items():
        if ppid not in servers:
            continue
        try:
            if os.readlink(f"/proc/{pid}/exe") not in exes:
                continue
            with open(f"/proc/{pid}/smaps_rollup", encoding="utf-8") as f:
                for line in f:
                    if line.startswith("Pss:"):
                        return r1(int(line.split()[1]) / 1024 ** 2)
        except OSError:
            continue
    return None


def gpu_summary(gs, prefix_all):
    s = {}
    if prefix_all:
        for i, g in enumerate(gs):
            for k, v in g.items():
                s[f"gpu{i}_{k}"] = v
    temps = [g["temp_c"] for g in gs if g["temp_c"] is not None]
    juncs = [g["temp_junction_c"] for g in gs if g["temp_junction_c"] is not None]
    mems = [g["temp_memory_c"] for g in gs if g["temp_memory_c"] is not None]
    utils = [g["util_pct"] for g in gs if g["util_pct"] is not None]
    powers = [g["power_w"] for g in gs if g["power_w"] is not None]
    used = [g["vram_used_gib"] for g in gs if g["vram_used_gib"] is not None]
    tot = [g["vram_total_gib"] for g in gs if g["vram_total_gib"]]
    # the hottest card (for "GPU over 85°C" alerts), mean load, total power and VRAM
    s.update({
        "gpu_count": len(gs),
        "gpu_temp_c": max(temps) if temps else None,
        "gpu_temp_junction_c": max(juncs) if juncs else None,
        "gpu_temp_memory_c": max(mems) if mems else None,
        "gpu_util_pct": r1(sum(utils) / len(utils)) if utils else None,
        "gpu_power_w": r1(sum(powers)) if powers else None,
        "vram_used_gib": r1(sum(used)) if used else None,
        "vram_used_pct": r1(sum(used) * 100 / sum(tot)) if used and tot else None,
    })
    return s


def gpu_part(gpus, idx):
    """A station's GPU keys: its own card (gpu_*) when the map names one, else every card (gpuN_* + summary)."""
    if idx is None:
        return gpu_summary(gpus, prefix_all=True)
    mine = gpus[idx:idx + 1]
    s = {f"gpu_{k}": v for k, v in (mine[0] if mine else {}).items()}   # this station's card
    s.update({k: v for k, v in gpu_summary(mine, prefix_all=False).items() if k not in s})
    s["gpu_index"] = idx
    return s


def llama_metrics(sport):
    """A llama-server's Prometheus /metrics on that port (nixllm split runs one beside a Strata server), as
    {name: value} without the "llamacpp:" prefix, or None when nothing answers."""
    req = urllib.request.Request(f"http://127.0.0.1:{sport}/metrics")
    try:
        with open(nixllm_apikey, encoding="utf-8") as f:
            key = f.read().strip()
        if key:
            req.add_header("Authorization", f"Bearer {key}")
    except OSError:
        pass
    try:
        with urllib.request.urlopen(req, timeout=2) as r:
            text = r.read().decode("utf-8", "replace")
    except Exception:
        return None
    out = {}
    for line in text.splitlines():
        p = line.split()
        if len(p) == 2 and p[0].startswith("llamacpp:"):
            try:
                out[p[0][len("llamacpp:"):]] = float(p[1])
            except ValueError:
                pass
    return out or None


def llama_slots(sport):
    """A llama-server's GET /slots (one entry per slot, with the running request's decoded-token count), or None."""
    req = urllib.request.Request(f"http://127.0.0.1:{sport}/slots")
    try:
        with open(nixllm_apikey, encoding="utf-8") as f:
            key = f.read().strip()
        if key:
            req.add_header("Authorization", f"Bearer {key}")
    except OSError:
        pass
    try:
        with urllib.request.urlopen(req, timeout=2) as r:
            s = json.load(r)
        return s if isinstance(s, list) else None
    except Exception:
        return None


# llama.cpp's predicted_tokens_seconds only counts a request once it ends, and every /metrics read resets it, so a
# poll mid-answer reads 0. The live speed comes from /slots instead: the running request's decoded-token count,
# differenced between two polls. Per port: the last sample, and the last speed seen (shown while idle, as Strata does).
llama_lock = threading.Lock()
llama_prev = {}          # port -> (monotonic time, task id, n_decoded)
llama_last_tps = {}      # port -> tokens/s of the last measured generation


def llama_live_tps(sport, slots):
    """(generating, tokens/s or None) for the busy slot, from the change in its n_decoded since the last call."""
    busy = [s for s in (slots or []) if s.get("is_processing")]
    now = time.monotonic()
    with llama_lock:
        if not busy:
            llama_prev.pop(sport, None)
            return False, None
        s = busy[0]
        nt = s.get("next_token")
        nt = nt[0] if isinstance(nt, list) and nt else nt
        n = (nt or {}).get("n_decoded")
        task = s.get("id_task", s.get("id"))
        prev, tps = llama_prev.get(sport), None
        if isinstance(n, (int, float)):
            if prev and prev[1] == task and n >= prev[2] and now > prev[0]:
                tps = (n - prev[2]) / (now - prev[0])
                if tps > 0:
                    llama_last_tps[sport] = tps
            llama_prev[sport] = (now, task, n)
        return True, tps


totals_prev = {}         # port -> (tokens generated, seconds spent generating)


def totals_tps(sport, m):
    """tokens/s since the last call, from a server's running totals, or None when they haven't moved."""
    n, s = m.get("tokens_predicted_total"), m.get("tokens_predicted_seconds_total")
    if n is None or s is None:
        return None
    with llama_lock:
        prev, totals_prev[sport] = totals_prev.get(sport), (n, s)
    if prev and n > prev[0] and s > prev[1]:
        return (n - prev[0]) / (s - prev[1])
    return None


def down_stats(st, gpus, mem):
    """A mapped station no Strata server serves: a llama-server's numbers when one answers on its port (nixllm
    ui / split cards, nixllm start / double), else down (nothing is running there)."""
    m = llama_metrics(st["port"])
    if m is not None:
        generating, live = llama_live_tps(st["port"], llama_slots(st["port"]))
        generating = generating or (m.get("requests_processing") or 0) > 0
        finished = m.get("predicted_tokens_seconds")
        if finished is None:    # Pyroclast: only running totals
            finished = totals_tps(st["port"], m)
        if finished:
            with llama_lock:
                llama_last_tps[st["port"]] = finished
        last = llama_last_tps.get(st["port"])
        return {"up": 1, "loaded": 1, "generating": 1 if generating else 0,
                "queued": m.get("requests_deferred"),
                # live speed while generating, else the last generation's (as for a Strata station)
                "tokens_per_sec": r1(live if live is not None else last) or 0,
                "last_decode_tok_s": r1(last),
                "last_prompt_tok_s": r1(m.get("prompt_tokens_seconds")),
                "prompt_tokens_total": m.get("prompt_tokens_total"),
                "output_tokens_total": m.get("tokens_predicted_total"),
                **mem, **gpu_part(gpus, st["gpu"])}
    return {"up": 0, "loaded": 0, "generating": 0, "tokens_per_sec": 0, **mem, **gpu_part(gpus, st["gpu"])}


def station_stats(st, server, gpus, mem):
    m = strata_metrics(st["port"], server["config"])
    live, eng, totals = (m or {}).get("live") or {}, (m or {}).get("engine") or {}, (m or {}).get("totals") or {}
    last = ((m or {}).get("requests") or [{}])[0]
    state_ = live.get("state")
    generating = state_ == "generating"
    prompt_ms, prompt_read = last.get("prompt_ms"), last.get("prompt_read")
    offered, accepted = last.get("drafts_offered"), last.get("drafts_accepted")
    hit = last.get("hit_rate")
    s = {
        "up": 1 if m is not None else 0,
        "loaded": 1 if state_ not in (None, "unloaded") else 0,
        "generating": 1 if generating else 0,
        "reading_prompt": 1 if state_ == "reading" else 0,
        "queued": live.get("queued"),
        # live speed while generating, else the last request's (what a dashboard wants to show)
        "tokens_per_sec": (live.get("tok_s") if generating else last.get("decode_tok_s")) or 0,
        "tokens_per_sec_mean": live.get("tok_s_mean") if generating else None,
        "prompt_progress_pct": r1(live["prompt_read"] * 100 / live["prompt_total"])
        if state_ == "reading" and live.get("prompt_read") is not None and live.get("prompt_total") else None,
        "last_decode_tok_s": last.get("decode_tok_s"),
        "last_prompt_tok_s": r1(prompt_read / (prompt_ms / 1000)) if prompt_ms and prompt_read else None,
        "last_prompt_tokens": last.get("prompt_tokens"),
        "last_output_tokens": last.get("output_tokens"),
        "last_duration_s": last.get("duration_s"),
        "expert_hit_pct": pct(hit),
        "expert_miss_pct": pct(1 - hit) if hit is not None else None,
        "expert_pcie_pct": pct(last.get("pcie_share")),
        "expert_misses_ram": last.get("ram_blobs"),
        "expert_misses_disk": last.get("file_blobs"),
        "draft_accept_pct": r1(accepted * 100 / offered) if offered and accepted is not None else None,
        "experts_in_vram": eng.get("expert_slots"),
        "context_max": eng.get("max_context"),
        "requests_total": totals.get("requests"),
        "prompt_tokens_total": totals.get("prompt_tokens"),
        "output_tokens_total": totals.get("output_tokens"),
        "engine_pss_gib": engine_pss_gib(server["config"]),
    }
    s.update(mem)
    s.update(gpu_part(gpus, st["gpu"]))
    return s


def live_servers():
    """The running servers keyed by the port each one serves now: the "port" its config holds (nixllm ui can move a card's
    Strata off its default port; the config is rewritten at every start), else the one it was registered with."""
    out = {}
    for sv in servers:
        if not active(sv["unit"]):
            continue
        p = sv["port"]
        try:
            with open(sv["config"]) as f:
                p = int(json.load(f).get("port", p))
        except (OSError, ValueError, TypeError):
            pass
        out[p] = sv
    return out


def stats():
    gpus, mem = all_gpus(), meminfo()
    live = live_servers()
    out = {}
    for st in mapped_stations():
        if st["port"] in live:
            out[st["name"]] = station_stats(st, live[st["port"]], gpus, mem)
        else:
            out[st["name"]] = down_stats(st, gpus, mem)
    return out


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        try:
            body, code = json.dumps(stats()).encode(), 200
        except Exception as e:   # never take the endpoint down over one bad read
            body, code = json.dumps({"error": str(e)}).encode(), 500
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


# localhost only: strata/nixstrata-control.py owns the public badger port and passes metrics requests here
ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
