// comfy-images: the OpenAI Images API (POST /v1/images/generations and /v1/images/edits) in front
// of the ComfyUI that 'nixllm img' / 'nixllm ui' has loaded on this box, so OpenCode's
// experimental_image_generate tool (provider package @opencode/ai/providers/openai-compatible/images)
// can render and edit through it.
//
// It does no ComfyUI work itself: every image is one 'nixllm-img gen' or 'nixllm-img edit' run,
// which already knows which card's ComfyUI is up, on which port (comfy.port under 'imaging'), and
// the workflow for the loaded model family. Jobs run one at a time (one GPU per ComfyUI). The model
// in the request is ignored: you get whatever profile is loaded, and a 503 that says so when none is.
package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	maxN        = 4
	minSide     = 256
	maxSide     = 2048
	maxGenBody  = 64 << 20 // generations are JSON prompts, or with an input image (edit routing) a base64 image
	maxFetch    = 32 << 20 // cap on an input image fetched from a URL
	maxEditBody = 64 << 20 // edits carry the image(s) to edit
)

type server struct {
	gen     string        // nixllm-img
	timeout time.Duration // per image
	mu      sync.Mutex    // one job at a time
}

type genRequest struct {
	Model          string `json:"model"`
	Prompt         string `json:"prompt"`
	N              int    `json:"n"`
	Size           string `json:"size"`
	ResponseFormat string `json:"response_format"`
	Seed           *int64 `json:"seed"` // not OpenAI's, but harmless to accept
	// Edit routing: any input image sends the request through the edit pipeline (Qwen-Image-Edit
	// + Lightning LoRA from the card's "edit" sub-spec) instead of text-to-image.
	ImageB64 string   `json:"image_b64"` // bare base64 PNG/JPEG (a data: prefix is tolerated)
	Image    string   `json:"image"`     // data: URL or http(s) URL
	Strength *float64 `json:"strength"`  // optional denoise 0..1 (nixllm-img edit -d); unset = the edit default
}

type apiError struct {
	Error struct {
		Message string `json:"message"`
		Type    string `json:"type"`
	} `json:"error"`
}

func writeErr(w http.ResponseWriter, status int, typ, msg string) {
	var e apiError
	e.Error.Message, e.Error.Type = msg, typ
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(e)
}

// parseSize turns "WxH" into ComfyUI-friendly sides (multiples of 16, clamped); "", "auto" or
// anything unparseable means the profile's own size (0, 0).
func parseSize(s string) (int, int) {
	ws, hs, ok := strings.Cut(strings.ToLower(strings.TrimSpace(s)), "x")
	if !ok {
		return 0, 0
	}
	w, err1 := strconv.Atoi(ws)
	h, err2 := strconv.Atoi(hs)
	if err1 != nil || err2 != nil || w <= 0 || h <= 0 {
		return 0, 0
	}
	fit := func(v int) int {
		v = (v + 8) / 16 * 16
		return max(minSide, min(maxSide, v))
	}
	return fit(w), fit(h)
}

// errNoComfy is nixllm-img's "nothing loaded" case: the client should hear 503, not 500.
var errNoComfy = errors.New("no ComfyUI is running on the image box (start one: nixllm img start <profile> a|b, or pick a comfy/imaging profile in nixllm ui)")

