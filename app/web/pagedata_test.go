package web

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// An HTML page keeps its data on the server through its frame: the app view
// and the file viewer frame it with pageframe.js, which reads and writes
// /api/pagedata/<the file>. The page itself still can't POST (Origin: null).
func TestPageData(t *testing.T) {
	s, dir, _, _ := newStateServer(t, "")
	s.cfg.HTMLScripts = true
	ts := httptest.NewServer(s.Handler())
	t.Cleanup(ts.Close)

	// the app view: the page full screen in a sandboxed frame, with its data's address
	expect(t, ts, "/app/z/docs/page.html", 200, `data-pageframe data-full data-src="/raw/z/docs/page.html"`,
		`data-pagedata="/api/pagedata/z/docs/page.html"`, `sandbox="allow-scripts"`, `/static/pageframe.js?v=`)
	// the file viewer frames it the same way
	expect(t, ts, "/f/z/docs/page.html", 200, `data-pageframe data-src="/raw/z/docs/page.html" data-pagedata="/api/pagedata/z/docs/page.html"`, `/static/pageframe.js?v=`)
	// the file viewer links to the app view of a page with script…
	expect(t, ts, "/f/z/docs/page.html", 200, `<a href="/app/z/docs/page.html" title="Open it on its own, the whole window; it keeps its settings">apps</a>`)
	expect(t, ts, "/f/z/docs/page.html?source=1", 200, `>apps</a>`)
	// …not of one without (a document to read)
	if err := os.WriteFile(filepath.Join(dir, "z", "docs", "static.html"), []byte("<h1>Notes</h1><p>no script</p>"), 0o644); err != nil {
		t.Fatal(err)
	}
	if body := expect(t, ts, "/f/z/docs/static.html", 200, `<iframe`); strings.Contains(body, ">apps</a>") {
		t.Error("apps link for a page without script")
	}
	// not HTML: the file viewer; nothing there: not found
	if code, h, _ := get(t, ts, "/app/z/docs/notes.txt"); code != http.StatusFound || h.Get("Location") != "/f/z/docs/notes.txt" {
		t.Errorf("app view of a text file: %d %s", code, h.Get("Location"))
	}
	expect(t, ts, "/app/z/docs/nope.html", 404)
	expect(t, ts, "/app/.z/state.json", 404)

	// nothing kept yet
	expect(t, ts, "/api/pagedata/z/docs/page.html", 200, `{"data":{}}`)
	// the frame (the site's own page) saves it
	data := map[string]any{"data": map[string]any{"settings": map[string]any{"bpm": 72}, "stats": []int{1, 2, 3}}}
	raw, _ := json.Marshal(data)
	if code, out := post(t, ts, "/api/pagedata/z/docs/page.html", string(raw), map[string]string{"Origin": ts.URL}); code != 200 || out["ok"] != true {
		t.Fatalf("save: %d %v", code, out)
	}
	expect(t, ts, "/api/pagedata/z/docs/page.html", 200, `"settings":{"bpm":72}`, `"stats":[1,2,3]`)
	if _, err := os.Stat(filepath.Join(s.cfg.DataDir, "pagedata", "z%2Fdocs%2Fpage.html.json")); err != nil {
		t.Errorf("not kept in -data/pagedata: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, ".z", "pagedata")); err == nil {
		t.Error("page data written into the notes folder")
	}
	// the sandboxed page itself still can't POST
	if code, _ := post(t, ts, "/api/pagedata/z/docs/page.html", string(raw), map[string]string{"Origin": "null"}); code != http.StatusForbidden {
		t.Errorf("POST from the sandboxed page: %d", code)
	}
	// only HTML pages of the notes, only JSON objects
	for path, body := range map[string]string{
		"/api/pagedata/z/docs/notes.txt":  `{"data":{}}`,
		"/api/pagedata/z/docs/nope.html":  `{"data":{}}`,
		"/api/pagedata/../outside.html":   `{"data":{}}`,
		"/api/pagedata/z/docs/page.html?": `{"data":[1]}`,
		"/api/pagedata/z/docs/page.html":  `not json`,
	} {
		if code, _ := post(t, ts, path, body, map[string]string{"Origin": ts.URL}); code < 400 {
			t.Errorf("%s %s: %d", path, body, code)
		}
	}
	big := `{"data":{"x":"` + strings.Repeat("a", maxPageData) + `"}}`
	if code, _ := post(t, ts, "/api/pagedata/z/docs/page.html", big, map[string]string{"Origin": ts.URL}); code != http.StatusRequestEntityTooLarge && code != http.StatusBadRequest {
		t.Errorf("over the limit: %d", code)
	}
	// unchanged by the refused saves
	expect(t, ts, "/api/pagedata/z/docs/page.html", 200, `"settings":{"bpm":72}`)
}

// Without -data there is nowhere to keep it: the frame has no data address
// and the endpoints say so.
func TestPageDataWithoutDataDir(t *testing.T) {
	_, _, ts := newTestServer(t, "")
	body := expect(t, ts, "/app/z/docs/page.html", 200, `data-pageframe`)
	if strings.Contains(body, "data-pagedata") {
		t.Error("data address without -data")
	}
	// scripts don't run here (no -html-scripts): not an app
	if body := expect(t, ts, "/f/z/docs/page.html", 200, `<iframe`); strings.Contains(body, ">apps</a>") {
		t.Error("apps link without -html-scripts")
	}
	expect(t, ts, "/api/pagedata/z/docs/page.html", http.StatusServiceUnavailable, "-data")
}
