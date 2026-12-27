package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/charmbracelet/bubbles/textinput"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

type mode int

const (
	modeMain mode = iota
	modeProfile
	modePort
	modeEdit
	modeLogs
)

type pending struct {
	profile string
	port    int
	set     bool // seeded from the card's applied state once
}

type editField struct {
	key, label string
	input      textinput.Model
}

type model struct {
	cfg      Config
	catalog  map[string]StrataModel
	profiles []Profile
	snap     Snapshot
	probing  bool
	sel      int
	pend     []pending
	busy     []bool
	mode     mode
	cursor   int
	edit     []editField
	editBase Profile
	logTitle string
	logLines []string
	logOff   int
	msg      string
	msgErr   bool
	w, h     int
	frame    int
	host     string
}

type tickMsg time.Time
type snapMsg Snapshot
type doneMsg struct {
	card int
	what string
	err  error
}
type execDoneMsg struct{ err error }

func newModel(cfg Config) model {
	host, _ := os.Hostname()
	m := model{
		cfg:     cfg,
		catalog: loadCatalog(cfg.Catalog),
		pend:    make([]pending, len(cards)),
		busy:    make([]bool, len(cards)),
		host:    host,
	}
	m.reloadProfiles()
	return m
}

func (m *model) reloadProfiles() {
	ps, warns := loadProfiles(m.cfg.ProfilesFile, m.cfg.LocalDir)
	m.profiles = ps
	if len(warns) > 0 {
		m.setErr(strings.Join(warns, "; "))
	}
}

func (m *model) setMsg(s string) { m.msg, m.msgErr = s, false }
func (m *model) setErr(s string) { m.msg, m.msgErr = s, true }

func probeCmd(cfg Config) tea.Cmd {
	return func() tea.Msg { return snapMsg(probe(cfg)) }
}

func tick() tea.Cmd {
	return tea.Tick(time.Second, func(t time.Time) tea.Msg { return tickMsg(t) })
}

func (m model) Init() tea.Cmd {
	return tea.Batch(probeCmd(m.cfg), tick())
}

// the profile / port the selected card would get on apply
func (m model) pendingProfile(i int) (Profile, bool) {
	if m.pend[i].profile == "" {
		return Profile{}, false
	}
	if p, ok := findProfile(m.profiles, m.pend[i].profile); ok {
		return p, true
	}
	// applied, but no longer a profile (renamed / removed): the card still has its snapshot
	if a := m.snap.Cards; len(a) > i && a[i].Applied.Profile != nil && a[i].Applied.Profile.Name == m.pend[i].profile {
		return *a[i].Applied.Profile, true
	}
	return Profile{}, false
}

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		m.w, m.h = msg.Width, msg.Height
		return m, nil

	case tickMsg:
		m.frame++
		if m.probing {
			return m, tick()
		}
		m.probing = true
		return m, tea.Batch(probeCmd(m.cfg), tick())

	case snapMsg:
		m.probing = false
		m.snap = Snapshot(msg)
		for i := range cards {
			if !m.pend[i].set && i < len(m.snap.Cards) {
				a := m.snap.Cards[i].Applied
				m.pend[i].port = a.Port
				if a.Profile != nil {
					m.pend[i].profile = a.Profile.Name
				}
				m.pend[i].set = true
			}
		}
		if m.mode == modeLogs {
			m.loadLogs()
		}
		return m, nil

	case doneMsg:
		m.busy[msg.card] = false
		if msg.err != nil {
			m.setErr(fmt.Sprintf("gpu-%s: %s failed: %v", cards[msg.card].ID, msg.what, msg.err))
		} else {
			m.setMsg(fmt.Sprintf("gpu-%s: %s", cards[msg.card].ID, msg.what))
		}
		m.probing = true
		return m, probeCmd(m.cfg)

	case execDoneMsg:
		if msg.err != nil {
			m.setErr("download: " + msg.err.Error())
		} else {
			m.setMsg("download finished")
		}
		return m, probeCmd(m.cfg)

	case tea.KeyMsg:
		if msg.String() == "ctrl+c" {
			return m, tea.Quit
		}
		switch m.mode {
		case modeMain:
			return m.keyMain(msg)
		case modeProfile:
			return m.keyProfile(msg)
		case modePort:
			return m.keyPort(msg)
		case modeEdit:
			return m.keyEdit(msg)
		case modeLogs:
			return m.keyLogs(msg)
		}
	}
	return m, nil
}

