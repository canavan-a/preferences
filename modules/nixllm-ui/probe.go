package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

type Phase int

const (
	PhaseStopped Phase = iota
	PhaseStarting
	PhaseLoading
	PhaseReady
	PhaseStopping
	PhaseRestarting
	PhaseFailed
)

func (p Phase) String() string {
	return [...]string{"STOPPED", "STARTING", "LOADING", "READY", "STOPPING", "RESTARTING", "FAILED"}[p]
}

type UnitState struct {
	Active string // active | activating | deactivating | inactive | failed
	Sub    string
	Result string
	Since  time.Time // when it last left "inactive" (the start of this run)
}

type GPU struct {
	OK        bool
	PCI       string
	Name      string
	VramUsed  uint64
	VramTotal uint64
	TempC     float64
	Busy      int
}

type CardSnap struct {
	Applied   Applied
	Llama     UnitState
	Strata    UnitState
	Carnelian UnitState
	Comfy     UnitState
	Vision    UnitState // the VLM beside ComfyUI ("imaging")
	Legacy    string    // a CLI-mode unit running on the card instead of the UI's ("" if none)
	Mode      string    // its mode, e.g. "nixllm split"
	Port      int       // the port the card serves on now (the legacy unit's, else the applied one)
	Engine    string    // the engine whose unit is up, or the applied one when both are down
	Phase     Phase
	Since     time.Time
	Detail    string  // loading progress / failure reason
	TPS       float64 // < 0: unknown
	GPU       GPU
}

type Snapshot struct {
	Cards     []CardSnap
	Listening map[int]bool
	At        time.Time
	Err       string
}

var httpc = &http.Client{Timeout: 800 * time.Millisecond}

func probe(cfg Config) Snapshot {
	if cfg.Demo {
		return demoSnapshot(cfg)
	}
	s := Snapshot{At: time.Now(), Cards: make([]CardSnap, len(cards))}
	var units []string
	seen := map[string]bool{}
	for _, c := range cards {
		units = append(units, c.allUnits()...)
		for _, l := range c.Legacy {
			if !seen[l.Unit] {
				seen[l.Unit] = true
				units = append(units, l.Unit)
			}
		}
	}
	us, err := unitStates(cfg, units)
	if err != nil {
		s.Err = err.Error()
	}
	gpus := readGPUs()
	s.Listening = listeningPorts()
	tps := badgerTPS(cfg)

	var wg sync.WaitGroup
	for i, c := range cards {
		cs := &s.Cards[i]
		cs.Applied = loadApplied(cfg, c)
		cs.Port = cs.Applied.Port
		cs.Carnelian = us[c.CarnelianUnit]
		cs.Llama, cs.Strata, cs.Comfy, cs.Vision = us[c.LlamaUnit], us[c.StrataUnit], us[c.ComfyUnit], us[c.VisionUnit]
		if c.Index < len(gpus) {
			cs.GPU = gpus[c.Index]
		}
		wg.Add(1)
		go func(c Card, cs *CardSnap) {
			defer wg.Done()
			classify(cfg, c, cs, us)
		}(c, cs)
	}
	wg.Wait()
	for i, c := range cards {
		cs := &s.Cards[i]
		cs.TPS = -1
		if v, ok := tps[stationFor(cfg, c, cs.Port)]; ok {
			cs.TPS = v
		}
	}
	return s
}

func unitUp(u UnitState) bool {
	return u.Active != "" && u.Active != "inactive" && u.Active != "failed"
}

