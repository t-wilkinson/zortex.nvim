// zortex serve: tabs, for the installed app, which has no browser tabs.
//
// A row of tabs under the top bar, scrolled sideways when it doesn't fit.
// Each tab is a page of the site; following a link changes the tab you're
// on, as in a browser. Swiping the page left or right moves to the next or
// the previous tab; tapping one goes to it, × closes it, + opens the home
// page in a new one, and a link that would open in a new window (the
// attribute list from the editor) opens in a new tab instead.
//
// On in the installed app, off in a browser (it has tabs of its own); the
// footer's "Show tabs" / "Hide tabs" changes that for this device. The tabs
// live in localStorage, with the scroll position of each, so they are
// there again when the app is next opened; which tab a window is on lives
// in sessionStorage, and each history entry records its tab, so Back
// returns to the tab the page was in.
(function () {
  "use strict";
  var header = document.querySelector("header.top");
  var main = document.querySelector("main");
  if (!header || !main) return;
  var base = document.body.dataset.base || "";
  var KEY = "zortex-tabs:" + base; // {tabs: [{id, url, title, scroll}]}
  var ON = "zortex-tabs-on:" + base; // "1" / "0"; unset: on in the installed app
  var CUR = "zortex-tab:" + base; // this window's tab
  var GO = "zortex-tab-go:" + base; // {id, dir}: a tab switch, for the page it lands on

  function get(store, k) { try { return store.getItem(k); } catch (e) { return null; } }
  function put(store, k, v) { try { if (v == null) store.removeItem(k); else store.setItem(k, v); } catch (e) { /* private mode, full */ } }

  var standalone = navigator.standalone === true ||
    ["standalone", "fullscreen", "minimal-ui"].some(function (m) { return window.matchMedia && matchMedia("(display-mode: " + m + ")").matches; });
  var pref = get(localStorage, ON);
  var enabled = pref === null ? standalone : pref === "1";

  var foot = document.querySelector(".site-foot nav");
  if (foot) {
    var toggle = document.createElement("button");
    toggle.type = "button";
    toggle.className = "foot-btn";
    toggle.textContent = enabled ? "Hide tabs" : "Show tabs";
    toggle.title = enabled ? "Turn the tab row off on this device" : "A row of tabs under the top bar; swipe the page to change tabs";
    toggle.addEventListener("click", function () {
      put(localStorage, ON, enabled ? "0" : "1");
      location.reload();
    });
    foot.appendChild(toggle);
  }
  if (!enabled) return;

  // ---- the tabs, as stored ----

  function load() {
    var s = null;
    try { s = JSON.parse(get(localStorage, KEY) || "null"); } catch (e) { /* corrupt: start again */ }
    var tabs = s && Array.isArray(s.tabs) ? s.tabs : [];
    return {
      tabs: tabs.filter(function (t) { return t && typeof t.id === "string" && typeof t.url === "string"; })
    };
  }
  function save(s) { put(localStorage, KEY, JSON.stringify({ tabs: s.tabs })); }
  function find(s, id) {
    for (var i = 0; i < s.tabs.length; i++) if (s.tabs[i].id === id) return i;
    return -1;
  }
  function newId() { return Date.now().toString(36) + Math.random().toString(36).slice(2, 7); }
  function here() { return location.pathname + location.search + location.hash; }
  var site = ((header.querySelector(".brand") || {}).textContent || "").trim();
  function pageTitle() {
    if (location.pathname === base + "/" || location.pathname === base) return "Home";
    var t = document.title, suffix = " · " + site;
    if (site && t.slice(-suffix.length) === suffix) t = t.slice(0, -suffix.length);
    return t || decode(location.pathname.slice(base.length + 1));
  }
  function decode(s) { try { return decodeURIComponent(s); } catch (e) { return s; } }

  var state = { tabs: [] }, active = null;

  // Which tab this page is in: the one its history entry names (Back and
  // Forward), else this window's, else (a new window: the app just opened)
  // a tab already showing this page, else a new tab.
  function attach() {
    state = load();
    var navs = window.performance && performance.getEntriesByType ? performance.getEntriesByType("navigation") : [];
    var hs = history.state && history.state.zTab;
    var id = null;
    if (hs && (attach.restored || (navs[0] && navs[0].type === "back_forward")) && find(state, hs) >= 0) id = hs;
    if (!id) {
      var mine = get(sessionStorage, CUR);
      if (mine && find(state, mine) >= 0) id = mine;
    }
    if (!id) {
      var url = here();
      state.tabs.forEach(function (t) { if (!id && t.url === url) id = t.id; });
    }
    if (!id) {
      id = newId();
      state.tabs.push({ id: id, url: here(), title: "", scroll: 0 });
    }
    active = id;
    var tab = state.tabs[find(state, id)];

    var go = null;
    try { go = JSON.parse(get(sessionStorage, GO) || "null"); } catch (e) { /* ignore */ }
    put(sessionStorage, GO, null);
    var switched = go && go.id === id;
    if (!switched && !attach.restored && tab.url !== here()) tab.scroll = 0; // a new page in this tab
    tab.url = here();
    tab.title = pageTitle();
    save(state);
    put(sessionStorage, CUR, id);
    try {
      var hstate = history.state && typeof history.state === "object" ? history.state : {};
      history.replaceState(Object.assign({}, hstate, { zTab: id }), "");
    } catch (e) { /* ignore */ }

    if (switched) {
      if (tab.scroll && !location.hash) restoreScroll(tab.scroll);
      if (go.dir) enter(go.dir);
    }
  }

  // the window's place in the page of the tab it is on, and the page it
  // shows (a #fragment followed since), kept for when it is shown again
  function remember() {
    var s = load(), i = find(s, active);
    if (i < 0) return;
    s.tabs[i].url = here();
    s.tabs[i].scroll = Math.round(window.scrollY);
    s.tabs[i].title = pageTitle();
    save(s);
  }

  var userMoved = false;
  function restoreScroll(y) {
    window.scrollTo(0, y);
    // again once images and fonts have moved things, unless you've scrolled since
    ["wheel", "touchstart", "keydown"].forEach(function (ev) {
      window.addEventListener(ev, function () { userMoved = true; }, { once: true, passive: true });
    });
    var again = function () { if (!userMoved) window.scrollTo(0, y); };
    if (document.readyState === "complete") setTimeout(again, 0);
    else window.addEventListener("load", again, { once: true });
  }

  // Go to a tab: the page it shows, where you left it.
  function go(id, dir) {
    remember();
    var s = load(), i = find(s, id);
    if (i < 0) return;
    var t = s.tabs[i];
    put(sessionStorage, CUR, id);
    put(sessionStorage, GO, JSON.stringify({ id: id, dir: dir || "" }));
    // a kept scroll position wins over the #fragment it was opened at
    var url = t.scroll ? t.url.split("#")[0] : t.url;
    var target = new URL(url, location.href);
    if (target.pathname + target.search === location.pathname + location.search) {
      // the same page in another tab: changing only the #fragment wouldn't reload it
      try { history.replaceState(null, "", url); } catch (e) { /* ignore */ }
      location.reload();
    } else {
      location.assign(url);
    }
  }

  function open(url) {
    remember();
    var s = load(), t = { id: newId(), url: url, title: "", scroll: 0 };
    var i = find(s, active);
    s.tabs.splice(i < 0 ? s.tabs.length : i + 1, 0, t);
    save(s);
    go(t.id);
  }

  function close(id) {
    var s = load(), i = find(s, id);
    if (i < 0 || s.tabs.length < 2) return;
    s.tabs.splice(i, 1);
    save(s);
    if (id === active) {
      active = null; // nothing to remember of a closed tab
      go(s.tabs[Math.min(i, s.tabs.length - 1)].id, i < s.tabs.length ? "next" : "prev");
      return;
    }
    state = s;
    render();
  }

  // ---- the row of tabs ----

  var bar = document.createElement("nav");
  bar.className = "tabbar";
  bar.setAttribute("aria-label", "Tabs");
  var list = document.createElement("ol");
  list.className = "tabs";
  var add = document.createElement("button");
  add.type = "button";
  add.className = "tab-new";
  add.textContent = "+";
  add.title = "New tab (the home page)";
  add.setAttribute("aria-label", "New tab");
  add.addEventListener("click", function () { open(base + "/"); });
  bar.appendChild(list);
  bar.appendChild(add);
  header.appendChild(bar);
  header.classList.add("has-tabs");

  function render() {
    list.textContent = "";
    state.tabs.forEach(function (t) {
      var li = document.createElement("li"), a = document.createElement("a");
      li.className = "tab";
      li.dataset.id = t.id;
      a.href = t.url;
      a.textContent = t.title || decode(t.url.slice(base.length + 1)) || "Home";
      a.title = a.textContent;
      if (t.id === active) {
        li.classList.add("on");
        a.setAttribute("aria-current", "page");
      }
      a.addEventListener("click", function (e) {
        if (e.button || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return; // a browser tab or window, as asked
        e.preventDefault();
        if (t.id !== active) go(t.id);
      });
      li.appendChild(a);
      if (state.tabs.length > 1) {
        var x = document.createElement("button");
        x.type = "button";
        x.className = "tab-x";
        x.textContent = "×";
        x.title = "Close tab";
        x.setAttribute("aria-label", "Close " + a.textContent);
        x.addEventListener("click", function () { close(t.id); });
        li.appendChild(x);
      }
      list.appendChild(li);
    });
    // the tab you're on, scrolled into the row (not the page: no scrollIntoView)
    var on = list.querySelector(".on");
    if (on) {
      var l = on.offsetLeft, r = l + on.offsetWidth;
      if (l < list.scrollLeft) list.scrollLeft = l - 16;
      else if (r > list.scrollLeft + list.clientWidth) list.scrollLeft = r - list.clientWidth + 16;
    }
  }

  // ---- swiping the page to the next or the previous tab ----

  var reduced = window.matchMedia && matchMedia("(prefers-reduced-motion: reduce)").matches;

  function enter(dir) {
    if (reduced) return;
    document.documentElement.classList.add("tab-swiping"); // no sideways scrollbar meanwhile
    main.classList.add(dir === "prev" ? "tab-enter-prev" : "tab-enter-next");
    main.addEventListener("animationend", function () {
      main.classList.remove("tab-enter-prev", "tab-enter-next");
      document.documentElement.classList.remove("tab-swiping");
    }, { once: true });
  }

  function resetMain() {
    main.style.transition = "";
    main.style.transform = "";
    main.style.opacity = "";
    document.documentElement.classList.remove("tab-swiping");
    list.querySelectorAll(".peek").forEach(function (li) { li.classList.remove("peek"); });
  }

  // Elements whose own sideways scrolling or gestures the swipe leaves alone.
  var SKIP = "input, textarea, select, [contenteditable], header.top, video, audio, iframe, [data-noswipe]";

  // Can el, or an element around it, still scroll the way a finger moving
  // dx would scroll it? Then the finger scrolls that, not the tabs.
  function scrollsSideways(el, dx) {
    for (; el && el !== document.body && el !== document.documentElement; el = el.parentElement) {
      if (el.scrollWidth <= el.clientWidth + 1) continue;
      var ox = getComputedStyle(el).overflowX;
      if (ox !== "auto" && ox !== "scroll") continue;
      if (dx < 0 ? el.scrollLeft + el.clientWidth < el.scrollWidth - 1 : el.scrollLeft > 0) return true;
    }
    return false;
  }

  var sw = null;
  document.addEventListener("touchstart", function (e) {
    sw = null;
    if (e.touches.length !== 1 || state.tabs.length < 2) return;
    if (window.visualViewport && visualViewport.scale > 1.01) return; // zoomed in: the finger pans
    var p = e.touches[0];
    if (p.clientX < 20 || p.clientX > window.innerWidth - 20) return; // the system's back gesture
    if (e.target.closest && e.target.closest(SKIP)) return;
    var sel = window.getSelection && getSelection();
    if (sel && !sel.isCollapsed) return; // moving a selection's handles
    sw = { x: p.clientX, y: p.clientY, target: e.target, dx: 0, on: false, t: Date.now(), v: 0 };
  }, { passive: true });

  document.addEventListener("touchmove", function (e) {
    if (!sw) return;
    if (e.touches.length !== 1) { if (sw.on) snapBack(); sw = null; return; }
    var p = e.touches[0], dx = p.clientX - sw.x, dy = p.clientY - sw.y;
    if (!sw.on) {
      if (Math.abs(dx) < 10 && Math.abs(dy) < 10) return;
      // mostly sideways, and nothing else there scrolls sideways
      if (Math.abs(dx) < Math.abs(dy) * 1.5 || scrollsSideways(sw.target, dx)) { sw = null; return; }
      var i = find(state, active);
      sw.to = state.tabs[i + (dx < 0 ? 1 : -1)] || null;
      sw.dir = dx < 0 ? "next" : "prev";
      sw.from = dx; // start from here, so the page doesn't jump
      sw.on = true;
      document.documentElement.classList.add("tab-swiping");
      if (sw.to) {
        var li = list.querySelector('[data-id="' + sw.to.id + '"]');
        if (li) li.classList.add("peek");
      }
    }
    if (e.cancelable) e.preventDefault(); // the page doesn't scroll up or down meanwhile
    var now = Date.now(), d = dx - sw.from;
    sw.v = 0.7 * ((d - sw.dx) / Math.max(1, now - sw.t)) + 0.3 * sw.v; // px/ms, smoothed
    sw.t = now;
    sw.dx = d;
    var shown = sw.to ? d : d / 4; // no tab that way: it gives a little, then springs back
    main.style.transition = "none";
    main.style.transform = "translateX(" + shown + "px)";
    main.style.opacity = String(1 - 0.5 * Math.min(1, Math.abs(shown) / window.innerWidth));
  }, { passive: false });

  function snapBack() {
    main.style.transition = reduced ? "none" : "transform 0.18s ease-out, opacity 0.18s ease-out";
    main.style.transform = "translateX(0)";
    main.style.opacity = "1";
    setTimeout(function () { if (!(sw && sw.on)) resetMain(); }, reduced ? 0 : 200);
  }

  function release() {
    if (!sw) return;
    var s = sw;
    sw = null;
    if (!s.on) return;
    var far = Math.abs(s.dx) > window.innerWidth * 0.3;
    var flick = Math.abs(s.dx) > 40 && Math.abs(s.v) > 0.45 && (s.v < 0) === (s.dx < 0);
    var wrongWay = (s.dir === "next") !== (s.dx < 0); // came back past the start
    if (!s.to || wrongWay || !(far || flick)) { snapBack(); return; }
    if (reduced) { go(s.to.id, s.dir); return; }
    main.style.transition = "transform 0.16s ease-in, opacity 0.16s ease-in";
    main.style.transform = "translateX(" + (s.dir === "next" ? -1 : 1) * window.innerWidth + "px)";
    main.style.opacity = "0";
    setTimeout(function () { go(s.to.id, s.dir); }, 150);
  }
  document.addEventListener("touchend", release);
  document.addEventListener("touchcancel", function () { if (sw && sw.on) snapBack(); sw = null; });

  // ---- links that would leave the installed app open in a new tab ----

  if (standalone) {
    document.addEventListener("click", function (e) {
      if (e.defaultPrevented || e.button) return;
      var a = e.target.closest && e.target.closest("a[target=_blank]");
      if (!a || a.hasAttribute("download") || a.origin !== location.origin) return;
      if (a.pathname !== base && a.pathname.indexOf(base + "/") !== 0) return;
      e.preventDefault();
      open(a.pathname + a.search + a.hash);
    });
  }

  // ---- keeping the tabs in step ----

  attach();
  render();
  window.addEventListener("pagehide", function () { if (active) remember(); });
  document.addEventListener("visibilitychange", function () { if (document.visibilityState === "hidden" && active) remember(); });
  window.addEventListener("hashchange", function () { if (active) remember(); });
  // Back or Forward to a page kept in memory: it may be another tab's, and
  // other pages have changed the tabs since; a page left by a swipe is still
  // pushed aside
  window.addEventListener("pageshow", function (e) {
    if (!e.persisted) return;
    resetMain();
    attach.restored = true;
    attach();
    attach.restored = false;
    render();
  });
  // another window of the app changed the tabs
  window.addEventListener("storage", function (e) {
    if (e.key !== KEY) return;
    state = load();
    if (find(state, active) < 0) {
      state.tabs.push({ id: active, url: here(), title: pageTitle(), scroll: Math.round(window.scrollY) });
      save(state);
    }
    render();
  });
})();
