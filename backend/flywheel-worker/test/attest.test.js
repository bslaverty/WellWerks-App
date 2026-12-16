import { test } from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { createHash, generateKeyPairSync, sign, X509Certificate } from 'node:crypto';
import { rootCertificates } from 'node:tls';
import { encode } from 'cbor2';
import { verifyAssertion, verifyAttestation } from 'node-app-attest';
import { parseAuthenticatorExtensions } from 'node-app-attest/src/verifyAttestation.js';
import { FlywheelAttest, verifyProductionAttestation } from '../src/attest.js';

const keyId = Buffer.alloc(32, 1).toString('base64');
const env = { APP_ATTEST_TEAM_ID: 'ABCDEFGHIJ', APP_ATTEST_BUNDLE_ID: 'com.example.app' };

function fixture(overrides = {}) {
  const db = new DatabaseSync(':memory:');
  const sql = { exec(statement, ...params) {
    if (statement.startsWith('CREATE')) { db.exec(statement); return { toArray: () => [] }; }
    const prepared = db.prepare(statement);
    if (statement.startsWith('SELECT')) return { toArray: () => prepared.all(...params) };
    prepared.run(...params);
    return { toArray: () => [] };
  } };
  const storage = { sql, transactionSync(callback) {
    db.exec('BEGIN');
    try { const result = callback(); db.exec('COMMIT'); return result; }
    catch (error) { db.exec('ROLLBACK'); throw error; }
  } };
  let count = 0;
  let signedPayload;
  const verifier = {
    verifyAttestation(options) {
      assert.equal(options.allowDevelopmentEnvironment, false);
      assert.deepEqual(options.authenticatorExtensions.allowedValidationCategories, [2]);
      return { keyId, publicKey: 'public key', environment: 'production' };
    },
    verifyAssertion(options) { signedPayload = options.payload; return { signCount: ++count }; },
  };
  const service = new FlywheelAttest({ storage }, env, { ...verifier, ...overrides });
  const post = (path, body, headers = {}) => service.fetch(new Request(`https://attest.internal/${path}`, { method: 'POST', headers, body }));
  const challenge = async purpose => (await (await post('challenge', JSON.stringify({ keyId, purpose }))).json()).challenge;
  return { db, post, challenge, payload: () => signedPayload };
}

test('registers once and consumes extraction challenges with monotonic counters', async () => {
  const instance = fixture();
  const registration = await instance.challenge('register');
  const register = JSON.stringify({ keyId, challenge: registration, attestation: 'YQ==' });
  assert.equal((await instance.post('register', register)).status, 204);
  assert.equal((await instance.post('register', register)).status, 401);
  const challenge = await instance.challenge('extract');
  const body = '{"photos": []}';
  const headers = { 'X-App-Attest-Key': keyId, 'X-App-Attest-Challenge': challenge, 'X-App-Attest-Assertion': 'YQ==' };
  const results = await Promise.all([instance.post('extract', body, headers), instance.post('extract', body, headers)]);
  assert.deepEqual(results.map(result => result.status).sort(), [204, 401]);
  assert.deepEqual(instance.payload(), Buffer.from(`wellwerks-flywheel-extract-v1\n${challenge}\n${body}`));
  assert.equal(instance.db.prepare('SELECT counter FROM device').get().counter, 1);
});

test('expired challenges are rejected and missing app configuration fails closed', async () => {
  const instance = fixture();
  const challenge = await instance.challenge('register');
  instance.db.prepare('UPDATE challenges SET expires = 0').run();
  assert.equal((await instance.post('register', JSON.stringify({ keyId, challenge, attestation: 'YQ==' }))).status, 401);
  const invalid = new FlywheelAttest({ storage: { sql: { exec() {} } } }, {});
  assert.equal((await invalid.fetch(new Request('https://attest.internal/challenge', { method: 'POST' }))).status, 503);
});

test('registration is single-use under concurrency and real verifier rejects malformed attestation', async () => {
  const instance = fixture();
  const challenge = await instance.challenge('register');
  const body = JSON.stringify({ keyId, challenge, attestation: 'YQ==' });
  const results = await Promise.all([instance.post('register', body), instance.post('register', body)]);
  assert.deepEqual(results.map(result => result.status).sort(), [204, 401]);
  const real = fixture({ verifyAttestation });
  const realChallenge = await real.challenge('register');
  assert.equal((await real.post('register', JSON.stringify({ keyId, challenge: realChallenge, attestation: 'YQ==' }))).status, 401);
  assert.equal(real.db.prepare('SELECT COUNT(*) AS count FROM device').get().count, 0);
  assert.throws(() => verifyProductionAttestation({ attestation: Buffer.from('a') }));
  const development = fixture({ verifyAttestation: () => ({ keyId, publicKey: 'key', environment: 'development' }) });
  const developmentChallenge = await development.challenge('register');
  assert.equal((await development.post('register', JSON.stringify({ keyId, challenge: developmentChallenge, attestation: 'YQ==' }))).status, 401);
});

