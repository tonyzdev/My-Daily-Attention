// POST /api/upload: issues a short-lived client token so the phone uploads the image straight to the private
// Blob store (the body never passes through a function, so the 4.5 MB request limit doesn't apply).

import { handleUpload } from '@vercel/blob/client';
import { deny, json } from '../lib/http.js';

export async function POST(request) {
  const no = deny(request); if (no) return no;
  const body = await request.json().catch(() => null);
  if (!body || typeof body !== 'object') return json({ error: 'bad json' }, 400);
  try {
    const res = await handleUpload({
      request,
      body,
      onBeforeGenerateToken: async (pathname) => {
        if (!/^inbox\/[A-Za-z0-9._-]+$/.test(pathname)) throw new Error('bad pathname');
        return {
          allowedContentTypes: ['image/*'],
          maximumSizeInBytes: 50 * 1024 * 1024,
          addRandomSuffix: true,        // unguessable even if the store were ever made public
          validUntil: Date.now() + 10 * 60_000,
        };
      },
      // No onUploadCompleted: the phone registers the item itself (POST /api/items) once the upload resolves,
      // which also works where Blob can't call back (local dev).
    });
    return json(res);
  } catch (e) {
    return json({ error: String(e?.message ?? e) }, 400);
  }
}
