package web

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync"
)

// Page data: what an HTML page of the notes folder keeps between visits —
// its settings, scores, progress — kept on the server (-data/pagedata/), so
// every browser and device sees the same.
//
// With -html-scripts an HTML page runs sandboxed in an opaque origin: it has
// no localStorage, and its POSTs are refused (htmlScriptsGuard). So the page
// never calls these endpoints itself. It asks the site page that frames it —
// the app view (/app/…) or the file viewer (/f/…) — over postMessage, and
// that page's own script (static/pageframe.js) reads and writes the data
// here. The frame knows which file it shows, so a page only ever reaches its
// own data. See doc/Server.md for the messages a page can send.
//
//	GET  /app/{rel...}            the HTML page full screen, framed (no site chrome)
//	GET  /api/pagedata/{rel...}   {data: {...}} ({} before the first save)
//	POST /api/pagedata/{rel...}   {data: {...}} -> {ok}   (replaces it)

// maxPageData: the most a page may keep.
const maxPageData = 4 << 20

type pageDataStore struct {
	mu  sync.Mutex
	dir string
}

// file: where rel's data is kept (one file per page, its path escaped).
func (p *pageDataStore) file(rel string) string {
	return filepath.Join(p.dir, url.PathEscape(rel)+".json")
}

func (p *pageDataStore) load(rel string) (json.RawMessage, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	raw, err := os.ReadFile(p.file(rel))
	if errors.Is(err, fs.ErrNotExist) {
		return json.RawMessage("{}"), nil
	}
	return raw, err
}

func (p *pageDataStore) save(rel string, data json.RawMessage) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if err := os.MkdirAll(p.dir, 0o750); err != nil {
		return err
	}
	f := p.file(rel)
	tmp := f + ".tmp"
	if err := os.WriteFile(tmp, data, 0o640); err != nil {
		return err
	}
	return os.Rename(tmp, f)
}

// htmlPage: rel names an HTML file of the notes folder.
func (s *Server) htmlPage(r *http.Request) (string, bool) {
	rel, ok := cleanRel(r.PathValue("rel"))
	if !ok || rel == "" {
		return "", false
	}
	_, st, found := s.resolvePath(rel)
	if !found || st.IsDir() {
		return "", false
	}
	return rel, strings.SplitN(mimeOf(rel), ";", 2)[0] == "text/html"
}

// appPage: rel is an HTML page that runs as an app — page scripts are on
// (-html-scripts) and it has a <script> — so the file viewer offers its app
// view beside open, download and source. A page without script (an exported
// document) is just read.
func (s *Server) appPage(rel, mt string) bool {
	if !s.cfg.HTMLScripts || !strings.HasPrefix(mt, "text/html") {
		return false
	}
	abs, _, ok := s.resolvePath(rel)
	if !ok {
		return false
	}
	f, err := os.Open(abs)
	if err != nil {
		return false
	}
	defer f.Close()
	head, _ := io.ReadAll(io.LimitReader(f, 1<<20))
	return bytes.Contains(bytes.ToLower(head), []byte("<script"))
}

// GET /app/{rel...}: an HTML page on its own, the whole window, without the
// site's top bar — for pages that are apps (trainers, tools, games). Its frame
// keeps its data and lets it move to other pages (pageframe.js). Not an HTML
// file: the file viewer.
func (s *Server) handleApp(w http.ResponseWriter, r *http.Request) {
	rel, ok := s.htmlPage(r)
	if !ok {
		if rel == "" {
			http.NotFound(w, r)
			return
		}
		http.Redirect(w, r, s.fileURL(rel), http.StatusFound)
		return
	}
	data := map[string]any{
		"Title":   path.Base(rel),
		"Rel":     rel,
		"Raw":     s.rawURL(rel),
		"Sandbox": s.sandbox(mimeOf(rel)),
		"Base":    s.cfg.Base,
		"Script":  s.assetURL("/static/pageframe.js"),
		"Icon":    s.assetURL("/static/icon.svg"),
	}
	if s.pageData != nil {
		data["DataURL"] = s.url("/api/pagedata/" + escapePath(rel))
	}
	t := s.pages["app"]
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	if err := t.ExecuteTemplate(w, "app.html", data); err != nil {
		s.log.Printf("render app: %v", err)
	}
}

func (s *Server) pageDataOn(w http.ResponseWriter) bool {
	if s.pageData == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "no data directory: start zortex serve with -data to keep page data"})
		return false
	}
	return true
}

// GET /api/pagedata/{rel...}
func (s *Server) apiPageData(w http.ResponseWriter, r *http.Request) {
	if !s.pageDataOn(w) {
		return
	}
	rel, ok := s.htmlPage(r)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "not an HTML page of the notes"})
		return
	}
	raw, err := s.pageData.load(rel)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"data": raw})
}

// POST /api/pagedata/{rel...} {data: {...}}
func (s *Server) apiPageDataSave(w http.ResponseWriter, r *http.Request) {
	if !s.pageDataOn(w) {
		return
	}
	rel, ok := s.htmlPage(r)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "not an HTML page of the notes"})
		return
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, maxPageData+1024))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	var req struct {
		Data json.RawMessage `json:"data"`
	}
	if err := json.Unmarshal(body, &req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "body must be {\"data\": {...}}"})
		return
	}
	var obj map[string]json.RawMessage
	if len(req.Data) == 0 || json.Unmarshal(req.Data, &obj) != nil || obj == nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "data must be a JSON object"})
		return
	}
	if len(req.Data) > maxPageData {
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "page data is limited to 4 MB"})
		return
	}
	if err := s.pageData.save(rel, req.Data); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}