// run invokes nixllm-img with args (which must not carry -o) and returns the PNG it writes.
func (s *server) run(ctx context.Context, args []string) ([]byte, error) {
	dir, err := os.MkdirTemp("", "comfy-images-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(dir)
	out := filepath.Join(dir, "image.png")
	args = append(args, "-o", out)
	ctx, cancel := context.WithTimeout(ctx, s.timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, s.gen, args...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if strings.Contains(msg, "no ComfyUI is running") {
			return nil, errNoComfy
		}
		if ctx.Err() != nil {
			return nil, fmt.Errorf("image took longer than %s", s.timeout)
		}
		if i := strings.LastIndex(msg, "nixllm img: "); i >= 0 {
			msg = msg[i:]
		}
		if len(msg) > 2000 {
			msg = msg[:2000]
		}
		return nil, fmt.Errorf("%s (%v)", msg, err)
	}
	return os.ReadFile(out)
}

func (s *server) render(ctx context.Context, prompt string, w, h int, seed *int64) ([]byte, error) {
	args := []string{"gen", prompt}
	if w > 0 && h > 0 {
		args = append(args, "-W", strconv.Itoa(w), "-H", strconv.Itoa(h))
	}
	if seed != nil && *seed >= 0 {
		args = append(args, "-s", strconv.FormatInt(*seed, 10))
	}
	return s.run(ctx, args)
}

// renderEdit runs 'nixllm img edit': mask may be "" (no mask).
func (s *server) renderEdit(ctx context.Context, prompt, img, mask string, seed *int64) ([]byte, error) {
	args := []string{"edit", prompt, "-i", img}
	if mask != "" {
		args = append(args, "-m", mask)
	}
	if seed != nil && *seed >= 0 {
		args = append(args, "-s", strconv.FormatInt(*seed, 10))
	}
	return s.run(ctx, args)
}

// loadInputImage resolves the image of an edit-routed generations request to bytes. image_b64 wins
// over image; ok is false when neither is set.
func loadInputImage(ctx context.Context, req *genRequest) (data []byte, ok bool, err error) {
	b64 := strings.TrimSpace(req.ImageB64)
	if b64 == "" {
		ref := strings.TrimSpace(req.Image)
		switch {
		case ref == "":
			return nil, false, nil
		case strings.HasPrefix(ref, "data:"):
			b64 = ref
		case strings.HasPrefix(ref, "http://") || strings.HasPrefix(ref, "https://"):
			fctx, cancel := context.WithTimeout(ctx, 60*time.Second)
			defer cancel()
			hr, err := http.NewRequestWithContext(fctx, http.MethodGet, ref, nil)
			if err != nil {
				return nil, true, fmt.Errorf("image url: %w", err)
			}
			resp, err := http.DefaultClient.Do(hr)
			if err != nil {
				return nil, true, fmt.Errorf("image url: %w", err)
			}
			defer resp.Body.Close()
			if resp.StatusCode != http.StatusOK {
				return nil, true, fmt.Errorf("image url: HTTP %d", resp.StatusCode)
			}
			data, err = io.ReadAll(io.LimitReader(resp.Body, maxFetch+1))
			if err != nil {
				return nil, true, fmt.Errorf("image url: %w", err)
			}
			if len(data) > maxFetch {
				return nil, true, fmt.Errorf("image url: larger than %d MB", maxFetch>>20)
			}
			return data, true, nil
		default:
			return nil, true, errors.New("image must be a data: URL or an http(s) URL (use image_b64 for bare base64)")
		}
	}
	if strings.HasPrefix(b64, "data:") {
		_, rest, found := strings.Cut(b64, ",")
		if !found {
			return nil, true, errors.New("malformed data: URL")
		}
		b64 = rest
	}
	b64 = strings.Map(func(r rune) rune {
		if r == '\n' || r == '\r' || r == ' ' {
			return -1
		}
		return r
	}, b64)
	data, err = base64.StdEncoding.DecodeString(b64)
	if err != nil {
		data, err = base64.RawStdEncoding.DecodeString(strings.TrimRight(b64, "="))
	}
	if err != nil {
		return nil, true, fmt.Errorf("image base64: %w", err)
	}
	return data, true, nil
}

// renderEditStrength runs the instruction-edit pipeline (-M edit pins the card's edit sub-spec, which
// carries the Lightning LoRA, 8 steps, cfg 1); strength, when set, becomes the denoise (-d).
func (s *server) renderEditStrength(ctx context.Context, prompt, img string, strength *float64, seed *int64) ([]byte, error) {
	args := []string{"edit", prompt, "-i", img, "-M", "edit"}
	if strength != nil {
		args = append(args, "-d", strconv.FormatFloat(*strength, 'f', -1, 64))
	}
	if seed != nil && *seed >= 0 {
		args = append(args, "-s", strconv.FormatInt(*seed, 10))
	}
	return s.run(ctx, args)
}

func (s *server) generations(w http.ResponseWriter, r *http.Request) {
	var req genRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxGenBody)).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_request_error", "body must be JSON: "+err.Error())
		return
	}
	if strings.TrimSpace(req.Prompt) == "" {
		writeErr(w, http.StatusBadRequest, "invalid_request_error", "prompt is required")
		return
	}
	if req.ResponseFormat != "" && req.ResponseFormat != "b64_json" {
		writeErr(w, http.StatusBadRequest, "invalid_request_error", "only response_format b64_json is supported")
		return
	}
	n := max(1, min(maxN, req.N))
	width, height := parseSize(req.Size)

	imgData, hasImg, err := loadInputImage(r.Context(), &req)
	if err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_request_error", err.Error())
		return
	}
	if hasImg && len(imgData) == 0 {
		writeErr(w, http.StatusBadRequest, "invalid_request_error", "input image is empty")
		return
	}
	if req.Strength != nil && (*req.Strength < 0 || *req.Strength > 1) {
		writeErr(w, http.StatusBadRequest, "invalid_request_error", "strength must be between 0 and 1")
		return
	}
	var imgPath string
	if hasImg {
		tmp, err := os.MkdirTemp("", "comfy-genedit-")
		if err != nil {
			writeErr(w, http.StatusInternalServerError, "server_error", err.Error())
			return
		}
		defer os.RemoveAll(tmp)
		imgPath = filepath.Join(tmp, "input.png") // ComfyUI sniffs the content; the name is cosmetic
		if err := os.WriteFile(imgPath, imgData, 0o600); err != nil {
			writeErr(w, http.StatusInternalServerError, "server_error", err.Error())
			return
		}
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	type item struct {
		B64 string `json:"b64_json"`
	}
	data := make([]item, 0, n)
	for i := 0; i < n; i++ {
		var seed *int64
		if req.Seed != nil {
			v := *req.Seed + int64(i)
			seed = &v
		}
		start := time.Now()
		var png []byte
		var err error
		if hasImg {
			png, err = s.renderEditStrength(r.Context(), req.Prompt, imgPath, req.Strength, seed)
		} else {
			png, err = s.render(r.Context(), req.Prompt, width, height, seed)
		}
		if err != nil {
			status := http.StatusInternalServerError
			if errors.Is(err, errNoComfy) || strings.Contains(err.Error(), "cannot instruction-edit") {
				status = http.StatusServiceUnavailable
			}
			log.Printf("generate (%d/%d): %v", i+1, n, err)
			writeErr(w, status, "server_error", err.Error())
			return
		}
		log.Printf("generated %d/%d: %d bytes in %s (size %q, edit=%v)", i+1, n, len(png), time.Since(start).Round(time.Second), req.Size, hasImg)
		data = append(data, item{B64: base64.StdEncoding.EncodeToString(png)})
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{
		"created":       time.Now().Unix(),
		"data":          data,
		"output_format": "png",
	})
}