func (m model) keyMain(k tea.KeyMsg) (tea.Model, tea.Cmd) {
	i := m.sel
	c := cards[i]
	switch k.String() {
	case "q", "esc":
		return m, tea.Quit
	case "left", "right", "tab", "shift+tab", "h":
		m.sel = (m.sel + 1) % len(cards)
	case "1":
		m.sel = 0
	case "2":
		m.sel = 1
	case "p":
		m.mode, m.cursor = modeProfile, 0
		for j, p := range m.profiles {
			if p.Name == m.pend[i].profile {
				m.cursor = j
			}
		}
	case "o":
		m.mode = modePort
		m.cursor = m.pend[i].port - m.cfg.PortMin
		if m.cursor < 0 || m.cursor > m.cfg.PortMax-m.cfg.PortMin {
			m.cursor = 0
		}
	case "enter", "a":
		if m.busy[i] {
			return m, nil
		}
		p, ok := m.pendingProfile(i)
		if !ok {
			m.setErr("pick a profile first (p)")
			return m, nil
		}
		if err := checkApply(m.cfg, c, p, m.pend[i].port, m.snap, m.catalog); err != nil {
			m.setErr(err.Error())
			return m, nil
		}
		m.busy[i] = true
		m.setMsg(fmt.Sprintf("gpu-%s: switching to %s on :%d ...", c.ID, p.Name, m.pend[i].port))
		port := m.pend[i].port
		cfg := m.cfg
		return m, func() tea.Msg {
			return doneMsg{i, "started " + p.Name, applyCard(cfg, c, p, port)}
		}
	case "x":
		if m.busy[i] {
			return m, nil
		}
		if cs := m.snap.Cards[i]; cs.Legacy != "" && cs.Legacy != c.StrataUnit {
			m.setErr("gpu-" + c.ID + " runs " + cs.Legacy + " (" + cs.Mode + "): stop it with the CLI, or apply a profile to replace it")
			return m, nil
		}
		m.busy[i] = true
		cfg := m.cfg
		return m, func() tea.Msg { return doneMsg{i, "stopping", stopCard(cfg, c)} }
	case "r":
		cs := m.snap.Cards[i]
		if cs.Applied.Profile == nil {
			m.setErr("nothing applied on this card yet")
			return m, nil
		}
		if m.busy[i] {
			return m, nil
		}
		m.busy[i] = true
		cfg, eng := m.cfg, cs.Applied.Profile.Engine
		return m, func() tea.Msg { return doneMsg{i, "restarting", restartCard(cfg, c, eng)} }
	case "l":
		m.mode, m.logOff = modeLogs, 0
		m.loadLogs()
	case "e":
		p, ok := m.pendingProfile(i)
		if !ok {
			m.setErr("pick a profile to start from first (p)")
			return m, nil
		}
		m.startEdit(p)
	case "d":
		p, ok := m.pendingProfile(i)
		if !ok {
			return m, nil
		}
		if modelStatus(p, m.cfg, m.catalog) == "" {
			m.setMsg(p.Name + ": model already on disk")
			return m, nil
		}
		cmd := downloadCommand(p)
		if cmd == "" {
			m.setErr(p.Name + ": no download source in the profile")
			return m, nil
		}
		if m.cfg.Demo {
			m.setMsg("demo: would run " + cmd)
			return m, nil
		}
		c := exec.Command("bash", "-c", cmd+"; s=$?; echo; read -rp 'press enter to return to nixllm ui ' _; exit $s")
		return m, tea.ExecProcess(c, func(err error) tea.Msg { return execDoneMsg{err} })
	case "R":
		m.reloadProfiles()
		m.catalog = loadCatalog(m.cfg.Catalog)
		if !m.msgErr {
			m.setMsg(fmt.Sprintf("%d profiles", len(m.profiles)))
		}
	}
	return m, nil
}

func (m model) keyProfile(k tea.KeyMsg) (tea.Model, tea.Cmd) {
	switch k.String() {
	case "esc", "q":
		m.mode = modeMain
	case "up", "k":
		if m.cursor > 0 {
			m.cursor--
		}
	case "down", "j":
		if m.cursor < len(m.profiles)-1 {
			m.cursor++
		}
	case "enter":
		if m.cursor < len(m.profiles) {
			m.pend[m.sel].profile = m.profiles[m.cursor].Name
			m.setMsg("enter applies " + m.profiles[m.cursor].Name + " to gpu-" + cards[m.sel].ID)
		}
		m.mode = modeMain
	}
	return m, nil
}

