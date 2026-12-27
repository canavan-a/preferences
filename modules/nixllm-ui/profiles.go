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
	RamGB      int    `json:"ramGB,omitempty"`  // system RAM the model holds, when that is a lot (experts kept off the card)
}

// StrataSpec is a Strata profile: the STRATA_* settings nixstrata-config.py reads.
type StrataSpec struct {
	Model      string `json:"model"`
	Ctx        int    `json:"ctx"`
	Effort     string `json:"effort"`
	APIMonitor bool   `json:"apiMonitor"`
}

// CarnelianSpec is a Carnelian profile, read by nixcarnelian-config.py. Model is a key of carnelian.nix's catalog.
type CarnelianSpec struct {
	Model  string `json:"model"`
	Ctx    int    `json:"ctx"`
	Effort string `json:"effort"`           // none | low | high | max
	APIKey string `json:"apiKey,omitempty"` // "off": no API key on this card (default: the box key, if set)
}

// ComfyFile is one file of an image-gen model: where to fetch it and which models/ folder of ComfyUI
// it belongs in (diffusion_models, text_encoders, vae, loras, checkpoints).
type ComfyFile struct {
	Repo string `json:"repo"`
	File string `json:"file"` // path inside the repo
	Dir  string `json:"dir"`
}

// ComfySpec is an image-gen profile: a ComfyUI instance on the card, plus the workflow settings
// 'nixllm img gen' builds its job from (imagegen.nix).
//
//	Family: "zimage" | "flux2" | "qwen-image" (picks the workflow template)
//	Loader: "unet" (safetensors, UNETLoader) | "gguf" (UnetLoaderGGUF from ComfyUI-GGUF)
type ComfySpec struct {
	Family    string      `json:"family"`
	Loader    string      `json:"loader"`
	Unet      string      `json:"unet"` // file name in models/diffusion_models
	Clip      string      `json:"clip"` // file name in models/text_encoders
	ClipType  string      `json:"clipType"`
	Vae       string      `json:"vae"`
	Steps     int         `json:"steps"`
	Cfg       float64     `json:"cfg"`
	Guidance  float64     `json:"guidance,omitempty"` // FLUX.2 guidance (FluxGuidance node)
	Sampler   string      `json:"sampler"`
	Scheduler string      `json:"scheduler"`
	Width     int         `json:"width"`
	Height    int         `json:"height"`
	Shift     float64     `json:"shift,omitempty"` // ModelSamplingAuraFlow shift
	ExtraArgs string      `json:"extraArgs"`       // ComfyUI flags, e.g. --lowvram
	Files     []ComfyFile `json:"files"`
	// Megapixels is the input scale of the edit graph (family qwen-image-edit).
	Megapixels float64 `json:"megapixels,omitempty"`
	// Lora/LoraStrength feed LoraLoaderModelOnly in the edit graph (e.g. the Lightning
	// distillation LoRA that cuts qwen-image-edit from 40 steps to 8). Empty = no LoRA node.
	Lora         string   `json:"lora,omitempty"`
	LoraStrength *float64 `json:"loraStrength,omitempty"`
	// Edit is the optional second spec behind 'nixllm img edit' (family qwen-image-edit + its own
	// files); gen/remix use the main spec. Only meaningful on the top-level comfy spec.
	Edit *ComfySpec `json:"edit,omitempty"`
}

// allFiles is the spec's files plus those of its edit sub-spec.
func (c *ComfySpec) allFiles() []ComfyFile {
	out := append([]ComfyFile{}, c.Files...)
	if c.Edit != nil {
		out = append(out, c.Edit.Files...)
	}
	return out
}

type Download struct {
	Repo  string   `json:"repo"`
	Files []string `json:"files"`
	// Also is files from other repos (a drafter, say).
	Also []Download `json:"also,omitempty"`
}

// all is the download and its Also, one per repo.
func (d *Download) all() []Download {
	return append([]Download{*d}, d.Also...)
}

