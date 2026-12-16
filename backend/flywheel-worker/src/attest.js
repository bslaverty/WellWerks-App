import { verifyAttestation, verifyAssertion } from 'node-app-attest';
import { decodeSequence } from 'cbor2';
import { X509Certificate } from 'node:crypto';

const lifetimeMs = 5 * 60 * 1000;
const prefix = 'wellwerks-flywheel-extract-v1\n';
const challengePattern = /^[A-Za-z0-9_-]{43}$/;
const keyPattern = /^[A-Za-z0-9+/]{43}=$/;

export function validKeyId(value) {
  return typeof value === 'string' && keyPattern.test(value) && Buffer.from(value, 'base64').toString('base64') === value;
}

export function validBase64(value, maxLength) {
  return typeof value === 'string' && value.length > 0 && value.length <= maxLength &&
    /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(value) &&
    Buffer.from(value, 'base64').toString('base64') === value;
}

export function validAppId(env) {
  return typeof env.APP_ATTEST_TEAM_ID === 'string' && /^[A-Z0-9]{10}$/.test(env.APP_ATTEST_TEAM_ID) &&
    typeof env.APP_ATTEST_BUNDLE_ID === 'string' && /^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/.test(env.APP_ATTEST_BUNDLE_ID);
}

export function verifyProductionAttestation(options) {
  const decoded = [...decodeSequence(options.attestation)];
  if (decoded.length !== 1 || !Array.isArray(decoded[0]?.attStmt?.x5c) || decoded[0].attStmt.x5c.length !== 2) throw new Error('Invalid certificate chain');
  const certificates = decoded[0].attStmt.x5c.map(certificate => new X509Certificate(certificate));
  const now = Date.now();
  for (const certificate of certificates) {
    const from = Date.parse(certificate.validFrom);
    const to = Date.parse(certificate.validTo);
    if (!Number.isFinite(from) || !Number.isFinite(to) || now < from || now > to) throw new Error('Certificate outside validity period');
  }
  const intermediate = certificates.find(certificate => certificate.subject.includes('Apple App Attestation CA 1'));
  const leaf = certificates.find(certificate => !certificate.subject.includes('Apple App Attestation CA 1'));
  if (!intermediate || !leaf || intermediate.ca !== true || leaf.ca !== false) throw new Error('Invalid CA constraints');
  return verifyAttestation(options);
}

export class FlywheelAttest {
  constructor(state, env, verifier = { verifyAttestation: verifyProductionAttestation, verifyAssertion }) {
    this.storage = state.storage;
    this.sql = state.storage.sql;
    this.env = env;
    this.verifier = verifier;
    this.sql.exec('CREATE TABLE IF NOT EXISTS device (id INTEGER PRIMARY KEY CHECK (id = 1), key_id TEXT NOT NULL, public_key TEXT NOT NULL, counter INTEGER NOT NULL)');
    this.sql.exec('CREATE TABLE IF NOT EXISTS challenges (challenge TEXT PRIMARY KEY, purpose TEXT NOT NULL, expires INTEGER NOT NULL)');
  }

