package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
)

func parseURL(raw string) (*url.URL, error) { return url.Parse(raw) }

type Metadata struct {
	Title       string
	Duration    float64
	Thumbnail   string
	ApproxBytes int64
}

type SearchResult struct {
	VideoID   string  `json:"video_id"`
	Title     string  `json:"title"`
	Duration  float64 `json:"duration"`
	Thumbnail string  `json:"thumbnail"`
	Channel   string  `json:"channel"`
}

// Fetcher is the source adapter seam. slice 1: youtube via yt-dlp.
// tests inject a fake; jellyfin lands behind the same shape later.
type Fetcher interface {
	Metadata(videoID string) (*Metadata, error)
	// Fetch downloads + remuxes to dest (webm vp9/opus preferred,
	// vp8/vorbis fallback, transcode only if neither exists).
	// progress reports ("fetching"|"remuxing", 0..1).
	Fetch(videoID string, quality int, dest string, progress func(string, float64)) error
	Search(query string, limit int) ([]SearchResult, error)
}

type YtdlpFetcher struct {
	Ytdlp  string
	Ffmpeg string
	// ExtractorArgs: optional yt-dlp --extractor-args value, e.g.
	// "youtubepot-bgutilhttp:base_url=http://127.0.0.1:4416" on hosts
	// with a PO-token provider. empty = yt-dlp defaults.
	ExtractorArgs string
}

func (f *YtdlpFetcher) baseArgs() []string {
	if f.ExtractorArgs == "" {
		return nil
	}
	return []string{"--extractor-args", f.ExtractorArgs}
}

func watchURL(videoID string) string {
	return "https://www.youtube.com/watch?v=" + videoID
}

// run argv, never a shell. videoID is regex-validated before it gets here.
func (f *YtdlpFetcher) run(args ...string) ([]byte, error) {
	cmd := exec.Command(f.Ytdlp, append(f.baseArgs(), args...)...)
	out, err := cmd.Output()
	if err != nil {
		if ee, ok := err.(*exec.ExitError); ok {
			return nil, classifyYtdlpError(string(ee.Stderr))
		}
		return nil, err
	}
	return out, nil
}

func classifyYtdlpError(stderr string) error {
	low := strings.ToLower(stderr)
	switch {
	case strings.Contains(low, "sign in to confirm"):
		return typed("unavailable",
			"youtube bot-checks this host's ip; backend placement or po-token provider needed")
	case strings.Contains(low, "private video"):
		return typed("private", "video is private")
	case strings.Contains(low, "age") && strings.Contains(low, "confirm"):
		return typed("unavailable", "age-gated; backend carries no logged-in session")
	case strings.Contains(low, "members-only"), strings.Contains(low, "join this channel"):
		return typed("unavailable", "members-only video")
	case strings.Contains(low, "not available in your country"),
		strings.Contains(low, "blocked it in your country"):
		return typed("unavailable", "region-locked")
	case strings.Contains(low, "video unavailable"), strings.Contains(low, "removed"),
		strings.Contains(low, "does not exist"):
		return typed("unavailable", "video unavailable")
	default:
		lines := strings.Split(strings.TrimSpace(stderr), "\n")
		return typed("unavailable", "yt-dlp: %s", lines[len(lines)-1])
	}
}

type ytdlpInfo struct {
	Title     string  `json:"title"`
	Duration  float64 `json:"duration"`
	Thumbnail string  `json:"thumbnail"`
	Formats   []struct {
		FormatID string `json:"format_id"`
		Height   int    `json:"height"`
		Vcodec   string `json:"vcodec"`
		Acodec   string `json:"acodec"`
		Filesize int64  `json:"filesize"`
		Approx   int64  `json:"filesize_approx"`
	} `json:"formats"`
}

func (f *YtdlpFetcher) Metadata(videoID string) (*Metadata, error) {
	out, err := f.run("-J", "--no-playlist", "--no-warnings", watchURL(videoID))
	if err != nil {
		return nil, err
	}
	var info ytdlpInfo
	if json.Unmarshal(out, &info) != nil {
		return nil, typed("unavailable", "could not parse yt-dlp metadata")
	}
	m := &Metadata{Title: info.Title, Duration: info.Duration, Thumbnail: info.Thumbnail}
	// rough size estimate from the largest format at/under 720p
	for _, fm := range info.Formats {
		sz := fm.Filesize
		if sz == 0 {
			sz = fm.Approx
		}
		if fm.Height <= 720 && sz > m.ApproxBytes {
			m.ApproxBytes = sz
		}
	}
	return m, nil
}

