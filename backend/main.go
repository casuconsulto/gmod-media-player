// gmp backend: resolves youtube urls to cached webm renditions and serves
// them over https with range support and short-lived signed urls.
// slice 1 of the gmod media player spec (~/workspace/specs/gmod-media-player.md).
package main

import (
	"crypto/hmac"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// version is stamped at build time via -ldflags -X main.version=...
var version = "dev"

// player page is embedded so binary and page can never skew: new lua
// against an old on-disk page read as a silent black tv (2026-12-26).
// GMP_PLAYER_DIR still overrides for development.
//
//go:embed player/index.html
var playerPage []byte

type Config struct {
	Addr          string
	Secret        string
	CacheDir      string
	CacheMaxBytes int64
	MaxDuration   time.Duration
	MaxFileBytes  int64
	MaxJobs       int
	Cooldown      time.Duration
	SignTTL       time.Duration
	Quality       int // max height, default 720
	YtdlpPath     string
	FfmpegPath    string
	ExtractorArgs string
	PublicBase    string // external base url for signed media urls, no trailing slash
	PlayerDir     string // static player page dir, served at /player/
	TokenFile     string // deploy token file, served unauthenticated at /.deploy-token
	IdleExit      time.Duration
}

func configFromEnv() Config {
	c := Config{
		Addr:          envOr("GMP_ADDR", envOr("HOST", "127.0.0.1")+":"+envOr("PORT", "8932")),
		Secret:        envOr("GMP_SECRET", os.Getenv("GMP_SHARED_SECRET")),
		CacheDir:      envOr("GMP_CACHE_DIR", "./cache"),
		CacheMaxBytes: envInt64("GMP_CACHE_MAX_BYTES", 20<<30),
		MaxDuration:   time.Duration(envInt64("GMP_MAX_DURATION_SECONDS", 3*3600)) * time.Second,
		MaxFileBytes:  envInt64("GMP_MAX_FILE_BYTES", 2<<30),
		MaxJobs:       int(envInt64("GMP_MAX_JOBS", 2)),
		Cooldown:      time.Duration(envInt64("GMP_COOLDOWN_SECONDS", 10)) * time.Second,
		SignTTL:       time.Duration(envInt64("GMP_SIGN_TTL_SECONDS", 6*3600)) * time.Second,
		Quality:       int(envInt64("GMP_QUALITY", 720)),
		YtdlpPath:     envOr("GMP_YTDLP", "yt-dlp"),
		ExtractorArgs: os.Getenv("GMP_YTDLP_EXTRACTOR_ARGS"),
		FfmpegPath:    envOr("GMP_FFMPEG", "ffmpeg"),
		PublicBase:    strings.TrimSuffix(os.Getenv("GMP_PUBLIC_BASE"), "/"),
		PlayerDir:     os.Getenv("GMP_PLAYER_DIR"),
		TokenFile:     os.Getenv("GMP_TOKEN_FILE"),
		IdleExit:      time.Duration(envInt64("GMP_IDLE_EXIT_SECONDS", 0)) * time.Second,
	}
	return c
}

func envOr(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

func envInt64(k string, d int64) int64 {
	if v := os.Getenv(k); v != "" {
		if n, err := strconv.ParseInt(v, 10, 64); err == nil {
			return n
		}
	}
	return d
}

// typed errors: the code string is the contract with the addon ui.
type apiError struct {
	Code string `json:"error"`
	Msg  string `json:"message"`
}

func (e *apiError) Error() string { return e.Code + ": " + e.Msg }

func typed(code, format string, args ...any) *apiError {
	return &apiError{Code: code, Msg: fmt.Sprintf(format, args...)}
}

var videoIDRe = regexp.MustCompile(`^[A-Za-z0-9_-]{11}$`)

// parseYouTubeURL validates host + single video id. returns the id.
// playlists, channels, search pages: typed unsupported. a watch url that
// also carries a playlist resolves to the single video (unambiguous).
func parseYouTubeURL(raw string) (string, error) {
	raw = strings.TrimSpace(raw)
	if videoIDRe.MatchString(raw) {
		return raw, nil
	}
	u, err := parseURL(raw)
	if err != nil {
		return "", typed("unsupported", "not a youtube video url")
	}
	host := strings.ToLower(u.Hostname())
	switch host {
	case "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com",
		"youtube-nocookie.com", "www.youtube-nocookie.com":
		switch {
		case u.Path == "/watch":
			id := u.Query().Get("v")
			if videoIDRe.MatchString(id) {
				return id, nil
			}
		case strings.HasPrefix(u.Path, "/shorts/"), strings.HasPrefix(u.Path, "/live/"),
			strings.HasPrefix(u.Path, "/embed/"), strings.HasPrefix(u.Path, "/v/"):
			parts := strings.Split(strings.Trim(u.Path, "/"), "/")
			if len(parts) == 2 && videoIDRe.MatchString(parts[1]) {
				return parts[1], nil
			}
		}
	case "youtu.be":
		id := strings.Trim(u.Path, "/")
		if videoIDRe.MatchString(id) {
			return id, nil
		}
	}
	return "", typed("unsupported", "not a single youtube video url")
}

type Rendition struct {
	ID        string    `json:"rendition_id"`
	VideoID   string    `json:"video_id"`
	Title     string    `json:"title"`
	Duration  float64   `json:"duration"`
	Thumbnail string    `json:"thumbnail"`
	Quality   int       `json:"quality"`
	Bytes     int64     `json:"bytes"`
	CreatedAt time.Time `json:"created_at"`
	LastUsed  time.Time `json:"last_used"`
	path      string
	pinned    bool
}

type Job struct {
	ID        string     `json:"job_id"`
	State     string     `json:"state"`    // queued|fetching|remuxing|ready|failed
	Stage     string     `json:"stage"`    // resolving|fetching|remuxing|ready|failed
	Progress  float64    `json:"progress"` // 0..1 within Stage
	Title     string     `json:"title,omitempty"`
	Thumbnail string     `json:"thumbnail,omitempty"`
	Duration  float64    `json:"duration,omitempty"`
	Error     *apiError  `json:"error,omitempty"`
	Rendition *Rendition `json:"rendition,omitempty"`
	MediaURL  string     `json:"media_url,omitempty"`
	ItemID    string     `json:"item_id,omitempty"`
	requester string
	videoID   string
	createdAt time.Time
}

type Server struct {
	cfg      Config
	jellyfin *jellyfinClient
	fetcher  Fetcher
	mu       sync.Mutex
	jobs     map[string]*Job
	cache    map[string]*Rendition // key videoID@quality
	cool     map[string]time.Time  // requester -> last resolve
	sem      chan struct{}
	seq      int
}

func NewServer(cfg Config, f Fetcher) (*Server, error) {
	if cfg.Secret == "" {
		return nil, errors.New("GMP_SECRET is required")
	}
	if err := os.MkdirAll(cfg.CacheDir, 0o755); err != nil {
		return nil, err
	}
	s := &Server{
		cfg: cfg, fetcher: f,
		jobs: map[string]*Job{}, cache: map[string]*Rendition{},
		cool: map[string]time.Time{}, sem: make(chan struct{}, cfg.MaxJobs),
	}
	s.jellyfin = newJellyfinClient(loadJellyfinConfig())
	s.loadCacheIndex()
	return s, nil
}

func (s *Server) cacheKey(videoID string) string {
	return fmt.Sprintf("%s@%d", videoID, s.cfg.Quality)
}

func (s *Server) renditionPath(videoID string) string {
	return filepath.Join(s.cfg.CacheDir, fmt.Sprintf("%s-%d.webm", videoID, s.cfg.Quality))
}

// loadCacheIndex re-adopts rendition files + sidecar json from disk so a
// restart keeps the cache. laziness: no daemon state beyond the files.
func (s *Server) loadCacheIndex() {
	entries, err := os.ReadDir(s.cfg.CacheDir)
	if err != nil {
		return
	}
	for _, e := range entries {
		if !strings.HasSuffix(e.Name(), ".json") {
			continue
		}
		data, err := os.ReadFile(filepath.Join(s.cfg.CacheDir, e.Name()))
		if err != nil {
			continue
		}
		var r Rendition
		if json.Unmarshal(data, &r) != nil {
			continue
		}
		r.path = s.renditionPath(r.VideoID)
		if st, err := os.Stat(r.path); err == nil {
			r.Bytes = st.Size()
			s.cache[s.cacheKey(r.VideoID)] = &r
		}
	}
}

func (s *Server) saveSidecar(r *Rendition) {
	data, _ := json.Marshal(r)
	_ = os.WriteFile(filepath.Join(s.cfg.CacheDir,
		fmt.Sprintf("%s-%d.json", r.VideoID, s.cfg.Quality)), data, 0o644)
}

func (s *Server) sign(renditionID string, exp int64) string {
	mac := hmac.New(sha256.New, []byte(s.cfg.Secret))
	fmt.Fprintf(mac, "%s.%d", renditionID, exp)
	return hex.EncodeToString(mac.Sum(nil))
}

func (s *Server) mediaURL(r *Rendition) string {
	exp := time.Now().Add(s.cfg.SignTTL).Unix()
	return fmt.Sprintf("%s/media/%s?exp=%d&sig=%s",
		s.cfg.PublicBase, r.ID, exp, s.sign(r.ID, exp))
}

func (s *Server) verifySig(renditionID, sig string, exp int64) bool {
	if time.Now().Unix() > exp {
		return false
	}
	return hmac.Equal([]byte(sig), []byte(s.sign(renditionID, exp)))
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, status int, err error) {
	var ae *apiError
	if errors.As(err, &ae) {
		writeJSON(w, status, ae)
		return
	}
	writeJSON(w, status, &apiError{Code: "internal", Msg: err.Error()})
}

func (s *Server) auth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		if !hmac.Equal([]byte(got), []byte(s.cfg.Secret)) {
			writeErr(w, http.StatusUnauthorized, typed("unauthorized", "bad or missing secret"))
			return
		}
		next(w, r)
	}
}

