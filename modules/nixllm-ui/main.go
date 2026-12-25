// nixllm ui: pick a profile (engine + model + settings) and a port for each GPU of the WRX80, and watch
// each engine load. The engines are systemd units (nixcard-llama-<card>, nixcard-carnelian-<card>, nixstrata-<card>), so quitting
// the UI leaves them running; reopen it to stop or swap one.
package main

import (
	"flag"
	"fmt"
	"os"

	tea "github.com/charmbracelet/bubbletea"
)

// set at build time from the Nix module (-ldflags -X), so the UI and the firewall agree
var (
	defPortMin = "8080"
	defPortMax = "8099"
)

func main() {
	var cfg Config
	var pmin, pmax int
	fmt.Sscan(defPortMin, &pmin)
	fmt.Sscan(defPortMax, &pmax)
	flag.StringVar(&cfg.ProfilesFile, "profiles", "/etc/nixllm/profiles.json", "Nix profiles (JSON)")
	flag.StringVar(&cfg.LocalDir, "local-profiles", "/var/lib/nixllm/profiles", "directory of UI-saved profiles")
	flag.StringVar(&cfg.CardsDir, "cards", "/var/lib/nixllm/cards", "per-card state directory")
	flag.StringVar(&cfg.StationMap, "station-map", "/var/lib/nixllm/badger-stations", "Super Badger station map")
	flag.StringVar(&cfg.BadgerKey, "badger-key", "/var/lib/nixllm/badger-apikey", "Super Badger API key file")
	flag.StringVar(&cfg.BadgerURL, "badger-url", "http://127.0.0.1:9999/", "Super Badger endpoint (tokens/s)")
	flag.StringVar(&cfg.StrataState, "strata-state", "/var/lib/nixstrata", "nixstrata state directory")
	flag.StringVar(&cfg.Catalog, "strata-catalog", "/etc/nixstrata/catalog.json", "nixstrata model catalog")
	flag.StringVar(&cfg.CarnelianState, "carnelian-state", "/var/lib/nixcarnelian", "nixcarnelian state directory")
	flag.StringVar(&cfg.CarnelianCatalog, "carnelian-catalog", "/etc/nixcarnelian/catalog.json", "nixcarnelian model catalog")
	flag.IntVar(&cfg.RAMLimitGB, "ram-limit", 110, "most GB of RAM both cards' engines may hold together (wrx has 128)")
	flag.StringVar(&cfg.ComfyDir, "comfy-dir", "/var/lib/comfyui", "ComfyUI data directory (models/ lives in it)")
	flag.StringVar(&cfg.Systemctl, "systemctl", "/run/current-system/sw/bin/systemctl", "systemctl (as allowed in sudoers)")
	flag.IntVar(&cfg.PortMin, "port-min", pmin, "lowest port offered")
	flag.IntVar(&cfg.PortMax, "port-max", pmax, "highest port offered")
	flag.BoolVar(&cfg.Demo, "demo", false, "fake cards, change nothing (to try the UI anywhere)")
	var applies applyFlags
	flag.Var(&applies, "apply", "no TUI: put a profile on a card, `card=profile[@port]` (repeatable; e.g. a=qwen3-vl-8b)")
	wait := flag.Duration("wait", 0, "with -apply: wait up to this long for every card to be ready (0: don't wait)")
	flag.Parse()

	if cfg.PortMin > cfg.PortMax || cfg.PortMin < 1 {
		fmt.Fprintln(os.Stderr, "nixllm ui: bad port range")
		os.Exit(2)
	}
	if len(applies) > 0 {
		if err := runApply(cfg, applies, *wait); err != nil {
			fmt.Fprintln(os.Stderr, "nixllm ui:", err)
			os.Exit(1)
		}
		return
	}
	if _, err := tea.NewProgram(newModel(cfg), tea.WithAltScreen()).Run(); err != nil {
		fmt.Fprintln(os.Stderr, "nixllm ui:", err)
		os.Exit(1)
	}
	fmt.Println("nixllm ui: closed - the engines keep running ('nixllm ui' to come back)")
}
