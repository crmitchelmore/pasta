import { createHash } from 'node:crypto';
import { deterministicNotes, markdownToHTML } from './release-notes-lib.mjs';

export const digest = value => createHash('sha256').update(value).digest('hex');
export const surfaces = ['mac-direct', 'ios'];
export const iosOnlyStableScope = 'ios-only';
export const internalIOSDistribution = 'internal-testflight-only';
export function releaseTagPrefix(train, distribution) {
    if (distribution === internalIOSDistribution && train === 'alpha') return 'internal-ios-build';
    if (distribution === undefined) return train === 'alpha' ? 'alpha-build' : 'stable-candidate';
    throw Error('Invalid release distribution');
}
export function validateManifest(manifest) {
    if (manifest.schema !== 1 || !['alpha', 'stable'].includes(manifest.train)) throw Error('Invalid release manifest');
    if (!/^[a-f0-9]{40}$/.test(manifest.source)) throw Error('A full immutable source SHA is required');
    const prefix = releaseTagPrefix(manifest.train, manifest.distribution);
    if (!new RegExp(`^${prefix}-[1-9][0-9]*$`).test(manifest.tag)) throw Error('Release tag/train mismatch');
    if (!/^\d+$/.test(manifest.build)) throw Error('Invalid upload build');
    if (!Number.isSafeInteger(manifest.ordinal) || manifest.ordinal < 1 || !manifest.tag.endsWith(`-${manifest.ordinal}`)) throw Error('Invalid allocation ordinal');
    if (!/^[a-f0-9]{64}$/.test(manifest.dependenciesHash)) throw Error('Missing frozen dependency hash');
    const scoped = manifest.publicationScope === iosOnlyStableScope;
    if (manifest.publicationScope !== undefined && (!scoped || manifest.train !== 'stable' || manifest.distribution !== undefined))
        throw Error('Invalid Stable publication scope');
    if (scoped && (Object.keys(manifest.surfaces).join(',') !== 'ios' || manifest.build !== manifest.surfaces.ios.build))
        throw Error('iOS-only Stable requires exactly one iOS build');
    for (const surface of scoped ? ['ios'] : surfaces) {
        const item = manifest.surfaces[surface];
        if (!/^\d+(?:\.\d+){0,2}$/.test(item.build)) throw Error("Missing per-surface build number");
        if (surface === 'mac-direct' && item.build !== manifest.build) throw Error('Direct build does not match allocation');
        if (surface !== 'mac-direct' && !/^[1-9]\d{0,3}(?:\.\d{1,2}){0,2}$/.test(item.build)) throw Error('Invalid Apple upload build components');
        if (item.storeNotes.length > 4000) throw Error('Store notes exceed the frozen Apple text limit');
        if (!/^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/.test(item.version)) throw Error('Apple marketing versions must be numeric X.Y.Z');
        if (!/^[a-f0-9]{40}$/.test(item.baseline)) throw Error('Missing published baseline');
        if (digest(item.notes) !== item.notesHash) throw Error(`Notes hash mismatch: ${surface}`);
        if (digest(item.storeNotes) !== item.storeNotesHash) throw Error(`Store notes hash mismatch: ${surface}`);
    }
    return manifest;
}

