package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
)

// Config is where everything lives; the defaults match wrx80-local-ai.nix / nixstrata.nix.
type Config struct {
	ProfilesFile     string // Nix profiles (JSON)
	LocalDir         string // UI-saved profiles
	CardsDir         string // per-card state: <CardsDir>/<a|b>/...
	StationMap       string // Super Badger station map (NAME=PORT[:GPU])
	BadgerKey        string // Super Badger API key file
	BadgerURL        string
	ComfyDir         string // /var/lib/comfyui
	StrataState      string // /var/lib/nixstrata
	Catalog          string // nixstrata catalog JSON
	CarnelianState   string // /var/lib/nixcarnelian
	CarnelianCatalog string // nixcarnelian catalog JSON
	RAMLimitGB       int    // the most the two cards' engines may hold in system RAM together
	Systemctl        string
	PortMin          int
	PortMax          int
	Demo             bool
}

// Card is one GPU. Index is its HIP number (the order ROCm, Strata and the launch script use).
type Card struct {
	ID            string // "a" | "b"
	Index         int
	DefaultPort   int
	LlamaUnit     string
	StrataUnit    string
	CarnelianUnit string
	ComfyUnit     string
	VisionUnit    string       // llama.cpp beside ComfyUI: the "imaging" engine
	ComfyPort     int          // ComfyUI's own loopback port under "imaging" (the card port serves the VLM)
	Legacy        []LegacyUnit // the CLI's own modes that can be running on this card
}

// LegacyUnit is a unit of 'nixllm single/double/split' or 'nixstrata start': shown, not managed - applying a
// profile to the card replaces it (the card units conflict with all of them).
type LegacyUnit struct {
	Unit, Engine, Mode string
	Port               int
}

var cards = []Card{
	{ID: "a", Index: 0, DefaultPort: 8091, LlamaUnit: "nixcard-llama-a", StrataUnit: "nixstrata-a", CarnelianUnit: "nixcard-carnelian-a", ComfyUnit: "nixcard-comfy-a", VisionUnit: "nixcard-vision-a", ComfyPort: 8189, Legacy: []LegacyUnit{
		{"nixllm-split-a", "llama", "nixllm split", 8091}, {"nixllm-double-a", "llama", "nixllm double", 8091},
		{"nixllm-single-a", "llama", "nixllm single", 8080}, {"nixllm", "llama", "nixllm start (both cards)", 8080},
		{"nixstrata", "strata", "nixstrata start (both cards)", 8080},
	}},
	{ID: "b", Index: 1, DefaultPort: 8092, LlamaUnit: "nixcard-llama-b", StrataUnit: "nixstrata-b", CarnelianUnit: "nixcard-carnelian-b", ComfyUnit: "nixcard-comfy-b", VisionUnit: "nixcard-vision-b", ComfyPort: 8190, Legacy: []LegacyUnit{
		{"nixllm-split-b", "llama", "nixllm split", 8092}, {"nixllm-double-b", "llama", "nixllm double", 8092},
		{"nixllm-single-b", "llama", "nixllm single", 8080}, {"nixllm", "llama", "nixllm start (both cards)", 8080},
		{"nixstrata", "strata", "nixstrata start (both cards)", 8080},
	}},
}

// Unit is the engine's main unit (its logs, its health): for "imaging", the VLM's.
func (c Card) Unit(engine string) string {
	switch engine {
	case "strata":
		return c.StrataUnit
	case "carnelian":
		return c.CarnelianUnit
	case "comfy":
		return c.ComfyUnit
	case "imaging":
		return c.VisionUnit
	}
	return c.LlamaUnit
}

// Units is every unit the engine runs on the card ("imaging": the VLM, then ComfyUI).
func (c Card) Units(engine string) []string {
	if engine == "imaging" {
		return []string{c.VisionUnit, c.ComfyUnit}
	}
	return []string{c.Unit(engine)}
}

