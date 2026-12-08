// GET /api/items/file?seq=<n>: the image of a queued item, streamed from the private store.
// 404 with { missing: true } only when it is definitely gone (no such row, or Blob says 404): the Mac acks those.
// Anything else (Blob errors, timeouts) is a 502 and the Mac tries again later.

import { blobResponse } from '../../lib/blobs.js';
import { deny, json, num } from '../../lib/http.js';
import { getStore } from '../../lib/store.js';

export async function GET(request) {
  const no = deny(request); if (no) return no;
  const row = await getStore().bySeq(num(new URL(request.url).searchParams.get('seq'), -1));
  if (!row || row.kind !== 'image') return json({ error: 'not found', missing: true }, 404);
  try {
    return (await blobResponse(row.pathname, row.contentType)) ?? json({ error: 'blob missing', missing: true }, 404);
  } catch (e) {
    return json({ error: `blob read failed: ${String(e?.message ?? e)}` }, 502);
  }
}
