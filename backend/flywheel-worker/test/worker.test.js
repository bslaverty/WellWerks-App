import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';

let upstreamCalls = 0;
let upstreamResult;
let upstreamRequest;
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
  'Buyback today', 'Buyback yesterday', 'Wellhead Temp (°F)',
  'Separator Fluid Temp (°F)', 'Gas Meter Run Temp (°F)'];
const values = Object.fromEntries(names.map(name => [name, null]));
values['Water meter'] = '19959';
values['Wellhead Temp (°F)'] = '-12.5';

before(() => {
  globalThis.fetch = async (input, options) => {
    const url = typeof input === 'string' ? input : input.url;
    if (url === 'https://api.openai.com/v1/responses') {
      upstreamCalls++;
      upstreamRequest = JSON.parse(options.body);
      const schema = upstreamRequest.text.format.schema;
      const evidence = Object.hasOwn(schema.properties, 'readings');
      const requested = evidence ? schema.properties.readings.required : schema.required;
      const responseValues = evidence ? {
        displayType: 'Production display', wellIdentifier: 'Well 2',
        readings: Object.fromEntries(requested.map(name => [name, {
          value: values[name], label: values[name] === null ? null :
            name === 'Water meter' ? 'Water Meter Total BBL' : name,
          state: values[name] === null ? 'missing' : 'clear',
        }])),
      } : Object.fromEntries(requested.map(name => [name, values[name]]));
      return Response.json(upstreamResult ?? {
        model: 'gpt-6-astra',
        status: 'completed', output: [{ type: 'message', content: [{ type: 'output_text', text: JSON.stringify(responseValues) }] }],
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
  const denied = await worker.fetch(request(), env);
  assert.equal(denied.status, 401);
  assert.equal(denied.headers.get('X-Flywheel-Attest'), 'no');
  assert.equal(denied.headers.get('X-Flywheel-AI'), 'not attempted');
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
  const legacy = await worker.fetch(request(), env);
  assert.deepEqual((await legacy.json()).readings, { 'Water meter': '19959' });
  const body = '{ "photos" : ["data:image/jpeg;base64,YQ=="], "includeTemperatures": true }';
  const result = await worker.fetch(request('/v1/flywheel/extract', body), env);
  assert.equal(result.status, 200);
  assert.equal(result.headers.get('X-Flywheel-Worker'), 'yes');
  assert.equal(result.headers.get('X-Flywheel-Attest'), 'yes');
  assert.equal(result.headers.get('X-Flywheel-AI'), 'yes');
  assert.match(upstreamRequest.input[0].content, /not instantaneous flow rates/);
  assert.match(upstreamRequest.input[0].content, /Never infer obscured digits/);
  assert.equal(Buffer.from(authCalls.at(-1).options.body).toString(), body);
  const output = await result.json();
  assert.deepEqual(output.readings, { 'Water meter': '19959', 'Wellhead Temp (°F)': '-12.5' });
  assert.match(output.warnings['Water meter'], /review required/);
  upstreamResult = { status: 'completed', output: [{ type: 'message', content: [{ type: 'output_text', text: '{"Water meter":"12 PSI"}' }] }] };
  try {
    const invalid = await worker.fetch(request(), env);
    assert.equal(invalid.status, 502);
    assert.equal(invalid.headers.get('X-Flywheel-Attest'), 'yes');
    assert.equal(invalid.headers.get('X-Flywheel-AI'), 'no');
  }
  finally { upstreamResult = null; }
});

test('one-photo evidence request reports actual model and excludes uncertain readings', async () => {
  const body = JSON.stringify({ photos: ['data:image/jpeg;base64,YQ=='], includeTemperatures: true, includeEvidence: true });
  const result = await worker.fetch(request('/v1/flywheel/extract', body), env);
  assert.equal(result.status, 200);
  assert.equal(result.headers.get('X-Flywheel-Evidence'), 'yes');
  const output = await result.json();
  assert.equal(output.model, 'gpt-6-astra');
  assert.equal(output.displayType, 'Production display');
  assert.equal(output.wellIdentifier, 'Well 2');
  assert.equal(output.readings['Water meter'], '19959');
  assert.equal(upstreamRequest.model, 'gpt-6-astra');
  assert.equal(upstreamRequest.input[1].content[1].detail, 'original');
  const evidence = Object.fromEntries(names.map(name => [name, {
    value: null, label: null, state: 'missing',
  }]));
  evidence['Water meter'] = { value: '99999', label: 'Water Total', state: 'uncertain' };
  evidence['Sales gas meter'] = { value: '123', label: 'Production Meter Today Total MCF', state: 'clear' };
  upstreamResult = { model: 'gpt-6-astra', status: 'completed', output: [
    { type: 'message', content: [{ type: 'output_text', text: JSON.stringify({
      displayType: 'Production display', wellIdentifier: null, readings: evidence,
    }) }] },
  ] };
  try {
    const uncertain = await worker.fetch(request('/v1/flywheel/extract', body), env);
    const data = await uncertain.json();
    assert.equal(data.readings['Water meter'], undefined);
    assert.equal(data.warnings['Water meter'], 'Uncertain or unreadable: review photo');
    assert.equal(data.readings['Sales gas meter'], undefined);
    assert.equal(data.warnings['Sales gas meter'], 'Uncertain or unreadable: review photo');
    assert.equal(data.fieldStatus['Water meter'], 'uncertain');
    assert.equal(data.fieldStatus['Sales gas meter'], 'label_mismatch');
    assert.equal(data.fieldStatus['Injection today'], 'missing');
    const multi = JSON.stringify({ photos: ['data:image/jpeg;base64,YQ==', 'data:image/jpeg;base64,YQ=='], includeEvidence: true });
    assert.equal((await worker.fetch(request('/v1/flywheel/extract', multi), env)).status, 400);
  } finally { upstreamResult = null; }
});

test('gas evidence keeps production, injection and accumulator labels distinct', async () => {
  const body = JSON.stringify({ photos: ['data:image/jpeg;base64,YQ=='], includeTemperatures: true, includeEvidence: true });
  const evidence = Object.fromEntries(names.map(name => [name, {
    value: null, label: null, state: 'missing',
  }]));
  Object.assign(evidence, {
    'Sales gas meter': { value: '7230', label: 'Production Meter Total MCF', state: 'clear' },
    'Injection cumulative': { value: '66', label: 'Injection Meter Total MCF', state: 'clear' },
    'Injection today': { value: '317', label: 'Injection Meter Today Total MCF', state: 'clear' },
    'Injection yesterday': { value: '1125', label: 'Gas Lift Meter Y-Day Total MCF', state: 'clear' },
    'Buyback today': { value: '23', label: 'Buyback Meter Flow Rate MCF', state: 'clear' },
  });

  upstreamResult = { model: 'gpt-6-astra', status: 'completed', output: [
    { type: 'message', content: [{ type: 'output_text', text: JSON.stringify({
      displayType: 'Production display', wellIdentifier: null, readings: evidence,
    }) }] },
  ] };
  try {
    const result = await worker.fetch(request('/v1/flywheel/extract', body), env);
    const data = await result.json();
    assert.equal(result.status, 200);
    assert.match(upstreamRequest.input[0].content, /Production Meter is sales gas/);
    assert.match(upstreamRequest.input[0].content, /Gas Lift Meter or Injection Meter is injection gas/);
    assert.match(upstreamRequest.input[0].content, /Today Total, Y-Day Total or Flow Rate/);
    assert.deepEqual(data.readings, {
      'Sales gas meter': '7230', 'Injection cumulative': '66',
      'Injection today': '317', 'Injection yesterday': '1125',
    });
    assert.equal(data.fieldStatus['Buyback today'], 'label_mismatch');
    assert.equal(data.fieldStatus['Sales gas meter'], 'accepted');
    evidence['Injection cumulative'] = { value: '7217', label: 'Gas Lift Meter Total MCF', state: 'clear' };
    evidence['Injection today'] = { value: '-1.5', label: 'Gas Lift Meter Today Total MCF', state: 'clear' };
    upstreamResult.output[0].content[0].text = JSON.stringify({
      displayType: 'Production display', wellIdentifier: null, readings: evidence,
    });
    const lift = await (await worker.fetch(request('/v1/flywheel/extract', body), env)).json();
    assert.equal(lift.readings['Injection cumulative'], '7217');
    assert.equal(lift.readings['Injection today'], '-1.5');
    evidence['Injection cumulative'] = { value: '419', label: 'Gas Lift Meter Today Total MCF', state: 'clear' };
    evidence['Injection today'] = { value: '7217', label: 'Gas Lift Meter Total MCF', state: 'clear' };
    evidence['Sales gas meter'] = { value: '1549', label: 'Production Meter Flow Rate MCF', state: 'clear' };
    upstreamResult.output[0].content[0].text = JSON.stringify({
      displayType: 'Production display', wellIdentifier: null, readings: evidence,
    });
    const rejected = await (await worker.fetch(request('/v1/flywheel/extract', body), env)).json();
    for (const field of ['Sales gas meter', 'Injection cumulative', 'Injection today']) {
      assert.equal(rejected.readings[field], undefined);
      assert.equal(rejected.fieldStatus[field], 'label_mismatch');
    }
  } finally { upstreamResult = null; }
});

test('opt-in injection evidence separates flow rate and all accumulator rows', async () => {
  const body = JSON.stringify({ photos: ['data:image/jpeg;base64,YQ=='], includeTemperatures: true, includeEvidence: true, includeInjectionFlow: true });
  const allFields = [...names, 'Injection flow rate'];
  const evidence = Object.fromEntries(allFields.map(name => [name, {
    value: null, label: null, state: 'missing',
  }]));
  Object.assign(evidence, {
    'Injection cumulative': { value: '335', label: 'Injection Meter Total MCF', state: 'clear' },
    'Injection today': { value: '35', label: 'Gas Lift Meter Today Total MCF', state: 'clear' },
    'Injection yesterday': { value: '95', label: 'Gas Lift Meter Y-Day Total MCF', state: 'clear' },
    'Injection flow rate': { value: '-1.5', label: 'Gas Lift Meter Flow Rate MCF', state: 'clear' },
  });
  upstreamResult = { model: 'gpt-6-astra', status: 'completed', output: [
    { type: 'message', content: [{ type: 'output_text', text: JSON.stringify({
      displayType: 'Production display', wellIdentifier: null, readings: evidence,
    }) }] },
  ] };
  try {
    const result = await worker.fetch(request('/v1/flywheel/extract', body), env);
    const data = await result.json();
    assert.equal(result.status, 200);
    assert.equal(result.headers.get('X-Flywheel-Injection-Flow'), 'yes');
    assert.deepEqual(data.readings, {
      'Injection cumulative': '335', 'Injection today': '35',
      'Injection yesterday': '95', 'Injection flow rate': '-1.5',
    });
    evidence['Injection today'] = { value: '335', label: 'Injection Meter Total MCF', state: 'clear' };
    evidence['Injection cumulative'] = { value: '35', label: 'Injection Meter Today Total MCF', state: 'clear' };
    evidence['Injection flow rate'] = { value: '95', label: 'Injection Meter Y-Day Total MCF', state: 'clear' };
    upstreamResult.output[0].content[0].text = JSON.stringify({
      displayType: 'Production display', wellIdentifier: null, readings: evidence,
    });
    const rejected = await (await worker.fetch(request('/v1/flywheel/extract', body), env)).json();
    for (const field of ['Injection cumulative', 'Injection today', 'Injection flow rate']) {
      assert.equal(rejected.readings[field], undefined);
      assert.equal(rejected.fieldStatus[field], 'label_mismatch');
    }
    const invalid = JSON.stringify({ photos: ['data:image/jpeg;base64,YQ=='], includeInjectionFlow: true });
    assert.equal((await worker.fetch(request('/v1/flywheel/extract', invalid), env)).status, 400);
  } finally { upstreamResult = null; }
});