func (m model) keyPort(k tea.KeyMsg) (tea.Model, tea.Cmd) {
	n := m.cfg.PortMax - m.cfg.PortMin + 1
	switch k.String() {
	case "esc", "q":
		m.mode = modeMain
	case "up", "k":
		if m.cursor > 0 {
			m.cursor--
		}
	case "down", "j":
		if m.cursor < n-1 {
			m.cursor++
		}
	case "enter":
		m.pend[m.sel].port = m.cfg.PortMin + m.cursor
		m.mode = modeMain
		m.setMsg(fmt.Sprintf("enter applies port %d to gpu-%s", m.pend[m.sel].port, cards[m.sel].ID))
	}
	return m, nil
}

func (m *model) startEdit(p Profile) {
	mk := func(key, label, val string) editField {
		ti := textinput.New()
		ti.SetValue(val)
		ti.CharLimit = 400
		ti.Width = 60
		return editField{key, label, ti}
	}
	name := p.Name
	if !strings.HasSuffix(name, "-custom") {
		name += "-custom"
	}
	f := []editField{mk("name", "save as", name)}
	switch p.Engine {
	case "llama", "imaging":
		l := p.Llama
		f = append(f,
			mk("ctx", "context", strconv.Itoa(l.Ctx)),
			mk("reasoning", "reasoning (off|low|full|N)", l.Reasoning),
			mk("backend", "backend (vulkan|vulkan-next|rocm|citri|citri-glimmer|enigma-rocm|pyroclast)", l.Backend),
			mk("flash", "flash attn (on|off|auto)", l.FlashAttn),
			mk("sample", "sampling args", l.SampleArgs),
			mk("extra", "extra args", l.ExtraArgs),
			mk("mmproj", "vision projector (mmproj .gguf, empty: none)", l.Mmproj),
		)
		if p.Engine == "imaging" {
			c := p.Comfy
			f = append(f,
				mk("steps", "image steps", strconv.Itoa(c.Steps)),
				mk("width", "image width", strconv.Itoa(c.Width)),
				mk("height", "image height", strconv.Itoa(c.Height)),
				mk("cextra", "ComfyUI flags", c.ExtraArgs),
			)
		}
	case "strata":
		s := p.Strata
		f = append(f,
			mk("ctx", "context", strconv.Itoa(s.Ctx)),
			mk("effort", "effort (none|low|medium|high)", s.Effort),
			mk("monitor", "api monitor (on|off)", map[bool]string{true: "on", false: "off"}[s.APIMonitor]),
		)
	case "carnelian":
		s := p.Carnelian
		f = append(f,
			mk("ctx", "context", strconv.Itoa(s.Ctx)),
			mk("effort", "effort (none|low|high|max)", s.Effort),
		)
	case "comfy":
		c := p.Comfy
		f = append(f,
			mk("steps", "steps", strconv.Itoa(c.Steps)),
			mk("cfg", "cfg", strconv.FormatFloat(c.Cfg, 'f', -1, 64)),
			mk("width", "width", strconv.Itoa(c.Width)),
			mk("height", "height", strconv.Itoa(c.Height)),
			mk("extra", "ComfyUI flags (e.g. --lowvram)", c.ExtraArgs),
		)
	}
	f[0].input.Focus()
	m.edit, m.editBase, m.cursor, m.mode = f, p, 0, modeEdit
}