func (s *Server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /health", s.handleHealth) // unauthenticated minimal: driver verify
	mux.HandleFunc("GET /.deploy-token", s.handleDeployToken)
	mux.HandleFunc("GET /player/", s.handlePlayer)
	mux.HandleFunc("POST /resolve", s.auth(s.handleResolve))
	mux.HandleFunc("POST /search", s.auth(s.handleSearch))
	mux.HandleFunc("GET /jobs/{id}", s.auth(s.handleJob))
	mux.HandleFunc("POST /renditions/{id}/pin", s.auth(s.handlePin))
	mux.HandleFunc("GET /jellyfin/libraries", s.auth(s.handleJellyfinLibraries))
	mux.HandleFunc("GET /jellyfin/items", s.auth(s.handleJellyfinItems))
	mux.HandleFunc("POST /jellyfin/progress", s.auth(s.handleJellyfinProgress))
	mux.HandleFunc("GET /jellyfin/poster/{id}", s.handleJellyfinPoster) // signed
	mux.HandleFunc("GET /jellyfin/stream/{id}", s.handleJellyfinStream) // signed
	mux.HandleFunc("HEAD /jellyfin/stream/{id}", s.handleJellyfinStream)
	mux.HandleFunc("GET /media/{id}", s.handleMedia) // signed url is the auth
	mux.HandleFunc("HEAD /media/{id}", s.handleMedia)
	return mux
}

