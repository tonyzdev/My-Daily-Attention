// Phone page: pick screenshots (they send right away) or type text / a link and tap 发送.
// Each item shows 上传中 → 已发出 → 已到 Mac. Bundled to public/app.js by esbuild.

import { upload } from '@vercel/blob/client';

const $ = (s) => document.querySelector(s);
const TOKEN_KEY = 'mda.token';
const LOG_KEY = 'mda.sent';
let token = localStorage.getItem(TOKEN_KEY);
let blobMode = 'vercel';
/** Newest first: { id, kind, label, state: uploading|sent|delivered|failed, pct?, at, thumb? (session only) } */
let items = JSON.parse(localStorage.getItem(LOG_KEY) ?? '[]');
const files = new Map();   // id → File, kept so a failed upload can be retried this session

const auth = () => ({ authorization: `Bearer ${token}` });
async function api(path, opts = {}) {
  const r = await fetch(path, { ...opts, headers: { ...auth(), ...(opts.body ? { 'content-type': 'application/json' } : {}), ...opts.headers } });
  if (r.status === 401) { forgetToken(); throw new Error('口令不对'); }
  if (!r.ok) throw new Error((await r.json().catch(() => ({}))).error ?? `HTTP ${r.status}`);
  return r.json();
}

function newId() {
  const a = crypto.getRandomValues(new Uint8Array(12));
  return Array.from(a, (b) => 'abcdefghijkmnpqrstuvwxyz23456789'[b % 32]).join('');
}

function save() {
  localStorage.setItem(LOG_KEY, JSON.stringify(items.slice(0, 30).map(({ thumb, pct, ...rest }) => rest)));
}
function update(id, patch) {
  const it = items.find((x) => x.id === id);
  if (it) Object.assign(it, patch);
  save(); render();
}

// MARK: Sending

async function sendImage(file, id = newId()) {
  const ext = (file.type.split('/')[1] ?? 'jpg').replace('jpeg', 'jpg').replace(/[^a-z0-9]/g, '');
  files.set(id, file);
  if (!items.some((x) => x.id === id)) {
    items.unshift({ id, kind: 'image', label: `截图 · ${(file.size / 1048576).toFixed(1)} MB`, state: 'uploading', pct: 0, at: Date.now(), thumb: URL.createObjectURL(file) });
  } else update(id, { state: 'uploading', pct: 0 });
  render();
  try {
    let pathname;
    if (blobMode === 'local') {
      const r = await fetch(`/dev-blob?name=${id}.${ext}`, { method: 'PUT', headers: auth(), body: file });
      if (!r.ok) throw new Error(`HTTP ${r.status}`);
      pathname = (await r.json()).pathname;
    } else {
      const b = await upload(`inbox/${id}.${ext}`, file, {
        access: 'private', handleUploadUrl: '/api/upload', headers: auth(), contentType: file.type || 'image/jpeg',
        multipart: file.size > 8 * 1048576,
        onUploadProgress: ({ percentage }) => update(id, { pct: Math.round(percentage) }),
      });
      pathname = b.pathname;
    }
    await api('/api/items', { method: 'POST', body: JSON.stringify({ id, kind: 'image', pathname, contentType: file.type || null }) });
    update(id, { state: 'sent', sentAt: Date.now() });
    files.delete(id);
  } catch (e) {
    update(id, { state: 'failed', error: String(e.message ?? e) });
  }
}

async function sendText(text, id = newId()) {
  if (!items.some((x) => x.id === id)) items.unshift({ id, kind: 'text', label: text, state: 'uploading', at: Date.now() });
  render();
  try {
    await api('/api/items', { method: 'POST', body: JSON.stringify({ id, kind: 'text', text }) });
    update(id, { state: 'sent', sentAt: Date.now() });
  } catch (e) {
    update(id, { state: 'failed', error: String(e.message ?? e) });
  }
}

function retry(id) {
  const it = items.find((x) => x.id === id);
  if (!it) return;
  if (it.kind === 'text') sendText(it.label, id);
  else if (files.has(id)) sendImage(files.get(id), id);
  else update(id, { error: '原图已不在本页，请重新选择' });
}

