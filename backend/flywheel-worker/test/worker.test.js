import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';

let upstreamCalls = 0;
let upstreamResult;
let authStatus = 204;
let authCalls = [];
const originalFetch = globalThis.fetch;
const keyId = Buffer.alloc(32, 1).toString('base64');
const challenge = Buffer.alloc(32, 2).toString('base64url');
const allow = { limit: async () => ({ success: true }) };
const env = {
  APP_ATTEST_TEAM_ID: 'ABCDEFGHIJ', APP_ATTEST_BUNDLE_ID: 'com.example.app', OPENAI_API_KEY: 'test-only',
  IP_LIMITER: allow, USER_LIMITER: allow,
  FLYWHEEL_ATTEST: { idFromName: name => name, get: name => ({ fetch: async (url, options) => {
    authCalls.push({ name, url, options });
    if (url.endsWith('/challenge')) return Response.json({ challenge, expiresInSeconds: 300 });
    return new Response(null, { status: authStatus });
  } }) },
  FLYWHEEL_QUOTA: { idFromName: name => name, get: () => ({ fetch: async () => new Response(null, { status: 204 }) }) },
};
const names = ['Tubing pressure', 'Casing pressure', 'Static pressure (flowline)',
  'Oil meter', 'Water meter', 'Sales gas meter', 'Injection cumulative',
  'Injection today', 'Injection yesterday', 'Buyback cumulative',
  'Buyback today', 'Buyback yesterday'];
const values = Object.fromEntries(names.map(name => [name, null]));
values['Water meter'] = '19959';

before(() => {
  globalThis.fetch = async input => {
    const url = typeof input === 'string' ? input : input.url;
    if (url === 'https://api.openai.com/v1/responses') {
      upstreamCalls++;
      return Response.json(upstreamResult ?? {
        status: 'completed', output: [{ type: 'message', content: [{ type: 'output_text', text: JSON.stringify(values) }] }],
      });
    }
    throw new Error('Unexpected request');
  };
});
after(() => { globalThis.fetch = originalFetch; });

function request(path = '/v1/flywheel/extract', body = JSON.stringify({ photos: ['data:image/jpeg;base64,YQ=='] }), headers = {}) {
  return new Request(`https://worker.example${path}`, {
    method: 'POST', headers: { 'CF-Connecting-IP': '192.0.2.1', 'Content-Type': 'application/json',
      'X-App-Attest-Key': keyId, 'X-App-Attest-Challenge': challenge, 'X-App-Attest-Assertion': 'YQ==', ...headers }, body,
  });
}

test('challenge and registration route to the key object and rate limit every valid key', async () => {
  authCalls = [];
  const challengeResponse = await worker.fetch(request('/v1/app-attest/challenge', JSON.stringify({ keyId, purpose: 'register' })), env);
  assert.equal(challengeResponse.status, 200);
  assert.deepEqual(await challengeResponse.json(), { challenge, expiresInSeconds: 300 });
  const register = JSON.stringify({ keyId, challenge, attestation: 'YQ==' });
  assert.equal((await worker.fetch(request('/v1/app-attest/register', register), env)).status, 204);
  assert.equal(authCalls[0].name, keyId);
  assert.match(authCalls[1].url, /\/register$/);
  const blocked = { limit: async () => ({ success: false }) };
  for (const [path, body] of [['/v1/app-attest/challenge', JSON.stringify({ keyId, purpose: 'register' })], ['/v1/app-attest/register', register], ['/v1/flywheel/extract', '{}']]) {
    assert.equal((await worker.fetch(request(path, body), { ...env, USER_LIMITER: blocked })).status, 429);
    assert.equal((await worker.fetch(request(path, body), { ...env, IP_LIMITER: blocked })).status, 429);
  }
});

test('rejects invalid authentication, unavailable services, bad JSON and oversized bodies', async () => {
  const start = upstreamCalls;
  assert.equal((await worker.fetch(request(), { ...env, APP_ATTEST_BUNDLE_ID: '' })).status, 503);
  assert.equal((await worker.fetch(request('/v1/flywheel/extract', '{}', { 'X-App-Attest-Key': 'invalid' }), env)).status, 401);
  authStatus = 401;
  assert.equal((await worker.fetch(request(), env)).status, 401);
  authStatus = 503;
  assert.equal((await worker.fetch(request(), env)).status, 503);
  authStatus = 204;
  assert.equal((await worker.fetch(request('/v1/flywheel/extract', '{'), env)).status, 400);
  assert.equal((await worker.fetch(request('/v1/flywheel/extract', 'x'.repeat(8 * 1024 * 1024 + 1)), env)).status, 413);
  assert.equal((await worker.fetch(request('/v1/app-attest/register', 'x'.repeat(65537)), env)).status, 413);
  assert.equal(upstreamCalls, start);
});

test('preserves quota, image validation and exact extraction body', async () => {
  const start = upstreamCalls;
  const exhausted = { idFromName: name => name, get: () => ({ fetch: async () => new Response(null, { status: 429 }) }) };
  assert.equal((await worker.fetch(request(), { ...env, FLYWHEEL_QUOTA: exhausted })).status, 429);
  assert.equal((await worker.fetch(request('/v1/flywheel/extract', JSON.stringify({ photos: ['https://example.test/a.jpg'] })), env)).status, 400);
  assert.equal((await worker.fetch(request('/v1/flywheel/extract', JSON.stringify({ photos: ['data:image/jpeg;base64,'] })), env)).status, 400);
  assert.equal(upstreamCalls, start);
  const body = '{ "photos" : ["data:image/jpeg;base64,YQ=="] }';
  const result = await worker.fetch(request('/v1/flywheel/extract', body), env);
  assert.equal(result.status, 200);
  assert.equal(Buffer.from(authCalls.at(-1).options.body).toString(), body);
  const output = await result.json();
  assert.deepEqual(output.readings, { 'Water meter': '19959' });
  assert.match(output.warnings['Water meter'], /review required/);
  upstreamResult = { status: 'completed', output: [{ type: 'message', content: [{ type: 'output_text', text: '{"Water meter":"12 PSI"}' }] }] };
  try { assert.equal((await worker.fetch(request(), env)).status, 502); }
  finally { upstreamResult = null; }
});