// formatSelector: vp9+opus, then vp8+vorbis, then any webm, then best
// (which may be h264 and will need the transcode path).
func formatSelector(quality int) string {
	return fmt.Sprintf(
		"bestvideo[height<=%d][vcodec^=vp9]+bestaudio[acodec^=opus]/"+
			"bestvideo[height<=%d][vcodec^=vp8]+bestaudio[acodec^=vorbis]/"+
			"best[height<=%d][ext=webm]/bestvideo[height<=%d]+bestaudio/best[height<=%d]",
		quality, quality, quality, quality, quality)
}

func (f *YtdlpFetcher) Fetch(videoID string, quality int, dest string,
	progress func(string, float64)) error {
	dir := filepath.Dir(dest)
	tmp := filepath.Join(dir, videoID+".download.%(ext)s")
	// clean leftovers from a crashed job
	if matches, _ := filepath.Glob(filepath.Join(dir, videoID+".download.*")); matches != nil {
		for _, m := range matches {
			_ = os.Remove(m)
		}
	}
	args := append(f.baseArgs(),
		"--no-playlist", "--no-warnings", "--newline",
		"-f", formatSelector(quality),
		"--merge-output-format", "webm",
		"--progress-template", "download:%(progress._percent_str)s",
		"-o", tmp,
		watchURL(videoID))
	cmd := exec.Command(f.Ytdlp, args...)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	var stderr strings.Builder
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		return err
	}
	sc := bufio.NewScanner(stdout)
	tracker := &downloadProgress{}
	for sc.Scan() {
		if frac, ok := tracker.feed(sc.Text()); ok {
			progress("fetching", frac)
		}
	}
	if err := cmd.Wait(); err != nil {
		return classifyYtdlpError(stderr.String())
	}

	matches, _ := filepath.Glob(filepath.Join(dir, videoID+".download.*"))
	if len(matches) == 0 {
		return typed("unavailable", "download produced no file")
	}
	downloaded := matches[0]
	defer os.Remove(downloaded)

	progress("remuxing", 0)
	return f.remuxOrTranscode(downloaded, dest, progress)
}

// remuxOrTranscode: stream-copy when codecs are already stock-safe
// (vp9/vp8 + opus/vorbis), else transcode to vp9+opus (slow, labeled
// by job state remuxing either way; queue ui copy distinguishes later).
// downloadProgress folds yt-dlp's per-stream percents (video, then
// audio, percent resetting between them) into one monotonic 0..1.
// streams are weighted equally; exact byte split is not known up front.
type downloadProgress struct {
	done int     // streams finished
	last float64 // last percent seen in current stream, 0..1
	peak float64 // monotonic floor for the combined value
}

func (d *downloadProgress) feed(line string) (float64, bool) {
	line = strings.TrimSpace(line)
	if !strings.HasPrefix(line, "download:") {
		return 0, false
	}
	pct := strings.TrimSuffix(strings.TrimSpace(
		strings.TrimPrefix(line, "download:")), "%")
	v, err := strconv.ParseFloat(pct, 64)
	if err != nil {
		return 0, false
	}
	v /= 100
	if v < d.last-0.01 { // percent reset: previous stream finished
		d.done++
	}
	d.last = v
	// assume two streams (video+audio); a single-stream download just
	// sits at its half until remuxing takes the stage over.
	frac := (float64(d.done) + v) / 2
	if frac > 1 {
		frac = 1
	}
	if frac < d.peak {
		frac = d.peak
	}
	d.peak = frac
	return frac, true
}

func (f *YtdlpFetcher) remuxOrTranscode(src, dest string,
	progress func(string, float64)) error {
	codecs, err := probeCodecs(f.Ffmpeg, src)
	if err != nil {
		return err
	}
	videoOK := codecs["video"] == "vp9" || codecs["video"] == "vp8"
	audioOK := codecs["audio"] == "opus" || codecs["audio"] == "vorbis" || codecs["audio"] == ""
	var args []string
	if videoOK && audioOK {
		args = []string{"-y", "-i", src, "-c", "copy", "-f", "webm", dest}
	} else {
		args = []string{"-y", "-i", src,
			"-c:v", "libvpx-vp9", "-b:v", "0", "-crf", "32",
			"-deadline", "realtime", "-cpu-used", "8",
			"-c:a", "libopus", "-b:a", "128k", "-f", "webm", dest}
	}
	args = append([]string{"-nostats", "-progress", "pipe:1"}, args...)
	cmd := exec.Command(f.Ffmpeg, args...)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	var stderr strings.Builder
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		return err
	}
	dur := probeDuration(f.Ffmpeg, src)
	sc := bufio.NewScanner(stdout)
	for sc.Scan() {
		if frac, ok := parseFfmpegProgress(sc.Text(), dur); ok && progress != nil {
			progress("remuxing", frac)
		}
	}
	if err := cmd.Wait(); err != nil {
		lines := strings.Split(strings.TrimSpace(stderr.String()), "\n")
		return typed("unavailable", "ffmpeg: %s", lines[len(lines)-1])
	}
	if progress != nil {
		progress("remuxing", 1)
	}
	return nil
}

