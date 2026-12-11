package main

import (
	"time"
)

var demoStart = time.Now()

// demoSnapshot fakes the WRX80 as it runs today (27B on gpu-a, Strata loading on gpu-b), so the UI
// can be tried on any machine with --demo.
func demoSnapshot(cfg Config) Snapshot {
	t := time.Since(demoStart)
	s := Snapshot{At: time.Now(), Listening: map[int]bool{8091: true, 9999: true}}
	p27, _ := findProfile(mustProfiles(cfg), "qwen3.8-27b")
	pst, _ := findProfile(mustProfiles(cfg), "strata-flashnext")

	a := CardSnap{
		Applied: Applied{Profile: &p27, Port: 8091}, Port: 8091,
		Llama:  UnitState{Active: "active", Sub: "running"},
		Engine: "llama", Phase: PhaseReady, Since: demoStart.Add(-3*time.Hour - 12*time.Minute),
		TPS: 31.4 + float64(int(t.Seconds())%5),
		GPU: GPU{OK: true, PCI: "0000:43:00.0", Name: "Radeon RX 7900 XTX", VramUsed: 21_900_000_000, VramTotal: 25_753_000_000, TempC: 61, Busy: 34},
	}
	b := CardSnap{
		Applied: Applied{Profile: &pst, Port: 8092}, Port: 8092,
		Strata: UnitState{Active: "active", Sub: "running"},
		Engine: "strata", Since: demoStart.Add(-2 * time.Minute), TPS: -1,
		GPU: GPU{OK: true, PCI: "0000:03:00.0", Name: "Radeon RX 7900 XTX", VramTotal: 25_753_000_000, TempC: 48, Busy: 99},
	}
	frac := t.Seconds() / 40
	if frac < 1 {
		b.Phase = PhaseLoading
		b.Detail = "loading experts into the shared arena ... " + itoa(int(frac*50)) + "/50 GB"
		b.GPU.VramUsed = uint64(frac * 14_000_000_000)
	} else {
		b.Phase = PhaseReady
		b.TPS = 24.8
		b.GPU.VramUsed = 14_200_000_000
		s.Listening[8092] = true
	}
	s.Cards = []CardSnap{a, b}
	return s
}

func mustProfiles(cfg Config) []Profile {
	ps, _ := loadProfiles(cfg.ProfilesFile, cfg.LocalDir)
	return ps
}

func itoa(n int) string {
	return commas(n)
}
