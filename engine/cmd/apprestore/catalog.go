package main

import (
	"bytes"
	"context"
	"encoding/csv"
	"encoding/json"
	"errors"
	"github.com/majd/ipatool/v2/internal/netguard"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"
)

type catalogApp struct {
	ID       int64    `json:"id"`
	Name     string   `json:"name"`
	Aliases  []string `json:"aliases"`
	Sources  []string `json:"sources"`
	Category string   `json:"category"`
	Icon     string   `json:"icon,omitempty"`
}
type catalogSource struct{ ID, Path, Format string }

var catalogSources = []catalogSource{
	{"back-to-iphone", "/n0hard/back-to-iphone/main/app/catalog.json", "json"},
	{"ipa-downloader", "/kda2495/IPA_Downloader/main/Files/AppsList.txt", "lines"},
	{"restoreipa-supplement", "/ToXiTy13/RestoreIPA/main/removed_ru_appstore_app_ids.csv", "csv"},
}

type sourceCache struct {
	Revision    int          `json:"revision"`
	SnapshotUTC string       `json:"snapshotUTC,omitempty"`
	ETag        string       `json:"etag"`
	Checked     string       `json:"checked"`
	Apps        []catalogApp `json:"apps"`
}
type sourceStatus struct {
	Source string `json:"source"`
	Status string `json:"status"`
	Count  int    `json:"count"`
}
type catalogResult struct {
	Apps   []catalogApp   `json:"apps"`
	Status []sourceStatus `json:"status"`
}

func nameClean(s string) string {
	s = strings.TrimSpace(s)
	s = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.In(r, unicode.Cf) {
			return -1
		}
		return r
	}, s)
	r := []rune(s)
	if len(r) > 240 {
		return string(r[:240])
	}
	return s
}

// Only retain relative artwork references. Never follow a source-supplied URL.
func localCatalogIcon(value string) string {
	raw := strings.TrimSuffix(strings.TrimPrefix(value, "icons/"), ".png")
	id, err := strconv.ParseInt(raw, 10, 64)
	if err != nil || id < 1 || id > 99999999999 || value != "icons/"+strconv.FormatInt(id, 10)+".png" {
		return ""
	}
	return value
}