func (m model) keyEdit(k tea.KeyMsg) (tea.Model, tea.Cmd) {
	switch k.String() {
	case "esc":
		m.mode = modeMain
		return m, nil
	case "tab", "down", "shift+tab", "up":
		m.edit[m.cursor].input.Blur()
		if k.String() == "tab" || k.String() == "down" {
			m.cursor = (m.cursor + 1) % len(m.edit)
		} else {
			m.cursor = (m.cursor + len(m.edit) - 1) % len(m.edit)
		}
		m.edit[m.cursor].input.Focus()
		return m, nil
	case "enter", "ctrl+s":
		p, err := m.editedProfile()
		if err != nil {
			m.setErr(err.Error())
			return m, nil
		}
		if _, clash := findProfile(m.profiles, p.Name); clash {
			if old, _ := findProfile(m.profiles, p.Name); !old.Local {
				m.setErr(p.Name + " is a Nix profile - save under another name")
				return m, nil
			}
		}
		if !m.cfg.Demo {
			if err := saveLocalProfile(m.cfg.LocalDir, p); err != nil {
				m.setErr(err.Error())
				return m, nil
			}
		}
		m.reloadProfiles()
		if m.cfg.Demo {
			p.Local = true
			m.profiles = append(m.profiles, p)
		}
		m.pend[m.sel].profile = p.Name
		m.mode = modeMain
		m.setMsg("saved " + p.Name + " - enter applies it to gpu-" + cards[m.sel].ID)
		return m, nil
	}
	var cmd tea.Cmd
	m.edit[m.cursor].input, cmd = m.edit[m.cursor].input.Update(k)
	return m, cmd
}

func (m model) editedProfile() (Profile, error) {
	p := m.editBase
	p.Local = true
	if p.Llama != nil {
		l := *p.Llama
		p.Llama = &l
	}
	if p.Strata != nil {
		s := *p.Strata
		p.Strata = &s
	}
	if p.Carnelian != nil {
		s := *p.Carnelian
		p.Carnelian = &s
	}
	if p.Comfy != nil {
		c := *p.Comfy
		p.Comfy = &c
	}
	if !strings.HasSuffix(p.Description, "(custom)") {
		p.Description = strings.TrimSpace(p.Description + " (custom)")
	}
	for _, f := range m.edit {
		v := strings.TrimSpace(f.input.Value())
		switch f.key {
		case "name":
			p.Name = v
		case "ctx":
			n, err := strconv.Atoi(v)
			if err != nil || n < 512 {
				return p, fmt.Errorf("context must be a number >= 512")
			}
			if p.Llama != nil {
				p.Llama.Ctx = n
			} else if p.Carnelian != nil {
				p.Carnelian.Ctx = n
			} else {
				p.Strata.Ctx = n
			}
		case "reasoning":
			p.Llama.Reasoning = v
		case "backend":
			switch v {
			case "vulkan", "vulkan-next", "rocm", "citri", "citri-glimmer", "enigma-rocm", "pyroclast":
			default:
				return p, fmt.Errorf("backend must be vulkan, vulkan-next, rocm, citri, citri-glimmer, enigma-rocm or pyroclast")
			}
			p.Llama.Backend = v
		case "flash":
			p.Llama.FlashAttn = v
		case "sample":
			p.Llama.SampleArgs = v
		case "extra":
			if p.Engine == "comfy" {
				p.Comfy.ExtraArgs = v
			} else {
				p.Llama.ExtraArgs = v
			}
		case "cextra":
			p.Comfy.ExtraArgs = v
		case "mmproj":
			if v != "" && !strings.HasSuffix(v, ".gguf") {
				return p, fmt.Errorf("mmproj must be a .gguf path (or empty)")
			}
			p.Llama.Mmproj = v
		case "steps", "width", "height":
			n, err := strconv.Atoi(v)
			if err != nil || n < 1 {
				return p, fmt.Errorf("%s must be a positive number", f.key)
			}
			switch f.key {
			case "steps":
				p.Comfy.Steps = n
			case "width":
				p.Comfy.Width = n
			default:
				p.Comfy.Height = n
			}
		case "cfg":
			x, err := strconv.ParseFloat(v, 64)
			if err != nil || x < 0 {
				return p, fmt.Errorf("cfg must be a number >= 0")
			}
			p.Comfy.Cfg = x
		case "effort":
			if p.Carnelian != nil {
				p.Carnelian.Effort = v
			} else {
				p.Strata.Effort = v
			}
		case "monitor":
			p.Strata.APIMonitor = v == "on"
		}
	}
	if !profileNameRE.MatchString(p.Name) {
		return p, fmt.Errorf("name: lowercase letters, digits, '.', '_' or '-'")
	}
	return p, nil
}

