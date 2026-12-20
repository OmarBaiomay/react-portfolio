// Run: cd server && npm test
import { test } from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { verifyTicket } from './ops-connect.js';

const AUD = 'https://app.bcodetech.com';
const { privateKey, publicKey } = crypto.generateKeyPairSync('ed25519');
const PUB = publicKey.export({ type: 'spki', format: 'pem' });
const NOW = Date.UTC(2026, 11, 21, 10, 0, 0);

// Same format as B-Code Ops' signTicket.
function ticket(over = {}, key = privateKey) {
  const iat = Math.floor(NOW / 1000);
  const payload = { v: 1, aud: AUD, sub: 'omar@x.test', iat, exp: iat + 60, jti: crypto.randomUUID(), ...over };
  const body = Buffer.from(JSON.stringify(payload)).toString('base64url');
  return `${body}.${crypto.sign(null, Buffer.from(body), key).toString('base64url')}`;
}
const opts = (over = {}) => ({ publicKeyPem: PUB, audience: AUD, now: NOW, ...over });

test('ticket good', () => {
  const t = ticket();
  const r = verifyTicket(t, opts());
  assert.equal(r.sub, 'omar@x.test');
  assert.match(r.jti, /^[0-9a-f-]{36}$/);
});

test('ticket accepts the public key with \\n written out, as in .env files', () => {
  assert.equal(verifyTicket(ticket(), opts({ publicKeyPem: PUB.replace(/\n/g, '\\n') })).sub, 'omar@x.test');
});

test('ticket expired 31 s past exp', () => {
  assert.throws(() => verifyTicket(ticket(), opts({ now: NOW + 91_000 })), /bad ticket/);
  assert.equal(verifyTicket(ticket(), opts({ now: NOW + 89_000 })).sub, 'omar@x.test');
});

test('ticket from the future is refused', () => {
  assert.throws(() => verifyTicket(ticket({ iat: NOW / 1000 + 120, exp: NOW / 1000 + 180 }), opts()), /bad ticket/);
});

test('ticket wrong aud', () => {
  assert.throws(() => verifyTicket(ticket({ aud: 'https://stage-app.bcodetech.com' }), opts()), /bad ticket/);
});

test('ticket signed by another key', () => {
  const other = crypto.generateKeyPairSync('ed25519').privateKey;
  assert.throws(() => verifyTicket(ticket({}, other), opts()), /bad ticket/);
});

test('ticket with a bad payload or v != 1', () => {
  for (const t of ['', 'abc', 'a.b.c', `${Buffer.from('not json').toString('base64url')}.xx`, ticket({ v: 2 }), ticket({ jti: 'x' }), ticket({ sub: '' })]) {
    assert.throws(() => verifyTicket(t, opts()), /bad ticket/, t);
  }
});

test('ticket tampered sub', () => {
  const [body, sig] = ticket().split('.');
  const p = JSON.parse(Buffer.from(body, 'base64url').toString());
  p.sub = 'attacker@x.test';
  assert.throws(() => verifyTicket(`${Buffer.from(JSON.stringify(p)).toString('base64url')}.${sig}`, opts()), /bad ticket/);
});

test('no public key means no Connect', () => {
  assert.throws(() => verifyTicket(ticket(), opts({ publicKeyPem: '' })), /bad ticket/);
});