type Profile struct {
	Name        string         `json:"name"`
	Description string         `json:"description"`
	Engine      string         `json:"engine"` // "llama" | "strata" | "carnelian" | "comfy" | "imaging" (comfy + a llama VLM, one card)
	Llama       *LlamaSpec     `json:"llama,omitempty"`
	Strata      *StrataSpec    `json:"strata,omitempty"`
	Carnelian   *CarnelianSpec `json:"carnelian,omitempty"`
	Comfy       *ComfySpec     `json:"comfy,omitempty"`
	Download    *Download      `json:"download,omitempty"`
	Local       bool           `json:"-"` // saved from the UI, not from Nix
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
	case "carnelian":
		if p.Carnelian != nil {
			return p.Carnelian.Model
		}
	case "comfy":
		if p.Comfy != nil {
			return p.Comfy.Unet
		}
	case "imaging":
		if p.Comfy != nil && p.Llama != nil {
			return filepath.Base(p.Llama.Model) + " + " + p.Comfy.Unet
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
	if p.Carnelian != nil {
		return p.Carnelian.Ctx
	}
	if p.Comfy != nil {
		return p.Comfy.Width // no context window: the list shows the image width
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
	case "carnelian":
		if p.Carnelian == nil || p.Carnelian.Model == "" {
			return fmt.Errorf("profile %s: carnelian.model is required", p.Name)
		}
		switch p.Carnelian.Effort {
		case "", "none", "low", "high", "max":
		default:
			return fmt.Errorf("profile %s: carnelian.effort must be none, low, high or max", p.Name)
		}
	case "comfy":
		return p.validateComfy()
	case "imaging":
		if p.Llama == nil || p.Llama.Model == "" {
			return fmt.Errorf("profile %s: imaging needs llama.model (the VLM)", p.Name)
		}
		return p.validateComfy()
	default:
		return fmt.Errorf("profile %s: unknown engine %q", p.Name, p.Engine)
	}
	return nil
}

func (p Profile) validateComfy() error {
	if p.Comfy == nil || p.Comfy.Unet == "" || p.Comfy.Family == "" {
		return fmt.Errorf("profile %s: comfy.family and comfy.unet are required", p.Name)
	}
	if p.Comfy.Loader != "unet" && p.Comfy.Loader != "gguf" {
		return fmt.Errorf("profile %s: comfy.loader must be unet or gguf", p.Name)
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
	RamGB int      `json:"ram_gb"`
}

// CarnelianModel is an entry of carnelian.nix's catalog.
type CarnelianModel struct {
	Dir    string `json:"dir"`
	MaxCtx int    `json:"maxCtx"`
	RamGB  int    `json:"ramGB"`
	Ready  string `json:"ready"` // exists once the model is converted for the engine
	Files  []struct {
		Name string `json:"name"`
	} `json:"files"`
}

func loadCarnelianCatalog(path string) map[string]CarnelianModel {
	m := map[string]CarnelianModel{}
	if b, err := os.ReadFile(path); err == nil {
		_ = json.Unmarshal(b, &m)
	}
	return m
}

func carnelianStatus(p Profile, cfg Config) string {
	m, ok := loadCarnelianCatalog(cfg.CarnelianCatalog)[p.Carnelian.Model]
	if !ok {
		return "not in the nixcarnelian catalog: " + p.Carnelian.Model
	}
	if p.Carnelian.Ctx > m.MaxCtx {
		return fmt.Sprintf("context is over this model's limit of %s", commas(m.MaxCtx))
	}
	for _, f := range m.Files {
		if _, err := os.Stat(filepath.Join(m.Dir, f.Name)); err != nil {
			return "model not downloaded (d: download)"
		}
	}
	if _, err := os.Stat(m.Ready); err != nil {
		return "not converted for Carnelian yet (d: convert)"
	}
	return ""
}

// profileRAM is roughly how many GB of system RAM a profile's engine holds (0: little, or not known).
func profileRAM(p Profile, cfg Config, catalog map[string]StrataModel) int {
	switch p.Engine {
	case "llama":
		return p.Llama.RamGB
	case "strata":
		return catalog[p.Strata.Model].RamGB
	case "carnelian":
		return loadCarnelianCatalog(cfg.CarnelianCatalog)[p.Carnelian.Model].RamGB
	}
	return 0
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
		return llamaStatus(p)
	case "comfy":
		return comfyStatus(p, cfg)
	case "imaging":
		if msg := llamaStatus(p); msg != "" {
			return "VLM: " + msg
		}
		return comfyStatus(p, cfg)
	case "carnelian":
		return carnelianStatus(p, cfg)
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

// llamaStatus: the GGUF, and every file of the download (shards, mmproj), next to it.
func llamaStatus(p Profile) string {
	if _, err := os.Stat(p.Llama.Model); err != nil {
		if p.Download != nil {
			return "model not downloaded (d: download)"
		}
		return "model not on disk: " + p.Llama.Model
	}
	if p.Download != nil {
		var files []string
		for _, d := range p.Download.all() {
			files = append(files, d.Files...)
		}
		for _, f := range files {
			if _, err := os.Stat(filepath.Join(filepath.Dir(p.Llama.Model), filepath.Base(f))); err != nil {
				return "file missing: " + filepath.Base(f) + " (d: download)"
			}
		}
	}
	if p.Llama.Mmproj != "" {
		if _, err := os.Stat(p.Llama.Mmproj); err != nil {
			return "mmproj not on disk: " + p.Llama.Mmproj
		}
	}
	return ""
}

func comfyStatus(p Profile, cfg Config) string {
	for _, f := range p.Comfy.allFiles() {
		if _, err := os.Stat(filepath.Join(cfg.ComfyDir, "models", f.Dir, filepath.Base(f.File))); err != nil {
			return "missing " + f.Dir + "/" + filepath.Base(f.File) + " (d: download)"
		}
	}
	return ""
}

// downloadCommand is the shell command 'd' runs for a profile whose model is missing ("imaging": the
// VLM's GGUFs, then the ComfyUI files).
func downloadCommand(p Profile) string {
	if p.Engine == "strata" && p.Strata != nil {
		return "nixstrata pull " + shQuote(p.Strata.Model)
	}
	if p.Engine == "carnelian" && p.Carnelian != nil {
		return "nixcarnelian pull " + shQuote(p.Carnelian.Model)
	}
	var parts []string
	if p.Engine != "comfy" && p.Download != nil {
		for _, d := range p.Download.all() {
			for _, f := range d.Files {
				parts = append(parts, "nixllm pull "+shQuote(d.Repo)+" "+shQuote(f))
			}
		}
	}
	if (p.Engine == "comfy" || p.Engine == "imaging") && p.Comfy != nil {
		for _, f := range p.Comfy.allFiles() {
			parts = append(parts, "nixllm img fetch "+shQuote(f.Repo)+" "+shQuote(f.File)+" "+shQuote(f.Dir))
		}
	}
	return strings.Join(parts, " && ")
}

func shQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}
