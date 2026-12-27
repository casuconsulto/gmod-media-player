package main

// jellyfin source (slice 2): backend holds api key, addon/clients only
// ever see signed backend urls. probe 2026-12-26: webm-only device
// profile -> vp9/vp8+opus stream.webm transcode; auth is
// Authorization: MediaBrowser ..., Token="..." (other headers 401).

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

type jellyfinConfig struct {
	URL    string `json:"url"`
	APIKey string `json:"api_key"`
	UserID string `json:"user_id,omitempty"`
}

// config resolution: env GMP_JELLYFIN_URL/GMP_JELLYFIN_API_KEY, else
// jellyfin.json beside the executable / working dir (oz pastes key
// into that local file on the host; never chat/git).
func loadJellyfinConfig() *jellyfinConfig {
	c := &jellyfinConfig{URL: os.Getenv("GMP_JELLYFIN_URL"),
		APIKey: os.Getenv("GMP_JELLYFIN_API_KEY"),
		UserID: os.Getenv("GMP_JELLYFIN_USER_ID")}
	if c.URL == "" || c.APIKey == "" {
		paths := []string{os.Getenv("GMP_JELLYFIN_CONFIG"), "jellyfin.json"}
		if exe, err := os.Executable(); err == nil {
			paths = append(paths, filepath.Join(filepath.Dir(exe), "jellyfin.json"))
		}
		for _, p := range paths {
			if p == "" {
				continue
			}
			data, err := os.ReadFile(p)
			if err != nil {
				continue
			}
			var f jellyfinConfig
			if json.Unmarshal(data, &f) == nil {
				if c.URL == "" {
					c.URL = f.URL
				}
				if c.APIKey == "" {
					c.APIKey = f.APIKey
				}
				if c.UserID == "" {
					c.UserID = f.UserID
				}
				break
			}
		}
	}
	c.URL = strings.TrimSuffix(strings.TrimSpace(c.URL), "/")
	if c.URL == "" || c.APIKey == "" {
		return nil
	}
	return c
}

type jellyfinClient struct {
	cfg    *jellyfinConfig
	http   *http.Client
	mu     sync.Mutex
	userID string
	// playSessions maps item id -> jellyfin PlaySessionId for progress
	playSessions map[string]string
	streamPaths  map[string]string
}

func newJellyfinClient(cfg *jellyfinConfig) *jellyfinClient {
	if cfg == nil {
		return nil
	}
	return &jellyfinClient{cfg: cfg, userID: cfg.UserID,
		http:         &http.Client{Timeout: 30 * time.Second},
		playSessions: map[string]string{}, streamPaths: map[string]string{}}
}

func (j *jellyfinClient) do(method, path string, body any) (int, []byte, error) {
	var rd io.Reader
	if body != nil {
		data, _ := json.Marshal(body)
		rd = bytes.NewReader(data)
	}
	req, err := http.NewRequest(method, j.cfg.URL+path, rd)
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Authorization", `MediaBrowser Client="gmp", Device="gmod", DeviceId="gmp-backend", Version="0.2", Token="`+j.cfg.APIKey+`"`)
	req.Header.Set("Content-Type", "application/json")
	resp, err := j.http.Do(req)
	if err != nil {
		return 0, nil, typed("unavailable", "jellyfin unreachable: %v", err)
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if resp.StatusCode == 401 || resp.StatusCode == 403 {
		return resp.StatusCode, data, typed("unauthorized", "jellyfin rejected the api key in jellyfin.json")
	}
	return resp.StatusCode, data, nil
}

func (j *jellyfinClient) ensureUser() (string, error) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.userID != "" {
		return j.userID, nil
	}
	_, data, err := j.do("GET", "/Users", nil)
	if err != nil {
		return "", err
	}
	var users []struct {
		ID     string `json:"Id"`
		Policy struct {
			IsAdministrator bool `json:"IsAdministrator"`
		} `json:"Policy"`
	}
	if json.Unmarshal(data, &users) != nil || len(users) == 0 {
		return "", typed("unavailable", "jellyfin returned no users")
	}
	j.userID = users[0].ID
	for _, u := range users {
		if u.Policy.IsAdministrator {
			j.userID = u.ID
			break
		}
	}
	return j.userID, nil
}

type libraryItem struct {
	ID        string  `json:"id"`
	Title     string  `json:"title"`
	Type      string  `json:"type"` // Movie|Series|Episode|BoxSet|library
	Year      int     `json:"year,omitempty"`
	Duration  float64 `json:"duration,omitempty"`
	Overview  string  `json:"overview,omitempty"`
	PosterURL string  `json:"poster_url,omitempty"`
	Played    bool    `json:"played,omitempty"`
	ResumeAt  float64 `json:"resume_at,omitempty"`
	Series    string  `json:"series,omitempty"`
	Season    int     `json:"season,omitempty"`
	Episode   int     `json:"episode,omitempty"`
}