func parseCatalog(data []byte, kind, source string) ([]catalogApp, error) {
	if len(data) == 0 || len(data) > 2*1024*1024 || !utf8.Valid(data) {
		return nil, errors.New("invalid_size")
	}
	var rows []catalogApp
	add := func(id int64, name, category string) error {
		name = nameClean(name)
		if id < 1 || id > 99999999999 || name == "" {
			return errors.New("invalid_record")
		}
		rows = append(rows, catalogApp{ID: id, Name: name, Aliases: []string{name}, Sources: []string{source}, Category: nameClean(category)})
		return nil
	}
	switch kind {
	case "json":
		var payload struct {
			Apps []struct {
				ID       int64  `json:"id"`
				Name     string `json:"name"`
				Category string `json:"category"`
				Icon     string `json:"icon"`
			} `json:"apps"`
		}
		if json.Unmarshal(data, &payload) != nil {
			return nil, errors.New("invalid_json")
		}
		for _, x := range payload.Apps {
			if err := add(x.ID, x.Name, x.Category); err != nil {
				return nil, err
			}
			if source == "back-to-iphone" {
				rows[len(rows)-1].Icon = localCatalogIcon(x.Icon)
			}
		}
	case "lines":
		for _, line := range strings.Split(string(bytes.TrimPrefix(data, []byte{239, 187, 191})), "\n") {
			line = strings.TrimSpace(line)
			if line == "" {
				continue
			}
			i := strings.LastIndex(line, ":")
			if i < 1 {
				return nil, errors.New("invalid_line")
			}
			id, err := strconv.ParseInt(strings.TrimSpace(line[i+1:]), 10, 64)
			if err != nil {
				return nil, err
			}
			if err = add(id, line[:i], ""); err != nil {
				return nil, err
			}
		}
	case "csv":
		r := csv.NewReader(bytes.NewReader(bytes.TrimPrefix(data, []byte{239, 187, 191})))
		records, err := r.ReadAll()
		if err != nil || len(records) < 2 {
			return nil, errors.New("invalid_csv")
		}
		idx := map[string]int{}
		for i, v := range records[0] {
			idx[v] = i
		}
		ii, iok := idx["app_id"]
		ni, nok := idx["name"]
		if !iok || !nok {
			return nil, errors.New("invalid_header")
		}
		for _, row := range records[1:] {
			id, err := strconv.ParseInt(row[ii], 10, 64)
			if err != nil {
				return nil, err
			}
			cat := ""
			if ci, ok := idx["category"]; ok {
				cat = row[ci]
			}
			if err = add(id, row[ni], cat); err != nil {
				return nil, err
			}
		}
	default:
		return nil, errors.New("unknown_format")
	}
	if len(rows) == 0 || len(rows) > 10000 {
		return nil, errors.New("invalid_count")
	}
	return rows, nil
}
func mergeCatalog(groups ...[]catalogApp) []catalogApp {
	m := map[int64]*catalogApp{}
	unique := func(xs []string, v string) []string {
		for _, x := range xs {
			if x == v {
				return xs
			}
		}
		return append(xs, v)
	}
	for _, g := range groups {
		for _, app := range g {
			cur, ok := m[app.ID]
			if !ok {
				x := app
				m[app.ID] = &x
				continue
			}
			cur.Aliases = unique(cur.Aliases, app.Name)
			for _, v := range app.Aliases {
				cur.Aliases = unique(cur.Aliases, v)
			}
			for _, v := range app.Sources {
				cur.Sources = unique(cur.Sources, v)
			}
			if cur.Category == "" {
				cur.Category = app.Category
			}
		}
	}
	out := make([]catalogApp, 0, len(m))
	for _, app := range m {
		sort.Strings(app.Sources)
		out = append(out, *app)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

type publicTransport struct{ base http.RoundTripper }

func (p publicTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	allowed := false
	for _, s := range catalogSources {
		if r.URL.Path == s.Path {
			allowed = true
		}
	}
	if !allowed || r.URL.Scheme != "https" || r.URL.Host != "raw.githubusercontent.com" || r.URL.RawQuery != "" || r.URL.User != nil || r.Method != "GET" {
		return nil, errors.New("public_destination_blocked")
	}
	// Fresh header set: this client cannot forward account tokens or cookies.
	clean := r.Clone(r.Context())
	clean.Header = make(http.Header)
	clean.Header.Set("User-Agent", "AppRestore/0.1 catalog")
	if tag := r.Header.Get("If-None-Match"); tag != "" && len(tag) < 256 {
		clean.Header.Set("If-None-Match", tag)
	}
	return p.base.RoundTrip(clean)
}

// Reject an entire malformed cache instead of accepting a partially decoded
// Go structure, particularly when an ETag would stop a fresh download.
func readSourceFile(root string, s catalogSource, bundled bool) sourceCache {
	if root == "" {
		return sourceCache{}
	}
	path := filepath.Join(root, s.ID+".json")
	fi, err := os.Lstat(path)
	if err != nil || !fi.Mode().IsRegular() || fi.Size() < 1 || fi.Size() > 4*1024*1024 {
		return sourceCache{}
	}
	data, err := os.ReadFile(path)
	var prev sourceCache
	if err != nil || len(data) > 4*1024*1024 || !utf8.Valid(data) || json.Unmarshal(data, &prev) != nil || len(prev.Apps) < 1 || len(prev.Apps) > 10000 {
		return sourceCache{}
	}
	for i := range prev.Apps {
		a := &prev.Apps[i]
		a.Name = nameClean(a.Name)
		if a.ID < 1 || a.ID > 99999999999 || a.Name == "" {
			return sourceCache{}
		}
		a.Aliases = []string{a.Name}
		a.Sources = []string{s.ID}
		a.Category = nameClean(a.Category)
		if s.ID == "back-to-iphone" {
			a.Icon = localCatalogIcon(a.Icon)
		} else {
			a.Icon = ""
		}
	}
	if bundled || (s.ID == "back-to-iphone" && prev.Revision < 2) || len(prev.ETag) >= 256 || strings.IndexFunc(prev.ETag, unicode.IsControl) != -1 {
		prev.ETag = ""
	}
	return prev
}

func uniqueAppIDs(apps []catalogApp) int {
	ids := make(map[int64]struct{}, len(apps))
	for _, a := range apps {
		ids[a.ID] = struct{}{}
	}
	return len(ids)
}

func bestSnapshot(root, seed string, s catalogSource) sourceCache {
	cached := readSourceFile(root, s, false)
	fallback := readSourceFile(seed, s, true)
	if len(cached.Apps) == 0 {
		return fallback
	}
	baseline, err := time.Parse(time.RFC3339, fallback.SnapshotUTC)
	checked, _ := time.Parse(time.RFC3339, cached.Checked)
	if err == nil && checked.Before(baseline) {
		return fallback
	}
	return cached
}

func storeCatalogFile(path string, value any) error {
	data, err := json.Marshal(value)
	if err != nil || len(data) > 4*1024*1024 {
		return errors.New("invalid_cache")
	}
	dir := filepath.Dir(path)
	if err = os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".catalog-")
	if err != nil {
		return err
	}
	name := f.Name()
	if _, err = f.Write(data); err == nil {
		err = f.Sync()
	}
	if e := f.Close(); err == nil {
		err = e
	}
	if err == nil {
		err = os.Rename(name, path)
	}
	if err != nil {
		_ = os.Remove(name)
	}
	return err
}

func deferSource(root string, s catalogSource, res *http.Response, now time.Time) {
	if root == "" {
		return
	}
	later := now.Add(15 * time.Minute)
	header := res.Header.Get("Retry-After")
	if until, err := http.ParseTime(header); err == nil {
		later = until
	} else if seconds, err := strconv.ParseUint(header, 10, 32); err == nil {
		later = now.Add(time.Duration(seconds) * time.Second)
	}
	if later.After(now.Add(24 * time.Hour)) {
		later = now.Add(24 * time.Hour)
	}
	if later.After(now) {
		_ = storeCatalogFile(filepath.Join(root, s.ID+".retry"), later.Unix())
	}
}

func coolingDown(root string, s catalogSource, now time.Time) bool {
	if root == "" {
		return false
	}
	p := filepath.Join(root, s.ID+".retry")
	f, e := os.Lstat(p)
	if e != nil || !f.Mode().IsRegular() || f.Size() > 32 {
		return false
	}
	b, e := os.ReadFile(p)
	var until int64
	return e == nil && json.Unmarshal(b, &until) == nil && now.Unix() < until && until <= now.Add(24*time.Hour).Unix()
}

func loadCatalog(parent context.Context) (catalogResult, error) {
	root := os.Getenv("APPRESTORE_CATALOG_CACHE")
	seedRoot := os.Getenv("APPRESTORE_CATALOG_SEED")
	ctx, cancel := context.WithTimeout(parent, 8*time.Second)
	defer cancel()
	base := netguard.Base()
	base.Proxy = nil
	base.TLSHandshakeTimeout = 6 * time.Second
	defer base.CloseIdleConnections()
	client := &http.Client{Timeout: 6 * time.Second, Transport: publicTransport{base}, CheckRedirect: func(*http.Request, []*http.Request) error { return errors.New("redirect_blocked") }}
	return fetchCatalog(ctx, client, root, seedRoot)
}
func fetchCatalog(ctx context.Context, client *http.Client, root, seedRoot string) (catalogResult, error) {
	groups := make([][]catalogApp, len(catalogSources))
	statuses := make([]sourceStatus, len(catalogSources))
	var wg sync.WaitGroup
	for i, src := range catalogSources {
		wg.Add(1)
		go func(i int, s catalogSource) {
			defer wg.Done()
			previous := bestSnapshot(root, seedRoot, s)
			path := filepath.Join(root, s.ID+".json")
			groups[i] = previous.Apps
			statuses[i] = sourceStatus{s.ID, "cached", uniqueAppIDs(previous.Apps)}
			if coolingDown(root, s, time.Now()) {
				statuses[i].Status = "rate_limited"
				return
			}
			req, e := http.NewRequestWithContext(ctx, "GET", "https://raw.githubusercontent.com"+s.Path, nil)
			if e != nil {
				return
			}
			req.Header.Set("If-None-Match", previous.ETag)
			res, e := client.Do(req)
			if e != nil {
				statuses[i].Status = "offline"
				return
			}
			defer res.Body.Close()
			if res.StatusCode == 429 || (res.StatusCode == 503 && res.Header.Get("Retry-After") != "") {
				deferSource(root, s, res, time.Now())
				statuses[i].Status = "rate_limited"
				return
			}
			if res.StatusCode == 304 && previous.ETag != "" && len(previous.Apps) > 0 {
				statuses[i].Status = "unchanged"
				return
			}
			if res.StatusCode != 200 {
				statuses[i].Status = "source_unavailable"
				return
			}
			b, e := io.ReadAll(io.LimitReader(res.Body, 2*1024*1024+1))
			if e != nil {
				statuses[i].Status = "source_unavailable"
				return
			}
			apps, e := parseCatalog(b, s.Format, s.ID)
			if e != nil {
				statuses[i].Status = "invalid_update_kept_previous"
				return
			}
			if count := uniqueAppIDs(previous.Apps); count > 30 && uniqueAppIDs(apps)*100 < count*60 {
				statuses[i].Status = "large_removal_kept_previous"
				return
			}
			groups[i] = apps
			statuses[i] = sourceStatus{s.ID, "updated", uniqueAppIDs(apps)}
			if root != "" {
				cache := sourceCache{Revision: 2, ETag: res.Header.Get("ETag"), Checked: time.Now().UTC().Format(time.RFC3339), Apps: apps}
				if storeCatalogFile(path, cache) != nil {
					statuses[i].Status = "updated_cache_write_failed"
				}
			}
		}(i, src)
	}
	wg.Wait()
	apps := mergeCatalog(groups...)
	if len(apps) == 0 {
		return catalogResult{}, errors.New("empty_catalog")
	}
	return catalogResult{apps, statuses}, nil
}
