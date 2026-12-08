// GET /api/config: tells the page where images go (Vercel Blob, or the dev server's local store).

import { isLocalBlob } from '../lib/blobs.js';
import { deny, json } from '../lib/http.js';

export async function GET(request) {
  const no = deny(request); if (no) return no;
  return json({ blob: isLocalBlob() ? 'local' : 'vercel' });
}
