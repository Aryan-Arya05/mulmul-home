/* Ask: the sales and stock assistant as a floating button and chat panel.
   One file, served from home.mulmul.co and loaded by every Mulmul app, so the assistant looks and behaves the same everywhere.
   An app calls MulmulAsk.mount({ sb }) once someone is signed in (sb is its Mulmul Threads Supabase client) and
   MulmulAsk.unmount() when they sign out. The button only appears for people who may open the Sales dashboard:
   the sales data gateway makes that decision, not this file. */
(function () {
  'use strict';
  var BOT = 'Ask Mulmul';                                   // the assistant's name, shown on the panel
  var DASH = 'https://idhtjxirqvaensqhozdc.supabase.co/functions/v1/dash';
  var SUGG = ['Which styles should we replenish first, and how many pieces?', 'Which styles are selling faster this week than last week?',
    'Which stores are over-stocked against their sales?', 'What sold through fastest in the last 30 days and is it still available?'];
  var CSS = '.mmask-fab{position:fixed;right:20px;bottom:var(--mmask-b,20px);z-index:900;display:flex;align-items:center;gap:8px;height:52px;padding:0 20px 0 16px;border:0;border-radius:26px;background:var(--accent,#2b3bb8);color:var(--on-accent,#fff);font:inherit;font-weight:650;font-size:15px;cursor:pointer;box-shadow:0 8px 24px rgba(10,12,28,.28)}' +
    '.mmask-fab{touch-action:none;user-select:none;-webkit-user-select:none}.mmask-fab.drag{cursor:grabbing;transition:none}.mmask-fab svg{width:22px;height:22px;pointer-events:none}.mmask-fab[hidden],.mmask-pane[hidden]{display:none}' +
    '.mmask-pane{position:fixed;right:20px;bottom:20px;z-index:901;width:420px;max-width:calc(100vw - 24px);height:min(640px,calc(100vh - 40px));display:flex;flex-direction:column;background:var(--mm-solid,var(--bg,#fff));color:var(--ink,#15182d);border:1px solid var(--line,rgba(21,24,45,.12));border-radius:18px;box-shadow:0 18px 50px rgba(10,12,28,.38);overflow:hidden;font-size:14px;text-align:left}' +
    '.mmask-head{display:flex;align-items:center;gap:10px;padding:12px 12px 12px 16px;border-bottom:1px solid var(--line,rgba(21,24,45,.12))}' +
    '.mmask-head div{flex:1;min-width:0}.mmask-head b{font-size:16px}.mmask-head span{display:block;font-size:12px;color:var(--mute,#4f5468);font-weight:400}' +
    '.mmask-x{border:0;background:none;color:inherit;font-size:18px;line-height:1;width:36px;height:36px;border-radius:10px;cursor:pointer}.mmask-x:hover{background:var(--hover,rgba(21,24,45,.06))}' +
    '.mmask-log{flex:1;overflow-y:auto;padding:14px 16px;display:flex;flex-direction:column;gap:10px}' +
    '.mmask-q{align-self:flex-end;max-width:85%;background:var(--accent,#2b3bb8);color:var(--on-accent,#fff);padding:8px 12px;border-radius:14px 14px 4px 14px}' +
    '.mmask-a{align-self:flex-start;max-width:100%;background:var(--soft,rgba(21,24,45,.05));padding:10px 12px;border-radius:14px 14px 14px 4px;line-height:1.45;overflow-wrap:anywhere}' +
    '.mmask-a p{margin:0 0 6px}.mmask-a p:last-child{margin:0}.mmask-a ul{margin:4px 0 6px;padding-left:18px}' +
    '.mmask-a.wait{color:var(--mute,#4f5468)}.mmask-a.bad{color:var(--bad,#b3261e)}' +
    '.mmask-tw{max-height:220px;overflow:auto;margin-top:8px;border:1px solid var(--line,rgba(21,24,45,.12));border-radius:8px}' +
    '.mmask-a table{font-size:12px;border-collapse:collapse;width:100%}.mmask-a th,.mmask-a td{padding:4px 8px;text-align:left;white-space:nowrap;border-bottom:1px solid var(--line2,rgba(21,24,45,.07))}' +
    '.mmask-sug{display:flex;flex-direction:column;gap:6px}' +
    '.mmask-sug button{text-align:left;background:none;border:1px solid var(--line,rgba(21,24,45,.12));color:inherit;border-radius:10px;padding:8px 10px;font:inherit;font-size:13px;cursor:pointer}.mmask-sug button:hover{background:var(--hover,rgba(21,24,45,.06))}' +
    '.mmask-form{display:flex;gap:8px;padding:10px 12px;border-top:1px solid var(--line,rgba(21,24,45,.12))}' +
    '.mmask-form input{flex:1;min-width:0;background:var(--field,#fff);color:inherit;border:1px solid var(--line,rgba(21,24,45,.12));border-radius:10px;padding:10px 12px;font:inherit;font-size:14px}' +
    '.mmask-form button{border:0;border-radius:10px;background:var(--accent,#2b3bb8);color:var(--on-accent,#fff);font:inherit;font-weight:650;padding:0 16px;cursor:pointer}.mmask-form button:disabled{opacity:.5;cursor:default}' +
    '@media (max-width:860px){.mmask-fab{right:14px;bottom:var(--mmask-bm,var(--mmask-b,20px));height:48px}.mmask-pane{right:0;left:0;bottom:0;width:auto;max-width:none;height:86vh;border-radius:18px 18px 0 0}}' +
    '@media print{.mmask-fab,.mmask-pane{display:none}}';

  var sb = null, hist = [], fab = null, pane = null, busy = false, gen = 0, cfg = {};
  function esc(s) { return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) { return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]; }); }
  function md(t) {                                          // minimal markdown: **bold**, bullets, paragraphs
    var lines = esc(t || '').replace(/\*\*(.+?)\*\*/g, '<b>$1</b>').split('\n'), out = '', li = false;
    lines.forEach(function (l) { var m = l.match(/^\s*[-•*]\s+(.*)/);
      if (m) { if (!li) { out += '<ul>'; li = true; } out += '<li>' + m[1] + '</li>'; }
      else { if (li) { out += '</ul>'; li = false; } if (l.trim()) out += '<p>' + l + '</p>'; } });
    return out + (li ? '</ul>' : '');
  }
  function el(tag, cls, text) { var e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; }
  function token() { return sb.auth.getSession().then(function (r) { var s = r && r.data && r.data.session; if (!s) throw new Error('Sign in again to ask a question.'); return s.access_token; }); }
  function call(body) { return token().then(function (t) { return fetch(cfg.endpoint || DASH, { method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + t }, body: JSON.stringify(body) }); }); }

  /* The button can be dragged anywhere on the screen edge so it never sits on top of what someone is doing.
     On release it snaps to the nearer side; where it was left is remembered on this device. */
  var POS_KEY = 'mm_ask_pos';
  function place(b, pos) {
    var h = b.offsetHeight || 52, y = Math.max(8, Math.min(pos.y, window.innerHeight - h - 8));
    b.style.top = 'auto'; b.style.bottom = y + 'px';
    b.style.left = pos.side === 'l' ? '14px' : 'auto'; b.style.right = pos.side === 'l' ? 'auto' : '14px';
  }
  function draggable(b, onTap) {
    var saved = null, start = null, moved = false;
    try { saved = JSON.parse(localStorage.getItem(POS_KEY) || 'null'); } catch (e) {}
    if (saved && typeof saved.y === 'number') place(b, saved);
    window.addEventListener('resize', function () { if (saved && b.isConnected) place(b, saved); });
    b.addEventListener('pointerdown', function (e) { if (e.button) return; var r = b.getBoundingClientRect(); start = { x: e.clientX, y: e.clientY, dx: e.clientX - r.left, dy: e.clientY - r.top }; moved = false; try { b.setPointerCapture(e.pointerId); } catch (x) {} });
    b.addEventListener('pointermove', function (e) {
      if (!start) return;
      if (!moved && Math.abs(e.clientX - start.x) + Math.abs(e.clientY - start.y) < 8) return;
      moved = true; b.classList.add('drag');
      var w = b.offsetWidth, h = b.offsetHeight;
      b.style.right = 'auto'; b.style.bottom = 'auto';
      b.style.left = Math.max(4, Math.min(e.clientX - start.dx, window.innerWidth - w - 4)) + 'px';
      b.style.top = Math.max(4, Math.min(e.clientY - start.dy, window.innerHeight - h - 4)) + 'px';
    });
    var end = function () {
      if (!start) return; start = null; b.classList.remove('drag');
      if (!moved) return;
      var r = b.getBoundingClientRect();
      saved = { side: r.left + r.width / 2 < window.innerWidth / 2 ? 'l' : 'r', y: Math.round(window.innerHeight - r.bottom) };
      place(b, saved); try { localStorage.setItem(POS_KEY, JSON.stringify(saved)); } catch (x) {}
    };
    b.addEventListener('pointerup', end); b.addEventListener('pointercancel', end);
    b.addEventListener('click', function (e) { if (moved) { moved = false; e.preventDefault(); e.stopPropagation(); return; } onTap(); });
  }
  function show(on) { pane.hidden = !on; fab.hidden = on; if (on) pane.querySelector('input').focus(); }
  function onKey(e) { if (e.key === 'Escape' && pane && !pane.hidden) show(false); }
  function build(o) {
    if (!document.getElementById('mmask-css')) { var st = el('style'); st.id = 'mmask-css'; st.textContent = CSS; document.head.appendChild(st); }
    fab = el('button', 'mmask-fab'); fab.type = 'button'; fab.setAttribute('aria-label', 'Open ' + BOT);
    fab.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12a8 8 0 0 1-8 8H5l-2 2V12a8 8 0 0 1 8-8h2a8 8 0 0 1 8 8z"/><path d="M9 11h6M9 15h4"/></svg>Ask';
    if (o.bottom != null) fab.style.setProperty('--mmask-b', o.bottom + 'px');
    if (o.bottomMobile != null) fab.style.setProperty('--mmask-bm', 'calc(' + o.bottomMobile + 'px + env(safe-area-inset-bottom))');
    pane = el('section', 'mmask-pane'); pane.hidden = true; pane.setAttribute('aria-label', BOT);
    pane.innerHTML = '<div class="mmask-head"><div><b>' + esc(BOT) + '</b><span>' + esc(cfg.sub || 'Mulmul’s own assistant, on live sales and stock') + '</span></div><button type="button" class="mmask-x" aria-label="Close">✕</button></div>' +
      '<div class="mmask-log"><div class="mmask-a">' + esc(cfg.hello || 'Namaste! I’m Mulmul’s own assistant. Ask me about our sales, stock, stores or replenishment. A data answer takes 20 to 60 seconds.') + '</div>' +
      '<div class="mmask-sug">' + (cfg.suggestions || SUGG).map(function (q) { return '<button type="button">' + esc(q) + '</button>'; }).join('') + '</div></div>' +
      '<form class="mmask-form"><input placeholder="Type a question" autocomplete="off" aria-label="Your question"><button>Ask</button></form>';
    document.body.appendChild(fab); document.body.appendChild(pane);
    draggable(fab, function () { show(true); });
    pane.querySelector('.mmask-x').onclick = function () { show(false); };
    pane.querySelector('.mmask-sug').onclick = function (e) { var b = e.target.closest('button'); if (b) { pane.querySelector('input').value = b.textContent; send(); } };
    pane.querySelector('form').onsubmit = function (e) { e.preventDefault(); send(); };
    document.addEventListener('keydown', onKey);
  }
  function send() {
    var inp = pane.querySelector('input'), go = pane.querySelector('form button'), log = pane.querySelector('.mmask-log'), question = inp.value.trim();
    if (!question || busy) return;
    var sug = pane.querySelector('.mmask-sug'); if (sug) sug.remove();
    var q = el('div', 'mmask-q', question), a = el('div', 'mmask-a wait', 'Checking the data…');
    log.appendChild(q); log.appendChild(a); log.scrollTop = log.scrollHeight; inp.value = ''; busy = true; go.disabled = true;
    call(cfg.endpoint ? { question: question, history: hist.slice(-4) } : { op: 'ask', payload: { question: question, history: hist.slice(-4) } }).then(function (r) {
      if (!cfg.endpoint && (r.status === 401 || r.status === 403)) throw new Error('You do not have access to sales data. Ask an admin for Sales access.');
      return r.json();
    }).then(function (d) {
      if (d.error) throw new Error(d.error);
      hist.push({ role: 'user', content: question }, { role: 'assistant', content: d.answer });
      var all = d.rows || [], rows = all.slice(0, 50), cols = rows.length ? Object.keys(rows[0]) : [];
      a.className = 'mmask-a';
      a.innerHTML = md(d.answer) + (rows.length ? '<div class="mmask-tw"><table><thead><tr>' + cols.map(function (c) { return '<th>' + esc(c) + '</th>'; }).join('') + '</tr></thead><tbody>' +
        rows.map(function (x) { return '<tr>' + cols.map(function (c) { var v = x[c]; return '<td>' + esc(typeof v === 'number' ? v.toLocaleString('en-IN', { maximumFractionDigits: 1 }) : v) + '</td>'; }).join('') + '</tr>'; }).join('') +
        '</tbody></table></div>' + (all.length > 50 ? '<p>First 50 of ' + all.length + ' rows.</p>' : '') : '');
    }).catch(function (e) { a.className = 'mmask-a bad'; a.textContent = (e && e.message) || 'Could not get an answer. Try again.'; })
      .then(function () { busy = false; go.disabled = false; if (a.scrollIntoView) a.scrollIntoView({ block: 'start', behavior: 'smooth' }); inp.focus(); });
  }

  function unmount() { gen++; if (fab) fab.remove(); if (pane) pane.remove(); fab = pane = null; hist = []; busy = false; document.removeEventListener('keydown', onKey); }
  /* o.sb: the app's Supabase client. o.allowed: true skips the access check (the app already knows).
     o.bottom / o.bottomMobile: pixels to lift the button above a fixed bar at the bottom of the page.
     An app with its own data can point the same panel at its own assistant: o.endpoint (takes { question, history },
     answers { answer } or { error }), with o.sub, o.hello and o.suggestions for the words shown. */
  function mount(o) {
    o = o || {}; if (!o.sb || fab) return; sb = o.sb; cfg = o; var mine = ++gen;
    var ready = function () { if (mine === gen && !fab) build(o); };
    if (o.allowed === true) return ready();
    call({ op: 'whoami' }).then(function (r) { if (r.ok) ready(); }).catch(function () {});
  }
  window.MulmulAsk = { mount: mount, unmount: unmount, draggable: draggable, name: BOT };
})();
