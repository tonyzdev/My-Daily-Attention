// POST /api/items/ack { seqs: [n…] }: the Mac has committed these items. Deletes the Blob object and the row,
// and remembers the id as delivered (for the phone's status). Acking twice is harmless.
// At most once an hour it also sweeps orphaned uploads (see blobs.sweepOrphans).

import { blobDelete, sweepOrphans } from '../../lib/blobs.js';
import { deny, json } from '../../lib/http.js';
import { getStore } from '../../lib/store.js';

export async function POST(request) {
  const no = deny(request); if (no) return no;
  const b = await request.json().catch(() => null);
  const seqs = Array.isArray(b?.seqs) ? b.seqs.filter(Number.isInteger).slice(0, 100) : null;
  if (!seqs) return json({ error: 'bad seqs' }, 400);
  const store = getStore();
  const done = [];
  for (const seq of seqs) {
    const row = await store.bySeq(seq);
    if (!row) continue;
    if (row.kind === 'image' && row.pathname) await blobDelete(row.pathname).catch(() => {});
    await store.remove(row);
    done.push(row.id);
  }
  if (await store.once('sweep', 3600)) {
    await sweepOrphans(await store.queuedPathnames()).catch((e) => console.error('sweep failed', e));
  }
  return json({ ok: true, acked: done });
}