func (s *Server) handlePlayer(w http.ResponseWriter, r *http.Request) {
	// never cache: cef holding a stale page against new lua is the
	// black-tv failure mode
	w.Header().Set("Cache-Control", "no-store")
	if s.cfg.PlayerDir != "" {
		http.StripPrefix("/player/",
			http.FileServer(http.Dir(s.cfg.PlayerDir))).ServeHTTP(w, r)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Write(playerPage)
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	var bytes int64
	for _, rd := range s.cache {
		bytes += rd.Bytes
	}
	depth := 0
	for _, j := range s.jobs {
		if j.State != "ready" && j.State != "failed" {
			depth++
		}
	}
	s.mu.Unlock()
	writeJSON(w, http.StatusOK, map[string]any{
		"service": "gmp", "version": version,
		"yt_dlp": s.fetcherVersion(), "cache_bytes": bytes,
		"cache_items": len(s.cache), "queue_depth": depth,
		"quality": s.cfg.Quality, "jellyfin": s.jellyfin != nil,
	})
}

type resolveRequest struct {
	Source    string `json:"source"`
	URL       string `json:"url"`
	ItemID    string `json:"item_id"`
	Requester string `json:"requester"`
}

func (s *Server) handleResolve(w http.ResponseWriter, r *http.Request) {
	var req resolveRequest
	if json.NewDecoder(r.Body).Decode(&req) != nil {
		writeErr(w, http.StatusBadRequest, typed("unsupported", "bad json"))
		return
	}
	if req.Source == "jellyfin" {
		job, err := s.resolveJellyfin(req.ItemID, req.Requester)
		if err != nil {
			writeErr(w, http.StatusBadGateway, err)
			return
		}
		writeJSON(w, http.StatusOK, job)
		return
	}
	if req.Source != "" && req.Source != "youtube" {
		writeErr(w, http.StatusBadRequest, typed("unsupported", "source %q unknown", req.Source))
		return
	}
	videoID, err := parseYouTubeURL(req.URL)
	if err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}

	s.mu.Lock()
	if req.Requester != "" && s.cfg.Cooldown > 0 {
		if last, ok := s.cool[req.Requester]; ok && time.Since(last) < s.cfg.Cooldown {
			s.mu.Unlock()
			writeErr(w, http.StatusTooManyRequests,
				typed("cooldown", "wait %ds between requests",
					int((s.cfg.Cooldown-time.Since(last)).Seconds())+1))
			return
		}
		s.cool[req.Requester] = time.Now()
	}
	// cache hit: ready immediately
	if rd, ok := s.cache[s.cacheKey(videoID)]; ok {
		rd.LastUsed = time.Now()
		s.saveSidecar(rd)
		job := s.newJobLocked(videoID, req.Requester)
		job.State = "ready"
		job.Stage = "ready"
		job.Title, job.Thumbnail, job.Duration = rd.Title, rd.Thumbnail, rd.Duration
		job.Progress = 1
		job.Rendition = rd
		job.MediaURL = s.mediaURL(rd)
		s.mu.Unlock()
		writeJSON(w, http.StatusOK, job)
		return
	}
	// dedupe in-flight job for same video
	for _, j := range s.jobs {
		if j.videoID == videoID && j.State != "failed" && j.State != "ready" {
			s.mu.Unlock()
			writeJSON(w, http.StatusAccepted, j)
			return
		}
	}
	job := s.newJobLocked(videoID, req.Requester)
	s.mu.Unlock()

	go s.runJob(job)
	writeJSON(w, http.StatusAccepted, job)
}