test('real assertion verifier binds exact bytes and rejects stale counters', async () => {
  const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const instance = fixture({ verifyAssertion });
  instance.db.prepare('INSERT INTO device (id, key_id, public_key, counter) VALUES (1, ?, ?, 0)')
    .run(keyId, publicKey.export({ type: 'spki', format: 'pem' }));
  const challenge = await instance.challenge('extract');
  const body = '{"photos":[]}';
  const authData = Buffer.alloc(37);
  createHash('sha256').update(`${env.APP_ATTEST_TEAM_ID}.${env.APP_ATTEST_BUNDLE_ID}`).digest().copy(authData);
  authData.writeUInt32BE(1, 33);
  const hash = data => createHash('sha256').update(data).digest();
  const makeAssertion = issuedChallenge => {
    const payload = Buffer.from(`wellwerks-flywheel-extract-v1\n${issuedChallenge}\n${body}`);
    const signature = sign('sha256', hash(Buffer.concat([authData, hash(payload)])), privateKey);
    return Buffer.concat([
      Buffer.from([0xa2, 0x69]), Buffer.from('signature'), Buffer.from([0x58, signature.length]), signature,
      Buffer.from([0x71]), Buffer.from('authenticatorData'), Buffer.from([0x58, authData.length]), authData,
    ]).toString('base64');
  };
  const assertion = makeAssertion(challenge);
  const headers = { 'X-App-Attest-Key': keyId, 'X-App-Attest-Challenge': challenge, 'X-App-Attest-Assertion': assertion };
  assert.equal((await instance.post('extract', `${body} `, headers)).status, 401);
  assert.equal(instance.db.prepare('SELECT counter FROM device').get().counter, 0);
  assert.equal((await instance.post('extract', body, headers)).status, 204);
  assert.equal((await instance.post('extract', body, headers)).status, 401);
  const next = await instance.challenge('extract');
  assert.equal((await instance.post('extract', body, { ...headers, 'X-App-Attest-Challenge': next, 'X-App-Attest-Assertion': makeAssertion(next) })).status, 401);
  assert.equal(instance.db.prepare('SELECT counter FROM device').get().counter, 1);
  authData.writeUInt32BE(2, 33);
  authData[0] ^= 1;
  assert.equal((await instance.post('extract', body, { ...headers, 'X-App-Attest-Challenge': next, 'X-App-Attest-Assertion': makeAssertion(next) })).status, 401);
  authData[0] ^= 1;
  assert.equal((await instance.post('extract', body, { ...headers, 'X-App-Attest-Challenge': next, 'X-App-Attest-Assertion': makeAssertion(next) })).status, 204);
  assert.equal(instance.db.prepare('SELECT counter FROM device').get().counter, 2);
});

test('challenge purpose and verifier failures do not advance state', async () => {
  const instance = fixture({ verifyAssertion: () => { throw new Error('invalid'); } });
  const registration = await instance.challenge('register');
  assert.equal((await instance.post('register', JSON.stringify({ keyId, challenge: registration, attestation: 'YQ==' }))).status, 204);
  const challenge = await instance.challenge('extract');
  assert.equal((await instance.post('register', JSON.stringify({ keyId, challenge, attestation: 'YQ==' }))).status, 401);
  const headers = { 'X-App-Attest-Key': keyId, 'X-App-Attest-Challenge': challenge, 'X-App-Attest-Assertion': 'YQ==' };
  assert.equal((await instance.post('extract', '{}', headers)).status, 401);
  assert.equal(instance.db.prepare('SELECT counter FROM device').get().counter, 0);
  assert.equal(instance.db.prepare('SELECT COUNT(*) AS count FROM challenges WHERE challenge = ?').get(challenge).count, 1);
});

test('validation category policy accepts TestFlight and rejects other present categories', () => {
  const prefix = Buffer.alloc(55);
  const name = Buffer.from('apple_validation_category_01');
  const extension = category => Buffer.concat([prefix, Buffer.from([0xa0, 0xa1, 0x78, name.length]), name, Buffer.from([0x44, category, 0, 0, 0])]);
  const policy = { allowedValidationCategories: [2] };
  assert.equal(parseAuthenticatorExtensions(extension(2), policy).validationCategory, 2);
  assert.throws(() => parseAuthenticatorExtensions(extension(4), policy));
  assert.deepEqual(parseAuthenticatorExtensions(Buffer.concat([prefix, Buffer.from([0xa0])]), policy), {});
});

test('attestation certificate validity is enforced before library verification', () => {
  const certificate = new X509Certificate(rootCertificates[0]);
  const certificateBytes = Uint8Array.from(certificate.raw);
  const attestation = encode({ attStmt: { x5c: [certificateBytes, certificateBytes] } });
  const originalNow = Date.now;
  try {
    Date.now = () => Date.parse(certificate.validTo) + 1;
    assert.throws(() => verifyProductionAttestation({ attestation }), /validity period/);
    Date.now = () => Date.parse(certificate.validFrom) - 1;
    assert.throws(() => verifyProductionAttestation({ attestation }), /validity period/);
  } finally { Date.now = originalNow; }
});

test('outstanding challenges are bounded and expired extraction challenges fail', async () => {
  const instance = fixture();
  const registration = await instance.challenge('register');
  assert.equal((await instance.post('register', JSON.stringify({ keyId, challenge: registration, attestation: 'YQ==' }))).status, 204);
  const challenges = [];
  for (let index = 0; index < 8; index++) challenges.push(await instance.challenge('extract'));
  assert.equal((await instance.post('challenge', JSON.stringify({ keyId, purpose: 'extract' }))).status, 429);
  instance.db.prepare('UPDATE challenges SET expires = 0 WHERE challenge = ?').run(challenges[0]);
  const headers = { 'X-App-Attest-Key': keyId, 'X-App-Attest-Challenge': challenges[0], 'X-App-Attest-Assertion': 'YQ==' };
  assert.equal((await instance.post('extract', '{}', headers)).status, 401);
  assert.equal((await instance.post('challenge', JSON.stringify({ keyId, purpose: 'extract' }))).status, 200);
});