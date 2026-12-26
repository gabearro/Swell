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
  <title>Swell – Remote</title>
  <link rel="stylesheet" href="/remote.css">
  <script src="/remote.js" defer></script>
</head>
<body>
  <header class="mast">
    <div class="frame bar">
      <svg class="logo" width="30" height="30" viewBox="0 0 40 40" aria-hidden="true">
        <defs>
          <linearGradient id="silver" x2="95%" y2="30%">
            <stop stop-color="#b6b6bc"/><stop offset=".35" stop-color="#fff"/>
            <stop offset=".64" stop-color="#c1c1c4"/><stop offset="1" stop-color="#f6f6f8"/>
          </linearGradient>
        </defs>
        <rect width="40" height="40" rx="11" fill="#222228"/>
        <path fill="#aaaab0" d="M20 18Q31 13 32.7 20.2C36 17 34 12 29 12H24Z"/>
        <path fill="url(#silver)" d="M3 23C10 22.7 13 9 24.5 9C29 9 34 12.5 34 16.8C33 12 26 12 20 18C14 24 9 25 3 23Z"/>
        <path fill="url(#silver)" d="M6.5 25C12 31 18 21 26 21C30 21 33 22 36 24C28 20.5 23 30.5 15 30.5Q9 30.5 6.5 25Z"/>
      </svg>
      <strong>Swell</strong><span class="sub">Remote</span>
      <button id="lock" title="Lock remote control" hidden>
        <svg viewBox="0 0 20 20" aria-hidden="true"><rect x="4" y="8" width="12" height="10" rx="2.5"/><path d="M6.5 8V5.5a3.5 3.5 0 0 1 7 0V8"/></svg>
        Lock
      </button>
    </div>
  </header>
  <main class="frame">
    <section id="gate">
      <h1>Connect to your Mac</h1>
      <p>In Swell, open <b>Settings → General → Remote control</b> and choose <b>Copy key</b>.</p>
      <form id="unlock" autocomplete="off">
        <label for="key">Session key</label>
        <input id="key" type="password" maxlength="64" required autocomplete="off" spellcheck="false" aria-describedby="key-note login-error">
        <p id="login-error" role="alert"></p>
        <button class="primary" type="submit">Connect</button>
      </form>
      <p class="note" id="key-note">The key stays in this tab until you lock or reload it.</p>
    </section>
    <section id="library" aria-labelledby="heading" hidden>
      <div class="titlebar">
        <h1 id="heading" tabindex="-1">Transfers <span id="total"></span></h1>
        <button class="primary" id="show-add" aria-expanded="false" aria-controls="add">
          <svg viewBox="0 0 20 20" aria-hidden="true"><path d="M10 3v14M3 10h14"/></svg>
          <span>Add magnet</span>
        </button>
      </div>
      <form id="add" hidden autocomplete="off">
        <label for="magnet">Magnet link</label>
        <textarea id="magnet" placeholder="magnet:?xt=…" maxlength="8192" required spellcheck="false" rows="2"
                  aria-describedby="magnet-error destination" autocapitalize="off"></textarea>
        <p id="magnet-error" role="alert"></p>
        <small id="destination">Uses the download folder saved on your Mac.</small>
        <div class="actions">
          <label><input id="paused" type="checkbox" checked> Start paused</label>
          <button type="button" id="cancel-add" aria-keyshortcuts="Escape">Cancel</button>
          <button type="submit" class="primary">Add to Mac</button>
        </div>
      </form>
      <section class="network" aria-label="Transfer activity">
        <div class="rates">
          <div class="down"><span aria-hidden="true">↓</span> Download<strong id="down">—</strong></div>
          <div class="up"><span aria-hidden="true">↑</span> Upload<strong id="up">—</strong></div>
        </div>
        <div class="history">
          <canvas id="graph" role="img" aria-label="Last minute of activity. Solid line for download, dashed line for upload."></canvas>
          <small id="live"></small>
        </div>
      </section>
      <div class="tools" role="search" aria-label="Transfers">
        <div class="search">
          <svg viewBox="0 0 20 20" aria-hidden="true"><circle cx="8.5" cy="8.5" r="6"/><path d="m13 13 4.5 4.5"/></svg>
          <input id="search" type="search" placeholder="Search transfers" aria-label="Search transfer names" autocomplete="off" maxlength="80" aria-controls="rows">
        </div>
        <div class="picker">
          <select id="state" aria-label="Filter by status" aria-controls="rows">
            <option value="">All states</option>
            <option value="downloading">Downloading</option><option value="seeding">Seeding</option>
            <option value="queued">Queued</option><option value="paused">Paused</option>
            <option value="checking">Checking</option><option value="waiting">Waiting for drive</option>
            <option value="selected">Selection complete</option><option value="idle">No files selected</option>
            <option value="moving">Moving</option><option value="error">Error</option>
          </select>
        </div>
        <button id="refresh" aria-label="Refresh transfers" title="Refresh transfers">
          <svg viewBox="0 0 20 20" aria-hidden="true"><path d="M16.5 8a7 7 0 1 0 .1 4M16.5 3v5h-5"/></svg>
          <span>Refresh</span>
        </button>
      </div>
      <p id="notice" role="status"></p>
      <div class="titles grid" aria-hidden="true">
        <span>Queue</span><span>Transfer</span><span>Rates</span><span>Priority</span><span>Action</span>
      </div>
      <ol id="rows" role="list" aria-label="Transfers in queue order"></ol>
      <p id="empty" role="status" hidden></p>
      <nav class="pages" aria-label="Transfer pages">
        <span id="range" role="status"></span><button id="prev" aria-controls="rows">Previous</button><button id="next" aria-controls="rows">Next</button>
      </nav>
    </section>
  </main>
  <template id="row">
    <li class="grid">
      <div class="info">
        <b dir="auto"></b>
        <progress value="0" max="1"></progress>
        <div class="details"><span class="status"></span><span class="size"></span></div>
      </div>
      <div class="position">
        <button class="earlier" title="Move up in queue">↑</button><span></span>
        <button class="later" title="Move down in queue">↓</button>
      </div>
      <div class="speed">
        <span class="down"><span aria-hidden="true">↓ </span><span class="spoken">Download </span><span class="rate"></span></span>
        <span class="up"><span aria-hidden="true">↑ </span><span class="spoken">Upload </span><span class="rate"></span></span>
      </div>
      <div class="picker">
        <select class="priority">
          <option value="first">Finish first</option><option value="normal">Normal</option>
          <option value="background">Background</option>
        </select>
      </div>
      <button class="toggle"></button>
    </li>
  </template>