var jfIDRe = regexp.MustCompile(`^[A-Za-z0-9-]{4,64}$`)

func (s *Server) signedPath(path string) string {
	exp := time.Now().Add(s.cfg.SignTTL).Unix()
	return fmt.Sprintf("%s%s?exp=%d&sig=%s", s.cfg.PublicBase, path, exp, s.sign(path, exp))
}

func (s *Server) jfItem(raw map[string]any) libraryItem {
	get := func(k string) string { v, _ := raw[k].(string); return v }
	it := libraryItem{ID: get("Id"), Title: get("Name"), Type: get("Type"),
		Overview: get("Overview"), Series: get("SeriesName")}
	if y, ok := raw["ProductionYear"].(float64); ok {
		it.Year = int(y)
	}
	if ticks, ok := raw["RunTimeTicks"].(float64); ok {
		it.Duration = ticks / 1e7
	}
	if n, ok := raw["ParentIndexNumber"].(float64); ok {
		it.Season = int(n)
	}
	if n, ok := raw["IndexNumber"].(float64); ok {
		it.Episode = int(n)
	}
	if ud, ok := raw["UserData"].(map[string]any); ok {
		it.Played, _ = ud["Played"].(bool)
		if ticks, ok := ud["PlaybackPositionTicks"].(float64); ok {
			it.ResumeAt = ticks / 1e7
		}
	}
	if tags, ok := raw["ImageTags"].(map[string]any); ok && tags["Primary"] != nil && it.ID != "" {
		it.PosterURL = s.signedPath("/jellyfin/poster/" + it.ID)
	}
	return it
}

func (s *Server) requireJellyfin(w http.ResponseWriter) bool {
	if s.jellyfin == nil {
		writeErr(w, http.StatusServiceUnavailable, typed("unavailable",
			"jellyfin not configured: put url + api_key in jellyfin.json beside gmpd.exe, restart start.ps1"))
		return false
	}
	return true
}

func (s *Server) handleJellyfinLibraries(w http.ResponseWriter, r *http.Request) {
	if !s.requireJellyfin(w) {
		return
	}
	uid, err := s.jellyfin.ensureUser()
	if err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	_, data, err := s.jellyfin.do("GET", "/Users/"+uid+"/Views", nil)
	if err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	var resp struct {
		Items []map[string]any `json:"Items"`
	}
	_ = json.Unmarshal(data, &resp)
	libs := []libraryItem{}
	for _, raw := range resp.Items {
		it := s.jfItem(raw)
		it.Type = "library"
		libs = append(libs, it)
	}
	writeJSON(w, http.StatusOK, map[string]any{"libraries": libs})
}

func (s *Server) handleJellyfinItems(w http.ResponseWriter, r *http.Request) {
	if !s.requireJellyfin(w) {
		return
	}
	uid, err := s.jellyfin.ensureUser()
	if err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	q := url.Values{}
	q.Set("Recursive", "true")
	q.Set("Fields", "Overview,ProductionYear,UserData")
	q.Set("SortBy", "SortName")
	q.Set("Limit", "200")
	if parent := r.URL.Query().Get("parent"); jfIDRe.MatchString(parent) {
		q.Set("ParentId", parent)
	}
	if search := r.URL.Query().Get("search"); search != "" {
		q.Set("SearchTerm", search)
	}
	types := r.URL.Query().Get("types")
	if types == "" {
		types = "Movie,Series"
	}
	q.Set("IncludeItemTypes", types)
	_, data, err := s.jellyfin.do("GET", "/Users/"+uid+"/Items?"+q.Encode(), nil)
	if err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	var resp struct {
		Items []map[string]any `json:"Items"`
		Total int              `json:"TotalRecordCount"`
	}
	_ = json.Unmarshal(data, &resp)
	items := []libraryItem{}
	for _, raw := range resp.Items {
		items = append(items, s.jfItem(raw))
	}
	writeJSON(w, http.StatusOK, map[string]any{"items": items, "total": resp.Total})
}

