// Connect from B-Code Ops: a one-time ticket, signed by ops with an ed25519 key, that logs an
// admin in without a password. B-Code holds only ops' public key (OPS_CONNECT_PUBLIC_KEY), so
// nothing here can create a ticket. Format: base64url(JSON) + "." + base64url(signature).
import crypto from 'node:crypto';

const SKEW_S = 30;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const fail = () => { throw new Error('bad ticket'); };

/** Returns { sub, jti } or throws Error('bad ticket'). The caller still checks jti was never used. */
export function verifyTicket(ticket, { publicKeyPem, audience, now = Date.now() }) {
  if (!publicKeyPem || typeof ticket !== 'string') fail();
  const parts = ticket.split('.');
  if (parts.length !== 2 || !parts[0] || !parts[1]) fail();
  let key;
  try { key = crypto.createPublicKey(String(publicKeyPem).replace(/\\n/g, '\n')); } catch { fail(); }
  let ok = false;
  try { ok = crypto.verify(null, Buffer.from(parts[0]), key, Buffer.from(parts[1], 'base64url')); } catch { ok = false; }
  if (!ok) fail();
  let p;
  try { p = JSON.parse(Buffer.from(parts[0], 'base64url').toString('utf8')); } catch { fail(); }
  const t = Math.floor(now / 1000);
  if (!p || p.v !== 1 || p.aud !== audience) fail();
  if (typeof p.sub !== 'string' || !p.sub || !UUID.test(String(p.jti))) fail();
  if (!Number.isInteger(p.exp) || !Number.isInteger(p.iat)) fail();
  if (t > p.exp + SKEW_S || p.iat > t + SKEW_S) fail();
  return { sub: p.sub, jti: p.jti };
}
