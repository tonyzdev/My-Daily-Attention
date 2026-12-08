// POST /api/items: the phone sends one item.
//   { id, kind: "text", text }                 text or a link (the Mac classifies links, as for a paste)
//   { id, kind: "image", pathname, contentType } after the image was uploaded to Blob
// Re-sending the same id is harmless: the Mac dedupes by id.

import { blobInfo } from '../../lib/blobs.js';
import { deny, json, validId } from '../../lib/http.js';
import { getStore } from '../../lib/store.js';

const MAX_TEXT = 20_000;

export async function POST(request) {
  const no = deny(request); if (no) return no;
  const b = await request.json().catch(() => null);
  if (!b || !validId(b.id)) return json({ error: 'bad id' }, 400);
  const store = getStore();
  let item;
  if (b.kind === 'text') {
    const text = String(b.text ?? '').trim();
    if (!text || text.length > MAX_TEXT) return json({ error: 'bad text' }, 400);
    item = { id: b.id, kind: 'text', text, at: Date.now() };
  } else if (b.kind === 'image') {
    const info = await blobInfo(String(b.pathname ?? '')).catch(() => null);
    if (!info) return json({ error: 'upload not found' }, 400);
    item = { id: b.id, kind: 'image', pathname: b.pathname, contentType: b.contentType ?? info.contentType ?? null, size: info.size, at: Date.now() };
  } else {
    return json({ error: 'bad kind' }, 400);
  }
  const row = await store.add(item);
  return json({ ok: true, seq: row.seq });
}
