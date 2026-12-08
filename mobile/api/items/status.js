// GET /api/items/status?ids=a,b: for the phone's list — queued (sent, waiting for the Mac) / delivered.

import { deny, json, validId } from '../../lib/http.js';
import { getStore } from '../../lib/store.js';

export async function GET(request) {
  const no = deny(request); if (no) return no;
  const ids = (new URL(request.url).searchParams.get('ids') ?? '').split(',').filter(validId).slice(0, 50);
  return json({ status: await getStore().status(ids) });
}
