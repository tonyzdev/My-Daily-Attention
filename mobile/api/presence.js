// POST /api/presence: the phone page is open. For the next few minutes the Mac's wait holds the connection
// (true long poll), so an item arrives on the Mac within about a second. Otherwise the wait returns at once and
// the Mac checks back after `retryAfter` — see README for why (Hobby memory allowance).

import { deny, json, num } from '../lib/http.js';
import { getStore } from '../lib/store.js';

export async function POST(request) {
  const no = deny(request); if (no) return no;
  await getStore().touchPresence(num(process.env.MDA_PRESENCE_SECONDS, 180));
  return json({ ok: true });
}
