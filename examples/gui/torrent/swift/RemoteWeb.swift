// Static same-origin assets. No credentials, transfer data, fonts, trackers,
// external requests or JavaScript dependencies are embedded in this shell.
enum RemoteWeb {
    static let html = #"""
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="color-scheme" content="light dark">
  <title>CPS Torrent – Remote</title>
  <link rel="stylesheet" href="/remote.css">
  <script src="/remote.js" defer></script>
</head>
<body>
  <header class="mast">
    <div class="frame bar">
      <svg class="logo" width="38" height="38" viewBox="0 0 40 40" aria-hidden="true">
        <rect width="40" height="40" rx="11" fill="currentColor"/>
        <g fill="#fff">
          <path d="M17 7h6v11h6L20 28 11 18h6z"/>
          <rect x="8" y="30" width="6" height="3" rx="1"/>
          <rect x="17" y="30" width="6" height="3" rx="1" opacity=".8"/>
          <rect x="26" y="30" width="6" height="3" rx="1" opacity=".5"/>
        </g>
      </svg>
      <strong>CPS Torrent</strong><span class="sub">Remote</span>
      <button id="lock" hidden>Lock</button>
    </div>
  </header>
  <main class="frame">
    <section id="gate">
      <h1>Connect to your Mac</h1>
      <p>In CPS Torrent, open <b>Settings → General → Remote control</b> and choose <b>Copy key</b>.</p>
      <form id="unlock" autocomplete="off">
        <label for="key">Session key</label>
        <input id="key" type="password" maxlength="64" required autocomplete="off" spellcheck="false">
        <button class="primary" type="submit">Connect</button>
      </form>
      <p class="note">The key stays in this tab until you lock or reload it.</p>
      <p id="login-error" role="alert"></p>
    </section>
    <section id="library" hidden>
      <section class="network" aria-label="Transfer activity">
        <div class="rates">
          <div class="down">↓ Download<strong id="down">—</strong></div>
          <div class="up">↑ Upload<strong id="up">—</strong></div>
        </div>
        <div class="history">
          <canvas id="graph" role="img" aria-label="Recent download and upload rates"></canvas>
          <small id="live"></small>
        </div>
      </section>
      <div class="titlebar">
        <h1>Transfers <span id="total"></span></h1>
        <button class="primary" id="show-add" aria-expanded="false" aria-controls="add">+ Add magnet</button>
      </div>
      <form id="add" hidden autocomplete="off">
        <label for="magnet">Magnet link</label>
        <textarea id="magnet" placeholder="magnet:?xt=…" maxlength="8192" required spellcheck="false" rows="2"></textarea>
        <div class="actions">
          <label><input id="paused" type="checkbox" checked> Start paused</label>
          <button type="button" id="cancel-add">Cancel</button>
          <button type="submit" class="primary">Add to Mac</button>
        </div>
        <small>Uses the download folder saved on your Mac.</small>
      </form>
      <div class="tools">
        <input id="search" type="search" placeholder="Search transfers" aria-label="Search transfer names" autocomplete="off" maxlength="80">
        <select id="state" aria-label="Filter by status">
          <option value="">All states</option>
          <option value="downloading">Downloading</option><option value="seeding">Seeding</option>
          <option value="queued">Queued</option><option value="paused">Paused</option>
          <option value="checking">Checking</option><option value="waiting">Waiting for drive</option>
          <option value="selected">Selection complete</option><option value="idle">No files selected</option>
          <option value="moving">Moving</option><option value="error">Error</option>
        </select>
        <button id="refresh" aria-label="Refresh transfers" title="Refresh transfers">↻</button>
      </div>
      <p id="notice" role="status"></p>
      <div class="titles grid" aria-hidden="true">
        <span>Queue</span><span>Transfer</span><span>Rates</span><span>Priority</span><span>Action</span>
      </div>
      <ol id="rows" aria-label="Transfers in queue order"></ol>
      <p id="empty" hidden></p>
      <nav class="pages" aria-label="Transfer pages">
        <span id="range"></span><button id="prev">Previous</button><button id="next">Next</button>
      </nav>
    </section>
  </main>
  <template id="row">
    <li class="grid">
      <div class="position">
        <button class="earlier" title="Move up in queue">↑</button><span></span>
        <button class="later" title="Move down in queue">↓</button>
      </div>
      <div class="info">
        <b dir="auto"></b>
        <progress value="0" max="1"></progress>
        <div class="details"><span class="status"></span><span class="size"></span></div>
      </div>
      <div class="speed"><span class="down"></span><span class="up"></span></div>
      <select class="priority">
        <option value="first">Finish first</option><option value="normal">Normal</option>
        <option value="background">Background</option>
      </select>
      <button class="toggle"></button>
    </li>
  </template>
</body>
</html>
"""#

    static let css = #"""
:root {
  color-scheme: light;
  --field:#fff; --paper:#f5f8fc; --ink:#142640; --muted:#52657e; --rule:#d8e1ec;
  --blue:#145cc5; --down:#0e756c; --up:#6651ba; --tint:#e7f0ff; --alert:#aa381f;
  font:15px/1.45 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;
  color:var(--ink); background:var(--paper); font-variant-numeric:tabular-nums;
}
@media (prefers-color-scheme:dark) {
  :root {color-scheme:dark;--field:#1b2c42;--paper:#0e1b2d;--ink:#f0f6ff;--muted:#b3c5db;
    --rule:#304860;--blue:#85bbff;--down:#65dac7;--up:#c8b6ff;--tint:#203a59;--alert:#ffab97}
}
* {box-sizing:border-box}
[hidden] {display:none!important}
body,h1,p,ol {margin:0}
.frame {margin:auto; width:min(1080px,93%)}
.mast {background:var(--field);border-bottom:1px solid var(--rule)}
.bar,.actions,.tools,.pages,.details,.titlebar,.network,.rates {display:flex;align-items:center}
.bar {height:72px;gap:12px}
.bar strong,h1,.rates strong {font-family:ui-rounded,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}
.bar strong {letter-spacing:-.6px;font-size:21px}
.logo {color:#185aba}
.sub,#total {color:var(--muted);font-weight:500}
.sub {border-left:1px solid var(--rule);padding-left:12px}
#lock,#cancel-add,#prev {margin-left:auto}
h1 {font-size:clamp(23px,3vw,30px);letter-spacing:-.7px;line-height:1.15}
#gate {margin:clamp(44px,13vh,120px) auto;width:min(410px,95%)}
#gate p {margin:16px 0;color:var(--muted)}
#gate form {display:grid;gap:12px;margin:26px 0 6px}
#gate input,#gate button {height:46px}
label {font-weight:600}
input,textarea,button,select {font:inherit;color:inherit;min-width:0;background:var(--field);
  border:1px solid var(--rule);border-radius:8px;padding:8px 11px}
input[type=checkbox] {width:17px;height:17px;vertical-align:-3px;accent-color:var(--blue)}
button,select {font-size:14px;cursor:pointer;font-weight:550;min-height:38px}
button:hover:not(:disabled),select:hover:not(:disabled) {border-color:var(--blue)}
button:disabled,select:disabled {opacity:.55;cursor:default}
.primary {background:#155bc0;border-color:#155bc0;color:white}
.primary:hover:not(:disabled) {background:#104da6}
:focus-visible {outline:3px solid var(--blue);outline-offset:3px}
#gate #login-error,.error {color:var(--alert)}
.note,small,.titles,.details,.pages,.position {color:var(--muted);font-size:13px}
.network {gap:5%;padding:24px 0 21px;border-bottom:1px solid var(--rule)}
.rates {gap:40px;line-height:1.6;font-weight:550}
.rates strong {color:var(--ink);display:block;min-width:148px;font-size:23px;letter-spacing:-.5px}
.down {color:var(--down)}
.up {color:var(--up)}
.history {flex:1;min-width:0}
#graph {display:block;width:100%;height:62px}
#live {display:block;text-align:right;font-size:12px}
.titlebar {justify-content:space-between;margin:28px 0 18px}
#total {font-size:.77em}
#add {padding:16px 20px;margin-bottom:18px;border-radius:12px;background:var(--tint)}
textarea {display:block;width:100%;resize:vertical;margin:9px 0}
.actions,.tools,.pages {gap:8px}
.actions {flex-wrap:wrap;font-size:14px}
#search {flex:1;min-height:40px}
#state {width:min(190px,42%);min-height:40px}
#refresh {width:42px;font-size:22px;line-height:1}
#notice:not(:empty) {padding:10px 0 0}
.grid {display:grid;align-items:center;gap:18px;grid-template-columns:114px minmax(0,1fr) 124px 143px 94px}
.position {display:flex;align-items:center;justify-content:space-between;gap:4px}
.position button {font-size:17px;width:32px;min-height:32px;padding:2px}
.titles {margin:18px 0 8px;padding:0 16px}
#rows {padding:0;list-style:none;background:var(--field);border-radius:12px}
#rows li {padding:18px 16px;border-bottom:1px solid var(--rule)}
#rows li:last-child {border-bottom:0}
.info b {display:block;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
progress {display:block;width:100%;height:7px;appearance:none;margin:9px 0;border:none;
  background:var(--rule);border-radius:3px;overflow:hidden;accent-color:var(--blue)}
progress::-webkit-progress-bar {background:var(--rule)}
progress::-webkit-progress-value {background:var(--fill,var(--blue))}
progress::-moz-progress-bar {background:var(--fill,var(--blue))}
li[data-state=seeding],li[data-state=selected] {--fill:var(--down)}
li[data-state=paused] {--fill:var(--muted)}
li[data-state=error] {--fill:var(--alert)}
.details {justify-content:space-between;gap:6px;flex-wrap:wrap;line-height:1.25}
.speed {display:grid;gap:6px;font-weight:550;font-size:14px}
#empty {padding:36px 0;color:var(--muted);text-align:center}
.pages {padding:16px 0 32px}
@media(max-width:820px) {
  .grid {grid-template-columns:minmax(0,1fr) 144px 96px;gap:12px}
  .titles {display:none}
  .position {grid-column:1;grid-row:3;max-width:140px}
  .position button {width:40px;min-height:40px}
  .speed {display:flex;grid-column:1/-1;grid-row:2;gap:14px;flex-wrap:wrap}
  .info {grid-row:1}
  #rows {margin-top:16px}
  .info {grid-column:1/-1}

  .rates {gap:18px}
  .rates strong {font-size:19px;min-width:122px}
  .network {gap:3%}
}
@media(max-width:550px) {
  .bar {height:60px;gap:9px}
  .bar strong {font-size:18px}
  .sub {font-size:13px;padding-left:9px}
  .logo {width:31px;height:31px}
  .network {display:block;padding:16px 0 12px}
  .rates {justify-content:space-between;font-size:13px}
  .rates strong {font-size:20px}
  #graph {height:46px;margin:8px 0 3px}
  .titlebar {margin:20px 0 14px}
  input,textarea,select {font-size:16px;min-height:44px}
  button {min-height:44px}
  #search {min-height:44px}
  .grid {grid-template-columns:minmax(0,1fr) 93px}
  .position {grid-column:1/-1}
  .priority {grid-column:1;grid-row:4}
  .toggle {grid-column:2;grid-row:4}
  .position button {width:44px;min-height:44px}
  #rows li {padding:16px 12px}
  .pages {flex-wrap:wrap}
  #range {width:100%}
  #add {padding:12px}
  .actions label {width:100%}
  #add small {display:block;margin-top:8px}
}
"""#

    static let javascript = #"""
(() => {
  'use strict';
  const by = id => document.getElementById(id);
  const rows = new Map(), history = [];
  const statuses = new Map(Array.from(by('state').options, o => [o.value, o.textContent]));
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB'];
  const formatter = new Intl.NumberFormat(undefined, {maximumFractionDigits: 1});
  let key = '', offset = 0, page = null, timer, request, sending = false;
  const limit = 50;

  function bytes(n) {
    let v = Math.max(0, n), i = 0;
    while (v >= 1024 && i < units.length - 1) { v /= 1024; ++i; }
    return formatter.format(v) + ' ' + units[i];
  }

  function notice(text, error = false) {
    by('notice').textContent = text;
    by('notice').classList.toggle('error', error);
  }

  function cancel() {
    clearTimeout(timer);
    if (request) request.abort();
    request = null;
  }

  function disconnect(message = '') {
    cancel();
    key = '';
    page = null;
    sending = false;
    offset = 0;
    rows.clear();
    history.length = 0;
    by('rows').replaceChildren();
    by('graph').width = 0;
    for (const id of ['total','live','down','up','range']) by(id).textContent = '';
    by('gate').hidden = false;
    by('lock').hidden = by('library').hidden = true;
    by('unlock').reset();
    by('unlock').querySelector('button').disabled = false;
    by('search').value = by('state').value = '';
    showAdd(false);
    notice('');
    by('login-error').textContent = message;
    by('key').focus();
  }

  async function api(path, payload) {
    cancel();
    const current = request = new AbortController();
    const deadline = setTimeout(() => current.abort(), 9000);
    const headers = {Authorization: 'Bearer ' + key};
    const options = {headers, signal: current.signal, cache: 'no-store', credentials: 'omit',
                     redirect: 'error', mode: 'same-origin'};
    if (payload) {
      options.method = 'POST';
      headers['Content-Type'] = 'application/json';
      options.body = JSON.stringify(payload);
    }
    try {
      const response = await fetch('/api/v1/' + path, options);
      const data = await response.json();
      if (request !== current) return null;
      if (response.status === 401) {
        disconnect('The key is invalid or expired. Copy the current key from your Mac.');
        return null;
      }
      if (!response.ok) return {error: data.error || 'The Mac could not complete this request.'};
      return data;
    } catch {
      return request === current ? {error: 'No response. Check Remote control on the Mac.'} : null;
    } finally {
      clearTimeout(deadline);
      if (request === current) request = null;
    }
  }

  function draw() {
    const canvas = by('graph'), ctx = canvas.getContext('2d');
    const w = canvas.clientWidth, h = canvas.clientHeight;
    if (!ctx || !w || h <= 8) return;
    const scale = Math.min(3, window.devicePixelRatio || 1);
    canvas.width = w * scale; canvas.height = h * scale;
    ctx.scale(scale, scale);
    const color = x => getComputedStyle(canvas).getPropertyValue('--' + x);
    const now = performance.now(), span = 60000;
    while (history.length && (history[0].at < now - span || history.length > 100)) history.shift();
    const peak = Math.max(1024, ...history.map(p => Math.max(p.down, p.up)));
    ctx.strokeStyle = color('rule');
    ctx.lineWidth = 1;
    for (let y = h - 4; y > 0; y -= (h - 8) / 2) {
      ctx.beginPath(); ctx.moveTo(0, y); ctx.lineTo(w, y); ctx.stroke();
    }
    for (const stream of ['up', 'down']) {
      ctx.strokeStyle = ctx.fillStyle = color(stream);
      ctx.lineWidth = 2;
      ctx.beginPath();
      let previous = 0;
      for (const point of history) {
        const x = w - 3 - (now - point.at) / span * (w - 6);
        const y = h - 4 - point[stream] / peak * (h - 8);
        if (!previous || point.at - previous > 6000) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
        previous = point.at;
        if (point === history[history.length - 1]) ctx.fillRect(x - 2, y - 2, 4, 4);
      }
      ctx.stroke();
    }
  }

  function row(item) {
    if (!rows.has(item.id)) {
      const li = by('row').content.firstElementChild.cloneNode(true);
      const toggle = li.querySelector('.toggle'), priority = li.querySelector('select');
      const id = item.id;
      for (const move of li.querySelectorAll('.position button')) {
        move.addEventListener('click', () => command({action:'before', id, before:Number(move.dataset.before)}));
      }
      toggle.addEventListener('click', () => command({action: toggle.dataset.action, id}));
      priority.addEventListener('change', () => {
        const value = priority.value;
        priority.value = priority.dataset.current;
        command({action:'priority', priority:value, id});
      });
      rows.set(id, li);
    }
    const li = rows.get(item.id), el = s => li.querySelector(s);
    li.dataset.state = item.state;
    const name = item.name || 'Unnamed transfer';
    el('b').textContent = name;
    el('b').title = name;
    el('.position span').textContent = String(item.position + 1);
    for (const [selector, target, verb] of [['.earlier', item.earlierBefore, 'up'], ['.later', item.laterBefore, 'down']]) {
      const move = el(selector);
      move.disabled = !item.canQueue || target == null;
      move.dataset.before = target ?? '';
      move.setAttribute('aria-label', 'Move ' + name + ' ' + verb + ' in the queue');
    }
    el('.position').title = page.matching < page.total ? 'Clear filters to change the queue order.' : '';
    const progress = el('progress');
    progress.value = item.progress;
    progress.setAttribute('aria-label', item.progressKind + ' progress for ' + name);
    const pct = item.progress >= 1 ? '100' : formatter.format(Math.min(99.9, item.progress * 100));
    const label = statuses.get(item.state) || item.state;
    const scope = item.progressKind === 'Transfer' ? '' : item.progressKind + ' ';
    el('.status').textContent = label + ' · ' + scope + pct + '%';
    el('.size').textContent = (item.bytes ? bytes(item.bytes) + ' · ' : '') +
      item.peers + (item.peers === 1 ? ' peer' : ' peers');
    el('.down').textContent = '↓ ' + bytes(item.downloadRate) + '/s';
    el('.up').textContent = '↑ ' + bytes(item.uploadRate) + '/s';
    const priority = el('select');
    if (priority.dataset.current !== item.priority) {
      priority.value = priority.dataset.current = item.priority;
    }
    priority.disabled = !item.canQueue;
    priority.setAttribute('aria-label', 'Queue priority for ' + name);
    const toggle = el('.toggle');
    toggle.dataset.action = item.canResume ? 'resume' : 'pause';
    toggle.textContent = item.canResume ? (item.state === 'paused' ? 'Resume' : 'Retry') : 'Pause';
    toggle.disabled = !item.canResume && !item.canPause;
    toggle.setAttribute('aria-label', toggle.textContent + ' ' + name);
    return li;
  }

  function render(data) {
    page = data;
    by('gate').hidden = true;
    by('library').hidden = by('lock').hidden = false;
    by('total').textContent = String(data.total);
    by('down').textContent = bytes(data.downloadRate) + '/s';
    by('up').textContent = bytes(data.uploadRate) + '/s';
    const now = performance.now();
    if (history.length && now - history[history.length - 1].at < 750) history.pop();
    history.push({at:now, down:data.downloadRate, up:data.uploadRate});
    draw();
    by('live').textContent = 'Last minute · Updated ' + new Date().toLocaleTimeString();
    const list = by('rows'), visible = new Set(data.items.map(t => t.id));
    for (const [id, li] of rows) {
      if (!visible.has(id)) { li.remove(); rows.delete(id); }
    }
    data.items.forEach((item, i) => {
      const li = row(item);
      if (list.children[i] !== li) list.insertBefore(li, list.children[i] || null);
    });
    by('empty').hidden = !!data.items.length;
    by('empty').textContent = data.total ? 'No matching transfers. Try a different name or state.' :
      'No transfers yet. Add a magnet to get started.';
    by('range').textContent = data.matching ?
      (offset + 1) + '–' + (offset + data.items.length) + ' of ' + data.matching : '';
    by('prev').disabled = offset === 0;
    by('next').disabled = offset + data.items.length >= data.matching;
  }

  function later(delay) {
    clearTimeout(timer);
    if (key && !document.hidden && !sending) timer = setTimeout(refresh, delay);
  }

  async function refresh() {
    if (!key || document.hidden || sending) return;
    const q = encodeURIComponent(by('search').value.trim());
    const state = encodeURIComponent(by('state').value);
    const data = await api('transfers?offset=' + offset + '&limit=' + limit + '&q=' + q + '&state=' + state);
    if (!data || !key) return;
    if (data.error) {
      if (!page) { disconnect(data.error); return; }
      by('live').textContent = 'Disconnected · Retrying';
      notice(data.error, true);
      later(5000);
      return;
    }
    if (offset > 0 && offset >= data.matching) {
      offset = Math.max(0, offset - limit);
      later(0);
      return;
    }
    if (!page) by('login-error').textContent = '';
    if (by('live').textContent.startsWith('Disconnected')) notice('');
    render(data);
    later(2000);
  }

  function showAdd(open) {
    by('add').hidden = !open;
    by('show-add').setAttribute('aria-expanded', String(open));
    if (open) by('magnet').focus();
    else by('add').reset();
  }

  async function command(payload) {
    if (sending || !key) return;
    sending = true;
    notice('Sending…');
    by('library').setAttribute('aria-busy', 'true');
    const result = await api('commands', payload);
    by('library').removeAttribute('aria-busy');
    if (!result || !key) return;
    sending = false;
    notice(result.error || result.message, !!result.error);
    if (!result.error && payload.action === 'add') {
      showAdd(false);
      by('show-add').focus();
    }
    refresh();
  }

  by('unlock').addEventListener('submit', event => {
    event.preventDefault();
    key = by('key').value.trim();
    by('key').value = '';
    if (!key) { disconnect('Paste a session key to continue.'); return; }
    by('unlock').querySelector('button').disabled = true;
    by('login-error').textContent = 'Connecting…';
    refresh();
  });
  by('lock').addEventListener('click', () => disconnect());
  by('show-add').addEventListener('click', () => showAdd(by('add').hidden));
  by('cancel-add').addEventListener('click', () => { showAdd(false); by('show-add').focus(); });
  by('add').addEventListener('submit', event => {
    event.preventDefault();
    command({action:'add', magnet:by('magnet').value.trim(), paused:by('paused').checked});
  });
  function filter() {
    offset = 0;
    if (!sending) { cancel(); later(220); }
  }
  by('search').addEventListener('input', filter);
  by('state').addEventListener('change', filter);
  by('refresh').addEventListener('click', refresh);
  by('prev').addEventListener('click', () => { offset = Math.max(0, offset - limit); refresh(); });
  by('next').addEventListener('click', () => { offset += limit; refresh(); });
  document.addEventListener('visibilitychange', () => document.hidden ? clearTimeout(timer) : refresh());
  window.addEventListener('pagehide', () => disconnect());
  window.addEventListener('resize', draw);
  window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', draw);
  by('key').focus();
})();
"""#
}