// parseFfmpegProgress reads one -progress key=value line; out_time_us
// against source duration gives the fraction. ok=false for other lines
// or unknown duration.
func parseFfmpegProgress(line string, durationSec float64) (float64, bool) {
	if durationSec <= 0 || !strings.HasPrefix(line, "out_time_us=") {
		return 0, false
	}
	us, err := strconv.ParseFloat(strings.TrimPrefix(line, "out_time_us="), 64)
	if err != nil {
		return 0, false
	}
	frac := us / 1e6 / durationSec
	if frac < 0 {
		frac = 0
	}
	if frac > 1 {
		frac = 1
	}
	return frac, true
}

func probeDuration(ffmpeg, src string) float64 {
	ffprobe := ffprobePath(ffmpeg)
	out, err := exec.Command(ffprobe, "-v", "error",
		"-show_entries", "format=duration", "-of", "csv=p=0", src).Output()
	if err != nil {
		return 0
	}
	v, _ := strconv.ParseFloat(strings.TrimSpace(string(out)), 64)
	return v
}

func ffprobePath(ffmpeg string) string {
	ffprobe := strings.Replace(filepath.Base(ffmpeg), "ffmpeg", "ffprobe", 1)
	if dir := filepath.Dir(ffmpeg); dir != "." {
		ffprobe = filepath.Join(dir, ffprobe)
	}
	return ffprobe
}

func probeCodecs(ffmpeg, src string) (map[string]string, error) {
	out, err := exec.Command(ffprobePath(ffmpeg), "-v", "error",
		"-show_entries", "stream=codec_type,codec_name",
		"-of", "json", src).Output()
	if err != nil {
		return nil, typed("unavailable", "ffprobe failed on download")
	}
	var probe struct {
		Streams []struct {
			CodecType string `json:"codec_type"`
			CodecName string `json:"codec_name"`
		} `json:"streams"`
	}
	if json.Unmarshal(out, &probe) != nil {
		return nil, typed("unavailable", "could not parse ffprobe output")
	}
	codecs := map[string]string{}
	for _, st := range probe.Streams {
		if _, seen := codecs[st.CodecType]; !seen {
			codecs[st.CodecType] = st.CodecName
		}
	}
	return codecs, nil
}

func (f *YtdlpFetcher) Search(query string, limit int) ([]SearchResult, error) {
	out, err := f.run("-J", "--flat-playlist", "--no-warnings",
		fmt.Sprintf("ytsearch%d:%s", limit, query))
	if err != nil {
		return nil, err
	}
	var info struct {
		Entries []struct {
			ID        string  `json:"id"`
			Title     string  `json:"title"`
			Duration  float64 `json:"duration"`
			Thumbnail string  `json:"thumbnail"`
			Channel   string  `json:"channel"`
			Uploader  string  `json:"uploader"`
		} `json:"entries"`
	}
	if json.Unmarshal(out, &info) != nil {
		return nil, typed("unavailable", "could not parse search results")
	}
	results := make([]SearchResult, 0, len(info.Entries))
	for _, e := range info.Entries {
		if !videoIDRe.MatchString(e.ID) {
			continue
		}
		ch := e.Channel
		if ch == "" {
			ch = e.Uploader
		}
		thumb := e.Thumbnail
		if thumb == "" {
			// flat-playlist entries often omit thumbnail; canonical
			// ytimg url derives from the video id alone
			thumb = "https://i.ytimg.com/vi/" + e.ID + "/hqdefault.jpg"
		}
		results = append(results, SearchResult{
			VideoID: e.ID, Title: e.Title, Duration: e.Duration,
			Thumbnail: thumb, Channel: ch,
		})
	}
	return results, nil
}

func (f *YtdlpFetcher) Version() string {
	out, err := f.run("--version")
	if err != nil {
		return "unavailable"
	}
	return strings.TrimSpace(string(out))
}