</body>
</html>
"""#

    static let css = #"""
:root {
  color-scheme:light dark;
  --paper:#f5f5f7; --field:#fff; --control:#f2f2f5; --hover:#e6e7eb;
  --ink:#1d1d1f; --muted:#606068; --rule:#dedee3; --edge:#bcbcc4;
  --accent:#065fc7; --down:#006b5d; --up:#6542b2; --alert:#b42b20;
  --target:2.125rem; --inset:1rem;
  font-family:-apple-system,system-ui,sans-serif;
  color:var(--ink); background:var(--paper); font-variant-numeric:tabular-nums;
}
@media (prefers-color-scheme:dark) {
  :root {
    --paper:#111113; --field:#1e1e21; --control:#313135; --hover:#404045;
    --ink:#f5f5f7; --muted:#b7b7c0; --rule:#39393e; --edge:#63636b;
    --accent:#75b5ff; --down:#5cdbc0; --up:#c1a6ff; --alert:#ff9087;
  }
}
@media (prefers-contrast:more) {
  :root {--muted:var(--ink); --rule:var(--ink); --edge:var(--ink)}
}
* {box-sizing:border-box}
[hidden] {display:none!important}
.spoken {position:absolute;width:1px;height:1px;overflow:hidden;clip-path:inset(50%);white-space:nowrap}
body,h1,p,ol {margin:0}
body {font-size:.9375rem;line-height:1.4}
.frame {width:min(68rem,100% - 3rem);margin-inline:auto}
.mast {background:var(--field);border-bottom:1px solid var(--rule)}
.bar,.actions,.pages,.details,.titlebar,.position {display:flex;align-items:center;gap:.625rem}
.bar {min-height:3.625rem;padding-block:.375rem}
.logo {flex:none}
.bar strong {font-size:1.0625rem;font-weight:650}
.sub,#total {color:var(--muted);font-weight:400}
.sub {padding-inline-start:.625rem;border-inline-start:1px solid var(--edge)}
#lock,#cancel-add,#prev {margin-inline-start:auto}
h1 {font-size:1.75rem;line-height:1.2;font-weight:700}
#total {font-size:1.25rem}
small,.note,.titles,.details,.pages,.position {color:var(--muted);font-size:.8125rem}
label {font-weight:600}
input,textarea,button,select {
  margin:0;min-width:0;color:inherit;font:inherit;line-height:1.3;
}
input:not([type=checkbox]),textarea,button,select {
  min-height:var(--target);padding:.375rem .75rem;border-radius:.5rem;
  border:1px solid var(--edge);background:var(--field);
}
input:not([type=checkbox]),textarea,select {width:100%}
input[type=checkbox] {width:1.125rem;height:1.125rem;accent-color:var(--accent);flex:none}
input::placeholder,textarea::placeholder {color:var(--muted);opacity:1}
button,select {font-size:.875rem;font-weight:500;cursor:pointer}
button {display:inline-flex;align-items:center;justify-content:center;gap:.375rem}
button svg,.search svg {
  flex:none;width:1.125rem;height:1.125rem;fill:none;stroke:currentColor;
  stroke-linecap:round;stroke-linejoin:round;stroke-width:1.75;
}
button:disabled,select:disabled {opacity:.48;cursor:default}
button:focus-visible,select:focus-visible,input:focus-visible,textarea:focus-visible {
  outline:3px solid var(--accent);outline-offset:2px;
}
#lock,.position button {color:var(--accent);background:transparent;border-color:transparent}
#lock {padding-inline:.5rem}
.picker,.search {position:relative;min-width:0}
.picker select {appearance:none;padding-inline-end:1.9rem}
.picker::after {
  content:"";pointer-events:none;position:absolute;inset-inline-end:.85rem;top:50%;
  width:.375rem;height:.375rem;transform:translateY(-70%) rotate(45deg);
  border:solid currentColor;border-width:0 1.5px 1.5px 0;
}
@media (hover:hover) {
  button:enabled:hover,.picker select:enabled:hover,#lock:hover,.position button:enabled:hover {background:var(--hover)}
}
button:enabled:active,#lock:active,.position button:enabled:active {background:var(--edge)}
button.primary {background:#075fc8;color:#fff;border-color:transparent;font-weight:600}
button.primary:enabled:hover {background:#064fa7}
button.primary:enabled:active {background:#053d82}
#show-add[aria-expanded=true] {background:var(--field);color:var(--accent);border-color:var(--edge)}
#show-add[aria-expanded=true] svg {transform:rotate(45deg)}
#gate,#add,#rows,#empty {
  background:var(--field);border:1px solid var(--rule);border-radius:.875rem;
}
#gate {margin:clamp(2rem,12vh,7rem) auto;width:min(27rem,100%);padding:2rem}
#gate h1 {font-size:1.5rem}
#gate p {margin-top:.875rem}
#gate b {font-weight:600}
#gate form {margin-top:1.375rem}
#gate input,#gate button {min-height:2.75rem;font-size:1rem}
#gate input {margin-top:.375rem}
#gate button {margin-top:1rem;width:100%}
#gate .note {text-align:center}
#login-error:empty,#magnet-error:empty,#notice:empty {display:none}
.error,#magnet-error,[aria-invalid=true]+#login-error {color:var(--alert)}
.titlebar {justify-content:space-between;margin:1.5rem 0 1rem;flex-wrap:wrap}
#add {padding:var(--inset);margin-bottom:1rem}
textarea {display:block;resize:vertical;margin:.5rem 0 .375rem}
@supports (field-sizing:content) {
  textarea {field-sizing:content;min-height:3.5rem;max-height:12rem}
}
textarea[aria-invalid=true] {border-color:var(--alert)}
#magnet-error {margin-bottom:.375rem}
.actions {margin-top:.75rem;flex-wrap:wrap}
.actions label {display:flex;align-items:center;gap:.5rem;font-weight:400;min-height:var(--target)}
.network {
  display:grid;grid-template-columns:auto minmax(0,1fr);align-items:center;gap:6%;
  padding:.25rem 0 1rem;border-bottom:1px solid var(--rule);
}
.rates {display:grid;grid-template-columns:repeat(2,minmax(8.5rem,1fr));gap:2rem;font-size:.875rem;font-weight:550}
.rates strong {display:block;color:var(--ink);font-size:1.375rem;font-weight:600}
.down {color:var(--down)}
.up {color:var(--up)}
#graph {display:block;width:100%;height:3.25rem}
#live {display:block;text-align:end;font-size:.75rem;margin-top:.25rem}
.tools {display:grid;grid-template-columns:minmax(0,1fr) 12.5rem auto;gap:.625rem;margin:1rem 0}
.tools :is(input,button,select) {min-height:max(var(--target),2.375rem)}
.search svg {position:absolute;top:50%;transform:translateY(-50%);left:.75rem;pointer-events:none;color:var(--muted)}
#search {appearance:none;padding-left:2.25rem}
#refresh {min-width:var(--target)}
#notice:not(:empty) {margin-block:0 .875rem}
.grid {
  display:grid;align-items:center;column-gap:1.125rem;padding-inline:var(--inset);
  grid-template-columns:7rem minmax(0,1fr) 7.5rem 8.75rem 5.5rem;
  grid-template-areas:"position info speed priority toggle";
}
.titles {font-weight:550;padding-bottom:.5rem}
.titles:has(+ #rows:empty) {display:none}
.titles span:first-child,.titles span:last-child {text-align:center}
#rows {padding:0;list-style:none}
#rows:empty {display:none}
#rows li {padding-block:.8125rem}
#rows li+li {border-top:1px solid var(--rule)}
.info {grid-area:info;min-width:0}
.info b {
  display:-webkit-box;-webkit-box-orient:vertical;-webkit-line-clamp:2;
  overflow:hidden;overflow-wrap:anywhere;line-height:1.3;font-weight:600;
}
progress {display:block;appearance:none;width:100%;height:.3125rem;margin:.5rem 0;
  background:var(--rule);border:none;border-radius:1rem;overflow:hidden;accent-color:var(--accent)}
progress::-webkit-progress-bar {background:var(--rule)}
progress::-webkit-progress-value {background:var(--fill,var(--accent))}
progress::-moz-progress-bar {background:var(--fill,var(--accent))}
li[data-state=seeding],li[data-state=selected] {--fill:var(--down)}
li[data-state=paused] {--fill:var(--muted)}
li[data-state=error] {--fill:var(--alert)}
li[data-state=error] .status {color:var(--alert)}
.details {justify-content:space-between;gap:.2rem .75rem;flex-wrap:wrap;line-height:1.25}
.position {grid-area:position;justify-content:space-between;gap:.125rem}
.position button {font-size:1.125rem;min-width:var(--target);padding:.25rem}
.speed {grid-area:speed;display:grid;gap:.25rem;font-size:.875rem;font-weight:500}
.grid .picker {grid-area:priority}
.toggle {grid-area:toggle}
.toggle,.grid select {background:var(--control);border-color:transparent}
#empty {padding:2.5rem var(--inset);text-align:center;color:var(--muted)}
.pages {padding:1rem 0 2rem;flex-wrap:wrap}
@media (pointer:coarse),(max-width:56rem) {
  :root {--target:2.75rem}
  input,textarea,.picker select {font-size:1rem}
}
@media (max-width:56rem) {
  .grid {
    grid-template-columns:minmax(0,1fr) 10rem 8rem;gap:.75rem;
    grid-template-areas:"info info speed" "position priority toggle";
  }
  .titles {display:none}
  .position {max-width:9rem}
  .speed {justify-items:end}
  .network {gap:4%}
  .rates {gap:1rem;grid-template-columns:repeat(2,minmax(7.5rem,1fr))}
  .rates strong {font-size:1.25rem}
}
@media (max-width:36rem) {
  :root {--inset:.875rem}
  .frame {width:calc(100% - 1.5rem)}
  .bar {gap:.5rem}
  .bar strong {font-size:1rem}
  .logo {width:1.625rem;height:1.625rem}
  .sub {font-size:.875rem;padding-inline-start:.5rem}
  #gate {padding:1.25rem;margin-top:2rem}
  .titlebar {margin:1rem 0}
  h1 {font-size:1.375rem}
  #total {font-size:1rem}
  textarea {min-height:6.25rem}
  .actions label {width:100%}
  .network {display:block;padding-bottom:.75rem}
  .rates {grid-template-columns:repeat(2,minmax(0,1fr));gap:.5rem}
  #graph {height:2.5rem;margin-top:.5rem}
  .tools {grid-template-columns:minmax(0,1fr) auto;gap:.5rem;margin:.75rem 0}
  .search {grid-column:1/-1}
  .grid {
    grid-template-columns:max-content minmax(0,1fr) 6rem;gap:.5rem .625rem;
    grid-template-areas:"info info info" "position speed speed" "priority priority toggle";
  }
  .info b {font-size:1rem}
  .position {gap:.25rem}
  .position span {min-width:1.375rem;text-align:center}
  .speed {gap:0}
  .pages {gap:.5rem}
  #range {width:100%}
}
@media (max-width:22rem) {
  #refresh span {display:none}
  .sub {display:none}
  button {padding-inline:.5rem}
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

  function disconnect(message = '', invalidKey = false) {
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
    by('key').setAttribute('aria-invalid', String(invalidKey));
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
        disconnect('The key is invalid or expired. Copy the current key from your Mac.', true);
        return null;
      }
      if (!response.ok) return {status: response.status, error: data.error || 'The Mac could not complete this request.'};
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
      ctx.setLineDash(stream === 'up' ? [5, 3] : []);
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
    progress.setAttribute('aria-valuetext', pct + '%');
    const label = statuses.get(item.state) || item.state;
    const scope = item.progressKind === 'Metadata' ||
      (item.progressKind === 'Selected files' && item.state !== 'selected') ? item.progressKind + ' ' : '';
    el('.status').textContent = label + ' · ' + scope + pct + '%';
    el('.size').textContent = (item.bytes ? bytes(item.bytes) + ' · ' : '') +
      item.peers + (item.peers === 1 ? ' peer' : ' peers');
    el('.down .rate').textContent = bytes(item.downloadRate) + '/s';
    el('.up .rate').textContent = bytes(item.uploadRate) + '/s';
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
    const firstPage = !page;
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
    const focused = list.contains(document.activeElement) ? document.activeElement : null;
    for (const [id, li] of rows) {
      if (!visible.has(id)) { li.remove(); rows.delete(id); }
    }
    data.items.forEach((item, i) => {
      const li = row(item);
      if (list.children[i] !== li) list.insertBefore(li, list.children[i] || null);
    });
    if (firstPage) by('heading').focus({preventScroll:true});
    else if (focused && focused !== document.activeElement) {
      // Reordering a row detaches it, even when the same button remains available.
      const next = !focused.isConnected ? by('search') :
        focused.disabled ? focused.closest('li').querySelector('button:enabled, select:enabled') : focused;
      (next || by('search')).focus({preventScroll:true});
    }
    by('empty').hidden = !!data.items.length;
    const empty = data.total ? 'No matching transfers. Try a different name or state.' :
      'No transfers yet. Add a magnet to get started.';
    if (by('empty').textContent !== empty) by('empty').textContent = empty;
    const paged = data.matching > limit;
    const range = paged ? (offset + 1) + '–' + (offset + data.items.length) + ' of ' + data.matching :
      data.matching && data.matching < data.total ? data.matching + (data.matching === 1 ? ' match' : ' matches') : '';
    if (by('range').textContent !== range) by('range').textContent = range;
    by('prev').hidden = by('next').hidden = !paged;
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

  function magnetError(message = '', invalid = false) {
    by('magnet').setAttribute('aria-invalid', String(invalid));
    by('magnet-error').textContent = message;
  }

  function showAdd(open) {
    magnetError();
    by('add').hidden = !open;
    by('show-add').setAttribute('aria-expanded', String(open));
    by('show-add').querySelector('span').textContent = open ? 'Close' : 'Add magnet';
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
    if (result.error && payload.action === 'add' && !by('add').hidden) {
      notice('');
      magnetError(result.error, result.status === 422);
      by('magnet').focus();
    } else {
      notice(result.error || result.message, !!result.error);
      if (!result.error && payload.action === 'add') {
        showAdd(false);
        by('show-add').focus();
      }
    }
    refresh();
  }

  by('unlock').addEventListener('submit', event => {
    event.preventDefault();
    key = by('key').value.trim();
    by('key').value = '';
    if (!key) { disconnect('Paste a session key to continue.', true); return; }
    by('unlock').querySelector('button').disabled = true;
    by('login-error').textContent = 'Connecting…';
    refresh();
  });
  by('key').addEventListener('input', () => {
    by('key').removeAttribute('aria-invalid');
    by('login-error').textContent = '';
  });
  by('lock').addEventListener('click', () => disconnect());
  by('show-add').addEventListener('click', () => showAdd(by('add').hidden));
  by('cancel-add').addEventListener('click', () => { showAdd(false); by('show-add').focus(); });
  by('magnet').addEventListener('input', () => magnetError());
  by('add').addEventListener('keydown', event => {
    if (event.key === 'Escape' && !event.isComposing) {
      event.preventDefault();
      by('cancel-add').click();
    }
  });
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
