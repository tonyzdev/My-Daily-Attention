// Image bodies. Production: a private Vercel Blob store (reads need the store token, so a leaked pathname is not
// enough), uploaded straight from the phone with a client token. Local dev: files under .dev-data/.

import { del, get, head, list } from '@vercel/blob';
import { mkdir, readdir, readFile, rm, stat, writeFile } from 'node:fs/promises';
import path from 'node:path';

export const isLocalBlob = () => process.env.MDA_DEV === '1' && !process.env.BLOB_READ_WRITE_TOKEN;
const devDir = () => path.resolve(process.env.MDA_DEV_DATA ?? '.dev-data');
const safe = (p) => {
  if (!/^inbox\/[A-Za-z0-9._-]+$/.test(p)) throw new Error('bad pathname');
  return p;
};

/** Does the uploaded object exist? Returns its size and type. */
export async function blobInfo(pathname) {
  safe(pathname);
  if (isLocalBlob()) {
    const s = await stat(path.join(devDir(), pathname)).catch(() => null);
    return s ? { size: s.size } : null;
  }
  const h = await head(pathname).catch(() => null);
  return h ? { size: h.size, contentType: h.contentType } : null;
}

/** Stream the object back (the Mac downloads through the relay, which holds the store token). */
export async function blobResponse(pathname, contentType) {
  safe(pathname);
  if (isLocalBlob()) {
    const data = await readFile(path.join(devDir(), pathname)).catch(() => null);
    return data ? new Response(data, { headers: { 'content-type': contentType ?? 'application/octet-stream' } }) : null;
  }
  const r = await get(pathname, { access: 'private', useCache: false });
  if (!r || r.statusCode !== 200) return null;
  return new Response(r.stream, { headers: { 'content-type': r.blob.contentType, 'cache-control': 'no-store' } });
}

export async function blobDelete(pathname) {
  safe(pathname);
  if (isLocalBlob()) return rm(path.join(devDir(), pathname), { force: true });
  await del(pathname);
}

/** Uploads nothing points at any more: the phone uploaded but never registered the item (POST /api/items
 * failed), or an ack's delete failed. Anything under inbox/ older than an hour (upload tokens last 10 min and
 * the phone registers right after) that no queued item references. Returns the pathnames deleted. */
export async function sweepOrphans(keep, olderThanMs = 3600_000) {
  const cutoff = Date.now() - olderThanMs;
  const gone = [];
  if (isLocalBlob()) {
    const dir = path.join(devDir(), 'inbox');
    for (const f of await readdir(dir).catch(() => [])) {
      const p = `inbox/${f}`, s = await stat(path.join(dir, f));
      if (!keep.has(p) && s.mtimeMs < cutoff) { await rm(path.join(dir, f), { force: true }); gone.push(p); }
    }
    return gone;
  }
  let cursor;
  do {
    const page = await list({ prefix: 'inbox/', cursor, limit: 1000 });
    const old = page.blobs.filter((b) => !keep.has(b.pathname) && new Date(b.uploadedAt).getTime() < cutoff);
    if (old.length) { await del(old.map((b) => b.url)); gone.push(...old.map((b) => b.pathname)); }
    cursor = page.hasMore ? page.cursor : undefined;
  } while (cursor);
  return gone;
}

/** Dev only: the phone PUTs the file here instead of to Vercel Blob. */
export async function devBlobWrite(pathname, data) {
  safe(pathname);
  await mkdir(path.join(devDir(), 'inbox'), { recursive: true });
  await writeFile(path.join(devDir(), pathname), data);
}
