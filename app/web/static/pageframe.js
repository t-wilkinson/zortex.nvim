// pageframe.js — the site's side of an HTML page of the notes, framed by the
// app view (/app/…) or the file viewer (/f/…).
//
// With -html-scripts the page runs sandboxed in an opaque origin: it has no
// localStorage and can't POST to this site. It asks this script, over
// postMessage, for the few things it may do. Messages carry zortex: 1; a
// request with an id gets its answer with re: <id>.
//
//   page → frame                              frame → page
//   {type:'hello'}                            {type:'hello', features:[…], storage: bool}
//   {type:'storage.get'}                      {type:'storage.value', data:{…}} | {type:'error'}
//   {type:'storage.set', data:{…}}            {type:'storage.saved'} | {type:'error'}
//   {type:'navigate', href}                   (goes there: a page of this site, relative to
//                                              the page; an HTML page opens the same way)
//   {type:'location', hash}                   (app view: the #fragment in the address bar)
//   {type:'title', title}                     (app view: the window's title)
//   {type:'midi.connect'}                     {type:'midi.state', inputs:[names]}, then
//                                              {type:'midi.message', data:[…], time} (epoch ms)
//   {type:'download', name, mime, text}       (saves the text as a file)
//
// Only the framed page is listened to, and storage reaches only that page's
// own data (/api/pagedata/<the file>, pagedata.go). If the frame moves to
// another document by itself, storage stops: the data isn't that one's.
(function () {
  'use strict';
  var frame = document.querySelector('iframe[data-pageframe]');
  if (!frame) return;
  var full = frame.hasAttribute('data-full');
  var src = frame.getAttribute('data-src');
  var dataURL = frame.getAttribute('data-pagedata');
  var base = frame.getAttribute('data-base') || '';
  var loads = 0;
  frame.addEventListener('load', function () {
    loads++;
    if (full) try { frame.focus(); } catch (e) {}
  });
  if (full) {
    // the address's #fragment goes to the page (deep links like #chords),
    // and so does a new one typed or followed later (no reload)
    frame.src = src + (location.hash || '');
    window.addEventListener('hashchange', function () { frame.src = src + (location.hash || '#'); });
  }

  function post(msg) {
    msg.zortex = 1;
    // an opaque origin can't be named as a target: '*' (the page's own data only)
    frame.contentWindow.postMessage(msg, '*');
  }

  function features() {
    var f = ['navigate', 'download'];
    if (dataURL) f.push('storage');
    if (navigator.requestMIDIAccess) f.push('midi');
    if (full) f.push('location', 'title');
    return f;
  }

  function storageOK() { return dataURL && loads <= 1; }

  function getData(reply) {
    if (!storageOK()) return reply({ type: 'error', error: 'no storage here' });
    fetch(dataURL, { credentials: 'same-origin', cache: 'no-store' })
      .then(function (r) { return r.json().then(function (j) { if (!r.ok) throw new Error(j.error || r.status); return j; }); })
      .then(function (j) { reply({ type: 'storage.value', data: j.data || {} }); })
      .catch(function (err) { reply({ type: 'error', error: String(err.message || err) }); });
  }

  function setData(data, reply) {
    if (!storageOK()) return reply({ type: 'error', error: 'no storage here' });
    if (!data || typeof data !== 'object' || Array.isArray(data)) return reply({ type: 'error', error: 'data must be an object' });
    var body = JSON.stringify({ data: data });
    fetch(dataURL, {
      method: 'POST', credentials: 'same-origin', headers: { 'Content-Type': 'application/json' }, body: body,
      keepalive: body.length < 60000 // still sent when the page is closing
    })
      .then(function (r) { return r.json().then(function (j) { if (!r.ok) throw new Error(j.error || r.status); }); })
      .then(function () { reply({ type: 'storage.saved' }); })
      .catch(function (err) { reply({ type: 'error', error: String(err.message || err) }); });
  }

  function navigate(href) {
    var u;
    try { u = new URL(String(href), new URL(src, location.href)); } catch (e) { return; }
    if (u.origin !== location.origin || u.protocol.indexOf('http') !== 0) return; // this site only
    var raw = base + '/raw/';
    if (u.pathname.indexOf(raw) === 0 && /\.html?$/i.test(u.pathname)) {
      u = new URL(base + (full ? '/app/' : '/f/') + u.pathname.slice(raw.length) + u.search + u.hash, location.href);
    }
    location.assign(u.href);
  }

  var midiAccess = null;
  function bindMidi() {
    var names = [];
    midiAccess.inputs.forEach(function (input) {
      names.push(input.name);
      input.onmidimessage = function (e) {
        post({ type: 'midi.message', data: Array.prototype.slice.call(e.data), time: performance.timeOrigin + e.timeStamp });
      };
    });
    return names;
  }
  function connectMidi(reply) {
    if (!navigator.requestMIDIAccess) return reply({ type: 'error', error: 'Web MIDI is not available in this browser' });
    if (midiAccess) return reply({ type: 'midi.state', inputs: bindMidi() });
    navigator.requestMIDIAccess().then(function (acc) {
      midiAccess = acc;
      reply({ type: 'midi.state', inputs: bindMidi() });
      acc.onstatechange = function () { post({ type: 'midi.state', inputs: bindMidi() }); };
    }, function () { reply({ type: 'error', error: 'MIDI access was refused' }); });
  }

  function download(m) {
    var a = document.createElement('a');
    a.href = URL.createObjectURL(new Blob([String(m.text == null ? '' : m.text)], { type: String(m.mime || 'text/plain') }));
    a.download = String(m.name || 'download.txt').replace(/[\\/:*?"<>|]/g, '_').slice(0, 120);
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(function () { URL.revokeObjectURL(a.href); }, 5000);
  }

  window.addEventListener('message', function (e) {
    if (e.source !== frame.contentWindow) return;
    var m = e.data;
    if (!m || m.zortex !== 1 || typeof m.type !== 'string') return;
    var reply = function (out) { if (m.id != null) out.re = m.id; post(out); };
    switch (m.type) {
      case 'hello': reply({ type: 'hello', features: features(), storage: !!storageOK() }); break;
      case 'storage.get': getData(reply); break;
      case 'storage.set': setData(m.data, reply); break;
      case 'navigate': navigate(m.href); break;
      case 'location':
        if (full && typeof m.hash === 'string' && m.hash.length < 500) {
          var h = m.hash === '' || m.hash.charAt(0) === '#' ? m.hash : '#' + m.hash;
          try { history.replaceState(null, '', location.pathname + location.search + h); } catch (err) {}
        }
        break;
      case 'title': if (full && m.title) document.title = String(m.title).slice(0, 120); break;
      case 'midi.connect': connectMidi(reply); break;
      case 'download': download(m); break;
    }
  });
})();
