// GET /api/items/file?seq=<n>: the image of a queued item, streamed from the private store.

import { blobResponse } from '../../lib/blobs.js';
import { deny, json, num } from '../../lib/http.js';
import { getStore } from '../../lib/store.js';

export async function GET(request) {
  const no = deny(request); if (no) return no;
  const row = await getStore().bySeq(num(new URL(request.url).searchParams.get('seq'), -1));
  if (!row || row.kind !== 'image') return json({ error: 'not found' }, 404);
  return (await blobResponse(row.pathname, row.contentType)) ?? json({ error: 'blob missing' }, 404);
}