func (m *model) loadLogs() {
	c := cards[m.sel]
	eng := "llama"
	if len(m.snap.Cards) > m.sel {
		eng = m.snap.Cards[m.sel].Engine
	}
	unit := c.Unit(eng)
	m.logTitle = "journal: " + unit
	lines := journal(m.cfg, unit, 300)
	if eng == "strata" {
		f := filepath.Join(m.cfg.StrataState, "strata-"+c.ID+".log")
		lines = append(append(lines, "", "──── engine log: "+f), tailFile(f, 200)...)
		m.logTitle += " + engine log"
	}
	if eng == "carnelian" {
		f := filepath.Join(m.cfg.CarnelianState, "card-"+c.ID+".log")
		lines = append(append(lines, "", "──── engine log: "+f), tailFile(f, 200)...)
		m.logTitle += " + engine log"
	}
	if eng == "imaging" {
		lines = append(append(lines, "", "──── journal: "+c.ComfyUnit), journal(m.cfg, c.ComfyUnit, 200)...)
		m.logTitle += " + " + c.ComfyUnit
	}
	if m.cfg.Demo {
		lines = []string{"demo: logs of " + unit}
	}
	m.logLines = lines
}

func (m model) keyLogs(k tea.KeyMsg) (tea.Model, tea.Cmd) {
	page := m.h - 4
	switch k.String() {
	case "esc", "q", "l":
		m.mode = modeMain
	case "up", "k":
		m.logOff++
	case "down", "j":
		if m.logOff > 0 {
			m.logOff--
		}
	case "pgup", "b":
		m.logOff += page
	case "pgdown", " ", "f":
		m.logOff -= page
		if m.logOff < 0 {
			m.logOff = 0
		}
	case "G", "end":
		m.logOff = 0
	}
	if max := len(m.logLines) - page; m.logOff > max {
		m.logOff = max
		if m.logOff < 0 {
			m.logOff = 0
		}
	}
	return m, nil
}

// ---- view

var (
	cAccent = lipgloss.AdaptiveColor{Light: "#1d63c4", Dark: "#5fafff"}
	cDim    = lipgloss.AdaptiveColor{Light: "#6b6b6b", Dark: "#8a8a8a"}
	cGreen  = lipgloss.AdaptiveColor{Light: "#1a7f37", Dark: "#5fd787"}
	cYellow = lipgloss.AdaptiveColor{Light: "#9a6700", Dark: "#ffd75f"}
	cOrange = lipgloss.AdaptiveColor{Light: "#bc4c00", Dark: "#ffaf5f"}
	cRed    = lipgloss.AdaptiveColor{Light: "#cf222e", Dark: "#ff5f5f"}

	sDim    = lipgloss.NewStyle().Foreground(cDim)
	sBold   = lipgloss.NewStyle().Bold(true)
	sAccent = lipgloss.NewStyle().Foreground(cAccent).Bold(true)
	sLabel  = lipgloss.NewStyle().Foreground(cDim).Width(9)
)

func phaseStyle(p Phase) lipgloss.Style {
	c := map[Phase]lipgloss.TerminalColor{
		PhaseStopped: cDim, PhaseStarting: cYellow, PhaseLoading: cYellow, PhaseReady: cGreen,
		PhaseStopping: cOrange, PhaseRestarting: cOrange, PhaseFailed: cRed,
	}[p]
	return lipgloss.NewStyle().Foreground(c).Bold(true)
}

func (m model) View() string {
	if m.w == 0 {
		return "nixllm ui: starting ..."
	}
	switch m.mode {
	case modeLogs:
		return m.viewLogs()
	}
	head := sAccent.Render(" nixllm ui") + sDim.Render(fmt.Sprintf("  ·  %s  ·  ports %d-%d  ·  q quits, the servers keep running", m.host, m.cfg.PortMin, m.cfg.PortMax))
	if m.cfg.Demo {
		head += lipgloss.NewStyle().Foreground(cOrange).Render("  ·  DEMO")
	}

	var body string
	switch m.mode {
	case modeProfile:
		body = m.viewProfiles()
	case modePort:
		body = m.viewPorts()
	case modeEdit:
		body = m.viewEdit()
	default:
		body = m.viewCards()
	}

	keys := "←/→ card   p profile   o port   enter apply   x stop   r restart   l logs   e edit/save-as   d download   R reload   q quit"
	switch m.mode {
	case modeProfile, modePort:
		keys = "↑/↓ move   enter choose   esc back"
	case modeEdit:
		keys = "tab/↑/↓ field   enter save as a local profile   esc cancel"
	}
	foot := sDim.Render(" " + keys)
	status := ""
	if m.msg != "" {
		st := lipgloss.NewStyle().Foreground(cGreen)
		if m.msgErr {
			st = lipgloss.NewStyle().Foreground(cRed)
		}
		status = st.Render(" " + truncate(m.msg, m.w-2))
	}
	if m.snap.Err != "" {
		status += "\n" + lipgloss.NewStyle().Foreground(cRed).Render(" "+truncate(m.snap.Err, m.w-2))
	}
	return lipgloss.JoinVertical(lipgloss.Left, head, "", body, "", status, foot)
}

