package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func mockJellyfin(t *testing.T) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("/Users", func(w http.ResponseWriter, r *http.Request) {
		if !strings.Contains(r.Header.Get("Authorization"), `Token="testkey"`) {
			w.WriteHeader(401)
			return
		}
		json.NewEncoder(w).Encode([]map[string]any{{"Id": "user1", "Policy": map[string]any{"IsAdministrator": true}}})
	})
	mux.HandleFunc("/Users/user1/Views", func(w http.ResponseWriter, r *http.Request) {
		json.NewEncoder(w).Encode(map[string]any{"Items": []map[string]any{{"Id": "lib1", "Name": "movies", "Type": "CollectionFolder"}}})
	})
	mux.HandleFunc("/Users/user1/Items", func(w http.ResponseWriter, r *http.Request) {
		json.NewEncoder(w).Encode(map[string]any{"TotalRecordCount": 1, "Items": []map[string]any{{
			"Id": "movie1", "Name": "Test Movie One", "Type": "Movie", "ProductionYear": 2024,
			"RunTimeTicks": 900000000, "ImageTags": map[string]any{"Primary": "tag"},
			"UserData": map[string]any{"Played": false, "PlaybackPositionTicks": 300000000}}}})
	})
	mux.HandleFunc("/Users/user1/Items/movie1", func(w http.ResponseWriter, r *http.Request) {
		json.NewEncoder(w).Encode(map[string]any{"Id": "movie1", "Name": "Test Movie One", "Type": "Movie", "RunTimeTicks": 900000000})
	})
	mux.HandleFunc("/Items/movie1/PlaybackInfo", func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		json.NewDecoder(r.Body).Decode(&body)
		prof := body["DeviceProfile"].(map[string]any)
		tp := prof["TranscodingProfiles"].([]any)[0].(map[string]any)
		if tp["Container"] != "webm" {
			t.Errorf("profile container %v", tp["Container"])
		}
		json.NewEncoder(w).Encode(map[string]any{"PlaySessionId": "sess1", "MediaSources": []map[string]any{{
			"Id": "src1", "SupportsTranscoding": true,
			"TranscodingUrl": "/videos/movie1/stream.webm?api_key=shouldnotleak"}}})
	})
	mux.HandleFunc("/videos/movie1/stream.webm", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/webm")
		if r.Header.Get("Range") == "bytes=2-5" {
			w.Header().Set("Content-Range", "bytes 2-5/10")
			w.WriteHeader(206)
			w.Write([]byte("2345"))
			return
		}
		w.Write([]byte("0123456789"))
	})
	mux.HandleFunc("/Items/movie1/Images/Primary", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("maxWidth") != "360" {
			t.Errorf("poster cap missing")
		}
		w.Header().Set("Content-Type", "image/jpeg")
		w.Write([]byte("jpeg"))
	})
	mux.HandleFunc("/Sessions/Playing", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(204) })
	return httptest.NewServer(mux)
}

func TestJellyfinBrowseResolveStream(t *testing.T) {
	jf := mockJellyfin(t)
	defer jf.Close()
	t.Setenv("GMP_JELLYFIN_URL", jf.URL)
	t.Setenv("GMP_JELLYFIN_API_KEY", "testkey")
	s, err := NewServer(Config{Secret: "s3cret", CacheDir: t.TempDir(), MaxJobs: 1, Quality: 720, SignTTL: 3600e9}, &fakeFetcher{})
	if err != nil {
		t.Fatal(err)
	}
	h := s.routes()
	get := func(path, auth string) *httptest.ResponseRecorder {
		req := httptest.NewRequest("GET", path, nil)
		if auth != "" {
			req.Header.Set("Authorization", "Bearer "+auth)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		return rec
	}
	if rec := get("/jellyfin/items", ""); rec.Code != 401 {
		t.Fatalf("unauth browse %d", rec.Code)
	}
	rec := get("/jellyfin/items?parent=lib1", "s3cret")
	if rec.Code != 200 || strings.Contains(rec.Body.String(), "testkey") || strings.Contains(rec.Body.String(), "api_key") {
		t.Fatalf("browse %d %s", rec.Code, rec.Body.String())
	}
	var browse struct {
		Items []libraryItem `json:"items"`
	}
	json.Unmarshal(rec.Body.Bytes(), &browse)
	if len(browse.Items) != 1 || browse.Items[0].ResumeAt != 30 || browse.Items[0].PosterURL == "" {
		t.Fatalf("items %+v", browse.Items)
	}
	// poster signed url works, unsigned does not
	posterPath := strings.TrimPrefix(browse.Items[0].PosterURL, s.cfg.PublicBase)
	if rec := get(posterPath, ""); rec.Code != 200 {
		t.Fatalf("poster %d", rec.Code)
	}
	if rec := get("/jellyfin/poster/movie1", ""); rec.Code != 403 {
		t.Fatalf("unsigned poster %d", rec.Code)
	}
	// resolve -> signed stream, range proxied, no key leak
	req := httptest.NewRequest("POST", "/resolve", strings.NewReader(`{"source":"jellyfin","item_id":"movie1"}`))
	req.Header.Set("Authorization", "Bearer s3cret")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != 200 || strings.Contains(rec.Body.String(), "shouldnotleak") {
		t.Fatalf("resolve %d %s", rec.Code, rec.Body.String())
	}
	var job Job
	json.Unmarshal(rec.Body.Bytes(), &job)
	if job.State != "ready" || job.ItemID != "movie1" {
		t.Fatalf("job %+v", job)
	}
	streamPath := strings.TrimPrefix(job.MediaURL, s.cfg.PublicBase)
	req = httptest.NewRequest("GET", streamPath, nil)
	req.Header.Set("Range", "bytes=2-5")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != 206 || rec.Body.String() != "2345" {
		t.Fatalf("stream %d %q", rec.Code, rec.Body.String())
	}
}
