// Phone page: pick screenshots (they send right away) or type text / a link and tap 发送.
// Each item shows 上传中 → 已发出 → 已到 Mac. Bundled to public/app.js by esbuild.

import { upload } from '@vercel/blob/client';

const $ = (s) => document.querySelector(s);

// A home-screen copy can keep an older page while loading this newer script: its elements don't match, the script
// would throw and leave a blank screen. Reload the page past the cache once; if that doesn't help, say so.
if (!document.getElementById('send') || !document.getElementById('toast')) {
  if (!sessionStorage.getItem('mda.reloaded')) {
    sessionStorage.setItem('mda.reloaded', '1');
    location.replace(`/?r=${Date.now()}`);
  } else {
    document.body.innerHTML = '<p style="padding:60px 24px;font:17px -apple-system;color:#888">页面是旧版本。请从主屏幕删掉这个图标，用 Safari 重新打开并「添加到主屏幕」。</p>';
  }
  throw new Error('stale page');
}
sessionStorage.removeItem('mda.reloaded');
// Anything else that throws shows up instead of a black screen.
window.addEventListener('error', (e) => { const t = document.getElementById('toast'); if (t) { t.textContent = `出错：${e.message}`; t.classList.add('on'); } });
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

const STATE = { uploading: '发送中', sent: '已发出', delivered: '已到 Mac', failed: '没发出' };
const hm = (t) => new Date(t).toLocaleTimeString('zh-CN', { hour: '2-digit', minute: '2-digit', timeZone: 'Asia/Shanghai' });
const dayKey = (t) => new Date(t).toLocaleDateString('zh-CN', { month: 'long', day: 'numeric', weekday: 'short', timeZone: 'Asia/Shanghai' });
let shown = 0;
function render() {
  $('#setup').hidden = !!token;
  for (const id of ['#top', '#main', '#text-form']) $(id).hidden = !token;
  const list = $('#list');
  const rows = items.slice(0, 30).reverse();   // oldest at the top, newest by the composer
  const out = [];
  let lastDay = null;
  for (const it of rows) {
    const d = dayKey(it.at);
    if (d !== lastDay && rows.length > 1) { const el = document.createElement('div'); el.className = 'day'; el.textContent = d; out.push(el); }
    lastDay = d;
    const msg = document.createElement('div');
    msg.className = `msg ${it.state}`;
    msg.dataset.id = it.id;
    if (it.kind === 'image') {
      const pic = document.createElement(it.thumb ? 'img' : 'div');
      pic.className = it.thumb ? 'shot' : 'shot ph';
      if (it.thumb) pic.src = it.thumb; else pic.textContent = '截图';
      msg.append(pic);
    } else {
      const b = document.createElement('div'); b.className = 'bubble';
      if (/^https?:\/\/\S+$/.test(it.label)) { const a = document.createElement('a'); a.href = it.label; a.target = '_blank'; a.rel = 'noreferrer'; a.textContent = it.label; b.append(a); }
      else b.textContent = it.label;
      msg.append(b);
    }
    const st = document.createElement('div'); st.className = 'status';
    const s = document.createElement('span'); s.className = 's';
    s.textContent = (it.state === 'uploading' && it.pct ? `发送中 ${it.pct}%` : STATE[it.state]) + (it.state === 'failed' && it.error ? ` · ${it.error}` : '');
    st.append(hm(it.at), s);
    if (it.state === 'failed') { const r = document.createElement('button'); r.type = 'button'; r.textContent = '重试'; r.onclick = () => retry(it.id); st.append(r); }
    msg.append(st);
    out.push(msg);
  }
  list.replaceChildren(...out);
  $('#empty').hidden = items.length > 0;
  $('#clear').hidden = !items.some((x) => x.state === 'delivered' || x.state === 'failed');
  if (items.length !== shown) { shown = items.length; scrollToEnd(); }
  if (items.some((x) => x.state === 'sent')) pollStatus();
}
function scrollToEnd() { const t = $('#main'); requestAnimationFrame(() => { t.scrollTop = t.scrollHeight; }); }

// Keep the layout the size of what is visible, so the composer rides on top of the keyboard.
function fitViewport() {
  const v = window.visualViewport;
  document.documentElement.style.setProperty('--vh', `${v ? v.height : window.innerHeight}px`);
  window.scrollTo(0, 0);
}
window.visualViewport?.addEventListener('resize', () => { fitViewport(); scrollToEnd(); });
window.visualViewport?.addEventListener('scroll', fitViewport);
fitViewport();

let toastTimer;
function toast(msg) {
  const el = $('#toast'); el.textContent = msg; el.classList.add('on');
  clearTimeout(toastTimer); toastTimer = setTimeout(() => el.classList.remove('on'), 2200);
}

// The text box grows with its content; the send button replaces the paste button once there is text.
function syncComposer() {
  const ta = $('#text');
  ta.style.height = '40px';
  ta.style.height = `${Math.min(ta.scrollHeight, 132)}px`;
  const has = !!ta.value.trim();
  $('#send').hidden = !has;
  $('#paste').hidden = has;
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
$('#text').addEventListener('input', syncComposer);
// An image pasted into the text box (long-press → 粘贴) goes out as a picture.
$('#text').addEventListener('paste', (e) => {
  const imgs = [...(e.clipboardData?.files ?? [])].filter((f) => f.type.startsWith('image/'));
  if (!imgs.length) return;
  e.preventDefault();
  imgs.forEach((f) => sendImage(f));
});
// 粘贴: a copied image is sent at once; copied text lands in the box to look at before sending.
$('#paste').onclick = async () => {
  try {
    if (navigator.clipboard?.read) {
      for (const item of await navigator.clipboard.read()) {
        const type = item.types.find((t) => t.startsWith('image/'));
        if (type) {
          const blob = await item.getType(type);
          sendImage(new File([blob], `paste.${type.split('/')[1]}`, { type }));
          return;
        }
      }
    }
    const text = await navigator.clipboard.readText();
    if (!text) { toast('剪贴板是空的'); return; }
    const ta = $('#text');
    ta.value = ta.value ? `${ta.value}\n${text}` : text;
    syncComposer();
  } catch { toast('没读到剪贴板，可以长按输入框粘贴'); }
};
$('#text-form').onsubmit = (e) => {
  e.preventDefault();
  const t = $('#text').value.trim();
  if (!t) return;
  $('#text').value = '';
  syncComposer();
  sendText(t);
  $('#text').focus();
};
$('#clear').onclick = () => {
  if (!confirm('清空已送达和没发出的记录？')) return;
  items = items.filter((x) => x.state === 'uploading' || x.state === 'sent'); save(); render(); };
document.addEventListener('visibilitychange', () => { presence(); if (document.visibilityState === 'visible') render(); });
start();