func (m model) viewCards() string {
	if len(m.snap.Cards) == 0 {
		return sDim.Render(" reading the cards ...")
	}
	side := m.w >= 100
	pw := m.w - 2
	if side {
		pw = (m.w - 3) / 2
	}
	var panels []string
	for i := range cards {
		panels = append(panels, m.viewCard(i, pw))
	}
	if side {
		return lipgloss.JoinHorizontal(lipgloss.Top, panels[0], " ", panels[1])
	}
	return lipgloss.JoinVertical(lipgloss.Left, panels...)
}

func (m model) viewCard(i, width int) string {
	c, cs := cards[i], m.snap.Cards[i]
	inner := width - 4
	border := lipgloss.NewStyle().Border(lipgloss.RoundedBorder()).Padding(0, 1).Width(width - 2)
	if i == m.sel {
		border = border.BorderForeground(cAccent)
	} else {
		border = border.BorderForeground(cDim)
	}

	gpuName := cs.GPU.Name
	if gpuName == "" {
		gpuName = "Radeon"
	}
	title := sBold.Render(fmt.Sprintf("GPU %d", c.Index)) + sDim.Render(fmt.Sprintf(" · gpu-%s · %s · %s", c.ID, gpuName, cs.GPU.PCI))
	row := func(label, val string) string { return sLabel.Render(label) + truncate(val, inner-9) }
	arrow := lipgloss.NewStyle().Foreground(cAccent)

	applied := cs.Applied.Profile
	pend, hasPend := m.pendingProfile(i)
	lines := []string{title, ""}

	profLine := sDim.Render("(none)")
	if applied != nil {
		profLine = applied.Name
	}
	if cs.Legacy != "" {
		// the CLI runs this card: the UI's profile isn't what's serving
		profLine = lipgloss.NewStyle().Foreground(cOrange).Render("CLI: " + cs.Mode)
		if hasPend {
			profLine += arrow.Render("  → " + pend.Name + " (enter replaces it)")
		}
	} else if hasPend && (applied == nil || pend.Name != applied.Name) {
		profLine += arrow.Render("  → " + pend.Name + " (enter)")
	}
	lines = append(lines, row("profile", profLine))

	show := applied
	if hasPend {
		show = &pend
	}
	if show != nil {
		eng := "llama.cpp (" + show.Llama.backendOr() + ")"
		if show.Engine == "strata" {
			eng = "Strata"
		}
		if show.Engine == "carnelian" {
			eng = "Carnelian (ROCm)"
		}
		if show.Engine == "comfy" {
			eng = "ComfyUI (127.0.0.1 only; 'nixllm img gen')"
		}
		if show.Engine == "imaging" {
			eng = "VLM llama.cpp (" + show.Llama.backendOr() + ") + ComfyUI"
		}
		lines = append(lines,
			row("engine", eng),
			row("model", show.ModelLabel()),
			row("context", commas(show.Ctx())),
		)
		if show.Engine == "imaging" {
			lines = append(lines, row("comfy", fmt.Sprintf("127.0.0.1:%d ('nixllm img gen -c %s')", c.ComfyPort, c.ID)))
		}
	}
	portLine := fmt.Sprintf(":%d", cs.Port)
	if m.pend[i].set && m.pend[i].port != cs.Port {
		portLine += arrow.Render(fmt.Sprintf("  → :%d (enter)", m.pend[i].port))
	}
	lines = append(lines, row("port", portLine))
	if cs.Phase != PhaseStopped {
		lines = append(lines, row("url", fmt.Sprintf("http://%s:%d", m.host, cs.Port)))
	}
	lines = append(lines, "")

	// state
	badge := "●"
	switch cs.Phase {
	case PhaseStarting, PhaseLoading, PhaseStopping, PhaseRestarting:
		badge = string([]rune("◐◓◑◒")[m.frame%4])
	case PhaseStopped:
		badge = "○"
	case PhaseFailed:
		badge = "✕"
	}
	st := phaseStyle(cs.Phase).Render(badge + " " + cs.Phase.String())
	if cs.Phase != PhaseStopped && !cs.Since.IsZero() {
		label := "up "
		if cs.Phase != PhaseReady {
			label = ""
		}
		st += sDim.Render("  " + label + dur(time.Since(cs.Since)))
	}
	if cs.Phase != PhaseStopped && cs.Phase != PhaseFailed {
		e := "llama.cpp"
		if cs.Engine == "strata" {
			e = "Strata"
		}
		if cs.Engine == "carnelian" {
			e = "Carnelian"
		}
		if cs.Engine == "comfy" {
			e = "ComfyUI"
		}
		if cs.Engine == "imaging" {
			e = "VLM + ComfyUI"
		}
		st += sDim.Render("  " + e)
	}
	if m.busy[i] {
		st += lipgloss.NewStyle().Foreground(cYellow).Render("  working ...")
	}
	lines = append(lines, st)
	detail := cs.Detail
	switch cs.Phase {
	case PhaseReady:
		detail = ""
	case PhaseStopped:
		detail = "stopped - enter starts the profile above"
	case PhaseStarting:
		if cs.Engine == "strata" && detail == "" {
			detail = "writing the engine config"
		}
	}
	if detail != "" {
		lines = append(lines, sDim.Render(truncate(detail, inner)))
	} else {
		lines = append(lines, "")
	}
	lines = append(lines, "")

	// gpu
	if cs.GPU.OK && cs.GPU.VramTotal > 0 {
		bw := inner - 24
		if bw < 10 {
			bw = 10
		}
		frac := float64(cs.GPU.VramUsed) / float64(cs.GPU.VramTotal)
		lines = append(lines, sLabel.Render("vram")+bar(frac, bw)+fmt.Sprintf(" %4.1f/%4.1f GB", gb(cs.GPU.VramUsed), gb(cs.GPU.VramTotal)))
		tps := "- tok/s"
		if cs.TPS >= 0 && cs.Phase == PhaseReady {
			tps = fmt.Sprintf("%.1f tok/s", cs.TPS)
		}
		lines = append(lines, sLabel.Render("gpu")+fmt.Sprintf("%.0f°C   util %d%%   %s", cs.GPU.TempC, cs.GPU.Busy, tps))
	} else {
		lines = append(lines, sDim.Render("no GPU data (amdgpu sysfs not readable)"))
	}

	if hasPend {
		if w := modelStatus(pend, m.cfg, m.catalog); w != "" {
			lines = append(lines, "", lipgloss.NewStyle().Foreground(cOrange).Render(truncate("⚠ "+pend.Name+": "+w, inner)))
		}
	}
	return border.Render(strings.Join(lines, "\n"))
}

