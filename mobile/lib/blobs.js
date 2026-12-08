// Image bodies. Production: a private Vercel Blob store (reads need the store token, so a leaked pathname is not
// enough), uploaded straight from the phone with a client token. Local dev: files under .dev-data/.

import { del, get, head } from '@vercel/blob';
import { mkdir, readFile, rm, stat, writeFile } from 'node:fs/promises';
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

/** Dev only: the phone PUTs the file here instead of to Vercel Blob. */
export async function devBlobWrite(pathname, data) {
  safe(pathname);
  await mkdir(path.join(devDir(), 'inbox'), { recursive: true });
  await writeFile(path.join(devDir(), pathname), data);
}