// poster proxy: capped width, signed url, api key never leaves backend.
func (s *Server) handleJellyfinPoster(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	exp, _ := strconv.ParseInt(r.URL.Query().Get("exp"), 10, 64)
	if !s.verifySig("/jellyfin/poster/"+id, r.URL.Query().Get("sig"), exp) || !jfIDRe.MatchString(id) {
		writeErr(w, http.StatusForbidden, typed("unauthorized", "bad or expired signature"))
		return
	}
	if s.jellyfin == nil {
		writeErr(w, http.StatusServiceUnavailable, typed("unavailable", "jellyfin not configured"))
		return
	}
	// poster resolution cap: case art never needs more than 360 wide
	req, _ := http.NewRequest("GET",
		s.jellyfin.cfg.URL+"/Items/"+id+"/Images/Primary?maxWidth=360&quality=80", nil)
	req.Header.Set("Authorization", `MediaBrowser Client="gmp", Device="gmod", DeviceId="gmp-backend", Version="0.2", Token="`+s.jellyfin.cfg.APIKey+`"`)
	resp, err := s.jellyfin.http.Do(req)
	if err != nil || resp.StatusCode != 200 {
		if resp != nil {
			resp.Body.Close()
		}
		writeErr(w, http.StatusNotFound, typed("unavailable", "no poster"))
		return
	}
	defer resp.Body.Close()
	w.Header().Set("Content-Type", resp.Header.Get("Content-Type"))
	w.Header().Set("Cache-Control", "public, max-age=86400")
	_, _ = io.Copy(w, io.LimitReader(resp.Body, 2<<20))
}

func webmProfile() map[string]any {
	return map[string]any{
		"Name":                "gmp-stock-cef",
		"MaxStreamingBitrate": 20000000,
		"DirectPlayProfiles": []map[string]any{{
			"Container": "webm", "Type": "Video",
			"VideoCodec": "vp9,vp8", "AudioCodec": "opus,vorbis"}},
		"TranscodingProfiles": []map[string]any{{
			"Container": "webm", "Type": "Video",
			"VideoCodec": "vp9,vp8", "AudioCodec": "opus,vorbis",
			"Protocol": "http", "MaxAudioChannels": "2",
			"MinSegments": 1, "BreakOnNonKeyFrames": true}},
		"SubtitleProfiles": []map[string]any{
			{"Format": "vtt", "Method": "External"}},
	}
}

// resolveJellyfin negotiates playback and returns a ready job whose
// media_url is the signed backend stream proxy.
func (s *Server) resolveJellyfin(itemID, requester string) (*Job, error) {
	if s.jellyfin == nil {
		return nil, typed("unavailable", "jellyfin not configured: jellyfin.json beside gmpd.exe")
	}
	if !jfIDRe.MatchString(itemID) {
		return nil, typed("unsupported", "bad jellyfin item id")
	}
	uid, err := s.jellyfin.ensureUser()
	if err != nil {
		return nil, err
	}
	_, data, err := s.jellyfin.do("GET", "/Users/"+uid+"/Items/"+itemID, nil)
	if err != nil {
		return nil, err
	}
	var raw map[string]any
	if json.Unmarshal(data, &raw) != nil || raw["Id"] == nil {
		return nil, typed("unavailable", "jellyfin item not found")
	}
	it := s.jfItem(raw)
	if it.Type == "Series" {
		// box set: first unwatched episode, else first episode
		ep, err := s.nextEpisode(uid, itemID)
		if err != nil {
			return nil, err
		}
		return s.resolveJellyfin(ep, requester)
	}
	_, data, err = s.jellyfin.do("POST", "/Items/"+itemID+"/PlaybackInfo",
		map[string]any{"UserId": uid, "DeviceProfile": webmProfile(),
			"MaxStreamingBitrate": 20000000})
	if err != nil {
		return nil, err
	}
	var info struct {
		PlaySessionID string `json:"PlaySessionId"`
		MediaSources  []struct {
			ID                  string `json:"Id"`
			SupportsTranscoding bool   `json:"SupportsTranscoding"`
			TranscodingURL      string `json:"TranscodingUrl"`
			DirectStreamURL     string `json:"DirectStreamUrl"`
		} `json:"MediaSources"`
	}
	if json.Unmarshal(data, &info) != nil || len(info.MediaSources) == 0 ||
		(info.MediaSources[0].TranscodingURL == "" && info.MediaSources[0].DirectStreamURL == "") {
		return nil, typed("unavailable", "jellyfin offered no webm stream for %s", it.Title)
	}
	src := info.MediaSources[0]
	streamPath := src.TranscodingURL
	if streamPath == "" {
		streamPath = src.DirectStreamURL
	}
	s.jellyfin.mu.Lock()
	s.jellyfin.playSessions[itemID] = info.PlaySessionID
	s.jellyfin.streamPaths[itemID] = streamPath
	s.jellyfin.mu.Unlock()

	s.mu.Lock()
	job := s.newJobLocked("jellyfin:"+itemID, requester)
	job.State, job.Stage, job.Progress = "ready", "ready", 1
	job.Title, job.Thumbnail, job.Duration = it.Title, it.PosterURL, it.Duration
	job.MediaURL = s.signedPath("/jellyfin/stream/" + itemID)
	job.ItemID = itemID
	s.mu.Unlock()
	go s.jellyfinProgress(itemID, "start", it.ResumeAt)
	return job, nil
}