func (l *LlamaSpec) backendOr() string {
	if l == nil || l.Backend == "" {
		return "rocm"
	}
	return l.Backend
}

func (m model) viewProfiles() string {
	var b strings.Builder
	b.WriteString(sBold.Render(fmt.Sprintf(" Profile for GPU %d (gpu-%s)", cards[m.sel].Index, cards[m.sel].ID)) + "\n\n")
	for j, p := range m.profiles {
		cur := "  "
		st := lipgloss.NewStyle()
		if j == m.cursor {
			cur = sAccent.Render("▶ ")
			st = st.Bold(true)
		}
		eng := "llama.cpp"
		if p.Engine == "strata" {
			eng = "strata   "
		}
		if p.Engine == "carnelian" {
			eng = "carnelian"
		}
		if p.Engine == "comfy" {
			eng = "comfy    "
		}
		if p.Engine == "imaging" {
			eng = "imaging  "
		}
		tags := ""
		if p.Local {
			tags += " (local)"
		}
		if modelStatus(p, m.cfg, m.catalog) != "" {
			tags += " (model missing)"
		}
		line := fmt.Sprintf("%-32s %s  %-9s %s", p.Name, eng, commas(p.Ctx()), p.ModelLabel())
		b.WriteString(" " + cur + st.Render(truncate(line, m.w-30)) + sDim.Render(tags) + "\n")
	}
	if m.cursor < len(m.profiles) {
		p := m.profiles[m.cursor]
		b.WriteString("\n " + sDim.Render(truncate(p.Description, m.w-2)))
		if w := modelStatus(p, m.cfg, m.catalog); w != "" {
			b.WriteString("\n " + lipgloss.NewStyle().Foreground(cOrange).Render(truncate("⚠ "+w, m.w-2)))
		}
	}
	return b.String()
}