func (c Card) allUnits() []string {
	return []string{c.LlamaUnit, c.StrataUnit, c.CarnelianUnit, c.ComfyUnit, c.VisionUnit}
}

func (c Card) Station() string { return "gpu-" + c.ID }

// Applied is what the UI last put on a card (cards/<id>/profile.json + port).
type Applied struct {
	Profile   *Profile
	Port      int
	ComfyPort int // cards/<id>/comfy.port (written under "imaging"); 0: ComfyUI serves on Port
}

func (cfg Config) cardDir(c Card) string { return filepath.Join(cfg.CardsDir, c.ID) }

func loadApplied(cfg Config, c Card) Applied {
	a := Applied{Port: c.DefaultPort}
	d := cfg.cardDir(c)
	if b, err := os.ReadFile(filepath.Join(d, "port")); err == nil {
		if p, err := strconv.Atoi(strings.TrimSpace(string(b))); err == nil {
			a.Port = p
		}
	}
	if b, err := os.ReadFile(filepath.Join(d, "comfy.port")); err == nil {
		if p, err := strconv.Atoi(strings.TrimSpace(string(b))); err == nil {
			a.ComfyPort = p
		}
	}
	if b, err := os.ReadFile(filepath.Join(d, "profile.json")); err == nil {
		var p Profile
		if json.Unmarshal(b, &p) == nil && p.validate() == nil {
			a.Profile = &p
		}
	}
	return a
}

func writeFileAtomic(path string, data []byte) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o664); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// llamaConfig is the card's NIXLLM_* file, sourced by the launch script (so: shell-quoted).
func llamaConfig(l *LlamaSpec) string {
	var b strings.Builder
	set := func(k, v string) { fmt.Fprintf(&b, "%s=%s\n", k, shQuote(v)) }
	b.WriteString("# written by nixllm ui - edits are replaced at the next apply\n")
	set("NIXLLM_BACKEND", l.Backend)
	set("NIXLLM_CTX", strconv.Itoa(l.Ctx))
	if l.Ngl > 0 {
		set("NIXLLM_NGL", strconv.Itoa(l.Ngl))
	}
	set("NIXLLM_FLASH_ATTN", l.FlashAttn)
	if l.Parallel > 0 {
		set("NIXLLM_PARALLEL", strconv.Itoa(l.Parallel))
	}
	set("NIXLLM_REASONING", l.Reasoning)
	set("NIXLLM_SAMPLE_ARGS", l.SampleArgs)
	set("NIXLLM_EXTRA_ARGS", l.ExtraArgs)
	if l.APIKey == "off" {
		set("NIXLLM_API_KEY", "off")
	}
	return b.String()
}

// strataEnv is the card's overlay over /var/lib/nixstrata/config (read by nixstrata-config.py).
func strataEnv(s *StrataSpec) string {
	mon := "off"
	if s.APIMonitor {
		mon = "on"
	}
	return fmt.Sprintf("# written by nixllm ui\nSTRATA_MODEL=%q\nSTRATA_CTX=%q\nSTRATA_EFFORT=%q\nSTRATA_API_MONITOR=%q\n",
		s.Model, strconv.Itoa(s.Ctx), s.Effort, mon)
}