// MARK: Status: while anything is waiting for the Mac, ask every 1.5 s.

let polling = false;
async function pollStatus() {
  if (polling) return;
  polling = true;
  try {
    // Not gated on visibility (a backgrounded page would show stale states); stops 10 min after the last send.
    while (true) {
      const sent = items.filter((x) => x.state === 'sent' && Date.now() - (x.sentAt ?? 0) < 600_000);
      const waiting = sent.map((x) => x.id);
      if (!waiting.length) break;
      const { status } = await api(`/api/items/status?ids=${waiting.join(',')}`).catch(() => ({ status: {} }));
      for (const [id, s] of Object.entries(status)) if (s === 'delivered') update(id, { state: 'delivered', deliveredAt: Date.now() });
      await new Promise((r) => setTimeout(r, 1500));
    }
  } finally { polling = false; }
}

// Presence: while this page is open the Mac holds its connection, so items land within a second.
let presenceTimer;
function presence() {
  clearInterval(presenceTimer);
  if (document.visibilityState !== 'visible' || !token) return;
  const ping = () => api('/api/presence', { method: 'POST', body: '{}' }).catch(() => {});
  ping();
  presenceTimer = setInterval(ping, 60_000);
}

// MARK: UI

const STATE = { uploading: '上传中', sent: '已发出 · 等 Mac', delivered: '已到 Mac', failed: '没发出' };
function render() {
  $('#setup').hidden = !!token;
  $('#main').hidden = !token;
  const list = $('#list');
  list.replaceChildren(...items.slice(0, 30).map((it) => {
    const li = document.createElement('li');
    li.className = `item ${it.state}`;
    li.dataset.id = it.id;
    const pic = document.createElement(it.thumb ? 'img' : 'div');
    pic.className = 'pic';
    if (it.thumb) pic.src = it.thumb; else pic.textContent = it.kind === 'image' ? '图' : /^https?:\/\//.test(it.label) ? '链' : '文';
    const body = document.createElement('div');
    body.className = 'body';
    const t = document.createElement('div'); t.className = 'label'; t.textContent = it.label;
    const m = document.createElement('div'); m.className = 'meta';
    const time = new Date(it.at).toLocaleTimeString('zh-CN', { hour: '2-digit', minute: '2-digit', timeZone: 'Asia/Shanghai' });
    m.textContent = `${time} · ${STATE[it.state]}${it.state === 'uploading' && it.pct ? ` ${it.pct}%` : ''}${it.state === 'failed' && it.error ? ` · ${it.error}` : ''}`;
    body.append(t, m);
    li.append(pic, body);
    if (it.state === 'failed') {
      const b = document.createElement('button'); b.className = 'mini'; b.textContent = '重试'; b.onclick = () => retry(it.id);
      li.append(b);
    }
    return li;
  }));
  $('#empty').hidden = items.length > 0;
  if (items.some((x) => x.state === 'sent')) pollStatus();
}

function forgetToken() { token = null; localStorage.removeItem(TOKEN_KEY); render(); }

async function start() {
  render();
  if (!token) return;
  const cfg = await api('/api/config').catch(() => null);
  if (cfg) blobMode = cfg.blob;
  presence();
}

$('#token-form').onsubmit = async (e) => {
  e.preventDefault();
  token = $('#token').value.trim();
  $('#token').value = '';
  const ok = await api('/api/config').then(() => true, () => false);
  if (ok) { localStorage.setItem(TOKEN_KEY, token); start(); } else { forgetToken(); $('#setup-err').hidden = false; }
};
$('#pick').onclick = () => $('#file').click();
$('#file').onchange = (e) => {
  for (const f of e.target.files) sendImage(f);
  e.target.value = '';
};
$('#text-form').onsubmit = (e) => {
  e.preventDefault();
  const t = $('#text').value.trim();
  if (!t) return;
  $('#text').value = '';
  sendText(t);
};
$('#clear').onclick = () => { items = items.filter((x) => x.state === 'uploading' || x.state === 'sent'); save(); render(); };
document.addEventListener('visibilitychange', () => { presence(); if (document.visibilityState === 'visible') render(); });
start();