// A revert and its reverted commit cancel only when both are within this range.
// Reverts of already-published behaviour remain visible in the release notes.
export function effectiveCommits(commits) {
    const removed = new Set();
    for (const commit of [...commits].reverse()) {
        if (removed.has(commit.sha)) continue;
        const target = commit.body.match(/This reverts commit ([a-f0-9]{40})\./)?.[1];
        if (target && commits.some(c => c.sha === target)) {
            removed.add(commit.sha); removed.add(target);
        }
    }
    const seen = new Set();
    return commits.filter(c => !removed.has(c.sha)).filter(c => {
        const key = c.sha;
        if (seen.has(key)) return false;
        seen.add(key); return true;
    });
}
export function notesFor(commits, platform, compareURL) {
    return deterministicNotes({commits: effectiveCommits(commits).filter(c => !c.subject.match(platform === 'ios' ? /^[a-z]+(?:\(mac\)!?:|!?:\s*\[mac\])/i : /^[a-z]+(?:\(ios\)!?:|!?:\s*\[ios\])/i)), compareURL});
}
export function notesHTML(manifest, surface) { return markdownToHTML(manifest.surfaces[surface].notes); }
export function canAdvance(current, incoming) { return !current || BigInt(incoming.build) > BigInt(current.build); }
// Alpha only ever advances to the newest successful main source. Rebuilding a
// superseded source runs today's workflows against an old checkout (missing
// scripts) and can never move the pointer, so reconciliation retries only the
// newest eligible run. `runs` is any order; `eligible` filters pre-adoption SHAs.
export function newestReconcileSource(runs, eligible = () => true) {
    const ordered = [...runs].sort((a, b) => (b.run_number ?? 0) - (a.run_number ?? 0) || String(b.created_at ?? '').localeCompare(String(a.created_at ?? '')));
    return ordered.find(r => eligible(r.head_sha))?.head_sha ?? null;
}
// Apple-side states that reconcile-apple-releases.rb advances on its own
// schedule. Redispatching the Alpha workflow cannot hasten Apple's review and
// would rebuild every surface hourly, so these count as delivered.
const appleOwnedStates = new Set(['processing', 'beta_processing', 'waiting_for_beta_review_slot', 'beta_review_pending']);
export function receiptDelivered(surface, status) {
    return status === 'verified' || (surface === 'ios' && appleOwnedStates.has(status));
}
// Apple refused this exact upload: rerunning the same allocation cannot
// succeed, so automation must wait for an explicit rebuild instead of looping.
export function receiptNeedsRebuild(surface, status) {
    return surface === 'ios' && ['invalid', 'beta_rejected'].includes(status);
}
// Only the direct Sparkle app gates Stable publication. The iOS candidate is
// submitted to App Store review asynchronously once Apple has processed it.
export const stableGateSurfaces = ['mac-direct'];
// A verified direct Alpha is only live once its release is public and the
// alpha-latest pointer has reached it (or a newer build). An interrupted run can
// stop between those steps, so retries repair publication without rebuilding.
export function alphaPublicationPending(release, pointer, manifest) {
    return release?.draft !== false || canAdvance(pointer, manifest);
}
// `manifests` is the whole ledger (both trains). The ordinal and direct-Mac
// build only follow the requested train, so the Mac lanes are unchanged.
export function nextAllocation(manifests, train, now = Date.now()) {
    const own = manifests.filter(m => m.train === train);
    const ordinal = 1 + Math.max(0, ...own.map(m => m.ordinal));
    // Preserve the existing direct-Mac YYYYMMDDHHmm update ordering.
    const timestamp = Number(new Date(now).toISOString().replace(/\D/g, "").slice(0,12));
    const build = String(Math.max(timestamp, ...own.filter(m => m.publicationScope !== iosOnlyStableScope).map(m => Number(m.build) + 1)));
    // Alpha and Stable iOS builds share the one App Store Connect record, so
    // CFBundleVersion comes from one increasing counter across both trains.
    const iosBuild = String(Math.max(1000 + ordinal, ...manifests.map(m => Number(String(m.surfaces?.ios?.build ?? '0').split('.')[0]) + 1)));
    return {ordinal, build, iosBuild};
}
const semver = value => value.split('.').map(Number);
const compareVersions = (a, b) => { const l = semver(a), r = semver(b); for (let i = 0; i < 3; i++) if (l[i] !== r[i]) return l[i] > r[i] ? 1 : -1; return 0; };
// iOS Alpha uploads to the Stable app record, where Apple refuses builds for a
// version train that is released or below the approved version. Alpha stays a
// patch above every Stable candidate unless the configured version is higher.
export function alphaIOSVersion(configured, stableVersions) {
    const newest = [...stableVersions].sort(compareVersions).at(-1);
    if (!newest) return configured;
    const [major, minor, patch] = semver(newest);
    const next = `${major}.${minor}.${patch + 1}`;
    return compareVersions(configured, next) >= 0 ? configured : next;
}

// A fresh Stable version must advance the published semantic version. An
// idempotent retry of the same version is checked separately against its source.
export function assertStableVersionAdvance(next, published, retry = false) {
    const compare = (a, b) => {
        const left = a.split('.').map(BigInt), right = b.split('.').map(BigInt);
        for (let i=0;i<3;i++) if(left[i] !== right[i]) return left[i] > right[i] ? 1 : -1;
        return 0;
    };
    for (const version of published) {
        const order = compare(next, version);
        if (order < 0 || (order === 0 && !retry)) throw Error('Stable version must advance published releases');
    }
}
