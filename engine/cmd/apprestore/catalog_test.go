package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type catalogTestTransport func(*http.Request) (*http.Response, error)

func (f catalogTestTransport) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func catalogTestReply(status int, body string) *http.Response {
	return &http.Response{StatusCode: status, Body: io.NopCloser(strings.NewReader(body)), Header: http.Header{"Etag": []string{"\"test\""}}}
}

func TestCatalogPublicRefresh(t *testing.T) {
	root, seed := t.TempDir(), t.TempDir()
	var called atomic.Int32
	client := &http.Client{Transport: publicTransport{catalogTestTransport(func(req *http.Request) (*http.Response, error) {
		called.Add(1)
		if req.Header.Get("Authorization") != "" || req.Header.Get("Cookie") != "" || req.URL.RawQuery != "" || req.URL.Host != "raw.githubusercontent.com" {
			t.Error("unexpected public request")
		}
		if req.Header.Get("If-None-Match") != "" {
			return catalogTestReply(304, ""), nil
		}
		switch req.URL.Path {
		case catalogSources[0].Path:
			return catalogTestReply(200, `{"apps":[{"name":"First","id":11,"icon":"icons/11.png"},{"name":"Second","id":12,"icon":"icons/11.png"},{"name":"Third","id":13,"icon":"https://invalid.example/1.png"}]}`), nil
		case catalogSources[1].Path:
			return catalogTestReply(200, "Alias: 11\nNew: 14"), nil
		default:
			return catalogTestReply(200, "app_id,name\n11,Uno\n15,First"), nil
		}
	})}}
	load := func() catalogResult {
		res, err := fetchCatalog(context.Background(), client, root, seed)
		if err != nil || len(res.Apps) != 5 {
			t.Fatalf("catalog: %v / %d", err, len(res.Apps))
		}
		return res
	}
	res := load()
	if res.Apps[1].Icon != "icons/11.png" || res.Apps[2].Icon != "" || len(res.Apps[0].Sources) != 3 || len(res.Apps[0].Aliases) != 3 {
		t.Fatal("merge or icon mapping")
	}
	for _, row := range load().Status {
		if row.Status != "unchanged" {
			t.Fatal(row)
		}
	}
	client.Transport = catalogTestTransport(func(req *http.Request) (*http.Response, error) {
		if req.URL.Path == catalogSources[0].Path {
			return nil, errors.New("offline")
		}
		if req.URL.Path == catalogSources[1].Path {
			return catalogTestReply(200, "Alias: 11\nNew: 14\nAddition: 16"), nil
		}
		return catalogTestReply(200, "app_id,name\nabc,Invalid"), nil
	})
	mixed, err := fetchCatalog(context.Background(), client, root, seed)
	if err != nil || len(mixed.Apps) != 6 || mixed.Apps[5].ID != 16 || mixed.Status[0].Status != "offline" || mixed.Status[2].Status != "invalid_update_kept_previous" {
		t.Fatal("partial refresh")
	}
	client.Transport = catalogTestTransport(func(req *http.Request) (*http.Response, error) {
		called.Add(1)
		r := catalogTestReply(429, "")
		r.Header.Set("Retry-After", "3600")
		return r, nil
	})
	for i := 0; i < 2; i++ {
		result, err := fetchCatalog(context.Background(), client, root, seed)
		if err != nil || len(result.Apps) != 6 || result.Status[1].Status != "rate_limited" {
			t.Fatal("lost cache during rate limit")
		}
	}
	if called.Load() != 9 {
		t.Fatal("ignored cooldown", called.Load())
	}
}

func TestCatalogCacheAndSeed(t *testing.T) {
	root, seed := t.TempDir(), t.TempDir()
	source := catalogSources[1]
	path := filepath.Join(root, source.ID+".json")
	baseline := sourceCache{SnapshotUTC: "2026-12-15T08:52:19Z", Apps: []catalogApp{{ID: 1, Name: "Built-in"}}}
	if err := storeCatalogFile(filepath.Join(seed, source.ID+".json"), baseline); err != nil {
		t.Fatal(err)
	}
	for _, value := range []string{`{"apps":[{"id":123,"name":"X"},{}`, `{"apps":[{"id":123,"name":"X"},{"id":-3,"name":"Bad"}],"checked":"2026-12-16T01:00:00Z"}`, `{"apps":[{"id":2,"name":"Old"}],"checked":"2026-12-14T01:00:00Z"}`} {
		if err := os.WriteFile(path, []byte(value), 0600); err != nil {
			t.Fatal(err)
		}
		if bestSnapshot(root, seed, source).Apps[0].ID != 1 {
			t.Fatal("stale or invalid cache")
		}
	}
	newer := sourceCache{Checked: "2026-12-16T10:00:00Z", Apps: []catalogApp{{ID: 2, Name: "New"}}}
	for i := 1; i < 40; i++ {
		newer.Apps = append(newer.Apps, catalogApp{ID: int64(2 + i), Name: "Fixture"})
	}
	if err := storeCatalogFile(path, newer); err != nil {
		t.Fatal(err)
	}
	if bestSnapshot(root, seed, source).Apps[0].ID != 2 {
		t.Fatal("newer snapshot ignored")
	}
	client := &http.Client{Transport: catalogTestTransport(func(req *http.Request) (*http.Response, error) {
		return catalogTestReply(200, strings.Repeat("X: 3\n", 40)), nil
	})}
	r, err := fetchCatalog(context.Background(), client, root, seed)
	if err != nil || len(r.Apps) != 40 || r.Status[1].Status != "large_removal_kept_previous" {
		t.Fatal("mass removal accepted")
	}
	r1 := catalogTestReply(429, "")
	r1.Header.Set("Retry-After", time.Now().UTC().Add(time.Hour).Format(http.TimeFormat))
	deferSource(root, source, r1, time.Now())
	if !coolingDown(root, source, time.Now()) || coolingDown(root, source, time.Now().Add(2*time.Hour)) {
		t.Fatal("Retry-After deadline")
	}
	for _, v := range []string{"icons/-1.png", "icons/../1.png", "icons/01.png", "icons/0.png", "icons/11.png?x", "icons/100000000000.png"} {
		if localCatalogIcon(v) != "" {
			t.Fatal("invalid icon")
		}
	}
	if _, err := parseCatalog([]byte{0xff, ':', '1'}, "lines", "test"); err == nil {
		t.Fatal("invalid UTF-8")
	}
	if _, err := parseCatalog(make([]byte, 2*1024*1024+1), "lines", "test"); err == nil {
		t.Fatal("oversized download")
	}
}

func TestCatalogOfflineSeedCount(t *testing.T) {
	seed := filepath.Join("..", "..", "..", "catalog", "seed")
	if _, err := os.Stat(seed); os.IsNotExist(err) {
		t.Skip("standalone engine without bundled seed")
	}
	client := &http.Client{Transport: catalogTestTransport(func(req *http.Request) (*http.Response, error) { return nil, errors.New("offline") })}
	res, err := fetchCatalog(context.Background(), client, t.TempDir(), seed)
	if err != nil || len(res.Apps) != 792 {
		t.Fatal(err, len(res.Apps))
	}
	if _, err = json.Marshal(res); err != nil {
		t.Fatal(err)
	}
}
