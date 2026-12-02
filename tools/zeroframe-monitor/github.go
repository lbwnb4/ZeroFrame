package main

import (
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

type GitHubDailyPoint struct {
	Date    string `json:"date"`
	Count   int    `json:"count"`
	Uniques int    `json:"uniques"`
}

type GitHubReleaseAsset struct {
	Name          string `json:"name"`
	Size          int64  `json:"size"`
	DownloadCount int    `json:"download_count"`
}

type GitHubRelease struct {
	TagName        string               `json:"tag_name"`
	Name           string               `json:"name"`
	PublishedAt    string               `json:"published_at"`
	TotalDownloads int                  `json:"total_downloads"`
	Assets         []GitHubReleaseAsset `json:"assets"`
}

type GitHubReferrer struct {
	Referrer string `json:"referrer"`
	Count    int    `json:"count"`
	Uniques  int    `json:"uniques"`
}

type GitHubStargazer struct {
	Login     string `json:"login"`
	HTMLURL   string `json:"html_url"`
	StarredAt string `json:"starred_at"`
}

type GitHubSnapshot struct {
	Enabled               bool               `json:"enabled"`
	Repo                  string             `json:"repo"`
	RepoURL               string             `json:"repo_url"`
	HasToken              bool               `json:"has_token"`
	LastSyncAt            string             `json:"last_sync_at"`
	LastError             string             `json:"last_error"`
	Stars                 int                `json:"stars"`
	Forks                 int                `json:"forks"`
	Watchers              int                `json:"watchers"`
	OpenIssues            int                `json:"open_issues"`
	Views14d              int                `json:"views_14d"`
	ViewsUniques14d       int                `json:"views_uniques_14d"`
	Clones14d             int                `json:"clones_14d"`
	ClonesUniques14d      int                `json:"clones_uniques_14d"`
	ReleaseDownloadsTotal int                `json:"release_downloads_total"`
	DailyViews            []GitHubDailyPoint `json:"daily_views"`
	DailyClones           []GitHubDailyPoint `json:"daily_clones"`
	Releases              []GitHubRelease    `json:"releases"`
	Referrers             []GitHubReferrer   `json:"referrers"`
	RecentStargazers      []GitHubStargazer  `json:"recent_stargazers"`
}

type persistedGitHub struct {
	Snapshot   GitHubSnapshot              `json:"snapshot"`
	ViewsByDay map[string]GitHubDailyPoint `json:"views_by_day"`
	ClonesByDay map[string]GitHubDailyPoint `json:"clones_by_day"`
}

type GitHubMonitor struct {
	mu        sync.RWMutex
	repo      string
	token     string
	stateFile string
	client    *http.Client
	data      persistedGitHub
}

func NewGitHubMonitor(repo, token, stateFile string) *GitHubMonitor {
	repo = strings.TrimSpace(repo)
	token = strings.TrimSpace(token)
	gm := &GitHubMonitor{
		repo:      repo,
		token:     token,
		stateFile: stateFile,
		client:    &http.Client{Timeout: 12 * time.Second},
		data: persistedGitHub{
			Snapshot: GitHubSnapshot{
				Enabled:          repo != "",
				Repo:             repo,
				RepoURL:          "https://github.com/" + repo,
				HasToken:         token != "",
				DailyViews:       []GitHubDailyPoint{},
				DailyClones:      []GitHubDailyPoint{},
				Releases:         []GitHubRelease{},
				Referrers:        []GitHubReferrer{},
				RecentStargazers: []GitHubStargazer{},
			},
			ViewsByDay:  map[string]GitHubDailyPoint{},
			ClonesByDay: map[string]GitHubDailyPoint{},
		},
	}
	gm.load()
	return gm
}

func (gm *GitHubMonitor) load() {
	if gm.stateFile == "" {
		return
	}
	raw, err := os.ReadFile(gm.stateFile)
	if err != nil {
		return
	}
	var loaded persistedGitHub
	if json.Unmarshal(raw, &loaded) != nil {
		return
	}
	if loaded.ViewsByDay == nil {
		loaded.ViewsByDay = map[string]GitHubDailyPoint{}
	}
	if loaded.ClonesByDay == nil {
		loaded.ClonesByDay = map[string]GitHubDailyPoint{}
	}
	loaded.Snapshot.Enabled = gm.repo != ""
	loaded.Snapshot.Repo = gm.repo
	loaded.Snapshot.RepoURL = "https://github.com/" + gm.repo
	loaded.Snapshot.HasToken = gm.token != ""
	gm.data = loaded
}

func (gm *GitHubMonitor) saveLocked() {
	if gm.stateFile == "" {
		return
	}
	_ = os.MkdirAll(filepath.Dir(gm.stateFile), 0o755)
	raw, err := json.MarshalIndent(gm.data, "", "  ")
	if err != nil {
		return
	}
	tmp := gm.stateFile + ".tmp"
	if os.WriteFile(tmp, raw, 0o600) == nil {
		_ = os.Rename(tmp, gm.stateFile)
	}
}

func (gm *GitHubMonitor) ghGet(path string, accept string, target any) error {
	url := "https://api.github.com" + path
	req, err := http.NewRequest(http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "ZeroFrame-Monitor/1.0")
	if accept != "" {
		req.Header.Set("Accept", accept)
	} else {
		req.Header.Set("Accept", "application/vnd.github+json")
	}
	if gm.token != "" {
		req.Header.Set("Authorization", "Bearer "+gm.token)
	}
	resp, err := gm.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if err != nil {
		return err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("GitHub API %s -> HTTP %d", path, resp.StatusCode)
	}
	return json.Unmarshal(body, target)
}

func mergeDailyMap(dst map[string]GitHubDailyPoint, incoming []struct {
	Timestamp string `json:"timestamp"`
	Count     int    `json:"count"`
	Uniques   int    `json:"uniques"`
}) []GitHubDailyPoint {
	for _, it := range incoming {
		if len(it.Timestamp) < 10 {
			continue
		}
		day := it.Timestamp[:10]
		dst[day] = GitHubDailyPoint{Date: day, Count: it.Count, Uniques: it.Uniques}
	}
	days := make([]string, 0, len(dst))
	for d := range dst {
		days = append(days, d)
	}
	sort.Strings(days)
	if len(days) > 30 {
		days = days[len(days)-30:]
	}
	out := make([]GitHubDailyPoint, 0, len(days))
	for _, d := range days {
		out = append(out, dst[d])
	}
	return out
}

func (gm *GitHubMonitor) Refresh() error {
	if gm.repo == "" {
		return nil
	}
	var errs []string

	// 1. Basic repo metrics
	var repoResp struct {
		StargazersCount  int    `json:"stargazers_count"`
		ForksCount       int    `json:"forks_count"`
		SubscribersCount int    `json:"subscribers_count"`
		OpenIssuesCount  int    `json:"open_issues_count"`
		HTMLURL          string `json:"html_url"`
	}
	repoErr := gm.ghGet("/repos/"+gm.repo, "", &repoResp)
	if repoErr != nil {
		errs = append(errs, repoErr.Error())
	}

	// 2. Releases & per-asset download counts
	var relRaw []struct {
		TagName     string `json:"tag_name"`
		Name        string `json:"name"`
		PublishedAt string `json:"published_at"`
		Assets      []struct {
			Name          string `json:"name"`
			Size          int64  `json:"size"`
			DownloadCount int    `json:"download_count"`
		} `json:"assets"`
	}
	relErr := gm.ghGet("/repos/"+gm.repo+"/releases?per_page=20", "", &relRaw)
	if relErr != nil {
		errs = append(errs, relErr.Error())
	}

	// 3. Recent stargazers (with starred_at timestamp)
	var starRaw []struct {
		StarredAt string `json:"starred_at"`
		User      struct {
			Login   string `json:"login"`
			HTMLURL string `json:"html_url"`
		} `json:"user"`
	}
	starErr := gm.ghGet("/repos/"+gm.repo+"/stargazers?per_page=30", "application/vnd.github.star+json", &starRaw)
	if starErr != nil {
		// non-fatal
		log.Printf("github stargazers fetch: %v", starErr)
	}

	// 4. Traffic views, clones & referrers (requires repo-scope token)
	var viewsResp struct {
		Count   int `json:"count"`
		Uniques int `json:"uniques"`
		Views   []struct {
			Timestamp string `json:"timestamp"`
			Count     int    `json:"count"`
			Uniques   int    `json:"uniques"`
		} `json:"views"`
	}
	var clonesResp struct {
		Count   int `json:"count"`
		Uniques int `json:"uniques"`
		Clones  []struct {
			Timestamp string `json:"timestamp"`
			Count     int    `json:"count"`
			Uniques   int    `json:"uniques"`
		} `json:"clones"`
	}
	var refResp []GitHubReferrer
	var viewsErr, clonesErr, refErr error
	if gm.token != "" {
		viewsErr = gm.ghGet("/repos/"+gm.repo+"/traffic/views", "", &viewsResp)
		if viewsErr != nil {
			errs = append(errs, viewsErr.Error())
		}
		clonesErr = gm.ghGet("/repos/"+gm.repo+"/traffic/clones", "", &clonesResp)
		if clonesErr != nil {
			errs = append(errs, clonesErr.Error())
		}
		refErr = gm.ghGet("/repos/"+gm.repo+"/traffic/popular/referrers", "", &refResp)
		if refErr != nil {
			log.Printf("github referrers fetch: %v", refErr)
		}
	}

	gm.mu.Lock()
	defer gm.mu.Unlock()

	snap := &gm.data.Snapshot
	snap.Enabled = true
	snap.Repo = gm.repo
	snap.HasToken = gm.token != ""
	snap.LastSyncAt = nowCST().Format("2006-01-02 15:04:05")
	snap.LastError = strings.Join(errs, "; ")

	if repoErr == nil {
		snap.Stars = repoResp.StargazersCount
		snap.Forks = repoResp.ForksCount
		snap.Watchers = repoResp.SubscribersCount
		snap.OpenIssues = repoResp.OpenIssuesCount
		if repoResp.HTMLURL != "" {
			snap.RepoURL = repoResp.HTMLURL
		}
	}
	if relErr == nil {
		rels := make([]GitHubRelease, 0, len(relRaw))
		totalDl := 0
		for _, r := range relRaw {
			gr := GitHubRelease{
				TagName:     r.TagName,
				Name:        r.Name,
				PublishedAt: formatUTCtoCST(r.PublishedAt),
				Assets:      make([]GitHubReleaseAsset, 0, len(r.Assets)),
			}
			for _, a := range r.Assets {
				gr.TotalDownloads += a.DownloadCount
				totalDl += a.DownloadCount
				gr.Assets = append(gr.Assets, GitHubReleaseAsset{
					Name:          a.Name,
					Size:          a.Size,
					DownloadCount: a.DownloadCount,
				})
			}
			rels = append(rels, gr)
		}
		snap.Releases = rels
		snap.ReleaseDownloadsTotal = totalDl
	}
	if starErr == nil {
		stars := make([]GitHubStargazer, 0, len(starRaw))
		for i := len(starRaw) - 1; i >= 0; i-- {
			s := starRaw[i]
			stars = append(stars, GitHubStargazer{
				Login:     s.User.Login,
				HTMLURL:   s.User.HTMLURL,
				StarredAt: formatUTCtoCST(s.StarredAt),
			})
		}
		snap.RecentStargazers = stars
	}
	if gm.token != "" {
		if viewsErr == nil {
			snap.Views14d = viewsResp.Count
			snap.ViewsUniques14d = viewsResp.Uniques
			snap.DailyViews = mergeDailyMap(gm.data.ViewsByDay, viewsResp.Views)
		}
		if clonesErr == nil {
			snap.Clones14d = clonesResp.Count
			snap.ClonesUniques14d = clonesResp.Uniques
			snap.DailyClones = mergeDailyMap(gm.data.ClonesByDay, clonesResp.Clones)
		}
		if refErr == nil {
			if refResp == nil {
				refResp = []GitHubReferrer{}
			}
			snap.Referrers = refResp
		}
	}

	gm.saveLocked()
	if len(errs) > 0 {
		return fmt.Errorf("%s", strings.Join(errs, "; "))
	}
	return nil
}

func formatUTCtoCST(raw string) string {
	t, err := time.Parse(time.RFC3339, raw)
	if err != nil {
		return raw
	}
	loc, err := time.LoadLocation("Asia/Shanghai")
	if err == nil {
		t = t.In(loc)
	}
	return t.Format("2006-01-02 15:04")
}

func (gm *GitHubMonitor) StartPoller() {
	if gm.repo == "" {
		return
	}
	go func() {
		if err := gm.Refresh(); err != nil {
			log.Printf("initial github sync warn: %v", err)
		}
		ticker := time.NewTicker(5 * time.Minute)
		defer ticker.Stop()
		for range ticker.C {
			if err := gm.Refresh(); err != nil {
				log.Printf("periodic github sync warn: %v", err)
			}
		}
	}()
}

func (gm *GitHubMonitor) Snapshot() GitHubSnapshot {
	gm.mu.RLock()
	defer gm.mu.RUnlock()
	return gm.data.Snapshot
}