func (s *Server) nextEpisode(uid, seriesID string) (string, error) {
	q := url.Values{"ParentId": {seriesID}, "Recursive": {"true"},
		"IncludeItemTypes": {"Episode"}, "SortBy": {"ParentIndexNumber,IndexNumber"},
		"Fields": {"UserData"}, "Limit": {"200"}}
	_, data, err := s.jellyfin.do("GET", "/Users/"+uid+"/Items?"+q.Encode(), nil)
	if err != nil {
		return "", err
	}
	var resp struct {
		Items []map[string]any `json:"Items"`
	}
	_ = json.Unmarshal(data, &resp)
	for _, raw := range resp.Items {
		ud, _ := raw["UserData"].(map[string]any)
		if played, _ := ud["Played"].(bool); !played {
			id, _ := raw["Id"].(string)
			return id, nil
		}
	}
	if len(resp.Items) > 0 {
		id, _ := resp.Items[0]["Id"].(string)
		return id, nil
	}
	return "", typed("unavailable", "series has no episodes")
}

// stream proxy: range forwarded, jellyfin url + key stay server-side.
func (s *Server) handleJellyfinStream(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	exp, _ := strconv.ParseInt(r.URL.Query().Get("exp"), 10, 64)
	if !s.verifySig("/jellyfin/stream/"+id, r.URL.Query().Get("sig"), exp) || !jfIDRe.MatchString(id) {
		writeErr(w, http.StatusForbidden, typed("unauthorized", "bad or expired signature"))
		return
	}
	if s.jellyfin == nil {
		writeErr(w, http.StatusServiceUnavailable, typed("unavailable", "jellyfin not configured"))
		return
	}
	s.jellyfin.mu.Lock()
	streamPath := s.jellyfin.streamPaths[id]
	s.jellyfin.mu.Unlock()
	if streamPath == "" {
		// backend restarted since resolve: renegotiate once
		if _, err := s.resolveJellyfin(id, ""); err != nil {
			writeErr(w, http.StatusBadGateway, err)
			return
		}
		s.jellyfin.mu.Lock()
		streamPath = s.jellyfin.streamPaths[id]
		s.jellyfin.mu.Unlock()
	}
	req, _ := http.NewRequest(r.Method, s.jellyfin.cfg.URL+streamPath, nil)
	req.Header.Set("Authorization", `MediaBrowser Client="gmp", Device="gmod", DeviceId="gmp-backend", Version="0.2", Token="`+s.jellyfin.cfg.APIKey+`"`)
	if rng := r.Header.Get("Range"); rng != "" {
		req.Header.Set("Range", rng)
	}
	client := &http.Client{} // no timeout: movie-length stream
	resp, err := client.Do(req)
	if err != nil {
		writeErr(w, http.StatusBadGateway, typed("unavailable", "jellyfin stream failed"))
		return
	}
	defer resp.Body.Close()
	for _, h := range []string{"Content-Type", "Content-Length", "Content-Range", "Accept-Ranges"} {
		if v := resp.Header.Get(h); v != "" {
			w.Header().Set(h, v)
		}
	}
	if w.Header().Get("Content-Type") == "" {
		w.Header().Set("Content-Type", "video/webm")
	}
	w.WriteHeader(resp.StatusCode)
	_, _ = io.Copy(w, resp.Body)
}

func (s *Server) jellyfinProgress(itemID, event string, position float64) {
	if s.jellyfin == nil {
		return
	}
	s.jellyfin.mu.Lock()
	session := s.jellyfin.playSessions[itemID]
	s.jellyfin.mu.Unlock()
	path := map[string]string{"start": "/Sessions/Playing",
		"progress": "/Sessions/Playing/Progress",
		"stop":     "/Sessions/Playing/Stopped"}[event]
	if path == "" {
		return
	}
	_, _, _ = s.jellyfin.do("POST", path, map[string]any{
		"ItemId": itemID, "PlaySessionId": session,
		"PositionTicks": int64(position * 1e7), "IsPaused": false})
}

func (s *Server) handleJellyfinProgress(w http.ResponseWriter, r *http.Request) {
	var req struct {
		ItemID   string  `json:"item_id"`
		Event    string  `json:"event"`
		Position float64 `json:"position"`
	}
	if json.NewDecoder(r.Body).Decode(&req) != nil || !jfIDRe.MatchString(req.ItemID) {
		writeErr(w, http.StatusBadRequest, typed("unsupported", "bad progress report"))
		return
	}
	s.jellyfinProgress(req.ItemID, req.Event, req.Position)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}