func (m model) viewPorts() string {
	var b strings.Builder
	b.WriteString(sBold.Render(fmt.Sprintf(" Port for GPU %d (gpu-%s)", cards[m.sel].Index, cards[m.sel].ID)) + sDim.Render("  - the firewall opens only this range") + "\n\n")
	n := m.cfg.PortMax - m.cfg.PortMin + 1
	rows := m.h - 10
	if rows < 5 {
		rows = 5
	}
	start := m.cursor - rows/2
	if start < 0 {
		start = 0
	}
	if start > n-rows {
		start = n - rows
		if start < 0 {
			start = 0
		}
	}
	for j := start; j < n && j < start+rows; j++ {
		port := m.cfg.PortMin + j
		note := ""
		for k, cs := range m.snap.Cards {
			if cs.Port == port || (cs.Applied.Port == port && cs.Legacy == "") {
				if k == m.sel {
					note = "this card"
				} else {
					note = "gpu-" + cards[k].ID
				}
			}
		}
		if note == "" && m.snap.Listening[port] {
			note = "in use"
		}
		cur := "  "
		st := lipgloss.NewStyle()
		if j == m.cursor {
			cur = sAccent.Render("▶ ")
			st = st.Bold(true)
		}
		b.WriteString(" " + cur + st.Render(fmt.Sprintf(":%d", port)) + "  " + sDim.Render(note) + "\n")
	}
	return b.String()
}

func (m model) viewEdit() string {
	var b strings.Builder
	b.WriteString(sBold.Render(" Edit "+m.editBase.Name) + sDim.Render("  - saved to "+m.cfg.LocalDir+", then picked for this card") + "\n\n")
	for j, f := range m.edit {
		label := lipgloss.NewStyle().Width(30).Foreground(cDim)
		if j == m.cursor {
			label = label.Foreground(cAccent)
		}
		b.WriteString(" " + label.Render(f.label) + f.input.View() + "\n")
	}
	return b.String()
}

func (m model) viewLogs() string {
	page := m.h - 4
	if page < 3 {
		page = 3
	}
	end := len(m.logLines) - m.logOff
	start := end - page
	if start < 0 {
		start = 0
	}
	var b strings.Builder
	b.WriteString(sAccent.Render(" "+m.logTitle) + sDim.Render(fmt.Sprintf("  (gpu-%s)  ↑/↓ pgup/pgdn scroll, esc back", cards[m.sel].ID)) + "\n\n")
	for _, l := range m.logLines[start:end] {
		b.WriteString(" " + truncate(l, m.w-2) + "\n")
	}
	return b.String()
}

// ---- helpers

func bar(frac float64, w int) string {
	if frac < 0 {
		frac = 0
	}
	if frac > 1 {
		frac = 1
	}
	n := int(frac*float64(w) + 0.5)
	col := cGreen
	switch {
	case frac > 0.95:
		col = cRed
	case frac > 0.85:
		col = cOrange
	}
	return lipgloss.NewStyle().Foreground(col).Render(strings.Repeat("█", n)) + sDim.Render(strings.Repeat("░", w-n))
}

func gb(b uint64) float64 { return float64(b) / 1e9 }

func dur(d time.Duration) string {
	d = d.Round(time.Second)
	h, mnt, s := int(d.Hours()), int(d.Minutes())%60, int(d.Seconds())%60
	switch {
	case h > 0:
		return fmt.Sprintf("%dh%02dm", h, mnt)
	case mnt > 0:
		return fmt.Sprintf("%dm%02ds", mnt, s)
	}
	return fmt.Sprintf("%ds", s)
}

func commas(n int) string {
	s := strconv.Itoa(n)
	for i := len(s) - 3; i > 0; i -= 3 {
		s = s[:i] + "," + s[i:]
	}
	return s
}

// truncate cuts to w cells, keeping colour escapes intact.
func truncate(s string, w int) string {
	if w <= 1 {
		return ""
	}
	return ansi.Truncate(s, w, "…")
}
