// GET /api/items/wait?after=<seq>&hold=<s>: the Mac's long poll.
// Items after <seq> → returned at once. None → if the phone page is open (it pings /api/presence) or
// MDA_HOLD_ALWAYS=1, hold and re-check every MDA_CHECK_MS until one arrives or the hold ends; else return empty
// with retryAfter (the Mac checks back then). Holding all day would keep a 2 GB instance alive around the clock
// (~$21/month on Pro at hkg1 rates); holding only while the page is open costs next to nothing.

import { deny, json, num, sleep } from '../../lib/http.js';
import { getStore } from '../../lib/store.js';

export const maxDuration = 300;

export async function GET(request) {
  const no = deny(request); if (no) return no;
  const q = new URL(request.url).searchParams;
  const store = getStore();
  let after = num(q.get('after'), 0);
  const { head, present } = await store.peek();             // one Redis command when idle
  // A cursor ahead of the counter means the queue store was reset: start over (the Mac dedupes by item id).
  if (after > head) after = 0;
  if (head > after) {
    const items = await store.after(after);
    if (items.length) return json({ items });
  }
  if (process.env.MDA_HOLD_ALWAYS !== '1' && !present) {
    return json({ items: [], retryAfter: num(process.env.MDA_IDLE_RETRY_SECONDS, 8) });
  }
  const hold = Math.min(num(q.get('hold'), 50), maxDuration - 10) * 1000;
  const every = num(process.env.MDA_CHECK_MS, 700);
  const end = Date.now() + hold;
  while (Date.now() + every < end && !request.signal?.aborted) {
    await sleep(every);
    if ((await store.head()) > after) {
      const items = await store.after(after);
      if (items.length) return json({ items });
    }
  }
  return json({ items: [], retryAfter: 0 });
}
