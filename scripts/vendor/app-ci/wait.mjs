import { createPrivateKey, sign } from 'node:crypto';
import { appendFileSync, readFileSync } from 'node:fs';
import { setTimeout as sleep } from 'node:timers/promises';
import { pathToFileURL } from 'node:url';

export function uploadURL({ app, version, build }) {
  if (!/^\d+$/.test(app) || !version || !build) throw Error('Missing app, version or build');
  const url = new URL(`https://api.appstoreconnect.apple.com/v1/apps/${app}/buildUploads`);
  url.search = new URLSearchParams({
    'filter[platform]': 'IOS',
    'filter[cfBundleShortVersionString]': version,
    'filter[cfBundleVersion]': build,
    sort: '-uploadedDate',
    limit: '1',
    include: 'build',
  });
  return url;
}

export function inspectUpload(document, { version, build }) {
  if (!Array.isArray(document.data)) throw Error('Missing build upload collection');
  if (!document.data.length) return { state: 'Awaiting upload registration' };
  const upload = document.data[0];
  const a = upload.attributes;
  if (upload.type !== 'buildUploads' || a?.platform !== 'IOS' ||
      a.cfBundleShortVersionString !== version || a.cfBundleVersion !== build) {
    throw Error('Apple returned a different upload than requested');
  }
  const { state, errors = [], warnings = [] } = a.state ?? {};
  const codes = (details) => details.map(item => item.code).filter(Boolean).join(', ');
  if (state === 'FAILED') throw Error(`Upload failed processing: ${codes(errors) || 'no error code supplied'}`);
  if (state === 'PROCESSING' || state === 'AWAITING_UPLOAD') return { state };
  if (state !== 'COMPLETE') throw Error(`Unknown upload state: ${state}`);

  const link = upload.relationships?.build?.data;
  const result = document.included?.find(row => row.type === 'builds' && link?.type === 'builds' && row.id === link.id);
  if (!result) return { state: 'Upload complete, waiting for linked build' };
  if (result.attributes?.version !== build) throw Error('Linked build number differs from uploaded build');
  const processing = result.attributes.processingState;
  if (processing === 'PROCESSING') return { state: processing };
  if (processing !== 'VALID' || result.attributes.expired === true) throw Error(`Linked build unavailable: ${processing}`);
  if (!/^[a-zA-Z0-9-]+$/.test(result.id) || typeof result.id !== 'string') throw Error('Invalid linked build ID');
  return { state: 'VALID', id: result.id, warnings: codes(warnings) };
}

function tokenProvider({ ASC_KEY_ID, ASC_ISSUER_ID, ASC_PRIVATE_KEY, ASC_KEY_PATH }) {
  const privateKey = ASC_PRIVATE_KEY || (ASC_KEY_PATH && readFileSync(ASC_KEY_PATH));
  if (!ASC_KEY_ID || !ASC_ISSUER_ID || !privateKey) throw Error('Missing App Store Connect credentials');
  const key = createPrivateKey(privateKey);
  const encode = value => Buffer.from(JSON.stringify(value)).toString('base64url');
  return () => {
    const now = Math.floor(Date.now() / 1000);
    const header = encode({ alg: 'ES256', kid: ASC_KEY_ID, typ: 'JWT' });
    const payload = encode({ iss: ASC_ISSUER_ID, iat: now, exp: now + 900, aud: 'appstoreconnect-v1' });
    const body = `${header}.${payload}`;
    const signature = sign('sha256', Buffer.from(body), { key, dsaEncoding: 'ieee-p1363' });
    return `${body}.${signature.toString('base64url')}`;
  };
}

export async function resolveApp(app, bundleId, getToken, request = fetch) {
  if (Boolean(app) === Boolean(bundleId)) throw Error('Supply exactly one of app-id and bundle-id');
  if (app) return app;
  const url = new URL('https://api.appstoreconnect.apple.com/v1/apps');
  url.search = new URLSearchParams({ 'filter[bundleId]': bundleId, 'fields[apps]': 'bundleId', limit: '200' });
  const response = await request(url, {
    headers: { Authorization: `Bearer ${getToken()}` },
    redirect: 'error',
    signal: AbortSignal.timeout(30000),
  });
  if (!response.ok) throw Error(`App Store Connect identity lookup HTTP ${response.status}`);
  const page = await response.json();
  const matches = page.data.filter(row => row.type === 'apps' && row.attributes?.bundleId === bundleId);
  if (page.links?.next || matches.length !== 1 || !/^\d+$/.test(matches[0].id)) {
    throw Error('Could not resolve one exact App Store Connect bundle identity');
  }
  return matches[0].id;
}

export async function waitForBuild(target, getToken, {
  request = fetch, pause = sleep, attempts = 150, report = console.log, now = Date.now,
} = {}) {
  const url = uploadURL(target);
  if (!Number.isSafeInteger(attempts) || attempts < 1) throw Error('timeout-minutes must be a positive integer');
  const deadline = now() + attempts * 60000;
  for (let attempt = 1; attempt <= attempts && now() < deadline; attempt++) {
    const options = {
      headers: { Authorization: `Bearer ${getToken()}` },
      signal: AbortSignal.timeout(30000),
      redirect: 'error',
    };
    let response;
    try {
      response = await request(url, options);
    } catch (error) {
      if (!(error instanceof TypeError) && error.name !== 'TimeoutError') throw error;
      report('App Store Connect could not be reached');
    }
    if (response?.ok) {
      const result = inspectUpload(await response.json(), target);
      report(`Attempt ${attempt}/${attempts}: ${result.state}`);
      if (result.warnings) report(`Apple upload warnings: ${result.warnings}`);
      if (result.id) return result.id;
    } else if (response) {
      if (response.status !== 429 && response.status < 500) throw Error(`App Store Connect HTTP ${response.status}`);
      report(`App Store Connect HTTP ${response.status}, attempt ${attempt}/${attempts}`);
    }
    if (attempt < attempts) await pause(Math.max(0, Math.min(60000, deadline - now())));
  }
  throw Error('Timed out waiting for the exact iOS upload to become a valid build');
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const token = tokenProvider(process.env);
    const app = await resolveApp(process.env['INPUT_APP-ID'], process.env['INPUT_BUNDLE-ID'], token);
    const target = { app, version: process.env.INPUT_VERSION, build: process.env.INPUT_BUILD };
    const id = await waitForBuild(target, token, { attempts: Number(process.env['INPUT_TIMEOUT-MINUTES']) });
    appendFileSync(process.env.GITHUB_OUTPUT, `build_id=${id}\n`);
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
