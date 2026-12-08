// Live publication/monitor probes fail closed. CI may run them advisory,
// while standalone deployment and the six-hour monitor require success.
// These probes check site headers, download routing, feed and asset reachability,
// and compare against the newest published release, never an unpublished tag.

import assert from 'node:assert/strict';
import { test } from 'node:test';
import { DMG_URL, compareSemver, latestGitTagVersion, parseAppcast } from '../support/appcast.mjs';

const ORIGIN = process.env.LANDING_LIVE_ORIGIN ?? 'https://pasta.thinkplay.chatgpt.site';
const TIMEOUT_MS = 60_000; // Includes Sites, GitHub and release-asset CDN redirects.
const UA = 'pasta-landing-live-probe/1 (+https://github.com/crmitchelmore/pasta)';

async function probe(url, { method = 'HEAD', redirect = 'manual' } = {}) {
  const response = await fetch(url, {
    method,
    redirect,
    headers: { 'user-agent': UA, 'cache-control': 'no-cache' },
    signal: AbortSignal.timeout(TIMEOUT_MS),
  });
  return response;
}

test(`live: ${ORIGIN}/ responds 200 with security headers`, async () => {
  const response = await probe(`${ORIGIN}/`);
  assert.equal(response.status, 200, `HEAD ${ORIGIN}/`);
  assert.match(response.headers.get('content-type') ?? '', /text\/html/);
  assert.equal(response.headers.get('x-content-type-options'), 'nosniff', '_headers not applied on /');
  assert.equal(response.headers.get('x-frame-options'), 'DENY', '_headers not applied on /');
});

test('live: /download redirects straight to the DMG for the visitor\'s chip', async () => {
  const appcast = parseAppcast(await (await probe(`${ORIGIN}/appcast.xml`, { method: 'GET', redirect: 'follow' })).text());
  const universal = appcast.items[0]?.enclosure.url ?? '';
  assert.match(universal, DMG_URL, 'live top enclosure URL');

  // Node sends no client hints, so the automatic route serves the universal DMG Sparkle also uses.
  const automatic = await probe(`${ORIGIN}/download`);
  assert.equal(automatic.status, 302, 'expected the _worker.js 302');
  assert.equal(automatic.headers.get('location'), universal);
  assert.equal(automatic.headers.get('accept-ch'), 'Sec-CH-UA-Arch');

  // Releases built before the architecture split only have the universal DMG.
  for (const [route, suffix] of [['apple-silicon', 'AppleSilicon'], ['intel', 'Intel']]) {
    const response = await probe(`${ORIGIN}/download/${route}`);
    assert.equal(response.status, 302, `/download/${route}`);
    assert.ok(
      [universal, universal.replace(/\.dmg$/, `-${suffix}.dmg`)].includes(response.headers.get('location')),
      `/download/${route} -> ${response.headers.get('location')}`,
    );
  }
});

test('live: appcast.xml is served, parses, and its top DMG is downloadable', async (t) => {
  const url = `${ORIGIN}/appcast.xml`;
  const endpoint = await probe(url, {method: 'GET'});
  assert.ok([200, 302].includes(endpoint.status), `GET ${url} returned ${endpoint.status}`);
  assert.match(endpoint.headers.get('cache-control') ?? '', /max-age=\d+/, 'feed endpoint cache lifetime');
  let response = endpoint;
  if (endpoint.status === 302) {
    const destination = endpoint.headers.get('location');
    assert.equal(destination, 'https://github.com/crmitchelmore/pasta/releases/latest/download/appcast.xml');
    response = await probe(destination, {method: 'GET', redirect: 'follow'});
  }
  assert.equal(response.status, 200, 'published feed asset');
  const appcast = parseAppcast(await response.text());
  assert.ok(appcast.items.length >= 1, 'live appcast has no items');
  const top = appcast.items[0];
  t.diagnostic(`live appcast top item: ${top.shortVersion} (build ${top.buildVersion})`);

  assert.match(top.enclosure.url ?? '', DMG_URL, 'live top enclosure URL');
  assert.ok(top.enclosure.edSignature, 'live top item is unsigned');

  // GitHub answers release asset URLs with a 302 to objects.githubusercontent.com.
  const dmg = await probe(top.enclosure.url);
  assert.ok([200, 302].includes(dmg.status), `HEAD ${top.enclosure.url} returned ${dmg.status}`);
});

test('live: appcast top version equals the newest PUBLISHED GitHub release', async (t) => {
  // The reference is the newest published (non-draft, non-prerelease) release,
  // not the newest tag: a tag whose release failed before publication must not
  // make the live feed look stale (issue #113). GitHub's releases/latest
  // endpoint is exactly that definition.
  const api = await fetch('https://api.github.com/repos/crmitchelmore/pasta/releases/latest', {
    headers: { 'user-agent': UA, accept: 'application/vnd.github+json' },
    signal: AbortSignal.timeout(TIMEOUT_MS),
  });
  assert.equal(api.status, 200, 'Cannot verify published release: GitHub releases/latest unavailable');
  const body = await api.json();
  const published = String(body.tag_name ?? '').replace(/^v/, '');
  assert.match(published, /^\d+\.\d+\.\d+$/, 'Invalid published release version');
  const latestTag = latestGitTagVersion();

  const response = await probe(`${ORIGIN}/appcast.xml`, { method: 'GET', redirect: 'follow' });
  assert.equal(response.status, 200);
  const { items } = parseAppcast(await response.text());
  const live = items[0].shortVersion;

  assert.equal(
    compareSemver(live, published),
    0,
    `live appcast serves ${live} but the newest published release is ${published}. ` +
      (compareSemver(live, published) < 0
        ? 'The release workflow did not regenerate/deploy the appcast, or a landing-page deploy overwrote it with a stale copy.'
        : 'The live feed advertises a version whose release is not published (drafted or pulled); Sparkle clients would hit a dead download.'),
  );
  if (latestTag && compareSemver(latestTag, published) > 0) {
    t.diagnostic(`note: tag v${latestTag} exists but is not published; its release failed or is still in flight`);
  }
});

test('legacy and canonical feed endpoints offer the same signed update on each channel', async () => {
  for (const [path, enclosurePattern] of [
    ['/appcast.xml', DMG_URL],
    ['/alpha/appcast.xml', /^https:\/\/github\.com\/crmitchelmore\/pasta\/releases\/download\/alpha-build-[1-9]\d*\/Pasta-Alpha-[\d.]+\.dmg$/],
  ]) {
    const [legacy, canonical] = await Promise.all(['https://pasta-app.com', ORIGIN].map(async origin => {
      const response = await probe(origin + path, {method: 'GET', redirect: 'follow'});
      assert.equal(response.status, 200, origin + path);
      const item = parseAppcast(await response.text()).items[0];
      assert.match(item.enclosure.url, enclosurePattern);
      assert.equal(Buffer.from(item.enclosure.edSignature, 'base64').length, 64);
      assert.match(item.buildVersion, /^\d+$/);
      return [item.buildVersion, item.enclosure.url, item.enclosure.length, item.enclosure.edSignature];
    }));
    assert.deepEqual(legacy, canonical, path);
  }
});
