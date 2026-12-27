package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type fakeFetcher struct {
	meta *Metadata
	err  error
	body []byte
}

func (f *fakeFetcher) Metadata(string) (*Metadata, error) { return f.meta, f.err }
func (f *fakeFetcher) Fetch(_ string, _ int, dest string, progress func(string, float64)) error {
	progress("fetching", 0.5)
	progress("remuxing", 0)
	return os.WriteFile(dest, f.body, 0o644)
}
func (f *fakeFetcher) Search(string, int) ([]SearchResult, error) {
	return []SearchResult{{VideoID: "dQw4w9WgXcQ", Title: "x"}}, nil
}

func testServer(t *testing.T) (*Server, http.Handler) {
	t.Helper()
	cfg := Config{
		Secret: "test-secret", CacheDir: t.TempDir(),
		CacheMaxBytes: 1 << 20, MaxDuration: time.Hour,
		MaxFileBytes: 1 << 20, MaxJobs: 2, Cooldown: 0,
		SignTTL: time.Hour, Quality: 720,
	}
	s, err := NewServer(cfg, &fakeFetcher{
		meta: &Metadata{Title: "t", Duration: 60},
		body: bytes.Repeat([]byte("x"), 10000),
	})
	if err != nil {
		t.Fatal(err)
	}
	return s, s.routes()
}

func req(h http.Handler, method, path, body string, auth bool) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	if auth {
		r.Header.Set("Authorization", "Bearer test-secret")
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

func TestParseYouTubeURL(t *testing.T) {
	good := map[string]string{
		"https://www.youtube.com/watch?v=dQw4w9WgXcQ":        "dQw4w9WgXcQ",
		"https://youtu.be/dQw4w9WgXcQ?t=10":                  "dQw4w9WgXcQ",
		"https://www.youtube.com/shorts/dQw4w9WgXcQ":         "dQw4w9WgXcQ",
		"https://m.youtube.com/watch?v=dQw4w9WgXcQ&list=PLx": "dQw4w9WgXcQ",
		"dQw4w9WgXcQ": "dQw4w9WgXcQ",
	}
	for in, want := range good {
		got, err := parseYouTubeURL(in)
		if err != nil || got != want {
			t.Errorf("%q -> %q, %v; want %q", in, got, err, want)
		}
	}
	bad := []string{
		"https://www.youtube.com/playlist?list=PL123",
		"https://evil.example/watch?v=dQw4w9WgXcQ",
		"https://www.youtube.com/watch?v=short",
		"not a url", "",
		"https://www.youtube.com/@somechannel",
	}
	for _, in := range bad {
		if _, err := parseYouTubeURL(in); err == nil {
			t.Errorf("%q accepted, want typed error", in)
		}
	}
}

func TestAuthRequired(t *testing.T) {
	_, h := testServer(t)
	if w := req(h, "GET", "/health", "", false); w.Code != 200 {
		t.Errorf("health unauthenticated = %d, want 200 (driver verify)", w.Code)
	}
	if w := req(h, "POST", "/resolve", `{}`, false); w.Code != 401 {
		t.Errorf("resolve without secret = %d, want 401", w.Code)
	}
	if w := req(h, "GET", "/health", "", true); w.Code != 200 {
		t.Errorf("health with secret = %d, want 200", w.Code)
	}
}

func TestResolveJobMediaRangeAndSig(t *testing.T) {
	_, h := testServer(t)
	w := req(h, "POST", "/resolve",
		`{"source":"youtube","url":"https://youtu.be/dQw4w9WgXcQ","requester":"oz"}`, true)
	if w.Code != 202 {
		t.Fatalf("resolve = %d: %s", w.Code, w.Body)
	}
	var job Job
	_ = json.Unmarshal(w.Body.Bytes(), &job)

	deadline := time.Now().Add(5 * time.Second)
	for {
		w = req(h, "GET", "/jobs/"+job.ID, "", true)
		_ = json.Unmarshal(w.Body.Bytes(), &job)
		if job.State == "ready" {
			break
		}
		if job.State == "failed" || time.Now().After(deadline) {
			t.Fatalf("job state %s err %+v", job.State, job.Error)
		}
		time.Sleep(20 * time.Millisecond)
	}
	if job.MediaURL == "" || job.Rendition == nil {
		t.Fatal("ready job missing media url/rendition")
	}

	// range request against signed url (path only; PublicBase empty in test)
	r := httptest.NewRequest("GET", job.MediaURL, nil)
	r.Header.Set("Range", "bytes=100-199")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, r)
	if rec.Code != 206 || rec.Body.Len() != 100 {
		t.Errorf("range = %d, %d bytes; want 206, 100", rec.Code, rec.Body.Len())
	}
	if ct := rec.Header().Get("Content-Type"); ct != "video/webm" {
		t.Errorf("content-type %q", ct)
	}

	// tampered signature refused
	bad := strings.Replace(job.MediaURL, "sig=", "sig=00", 1)
	if w := req(h, "GET", bad, "", false); w.Code != 403 {
		t.Errorf("tampered sig = %d, want 403", w.Code)
	}
	// expired signature refused
	s, _ := testServer(t)
	exp := time.Now().Add(-time.Hour).Unix()
	expired := fmt.Sprintf("/media/x@720?exp=%d&sig=%s", exp, s.sign("x@720", exp))
	if w := req(h, "GET", expired, "", false); w.Code != 403 {
		t.Errorf("expired sig = %d, want 403", w.Code)
	}
}