// edits serves POST /v1/images/edits in both shapes OpenAI-shaped clients use: multipart/form-data
// (image / image[] file fields, optional mask file, prompt, n, seed) and JSON (image_b64 or
// images_b64, mask_b64, prompt, n, seed). Every uploaded image is edited n times (seed, seed+1,
// ...); results come back as b64_json like generations. The output size follows the input image,
// so a requested size only matters to clients that upscale themselves.
func (s *server) edits(w http.ResponseWriter, r *http.Request) {
	tmp, err := os.MkdirTemp("", "comfy-edits-")
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "server_error", err.Error())
		return
	}
	defer os.RemoveAll(tmp)

	var prompt, maskPath string
	var imgPaths []string
	var seed *int64
	n := 1

	if strings.HasPrefix(r.Header.Get("Content-Type"), "multipart/") {
		if err := r.ParseMultipartForm(maxEditBody); err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_request_error", "multipart body: "+err.Error())
			return
		}
		prompt = r.FormValue("prompt")
		if v := r.FormValue("seed"); v != "" {
			if sv, err := strconv.ParseInt(v, 10, 64); err == nil {
				seed = &sv
			}
		}
		if v := r.FormValue("n"); v != "" {
			if nv, err := strconv.Atoi(v); err == nil {
				n = nv
			}
		}
		files := r.MultipartForm.File["image"]
		if len(files) == 0 {
			files = r.MultipartForm.File["image[]"]
		}
		for i, fh := range files {
			name := filepath.Base(fh.Filename)
			if name == "." || name == "/" || name == "" {
				name = fmt.Sprintf("image-%d.png", i)
			}
			src, err := fh.Open()
			if err != nil {
				writeErr(w, http.StatusBadRequest, "invalid_request_error", "cannot open upload: "+err.Error())
				return
			}
			dst := filepath.Join(tmp, fmt.Sprintf("image-%d-%s", i, name))
			out, err := os.Create(dst)
			if err != nil {
				src.Close()
				writeErr(w, http.StatusInternalServerError, "server_error", err.Error())
				return
			}
			_, err = io.Copy(out, src)
			src.Close()
			out.Close()
			if err != nil {
				writeErr(w, http.StatusInternalServerError, "server_error", err.Error())
				return
			}
			imgPaths = append(imgPaths, dst)
		}
		if masks := r.MultipartForm.File["mask"]; len(masks) > 0 {
			src, err := masks[0].Open()
			if err == nil {
				dst := filepath.Join(tmp, "mask.png")
				out, err2 := os.Create(dst)
				if err2 == nil {
					_, err = io.Copy(out, src)
					out.Close()
					maskPath = dst
				}
				src.Close()
			}
		}
	} else {
		var req struct {
			Prompt    string   `json:"prompt"`
			N         int      `json:"n"`
			Seed      *int64   `json:"seed"`
			ImageB64  string   `json:"image_b64"`
			ImagesB64 []string `json:"images_b64"`
			MaskB64   string   `json:"mask_b64"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxEditBody)).Decode(&req); err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_request_error", "body must be multipart or JSON: "+err.Error())
			return
		}
		prompt, seed, n = req.Prompt, req.Seed, req.N
		b64s := req.ImagesB64
		if req.ImageB64 != "" {
			b64s = append([]string{req.ImageB64}, b64s...)
		}
		for i, b := range b64s {
			data, err := base64.StdEncoding.DecodeString(b)
			if err != nil {
				writeErr(w, http.StatusBadRequest, "invalid_request_error", fmt.Sprintf("images_b64[%d]: %s", i, err))
				return
			}
			dst := filepath.Join(tmp, fmt.Sprintf("image-%d.png", i))
			if err := os.WriteFile(dst, data, 0o600); err != nil {
				writeErr(w, http.StatusInternalServerError, "server_error", err.Error())
				return
			}
			imgPaths = append(imgPaths, dst)
		}
		if req.MaskB64 != "" {
			data, err := base64.StdEncoding.DecodeString(req.MaskB64)
			if err != nil {
				writeErr(w, http.StatusBadRequest, "invalid_request_error", "mask_b64: "+err.Error())
				return
			}
			maskPath = filepath.Join(tmp, "mask.png")
			if err := os.WriteFile(maskPath, data, 0o600); err != nil {
				writeErr(w, http.StatusInternalServerError, "server_error", err.Error())
				return
			}
		}
	}

	if strings.TrimSpace(prompt) == "" {
		writeErr(w, http.StatusBadRequest, "invalid_request_error", "prompt is required")
		return
	}
	if len(imgPaths) == 0 {
		writeErr(w, http.StatusBadRequest, "invalid_request_error", "at least one image is required (image file or image_b64/images_b64)")
		return
	}
	n = max(1, min(maxN, n))

	s.mu.Lock()
	defer s.mu.Unlock()
	type item struct {
		B64 string `json:"b64_json"`
	}
	data := make([]item, 0, len(imgPaths)*n)
	count := 0
	for _, img := range imgPaths {
		for i := 0; i < n; i++ {
			var jobSeed *int64
			if seed != nil {
				v := *seed + int64(i)
				jobSeed = &v
			}
			start := time.Now()
			png, err := s.renderEdit(r.Context(), prompt, img, maskPath, jobSeed)
			if err != nil {
				status := http.StatusInternalServerError
				if errors.Is(err, errNoComfy) {
					status = http.StatusServiceUnavailable
				}
				log.Printf("edit (%d): %v", count+1, err)
				writeErr(w, status, "server_error", err.Error())
				return
			}
			log.Printf("edited %d: %d bytes in %s", count+1, len(png), time.Since(start).Round(time.Second))
			data = append(data, item{B64: base64.StdEncoding.EncodeToString(png)})
			count++
		}
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{
		"created":       time.Now().Unix(),
		"data":          data,
		"output_format": "png",
	})
}

func main() {
	addr := flag.String("listen", ":8195", "listen address")
	gen := flag.String("nixllm-img", "nixllm-img", "path of nixllm-img")
	timeout := flag.Duration("timeout", 15*time.Minute, "per-image limit (the first job also loads the model)")
	flag.Parse()

	s := &server{gen: *gen, timeout: *timeout}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/images/generations", s.generations)
	mux.HandleFunc("POST /v1/images/edits", s.edits)
	mux.HandleFunc("GET /v1/models", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"object": "list",
			"data":   []map[string]any{{"id": "comfy", "object": "model", "owned_by": "nixllm"}},
		})
	})
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) { _, _ = w.Write([]byte("ok\n")) })

	srv := &http.Server{Addr: *addr, Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	log.Printf("comfy-images: OpenAI Images API on %s -> %s gen", *addr, *gen)
	log.Fatal(srv.ListenAndServe())
}