// classify turns the units' states plus /health into one phase for the card.
func classify(cfg Config, c Card, cs *CardSnap, us map[string]UnitState) {
	var u UnitState
	unit := ""
	engineLog := filepath.Join(cfg.StrataState, "strata-"+c.ID+".log")
	switch {
	case unitUp(cs.Vision):
		// imaging: the VLM is the card's main unit; ComfyUI beside it is checked below
		cs.Engine, u, unit = "imaging", cs.Vision, c.VisionUnit
		if cs.Comfy.Active == "failed" {
			cs.Phase, cs.Since = PhaseFailed, cs.Comfy.Since
			cs.Detail = "ComfyUI: " + lastLog(cfg, c.ComfyUnit, "comfy", engineLog, true)
			return
		}
	case unitUp(cs.Llama):
		cs.Engine, u, unit = "llama", cs.Llama, c.LlamaUnit
	case unitUp(cs.Carnelian):
		cs.Engine, u, unit = "carnelian", cs.Carnelian, c.CarnelianUnit
		engineLog = filepath.Join(cfg.CarnelianState, "card-"+c.ID+".log")
	case unitUp(cs.Comfy):
		cs.Engine, u, unit = "comfy", cs.Comfy, c.ComfyUnit
	case unitUp(cs.Strata):
		cs.Engine, u, unit = "strata", cs.Strata, c.StrataUnit
		// started by 'nixstrata double' / 'nixllm split', not the UI: their port and settings
		if _, err := os.Stat(filepath.Join(cfg.CardsDir, c.ID, "active")); err != nil {
			cs.Legacy, cs.Mode, cs.Port = c.StrataUnit, "nixstrata double / nixllm split", c.DefaultPort
		}
	case legacyUp(c, cs, us):
		u, unit = us[cs.Legacy], cs.Legacy
		if cs.Legacy == "nixstrata" {
			engineLog = filepath.Join(cfg.StrataState, "strata.log")
		}
	default:
		cs.Engine, unit = "llama", c.LlamaUnit
		if cs.Applied.Profile != nil && cs.Applied.Profile.Engine == "strata" {
			cs.Engine, unit = "strata", c.StrataUnit
		}
		if cs.Applied.Profile != nil && cs.Applied.Profile.Engine == "carnelian" {
			cs.Engine, unit = "carnelian", c.CarnelianUnit
			engineLog = filepath.Join(cfg.CarnelianState, "card-"+c.ID+".log")
		}
		if cs.Applied.Profile != nil && cs.Applied.Profile.Engine == "comfy" {
			cs.Engine, unit = "comfy", c.ComfyUnit
		}
		if cs.Applied.Profile != nil && cs.Applied.Profile.Engine == "imaging" {
			cs.Engine, unit = "imaging", c.VisionUnit
			if us[unit].Active != "failed" && us[c.ComfyUnit].Active == "failed" {
				unit = c.ComfyUnit // the VLM stopped cleanly; ComfyUI is what broke
			}
		}
		if us[unit].Active == "failed" {
			cs.Phase = PhaseFailed
			cs.Detail = lastLog(cfg, unit, cs.Engine, engineLog, true)
		} else {
			cs.Phase = PhaseStopped
		}
		return
	}
	cs.Since = u.Since
	switch u.Active {
	case "deactivating":
		cs.Phase = PhaseStopping
		return
	case "activating":
		if u.Sub == "auto-restart" {
			cs.Phase = PhaseRestarting
			cs.Detail = lastLog(cfg, unit, cs.Engine, engineLog, true)
		} else {
			cs.Phase = PhaseStarting
			cs.Detail = lastLog(cfg, unit, cs.Engine, engineLog, false)
		}
		return
	}
	// active: the process runs; /health says whether the model is in.
	code, body := health(cs.Port)
	ready := false
	switch cs.Engine {
	case "comfy":
		// ComfyUI has no /health; /system_stats answers once the server is up (models load per job)
		ready = comfyUp(cs.ComfyPort())
	case "llama":
		ready = code == 200 && body["status"] == "ok"
	case "imaging":
		ready = code == 200 && body["status"] == "ok"
		if ready && !comfyUp(cs.ComfyPort()) {
			cs.Phase = PhaseLoading
			cs.Detail = "VLM ready; ComfyUI starting on 127.0.0.1:" + strconv.Itoa(cs.ComfyPort())
			return
		}
	case "strata", "carnelian": // Carnelian is a Strata fork: the same server
		loaded, has := body["loaded"].(bool)
		ready = code == 200 && body["status"] == "ok" && (!has || loaded)
	}
	if ready {
		cs.Phase = PhaseReady
		return
	}
	cs.Phase = PhaseLoading
	cs.Detail = lastLog(cfg, unit, cs.Engine, engineLog, false)
}

// ComfyPort is where the card's ComfyUI listens: its own port under "imaging", else the card's.
func (cs CardSnap) ComfyPort() int {
	if cs.Applied.ComfyPort != 0 {
		return cs.Applied.ComfyPort
	}
	return cs.Port
}

