import { test } from 'node:test';
import assert from 'node:assert/strict';
import { FlywheelQuota } from '../src/quota.js';

test('daily global quota rejects requests above the configured limit', async () => {
  let value;
  const storage = { transaction: async callback => callback({
    get: async () => value,
    put: async (_, next) => { value = next; },
  }) };
  const quota = new FlywheelQuota({ storage }, { DAILY_REQUEST_LIMIT: '2' });
  const makeRequest = () => new Request('https://quota.internal/', { method: 'POST' });
  assert.equal((await quota.fetch(makeRequest())).status, 204);
  assert.equal((await quota.fetch(makeRequest())).status, 204);
  assert.equal((await quota.fetch(makeRequest())).status, 429);
  const invalid = new FlywheelQuota({ storage }, { DAILY_REQUEST_LIMIT: '0' });
  assert.equal((await invalid.fetch(makeRequest())).status, 503);
});