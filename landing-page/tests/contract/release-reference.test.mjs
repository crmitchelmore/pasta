import assert from 'node:assert/strict';
import { test } from 'node:test';
import { compareReleaseReference } from '../support/appcast.mjs';
import { readReleaseReference } from '../support/release-reference.mjs';

test('missing, invalid or ineligible release evidence cannot become a version comparison', async () => {
  const denied = await readReleaseReference(async () => { throw Object.assign(new Error(), { status: 403 }); });
  assert.deepEqual(denied, { unavailable: 'HTTP 403' });
  assert.match(compareReleaseReference(undefined, denied).detail, /HTTP 403.*comparison did not run/);
  const network = await readReleaseReference(async () => { throw new Error('network'); });
  assert.equal(compareReleaseReference(undefined, network).kind, 'unavailable');
  const valid = { tag_name: 'v1.11.0', draft: false, prerelease: false };
  for (const change of [{ draft: true }, { prerelease: true }, { tag_name: 'bad-tag' }, { draft: undefined }]) {
    const result = await readReleaseReference(async () => ({ ...valid, ...change }));
    assert.equal(compareReleaseReference('1.11.0', result).kind, 'unavailable');
  }
});

test('verified stable metadata supports match, stale and ahead verdicts', async () => {
  const reference = await readReleaseReference(async () => ({ tag_name: 'v1.11.0', draft: false, prerelease: false }));
  assert.equal(compareReleaseReference('1.11.0', reference).kind, 'match');
  for (const [live, direction] of [['1.9.0', 'behind'], ['1.12.0', 'ahead']]) {
    const result = compareReleaseReference(live, reference);
    assert.equal(result.kind, 'mismatch');
    assert.match(result.detail, new RegExp(direction));
  }
});