func comfyUp(port int) bool {
	resp, err := httpc.Get(fmt.Sprintf("http://127.0.0.1:%d/system_stats", port))
	if err != nil {
		return false
	}
	resp.Body.Close()
	return resp.StatusCode == 200
}

// legacyUp finds a CLI-mode unit serving this card (the first that is up).
func legacyUp(c Card, cs *CardSnap, us map[string]UnitState) bool {
	for _, l := range c.Legacy {
		if unitUp(us[l.Unit]) {
			cs.Legacy, cs.Mode, cs.Engine, cs.Port = l.Unit, l.Mode, l.Engine, l.Port
			return true
		}
	}
	return false
}

func unitStates(cfg Config, units []string) (map[string]UnitState, error) {
	out := map[string]UnitState{}
	if len(units) == 0 {
		return out, nil
	}
	args := []string{"show", "--timestamp=unix", "-p", "Id", "-p", "ActiveState", "-p", "SubState", "-p", "Result", "-p", "InactiveExitTimestamp"}
	cmd := exec.Command(cfg.Systemctl, append(args, units...)...)
	b, err := cmd.Output()
	if err != nil {
		return out, fmt.Errorf("systemctl show: %v", err)
	}
	for _, block := range strings.Split(string(b), "\n\n") {
		var id string
		var u UnitState
		for _, line := range strings.Split(block, "\n") {
			k, v, ok := strings.Cut(line, "=")
			if !ok {
				continue
			}
			switch k {
			case "Id":
				id = strings.TrimSuffix(v, ".service")
			case "ActiveState":
				u.Active = v
			case "SubState":
				u.Sub = v
			case "Result":
				u.Result = v
			case "InactiveExitTimestamp":
				if n, err := strconv.ParseInt(strings.TrimPrefix(v, "@"), 10, 64); err == nil && n > 0 {
					u.Since = time.Unix(n, 0)
				}
			}
		}
		if id != "" {
			out[id] = u
		}
	}
	return out, nil
}

func health(port int) (int, map[string]any) {
	resp, err := httpc.Get(fmt.Sprintf("http://127.0.0.1:%d/health", port))
	if err != nil {
		return 0, nil
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	m := map[string]any{}
	_ = json.Unmarshal(b, &m)
	return resp.StatusCode, m
}

// lastLog is the newest line that says what the engine is doing: Strata's own engine log, or the
// llama unit's journal. With failed, the last lines that look like an error, for the reason.
func lastLog(cfg Config, unit, engine, engineLog string, failed bool) string {
	var lines []string
	if engine == "strata" || engine == "carnelian" {
		lines = tailFile(engineLog, 40)
		if failed || len(lines) == 0 {
			lines = append(lines, journal(cfg, unit, 40)...)
		}
	} else {
		lines = journal(cfg, unit, 40)
	}
	if failed {
		for i := len(lines) - 1; i >= 0; i-- {
			l := strings.ToLower(lines[i])
			if strings.Contains(l, "error") || strings.Contains(l, "fail") || strings.Contains(l, "nixllm:") || strings.Contains(l, "nixstrata") || strings.Contains(l, "nixcarnelian") {
				return strings.TrimSpace(lines[i])
			}
		}
	}
	for i := len(lines) - 1; i >= 0; i-- {
		if t := strings.TrimSpace(lines[i]); t != "" {
			return t
		}
	}
	return ""
}

func journal(cfg Config, unit string, n int) []string {
	b, err := exec.Command("journalctl", "-u", unit, "-n", strconv.Itoa(n), "-o", "cat", "--no-pager", "-q").Output()
	if err != nil {
		return nil
	}
	return strings.Split(strings.TrimRight(string(b), "\n"), "\n")
}

func tailFile(path string, n int) []string {
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return nil
	}
	const max = 32 << 10
	off := st.Size() - max
	if off < 0 {
		off = 0
	}
	buf := make([]byte, st.Size()-off)
	if _, err := f.ReadAt(buf, off); err != nil && err != io.EOF {
		return nil
	}
	// engines redraw progress with \r: keep the last frame of each line
	var out []string
	for _, l := range strings.Split(string(buf), "\n") {
		if i := strings.LastIndex(strings.TrimRight(l, "\r"), "\r"); i >= 0 {
			l = l[i+1:]
		}
		out = append(out, strings.TrimRight(l, "\r"))
	}
	if len(out) > n {
		out = out[len(out)-n:]
	}
	return out
}

