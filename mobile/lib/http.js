// One bearer token for everything (MDA_RELAY_TOKEN). The phone stores it after a one-time entry; the Mac keeps
// it in the Keychain.

import { createHash, timingSafeEqual } from 'node:crypto';

const digest = (s) => createHash('sha256').update(s).digest();

/** Returns a 401 Response when the request isn't authorized, else null. */
export function deny(request) {
  const want = process.env.MDA_RELAY_TOKEN;
  if (!want || want.length < 24) return json({ error: 'relay token not configured' }, 500);
  const got = (request.headers.get('authorization') ?? '').replace(/^Bearer\s+/i, '');
  return got && timingSafeEqual(digest(got), digest(want)) ? null : json({ error: 'unauthorized' }, 401);
}

export function json(body, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json', 'cache-control': 'no-store' } });
}

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** Item ids come from the phone: short, URL-safe. */
export const validId = (id) => typeof id === 'string' && /^[A-Za-z0-9_-]{8,40}$/.test(id);

export const num = (v, d) => (Number.isFinite(Number(v)) ? Number(v) : d);