// checkApply refuses what can't work, before anything is touched.
func checkApply(cfg Config, c Card, p Profile, port int, snap Snapshot, catalog map[string]StrataModel) error {
	if port < cfg.PortMin || port > cfg.PortMax {
		return fmt.Errorf("port %d is outside the firewall's open range %d-%d", port, cfg.PortMin, cfg.PortMax)
	}
	for _, o := range cards {
		if o.ID == c.ID {
			continue
		}
		oc := snap.Cards[o.Index]
		if (oc.Applied.Port == port || oc.Port == port) && oc.Phase != PhaseStopped {
			return fmt.Errorf("port %d is gpu-%s's", port, o.ID)
		}
		// Two different engines each keep their own experts in RAM, and there is no swap (two Strata cards share
		// one copy; the check below covers them).
		if other := oc.Applied.Profile; other != nil && other.Engine == oc.Engine && unitUpPhase(oc.Phase) &&
			!(p.Engine == "strata" && oc.Engine == "strata") {
			mine, theirs := profileRAM(p, cfg, catalog), profileRAM(*other, cfg, catalog)
			if mine > 0 && theirs > 0 && mine+theirs > cfg.RAMLimitGB {
				return fmt.Errorf("%s needs ~%d GB of RAM and gpu-%s's %s holds ~%d: together over the %d GB limit - stop that one first",
					p.Name, mine, o.ID, other.Name, theirs, cfg.RAMLimitGB)
			}
		}
		if p.Engine == "strata" && oc.Engine == "strata" && oc.Phase != PhaseStopped && oc.Phase != PhaseFailed {
			if oc.Applied.Profile != nil && oc.Applied.Profile.Strata != nil && oc.Applied.Profile.Strata.Model != p.Strata.Model {
				return fmt.Errorf("gpu-%s runs Strata with %s: two Strata models don't fit in RAM - use the same one", o.ID, oc.Applied.Profile.Strata.Model)
			}
			if oc.Phase != PhaseReady {
				return fmt.Errorf("gpu-%s's Strata is still loading the shared experts - start this one once it is ready", o.ID)
			}
		}
	}
	mine := snap.Cards[c.Index]
	// the card's own engine holds it now; it stops before the new one starts
	ownPort := mine.Port == port && mine.Phase != PhaseStopped
	if snap.Listening[port] && !ownPort {
		return fmt.Errorf("port %d is already in use on this machine", port)
	}
	if p.Engine == "imaging" {
		if port == c.ComfyPort {
			return fmt.Errorf("port %d is ComfyUI's under imaging - pick another for the VLM", port)
		}
		ownComfy := unitUp(mine.Comfy) && mine.Applied.ComfyPort == c.ComfyPort
		if snap.Listening[c.ComfyPort] && !ownComfy {
			return fmt.Errorf("ComfyUI's port %d (127.0.0.1) is already in use on this machine", c.ComfyPort)
		}
	}
	if msg := modelStatus(p, cfg, catalog); msg != "" {
		return errors.New(msg)
	}
	return nil
}

// unitUpPhase: the card's engine is running or on its way, so it holds its RAM.
func unitUpPhase(p Phase) bool { return p != PhaseStopped && p != PhaseFailed }

// writeCard puts a profile's files in the card's directory. The unit reads them when it starts.
func writeCard(cfg Config, c Card, p Profile, port int) error {
	d := cfg.cardDir(c)
	if err := os.MkdirAll(d, 0o775); err != nil {
		return err
	}
	pj, _ := json.MarshalIndent(p, "", "  ")
	files := map[string]string{
		"port":         strconv.Itoa(port) + "\n",
		"profile.json": string(pj) + "\n",
	}
	switch p.Engine {
	case "llama":
		files["config"] = llamaConfig(p.Llama)
		files["model"] = p.Llama.Model
		files["mmproj"] = p.Llama.Mmproj
	case "strata":
		files["strata.env"] = strataEnv(p.Strata)
	case "carnelian":
		cj, _ := json.MarshalIndent(p.Carnelian, "", "  ")
		files["carnelian.json"] = string(cj) + "\n"
	case "comfy", "imaging":
		// comfy.json: what 'nixllm img gen' builds its workflow from; comfy.args: the unit's extra flags
		cj, _ := json.MarshalIndent(p.Comfy, "", "  ")
		files["comfy.json"] = string(cj) + "\n"
		files["comfy.args"] = p.Comfy.ExtraArgs + "\n"
	}
	if p.Engine == "imaging" {
		// the VLM (nixcard-vision-<id>) takes the card port; ComfyUI moves to its loopback comfy.port
		if err := os.MkdirAll(filepath.Join(d, "vision"), 0o775); err != nil {
			return err
		}
		files["vision/config"] = llamaConfig(p.Llama)
		files["vision/model"] = p.Llama.Model
		files["vision/mmproj"] = p.Llama.Mmproj
		files["comfy.port"] = strconv.Itoa(c.ComfyPort) + "\n"
	} else if err := os.Remove(filepath.Join(d, "comfy.port")); err != nil && !os.IsNotExist(err) {
		// without it a plain comfy profile serves on the card port again
		return err
	}
	for name, body := range files {
		if err := writeFileAtomic(filepath.Join(d, name), []byte(body)); err != nil {
			return err
		}
	}
	// 'active' tells nixstrata-<id> to take this card's port and settings; the legacy CLI's double
	// and split starts remove it, so they keep their own (8091/8092, the global config).
	return writeFileAtomic(filepath.Join(d, "active"), []byte("nixllm ui\n"))
}