  async fetch(request) {
    if (request.method !== 'POST' || !validAppId(this.env)) return new Response(null, { status: 503 });
    try {
      const path = new URL(request.url).pathname;
      if (path === '/challenge') {
        const { keyId, purpose } = await request.json();
        if (!validKeyId(keyId) || !['register', 'extract'].includes(purpose)) return new Response(null, { status: 400 });
        const result = this.storage.transactionSync(() => {
          const now = Date.now();
          this.sql.exec('DELETE FROM challenges WHERE expires <= ?', now);
          const device = this.sql.exec('SELECT key_id FROM device WHERE id = 1').toArray()[0];
          if ((purpose === 'register' && device) || (purpose === 'extract' && (!device || device.key_id !== keyId))) return null;
          if (this.sql.exec('SELECT COUNT(*) AS count FROM challenges').toArray()[0].count >= 8) return false;
          const challenge = Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString('base64url');
          this.sql.exec('INSERT INTO challenges (challenge, purpose, expires) VALUES (?, ?, ?)', challenge, purpose, now + lifetimeMs);
          return challenge;
        });
        if (result === null) return new Response(null, { status: 401 });
        if (result === false) return new Response(null, { status: 429 });
        return Response.json({ challenge: result, expiresInSeconds: lifetimeMs / 1000 }, { headers: { 'Cache-Control': 'no-store' } });
      }
      if (path === '/register') {
        const { keyId, challenge, attestation } = await request.json();
        if (!validKeyId(keyId) || !challengePattern.test(challenge) || !validBase64(attestation, 65536)) return new Response(null, { status: 400 });
        const accepted = this.storage.transactionSync(() => {
          const row = this.sql.exec('SELECT expires FROM challenges WHERE challenge = ? AND purpose = ?', challenge, 'register').toArray()[0];
          if (!row || row.expires <= Date.now() || this.sql.exec('SELECT id FROM device WHERE id = 1').toArray().length) return false;
          let verified;
          try {
            verified = this.verifier.verifyAttestation({
              keyId, challenge, attestation: Buffer.from(attestation, 'base64'),
              teamIdentifier: this.env.APP_ATTEST_TEAM_ID, bundleIdentifier: this.env.APP_ATTEST_BUNDLE_ID,
              allowDevelopmentEnvironment: false, authenticatorExtensions: { allowedValidationCategories: [2] },
            });
          } catch (_) { return false; }
          if (verified.keyId !== keyId || verified.environment !== 'production' || typeof verified.publicKey !== 'string' || !verified.publicKey) return false;
          this.sql.exec('INSERT INTO device (id, key_id, public_key, counter) VALUES (1, ?, ?, 0)', keyId, verified.publicKey);
          this.sql.exec('DELETE FROM challenges WHERE challenge = ?', challenge);
          return true;
        });
        return new Response(null, { status: accepted ? 204 : 401 });
      }
      if (path === '/extract') {
        const keyId = request.headers.get('X-App-Attest-Key');
        const challenge = request.headers.get('X-App-Attest-Challenge');
        const assertion = request.headers.get('X-App-Attest-Assertion');
        if (!validKeyId(keyId) || !challengePattern.test(challenge ?? '') || !validBase64(assertion, 16384)) return new Response(null, { status: 401 });
        const body = Buffer.from(await request.arrayBuffer());
        const accepted = this.storage.transactionSync(() => {
          const row = this.sql.exec('SELECT expires FROM challenges WHERE challenge = ? AND purpose = ?', challenge, 'extract').toArray()[0];
          const device = this.sql.exec('SELECT key_id, public_key, counter FROM device WHERE id = 1').toArray()[0];
          if (!row || row.expires <= Date.now() || !device || device.key_id !== keyId || !Number.isSafeInteger(device.counter) || device.counter < 0) return false;
          let verified;
          try {
            verified = this.verifier.verifyAssertion({
              assertion: Buffer.from(assertion, 'base64'),
              payload: Buffer.concat([Buffer.from(`${prefix}${challenge}\n`, 'utf8'), body]),
              publicKey: device.public_key, signCount: device.counter,
              teamIdentifier: this.env.APP_ATTEST_TEAM_ID, bundleIdentifier: this.env.APP_ATTEST_BUNDLE_ID,
            });
          } catch (_) { return false; }
          if (!Number.isSafeInteger(verified.signCount) || verified.signCount <= device.counter) return false;
          this.sql.exec('UPDATE device SET counter = ? WHERE id = 1', verified.signCount);
          this.sql.exec('DELETE FROM challenges WHERE challenge = ?', challenge);
          return true;
        });
        return new Response(null, { status: accepted ? 204 : 401 });
      }
      return new Response(null, { status: 404 });
    } catch (_) {
      return new Response(null, { status: 503 });
    }
  }
}