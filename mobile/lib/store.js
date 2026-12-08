// Queue of items waiting for the Mac. Upstash Redis in production; an in-process map for local dev.
//
// Layout (Redis):
//   mda:seq                  INCR counter; each item gets the next seq
//   mda:queue                sorted set, score = seq, member = item JSON (unique: it carries the id)
//   mda:delivered:<id>       "1", 7-day TTL: lets the phone show "delivered to Mac" after the row is gone
//   mda:presence             "1", short TTL: the phone page is open, so the Mac's wait should hold
//
// The Mac waits with after=<highest seq it acked>. Items it received but failed to ack stay in the queue and
// come back on the next wait; the Mac dedupes them by id.

import { Redis } from '@upstash/redis';

const K = { seq: 'mda:seq', queue: 'mda:queue', presence: 'mda:presence', delivered: (id) => `mda:delivered:${id}` };
const DELIVERED_TTL = 7 * 86400;

class RedisStore {
  constructor(redis) { this.r = redis; }
  async add(item) {
    const seq = await this.r.incr(K.seq);
    const row = { ...item, seq };
    await this.r.zadd(K.queue, { score: seq, member: JSON.stringify(row) });
    return row;
  }
  async after(seq, limit = 20) {
    const rows = await this.r.zrange(K.queue, `(${seq}`, '+inf', { byScore: true, offset: 0, count: limit });
    return rows.map(parse);
  }
  async head() { return Number((await this.r.get(K.seq)) ?? 0); }
  /** One command for the idle check: highest seq and whether the phone page is open. */
  async peek() { const [seq, p] = await this.r.mget(K.seq, K.presence); return { head: Number(seq ?? 0), present: !!p }; }
  async bySeq(seq) {
    const rows = await this.r.zrange(K.queue, seq, seq, { byScore: true });
    return rows.map(parse)[0] ?? null;
  }
  async remove(row) {
    const p = this.r.pipeline();
    p.zremrangebyscore(K.queue, row.seq, row.seq);
    p.set(K.delivered(row.id), 1, { ex: DELIVERED_TTL });
    await p.exec();
  }
  async status(ids) {
    if (ids.length === 0) return {};
    const queued = new Set((await this.r.zrange(K.queue, 0, -1)).map((m) => parse(m).id));
    const delivered = await this.r.mget(...ids.map(K.delivered));
    return Object.fromEntries(ids.map((id, i) => [id, delivered[i] ? 'delivered' : queued.has(id) ? 'queued' : 'unknown']));
  }
  async touchPresence(seconds) { await this.r.set(K.presence, 1, { ex: seconds }); }
  async present() { return (await this.r.exists(K.presence)) === 1; }
}

// Upstash may hand back a parsed object (automatic deserialization) or the raw string.
function parse(m) { return typeof m === 'string' ? JSON.parse(m) : m; }

class MemoryStore {
  constructor() { this.seq = 0; this.queue = []; this.delivered = new Set(); this.presenceUntil = 0; }
  async add(item) { const row = { ...item, seq: ++this.seq }; this.queue.push(row); return row; }
  async after(seq, limit = 20) { return this.queue.filter((r) => r.seq > seq).slice(0, limit); }
  async head() { return this.seq; }
  async peek() { return { head: this.seq, present: Date.now() < this.presenceUntil }; }
  async bySeq(seq) { return this.queue.find((r) => r.seq === seq) ?? null; }
  async remove(row) { this.queue = this.queue.filter((r) => r.seq !== row.seq); this.delivered.add(row.id); }
  async status(ids) {
    return Object.fromEntries(ids.map((id) => [id, this.delivered.has(id) ? 'delivered' : this.queue.some((r) => r.id === id) ? 'queued' : 'unknown']));
  }
  async touchPresence(seconds) { this.presenceUntil = Date.now() + seconds * 1000; }
  async present() { return Date.now() < this.presenceUntil; }
}

let store;
export function getStore() {
  if (store) return store;
  const url = process.env.KV_REST_API_URL ?? process.env.UPSTASH_REDIS_REST_URL;
  const token = process.env.KV_REST_API_TOKEN ?? process.env.UPSTASH_REDIS_REST_TOKEN;
  if (url && token) store = new RedisStore(new Redis({ url, token }));
  else if (process.env.MDA_DEV === '1') store = new MemoryStore();
  else throw new Error('No Redis configured (KV_REST_API_URL / KV_REST_API_TOKEN)');
  return store;
}