// updateStation points the card's Super Badger station at its port (other lines are kept).
func updateStation(cfg Config, c Card, port int) error {
	b, _ := os.ReadFile(cfg.StationMap)
	want := fmt.Sprintf("%s=%d:%d", c.Station(), port, c.Index)
	var lines []string
	found := false
	for _, l := range strings.Split(strings.TrimRight(string(b), "\n"), "\n") {
		if l == "" {
			continue
		}
		if strings.HasPrefix(l, c.Station()+"=") {
			if l == want {
				return nil
			}
			l, found = want, true
		}
		lines = append(lines, l)
	}
	if !found {
		lines = append(lines, want)
	}
	return writeFileAtomic(cfg.StationMap, []byte(strings.Join(lines, "\n")+"\n"))
}

// systemctl runs one of the sudo-allowed calls (see wrx80-local-ai.nix's sudo rules).
func systemctl(cfg Config, args ...string) error {
	if cfg.Demo {
		return nil
	}
	cmd := exec.Command("sudo", append([]string{"-n", cfg.Systemctl}, args...)...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		msg := strings.TrimSpace(string(out))
		if msg == "" {
			msg = err.Error()
		}
		return fmt.Errorf("systemctl %s: %s", strings.Join(args, " "), msg)
	}
	return nil
}

// applyCard switches a card to a profile: stop the other engine and wait for it (it holds the
// card's VRAM and maybe the port), then start this one without waiting - the UI shows it load.
func applyCard(cfg Config, c Card, p Profile, port int) error {
	if cfg.Demo {
		return nil
	}
	if err := writeCard(cfg, c, p, port); err != nil {
		return err
	}
	if err := updateStation(cfg, c, port); err != nil {
		return fmt.Errorf("badger station map: %w", err)
	}
	want := c.Units(p.Engine)
	for _, other := range c.allUnits() {
		if slices.Contains(want, other) {
			continue
		}
		if err := systemctl(cfg, "stop", other); err != nil {
			return err
		}
	}
	return restartUnits(cfg, want)
}

// restartUnits restarts each unit without waiting; reset-failed first clears a crash loop's start
// limit (it fails harmlessly when there is none).
func restartUnits(cfg Config, units []string) error {
	for _, u := range units {
		_ = systemctl(cfg, "reset-failed", u)
		if err := systemctl(cfg, "--no-block", "restart", u); err != nil {
			return err
		}
	}
	return nil
}

func stopCard(cfg Config, c Card) error {
	var errs []string
	for _, u := range c.allUnits() {
		if err := systemctl(cfg, "--no-block", "stop", u); err != nil {
			errs = append(errs, err.Error())
		}
	}
	if len(errs) > 0 {
		return errors.New(strings.Join(errs, "; "))
	}
	return nil
}

func restartCard(cfg Config, c Card, engine string) error {
	return restartUnits(cfg, c.Units(engine))
}
