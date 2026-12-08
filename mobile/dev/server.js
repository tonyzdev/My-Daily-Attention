// Local stand-in for Vercel: serves public/ and the api/ handlers (same files Vercel deploys), with an in-memory
// queue and images on disk. MDA_RELAY_TOKEN must be set (read it from KeePassXC in the same command).
//   MDA_DEV=1 MDA_RELAY_TOKEN=… node dev/server.js [port]

import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { devBlobWrite } from '../lib/blobs.js';
import { deny } from '../lib/http.js';

process.env.MDA_DEV = '1';
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const port = Number(process.argv[2] ?? 8787);
const types = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.webmanifest': 'application/manifest+json', '.png': 'image/png', '.svg': 'image/svg+xml' };

async function toRequest(req) {
  const chunks = []; for await (const c of req) chunks.push(c);
  const body = chunks.length ? Buffer.concat(chunks) : undefined;
  const ac = new AbortController(); req.on('close', () => { if (!req.complete || req.destroyed) ac.abort(); });
  return new Request(`http://localhost:${port}${req.url}`, { method: req.method, headers: req.headers, body: ['GET', 'HEAD'].includes(req.method) ? undefined : body, signal: ac.signal });
}

async function send(res, r) {
  res.writeHead(r.status, Object.fromEntries(r.headers));
  res.end(Buffer.from(await r.arrayBuffer()));
}

createServer(async (req, res) => {
  const t0 = Date.now();
  try {
    const url = new URL(req.url, 'http://x');
    if (url.pathname.startsWith('/api/')) {
      const rel = url.pathname.slice(1).replace(/\/$/, '');
      if (!/^api(\/[a-z]+)+$/.test(rel)) return send(res, new Response('not found', { status: 404 }));
      let mod;
      for (const f of [`${rel}.js`, `${rel}/index.js`]) {
        mod = await import(pathToFileURL(path.join(root, f)).href).catch((e) => (e.code === 'ERR_MODULE_NOT_FOUND' ? null : Promise.reject(e)));
        if (mod) break;
      }
      const h = mod?.[req.method];
      if (!h) return send(res, new Response('not found', { status: 404 }));
      const r = await h(await toRequest(req));
      await send(res, r);
    } else if (url.pathname === '/dev-login' && ['127.0.0.1', '::1', '::ffff:127.0.0.1'].includes(req.socket.remoteAddress)) {
      // Local testing only (this file is never deployed): put the token into the page's storage without it
      // passing through a test script or a log. Loopback clients only.
      const page = `<script>localStorage.setItem('mda.token', ${JSON.stringify(process.env.MDA_RELAY_TOKEN)}); location.replace('/');</script>`;
      await send(res, new Response(page, { headers: { 'content-type': 'text/html', 'cache-control': 'no-store' } }));
    } else if (url.pathname === '/dev-blob' && req.method === 'PUT') {
      const request = await toRequest(req);
      const no = deny(request); if (no) return send(res, no);
      const pathname = `inbox/${url.searchParams.get('name')}`;
      await devBlobWrite(pathname, Buffer.from(await request.arrayBuffer()));
      await send(res, Response.json({ pathname }));
    } else {
      const f = path.join(root, 'public', url.pathname === '/' ? 'index.html' : path.normalize(url.pathname));
      if (!f.startsWith(path.join(root, 'public'))) return send(res, new Response('no', { status: 403 }));
      const data = await readFile(f).catch(() => null);
      await send(res, data ? new Response(data, { headers: { 'content-type': types[path.extname(f)] ?? 'application/octet-stream' } }) : new Response('not found', { status: 404 }));
    }
  } catch (e) {
    console.error(e);
    if (!res.headersSent) await send(res, Response.json({ error: String(e) }, { status: 500 }));
  } finally {
    if (!req.url.startsWith('/api/items/status')) console.log(new Date().toISOString(), req.method, req.url.replace(/token=[^&]*/, ''), res.statusCode, `${Date.now() - t0}ms`);
  }
}).listen(port, '0.0.0.0', () => console.log(`relay dev on http://localhost:${port}`));