func TestTooLongFailsTyped(t *testing.T) {
	s, h := testServer(t)
	s.fetcher.(*fakeFetcher).meta.Duration = 99999
	w := req(h, "POST", "/resolve", `{"url":"https://youtu.be/dQw4w9WgXcQ"}`, true)
	var job Job
	_ = json.Unmarshal(w.Body.Bytes(), &job)
	deadline := time.Now().Add(5 * time.Second)
	for job.State != "failed" && time.Now().Before(deadline) {
		w = req(h, "GET", "/jobs/"+job.ID, "", true)
		_ = json.Unmarshal(w.Body.Bytes(), &job)
		time.Sleep(20 * time.Millisecond)
	}
	if job.Error == nil || job.Error.Code != "too_long" {
		t.Errorf("want too_long, got %+v", job.Error)
	}
}

func TestEvictionSkipsPinned(t *testing.T) {
	s, _ := testServer(t)
	s.cfg.CacheMaxBytes = 150
	mk := func(id string, used time.Time, pinned bool) {
		p := filepath.Join(s.cfg.CacheDir, id+".webm")
		_ = os.WriteFile(p, bytes.Repeat([]byte("x"), 100), 0o644)
		s.cache[id] = &Rendition{ID: id, VideoID: id, Bytes: 100,
			LastUsed: used, path: p, pinned: pinned}
	}
	now := time.Now()
	mk("old-pinned", now.Add(-time.Hour), true)
	mk("old", now.Add(-time.Minute), false)
	mk("new", now, false)
	s.evict()
	if _, ok := s.cache["old-pinned"]; !ok {
		t.Error("pinned rendition evicted")
	}
	if _, ok := s.cache["old"]; ok {
		t.Error("lru rendition not evicted")
	}
}

func TestFormatSelectorPrefersVP9(t *testing.T) {
	sel := formatSelector(720)
	if !strings.HasPrefix(sel, "bestvideo[height<=720][vcodec^=vp9]") {
		t.Errorf("selector does not lead with vp9: %s", sel)
	}
}

func TestDownloadProgressMonotonicAcrossStreams(t *testing.T) {
	d := &downloadProgress{}
	var last float64
	for _, line := range []string{
		"download: 10.0%", "download: 55.5%", "download:100.0%",
		"download:  3.0%", "download: 80.0%", "download:100.0%",
		"[Merger] Merging formats", "download:garbage%",
	} {
		frac, ok := d.feed(line)
		if strings.HasPrefix(line, "download:") && !strings.Contains(line, "garbage") && !ok {
			t.Fatalf("%q not parsed", line)
		}
		if ok {
			if frac < last {
				t.Fatalf("progress went backwards: %v after %v", frac, last)
			}
			last = frac
		}
	}
	if last != 1 {
		t.Fatalf("final progress %v, want 1", last)
	}
}

func TestParseFfmpegProgress(t *testing.T) {
	if frac, ok := parseFfmpegProgress("out_time_us=30000000", 60); !ok || frac != 0.5 {
		t.Errorf("half = %v,%v want 0.5,true", frac, ok)
	}
	if _, ok := parseFfmpegProgress("frame=123", 60); ok {
		t.Error("non-progress line parsed")
	}
	if _, ok := parseFfmpegProgress("out_time_us=30000000", 0); ok {
		t.Error("unknown duration parsed")
	}
	if frac, _ := parseFfmpegProgress("out_time_us=999000000", 60); frac != 1 {
		t.Errorf("overrun = %v, want clamped 1", frac)
	}
}

func TestJobExposesStageAndTitle(t *testing.T) {
	_, h := testServer(t)
	w := req(h, "POST", "/resolve",
		`{"source":"youtube","url":"https://youtu.be/dQw4w9WgXcQ","requester":"oz"}`, true)
	var job Job
	_ = json.Unmarshal(w.Body.Bytes(), &job)
	deadline := time.Now().Add(5 * time.Second)
	for job.State != "ready" {
		if time.Now().After(deadline) {
			t.Fatalf("job never ready: %+v", job)
		}
		w = req(h, "GET", "/jobs/"+job.ID, "", true)
		_ = json.Unmarshal(w.Body.Bytes(), &job)
	}
	if job.Stage != "ready" || job.Title != "t" || job.Progress != 1 {
		t.Errorf("job stage/title/progress = %q/%q/%v", job.Stage, job.Title, job.Progress)
	}
	raw := w.Body.String()
	for _, field := range []string{`"stage"`, `"title"`, `"progress"`} {
		if !strings.Contains(raw, field) {
			t.Errorf("job json missing %s: %s", field, raw)
		}
	}
}

func TestPlayerPageEmbedded(t *testing.T) {
	s := &Server{cfg: Config{Secret: "x"}}
	rec := httptest.NewRecorder()
	s.routes().ServeHTTP(rec, httptest.NewRequest("GET", "/player/index.html", nil))
	if rec.Code != 200 {
		t.Fatalf("player page status %d", rec.Code)
	}
	body := rec.Body.String()
	for _, want := range []string{"showState", "inset:0", "object-fit:contain", "scroll-window", "window_start", "features", "selected-pane", "thumbUrl", "hqdefault", "pip", "setPip", "next_loading", "queues "} {
		if !strings.Contains(body, want) {
			t.Fatalf("player page missing %q", want)
		}
	}
	if rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("player page must be no-store, got %q", rec.Header().Get("Cache-Control"))
	}
}