// readGPUs lists the amdgpu cards in HIP order: the KFD topology's GPU nodes, as the launch script does.
func readGPUs() []GPU {
	nodes, _ := filepath.Glob("/sys/class/kfd/kfd/topology/nodes/*")
	sort.Slice(nodes, func(i, j int) bool {
		a, _ := strconv.Atoi(filepath.Base(nodes[i]))
		b, _ := strconv.Atoi(filepath.Base(nodes[j]))
		return a < b
	})
	var out []GPU
	for _, n := range nodes {
		props := readProps(filepath.Join(n, "properties"))
		if props["simd_count"] == "0" || props["gfx_target_version"] == "0" || props["simd_count"] == "" {
			continue
		}
		g := GPU{}
		dev, err := filepath.EvalSymlinks("/sys/class/drm/renderD" + props["drm_render_minor"] + "/device")
		if err == nil {
			g.OK = true
			g.PCI = filepath.Base(dev)
			g.VramUsed = readUint(filepath.Join(dev, "mem_info_vram_used"))
			g.VramTotal = readUint(filepath.Join(dev, "mem_info_vram_total"))
			g.Busy = int(readUint(filepath.Join(dev, "gpu_busy_percent")))
			g.Name = strings.TrimSpace(readString(filepath.Join(dev, "product_name")))
			hw, _ := filepath.Glob(filepath.Join(dev, "hwmon", "hwmon*"))
			for _, h := range hw {
				if strings.TrimSpace(readString(filepath.Join(h, "name"))) == "amdgpu" {
					g.TempC = float64(readUint(filepath.Join(h, "temp1_input"))) / 1000
					break
				}
			}
		}
		out = append(out, g)
	}
	return out
}

func readProps(path string) map[string]string {
	m := map[string]string{}
	f, err := os.Open(path)
	if err != nil {
		return m
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		if k, v, ok := strings.Cut(sc.Text(), " "); ok {
			m[k] = strings.TrimSpace(v)
		}
	}
	return m
}

func readString(path string) string {
	b, _ := os.ReadFile(path)
	return string(b)
}

func readUint(path string) uint64 {
	n, _ := strconv.ParseUint(strings.TrimSpace(readString(path)), 10, 64)
	return n
}

// listeningPorts: every TCP port something listens on (IPv4 or IPv6).
func listeningPorts() map[int]bool {
	out := map[int]bool{}
	for _, f := range []string{"/proc/net/tcp", "/proc/net/tcp6"} {
		b, err := os.ReadFile(f)
		if err != nil {
			continue
		}
		for _, line := range strings.Split(string(b), "\n")[1:] {
			fs := strings.Fields(line)
			if len(fs) < 4 || fs[3] != "0A" { // 0A = LISTEN
				continue
			}
			if _, p, ok := strings.Cut(fs[1], ":"); ok {
				if n, err := strconv.ParseInt(p, 16, 32); err == nil {
					out[int(n)] = true
				}
			}
		}
	}
	return out
}

// stationFor finds the badger station that reports the card's port (the map is NAME=PORT[:GPU]).
func stationFor(cfg Config, c Card, port int) string {
	b, _ := os.ReadFile(cfg.StationMap)
	for _, l := range strings.Split(string(b), "\n") {
		name, rest, ok := strings.Cut(strings.TrimSpace(l), "=")
		if !ok {
			continue
		}
		p, _, _ := strings.Cut(rest, ":")
		if n, _ := strconv.Atoi(p); n == port {
			return name
		}
	}
	return c.Station()
}

// badgerTPS: tokens/s per station from the Super Badger endpoint (it knows both engines' metrics).
func badgerTPS(cfg Config) map[string]float64 {
	out := map[string]float64{}
	req, err := http.NewRequest("GET", cfg.BadgerURL, nil)
	if err != nil {
		return out
	}
	if k := strings.TrimSpace(readString(cfg.BadgerKey)); k != "" {
		req.Header.Set("Authorization", "Bearer "+k)
	}
	resp, err := httpc.Do(req)
	if err != nil {
		return out
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	m := map[string]map[string]any{}
	if json.Unmarshal(bytes.TrimSpace(b), &m) != nil {
		return out
	}
	for name, st := range m {
		if v, ok := st["tokens_per_sec"].(float64); ok {
			out[name] = v
		}
	}
	return out
}