func (s *Server) newJobLocked(videoID, requester string) *Job {
	s.seq++
	j := &Job{
		ID:    fmt.Sprintf("job-%d-%d", time.Now().Unix(), s.seq),
		State: "queued", Stage: "resolving", videoID: videoID, requester: requester,
		createdAt: time.Now(),
	}
	s.jobs[j.ID] = j
	return j
}

func (s *Server) setJob(j *Job, state string, progress float64) {
	s.mu.Lock()
	j.State = state
	j.Stage = state
	if progress >= 0 {
		j.Progress = progress
	}
	s.mu.Unlock()
}

// setStage moves only the display stage (metadata lookup is "resolving"
// while State stays "fetching" for older clients).
func (s *Server) setStage(j *Job, stage string, progress float64) {
	s.mu.Lock()
	j.Stage = stage
	if progress >= 0 {
		j.Progress = progress
	}
	s.mu.Unlock()
}

func (s *Server) failJob(j *Job, err error) {
	var ae *apiError
	if !errors.As(err, &ae) {
		ae = typed("unavailable", "%s", err.Error())
	}
	s.mu.Lock()
	j.State = "failed"
	j.Stage = "failed"
	j.Error = ae
	s.mu.Unlock()
	log.Printf("job %s failed: %s", j.ID, ae)
}

