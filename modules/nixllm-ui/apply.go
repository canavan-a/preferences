package main

// Headless mode: 'nixllm ui -apply a=<profile> -apply b=<profile>[@port] [-wait 10m]' does what enter
// does in the TUI (the same checks, card files, station map and units), for scripts and presets such as
// 'nixllm imaging' and 'nixllm img start <imaging profile>'.

import (
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"
)

type applyFlags []string

func (a *applyFlags) String() string     { return strings.Join(*a, ",") }
func (a *applyFlags) Set(v string) error { *a = append(*a, v); return nil }

type applyJob struct {
	card    Card
	profile Profile
	port    int
}

func parseApply(spec string, ps []Profile, snap Snapshot) (applyJob, error) {
	id, rest, ok := strings.Cut(spec, "=")
	if !ok || rest == "" {
		return applyJob{}, fmt.Errorf("-apply %q: want card=profile[@port]", spec)
	}
	name, portS, hasPort := strings.Cut(rest, "@")
	var j applyJob
	found := false
	for _, c := range cards {
		if c.ID == id {
			j.card, found = c, true
		}
	}
	if !found {
		return j, fmt.Errorf("-apply %q: no card %q (a or b)", spec, id)
	}
	p, ok := findProfile(ps, name)
	if !ok {
		return j, fmt.Errorf("-apply %q: no profile %q", spec, name)
	}
	j.profile = p
	// the card keeps the port it was given last (the TUI's default too)
	j.port = j.card.DefaultPort
	if j.card.Index < len(snap.Cards) {
		j.port = snap.Cards[j.card.Index].Applied.Port
	}
	if hasPort {
		n, err := strconv.Atoi(portS)
		if err != nil {
			return j, fmt.Errorf("-apply %q: bad port %q", spec, portS)
		}
		j.port = n
	}
	return j, nil
}

func runApply(cfg Config, specs []string, wait time.Duration) error {
	ps, perrs := loadProfiles(cfg.ProfilesFile, cfg.LocalDir)
	for _, e := range perrs {
		fmt.Println("nixllm ui: warning:", e)
	}
	catalog := loadCatalog(cfg.Catalog)
	snap := probe(cfg)
	var jobs []applyJob
	seen := map[string]bool{}
	for _, s := range specs {
		j, err := parseApply(s, ps, snap)
		if err != nil {
			return err
		}
		if seen[j.card.ID] {
			return fmt.Errorf("gpu-%s is in -apply twice", j.card.ID)
		}
		seen[j.card.ID] = true
		jobs = append(jobs, j)
	}
	// check every card before touching any, so a bad second card leaves the first one alone
	for _, j := range jobs {
		if err := checkApply(cfg, j.card, j.profile, j.port, snap, catalog); err != nil {
			return fmt.Errorf("gpu-%s <- %s: %w", j.card.ID, j.profile.Name, err)
		}
	}
	if len(jobs) == 2 && jobs[0].port == jobs[1].port {
		return fmt.Errorf("both cards on port %d", jobs[0].port)
	}
	if len(jobs) == 2 && !(jobs[0].profile.Engine == "strata" && jobs[1].profile.Engine == "strata") {
		x, y := profileRAM(jobs[0].profile, cfg, catalog), profileRAM(jobs[1].profile, cfg, catalog)
		if x > 0 && y > 0 && x+y > cfg.RAMLimitGB {
			return fmt.Errorf("%s (~%d GB) and %s (~%d GB) don't fit in RAM together (limit %d GB)",
				jobs[0].profile.Name, x, jobs[1].profile.Name, y, cfg.RAMLimitGB)
		}
	}
	for _, j := range jobs {
		if err := applyCard(cfg, j.card, j.profile, j.port); err != nil {
			return fmt.Errorf("gpu-%s <- %s: %w", j.card.ID, j.profile.Name, err)
		}
		fmt.Printf("nixllm ui: gpu-%s <- %s (%s) on :%d\n", j.card.ID, j.profile.Name, j.profile.Engine, j.port)
		if j.profile.Engine == "imaging" {
			fmt.Printf("nixllm ui:   ComfyUI beside it on 127.0.0.1:%d\n", j.card.ComfyPort)
		}
	}
	if wait <= 0 {
		fmt.Println("nixllm ui: loading - watch it with 'nixllm ui'")
		return nil
	}
	return waitReady(cfg, jobs, wait)
}

// waitReady polls the cards until all are READY, one FAILS, or the time runs out; it prints each change.
func waitReady(cfg Config, jobs []applyJob, wait time.Duration) error {
	deadline := time.Now().Add(wait)
	last := map[string]string{}
	time.Sleep(2 * time.Second) // let systemd pick up the restarts
	for {
		snap := probe(cfg)
		ready := 0
		for _, j := range jobs {
			cs := snap.Cards[j.card.Index]
			st := cs.Phase.String()
			if cs.Detail != "" && cs.Phase != PhaseReady {
				st += ": " + truncate(cs.Detail, 100)
			}
			if last[j.card.ID] != st {
				last[j.card.ID] = st
				fmt.Printf("nixllm ui: gpu-%s %s\n", j.card.ID, st)
			}
			switch cs.Phase {
			case PhaseReady:
				ready++
			case PhaseFailed:
				return fmt.Errorf("gpu-%s failed ('nixllm ui', l: logs)", j.card.ID)
			}
		}
		if ready == len(jobs) {
			fmt.Println("nixllm ui: all ready")
			return nil
		}
		if time.Now().After(deadline) {
			return errors.New("not ready after " + wait.String() + " - still loading? 'nixllm ui' shows it")
		}
		time.Sleep(3 * time.Second)
	}
}
