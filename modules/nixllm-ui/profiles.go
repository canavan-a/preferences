package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

// LlamaSpec is a llama.cpp profile: the NIXLLM_* settings of wrx80-local-ai.nix's launch script.
type LlamaSpec struct {
	Model      string `json:"model"`
	Mmproj     string `json:"mmproj,omitempty"`
	Backend    string `json:"backend"`
	Ctx        int    `json:"ctx"`
	Ngl        int    `json:"ngl"`
	FlashAttn  string `json:"flashAttn"`
	Parallel   int    `json:"parallel"`
	Reasoning  string `json:"reasoning"`
	SampleArgs string `json:"sampleArgs"`
	ExtraArgs  string `json:"extraArgs"`
	APIKey     string `json:"apiKey,omitempty"` // "off": no API key on this card (default: the box key, if set)
}

// StrataSpec is a Strata profile: the STRATA_* settings nixstrata-config.py reads.
type StrataSpec struct {
	Model      string `json:"model"`
	Ctx        int    `json:"ctx"`
	Effort     string `json:"effort"`
	APIMonitor bool   `json:"apiMonitor"`
}

type Download struct {
	Repo  string   `json:"repo"`
	Files []string `json:"files"`
}

type Profile struct {
	Name        string      `json:"name"`
	Description string      `json:"description"`
	Engine      string      `json:"engine"` // "llama" | "strata"
	Llama       *LlamaSpec  `json:"llama,omitempty"`
	Strata      *StrataSpec `json:"strata,omitempty"`
	Download    *Download   `json:"download,omitempty"`
	Local       bool        `json:"-"` // saved from the UI, not from Nix
}

func (p Profile) ModelLabel() string {
	switch p.Engine {
	case "llama":
		if p.Llama != nil {
			return filepath.Base(p.Llama.Model)
		}
	case "strata":
		if p.Strata != nil {
			return p.Strata.Model
		}
	}
	return "?"
}

func (p Profile) Ctx() int {
	if p.Llama != nil {
		return p.Llama.Ctx
	}
	if p.Strata != nil {
		return p.Strata.Ctx
	}
	return 0
}

func (p Profile) validate() error {
	switch p.Engine {
	case "llama":
		if p.Llama == nil || p.Llama.Model == "" {
			return fmt.Errorf("profile %s: llama.model is required", p.Name)
		}
	case "strata":
		if p.Strata == nil || p.Strata.Model == "" {
			return fmt.Errorf("profile %s: strata.model is required", p.Name)
		}
	default:
		return fmt.Errorf("profile %s: unknown engine %q", p.Name, p.Engine)
	}
	return nil
}

var profileNameRE = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,47}$`)

// loadProfiles reads the Nix profiles (an object keyed by name) and the UI-saved ones (one file each).
// A bad file is reported, not fatal: the rest still load.
func loadProfiles(nixFile, localDir string) ([]Profile, []string) {
	var out []Profile
	var warns []string
	seen := map[string]bool{}

	if b, err := os.ReadFile(nixFile); err != nil {
		warns = append(warns, fmt.Sprintf("profiles: %v", err))
	} else {
		m := map[string]Profile{}
		if err := json.Unmarshal(b, &m); err != nil {
			warns = append(warns, fmt.Sprintf("%s: %v", nixFile, err))
		}
		for name, p := range m {
			p.Name = name
			if err := p.validate(); err != nil {
				warns = append(warns, err.Error())
				continue
			}
			seen[name] = true
			out = append(out, p)
		}
	}

	files, _ := filepath.Glob(filepath.Join(localDir, "*.json"))
	for _, f := range files {
		b, err := os.ReadFile(f)
		if err != nil {
			warns = append(warns, err.Error())
			continue
		}
		var p Profile
		if err := json.Unmarshal(b, &p); err != nil {
			warns = append(warns, fmt.Sprintf("%s: %v", f, err))
			continue
		}
		p.Name = strings.TrimSuffix(filepath.Base(f), ".json")
		p.Local = true
		if seen[p.Name] {
			warns = append(warns, fmt.Sprintf("%s: shadowed by the Nix profile of the same name", f))
			continue
		}
		if err := p.validate(); err != nil {
			warns = append(warns, err.Error())
			continue
		}
		out = append(out, p)
	}

	sort.Slice(out, func(i, j int) bool {
		if out[i].Local != out[j].Local {
			return !out[i].Local
		}
		return out[i].Name < out[j].Name
	})
	return out, warns
}

func saveLocalProfile(localDir string, p Profile) error {
	if !profileNameRE.MatchString(p.Name) {
		return fmt.Errorf("name must be lowercase letters, digits, '.', '_' or '-'")
	}
	if err := p.validate(); err != nil {
		return err
	}
	if err := os.MkdirAll(localDir, 0o775); err != nil {
		return err
	}
	b, err := json.MarshalIndent(p, "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic(filepath.Join(localDir, p.Name+".json"), append(b, '\n'))
}

func findProfile(ps []Profile, name string) (Profile, bool) {
	for _, p := range ps {
		if p.Name == name {
			return p, true
		}
	}
	return Profile{}, false
}

// StrataCatalog is nixstrata.nix's catalog: key -> where the shards live.
type StrataModel struct {
	About string   `json:"about"`
	Dir   string   `json:"dir"`
	Files []string `json:"files"`
}

func loadCatalog(path string) map[string]StrataModel {
	m := map[string]StrataModel{}
	if b, err := os.ReadFile(path); err == nil {
		_ = json.Unmarshal(b, &m)
	}
	return m
}

// modelStatus says whether a profile's model is ready to run: "" when it is, else why not.
func modelStatus(p Profile, cfg Config, catalog map[string]StrataModel) string {
	switch p.Engine {
	case "llama":
		if _, err := os.Stat(p.Llama.Model); err != nil {
			if p.Download != nil {
				return "model not downloaded (d: download)"
			}
			return "model not on disk: " + p.Llama.Model
		}
		if p.Download != nil {
			for _, f := range p.Download.Files {
				if _, err := os.Stat(filepath.Join(filepath.Dir(p.Llama.Model), filepath.Base(f))); err != nil {
					return "shard missing: " + filepath.Base(f) + " (d: download)"
				}
			}
		}
	case "strata":
		m, ok := catalog[p.Strata.Model]
		if !ok {
			return "not in the nixstrata catalog: " + p.Strata.Model
		}
		for _, f := range m.Files {
			if _, err := os.Stat(filepath.Join(m.Dir, f)); err != nil {
				return "shards not downloaded (d: download)"
			}
		}
		if _, err := os.Stat(filepath.Join(cfg.StrataState, "packs", p.Strata.Model, "native_experts.txt")); err != nil {
			return "no pack yet: run 'nixstrata use " + p.Strata.Model + "' once"
		}
	}
	return ""
}

// downloadCommand is the shell command 'd' runs for a profile whose model is missing.
func downloadCommand(p Profile) string {
	if p.Engine == "strata" && p.Strata != nil {
		return "nixstrata pull " + shQuote(p.Strata.Model)
	}
	if p.Download == nil {
		return ""
	}
	var parts []string
	for _, f := range p.Download.Files {
		parts = append(parts, "nixllm pull "+shQuote(p.Download.Repo)+" "+shQuote(f))
	}
	return strings.Join(parts, " && ")
}

func shQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}