func (s *Server) runJob(j *Job) {
	s.sem <- struct{}{}
	defer func() { <-s.sem }()

	s.setJob(j, "fetching", 0)
	s.setStage(j, "resolving", 0)
	meta, err := s.fetcher.Metadata(j.videoID)
	if err != nil {
		s.failJob(j, err)
		return
	}
	if meta.Duration > s.cfg.MaxDuration.Seconds() {
		s.failJob(j, typed("too_long", "%s is %.0f minutes, cap is %.0f",
			meta.Title, meta.Duration/60, s.cfg.MaxDuration.Minutes()))
		return
	}
	if meta.ApproxBytes > s.cfg.MaxFileBytes && meta.ApproxBytes > 0 {
		s.failJob(j, typed("too_large", "rendition would exceed size cap"))
		return
	}

	s.mu.Lock()
	j.Title, j.Thumbnail, j.Duration = meta.Title, meta.Thumbnail, meta.Duration
	s.mu.Unlock()
	dest := s.renditionPath(j.videoID)
	err = s.fetcher.Fetch(j.videoID, s.cfg.Quality, dest,
		func(state string, progress float64) { s.setJob(j, state, progress) })
	if err != nil {
		s.failJob(j, err)
		return
	}
	st, err := os.Stat(dest)
	if err != nil {
		s.failJob(j, err)
		return
	}
	if st.Size() > s.cfg.MaxFileBytes {
		_ = os.Remove(dest)
		s.failJob(j, typed("too_large", "rendition exceeds size cap"))
		return
	}

	rd := &Rendition{
		ID: s.cacheKey(j.videoID), VideoID: j.videoID, Title: meta.Title,
		Duration: meta.Duration, Thumbnail: meta.Thumbnail,
		Quality: s.cfg.Quality, Bytes: st.Size(),
		CreatedAt: time.Now(), LastUsed: time.Now(), path: dest,
	}
	s.mu.Lock()
	s.cache[rd.ID] = rd
	j.State = "ready"
	j.Stage = "ready"
	j.Progress = 1
	j.Rendition = rd
	j.MediaURL = s.mediaURL(rd)
	s.mu.Unlock()
	s.saveSidecar(rd)
	s.evict()
}

// evict is lru by bytes; pinned (currently playing) renditions never go.
func (s *Server) evict() {
	s.mu.Lock()
	defer s.mu.Unlock()
	var total int64
	for _, rd := range s.cache {
		total += rd.Bytes
	}
	if total <= s.cfg.CacheMaxBytes {
		return
	}
	var sorted []*Rendition
	for _, rd := range s.cache {
		if !rd.pinned {
			sorted = append(sorted, rd)
		}
	}
	sort.Slice(sorted, func(i, k int) bool {
		return sorted[i].LastUsed.Before(sorted[k].LastUsed)
	})
	for _, rd := range sorted {
		if total <= s.cfg.CacheMaxBytes {
			break
		}
		_ = os.Remove(rd.path)
		_ = os.Remove(filepath.Join(s.cfg.CacheDir,
			fmt.Sprintf("%s-%d.json", rd.VideoID, s.cfg.Quality)))
		total -= rd.Bytes
		delete(s.cache, rd.ID)
		log.Printf("evicted %s (%d bytes)", rd.ID, rd.Bytes)
	}
}

func (s *Server) handleJob(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	j, ok := s.jobs[r.PathValue("id")]
	var snapshot *Job
	if ok {
		cp := *j
		snapshot = &cp
		if cp.State == "ready" && cp.Rendition != nil {
			snapshot.MediaURL = s.mediaURL(cp.Rendition) // fresh signature
		}
	}
	s.mu.Unlock()
	if !ok {
		writeErr(w, http.StatusNotFound, typed("unavailable", "no such job"))
		return
	}
	writeJSON(w, http.StatusOK, snapshot)
}

func (s *Server) handlePin(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Playing bool `json:"playing"`
	}
	_ = json.NewDecoder(r.Body).Decode(&req)
	s.mu.Lock()
	rd, ok := s.cache[r.PathValue("id")]
	if ok {
		rd.pinned = req.Playing
		if req.Playing {
			rd.LastUsed = time.Now()
		}
	}
	s.mu.Unlock()
	if !ok {
		writeErr(w, http.StatusNotFound, typed("unavailable", "no such rendition"))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

type searchRequest struct {
	Query string `json:"query"`
	Limit int    `json:"limit"`
}

func (s *Server) handleSearch(w http.ResponseWriter, r *http.Request) {
	var req searchRequest
	if json.NewDecoder(r.Body).Decode(&req) != nil || strings.TrimSpace(req.Query) == "" {
		writeErr(w, http.StatusBadRequest, typed("unsupported", "empty query"))
		return
	}
	if req.Limit <= 0 || req.Limit > 25 {
		req.Limit = 10
	}
	results, err := s.fetcher.Search(req.Query, req.Limit)
	if err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"results": results})
}

func (s *Server) handleMedia(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	exp, _ := strconv.ParseInt(r.URL.Query().Get("exp"), 10, 64)
	if !s.verifySig(id, r.URL.Query().Get("sig"), exp) {
		writeErr(w, http.StatusForbidden, typed("unauthorized", "bad or expired signature"))
		return
	}
	s.mu.Lock()
	rd, ok := s.cache[id]
	s.mu.Unlock()
	if !ok {
		writeErr(w, http.StatusNotFound, typed("unavailable", "rendition evicted or unknown"))
		return
	}
	f, err := os.Open(rd.path)
	if err != nil {
		writeErr(w, http.StatusNotFound, typed("unavailable", "rendition file missing"))
		return
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err)
		return
	}
	w.Header().Set("Content-Type", "video/webm")
	w.Header().Set("Accept-Ranges", "bytes")
	// ServeContent handles Range, If-Range, HEAD correctly.
	http.ServeContent(w, r, filepath.Base(rd.path), st.ModTime(), f)
}

func (s *Server) fetcherVersion() string {
	if vf, ok := s.fetcher.(interface{ Version() string }); ok {
		return vf.Version()
	}
	return "unknown"
}

func (s *Server) handleDeployToken(w http.ResponseWriter, r *http.Request) {
	if s.cfg.TokenFile == "" {
		http.NotFound(w, r)
		return
	}
	data, err := os.ReadFile(s.cfg.TokenFile)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "text/plain")
	_, _ = w.Write(data)
}

func (s *Server) activeJobs() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := 0
	for _, j := range s.jobs {
		if j.State != "ready" && j.State != "failed" {
			n++
		}
	}
	return n
}

func main() {
	cfg := configFromEnv()
	s, err := NewServer(cfg, &YtdlpFetcher{Ytdlp: cfg.YtdlpPath, Ffmpeg: cfg.FfmpegPath, ExtractorArgs: cfg.ExtractorArgs})
	if err != nil {
		log.Fatal(err)
	}
	ln, err := listen(cfg)
	if err != nil {
		log.Fatal(err)
	}
	log.Printf("gmp backend listening on %s cache=%s quality=%dp", ln.Addr(), cfg.CacheDir, cfg.Quality)
	srv := &http.Server{Handler: s.routes()}
	if cfg.IdleExit > 0 {
		go idleWatch(s, srv, cfg.IdleExit)
	}
	if err := srv.Serve(ln); err != nil && err != http.ErrServerClosed {
		log.Fatal(err)
	}
}
