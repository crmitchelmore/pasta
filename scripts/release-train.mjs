#!/usr/bin/env node
import { execFileSync } from 'node:child_process';
import { runReleaseCommand } from './release-command.mjs';
import { readFileSync, writeFileSync, mkdirSync, mkdtempSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { parseCommits } from './release-notes-lib.mjs';
import { digest, validateManifest, surfaces, notesFor, notesHTML, nextAllocation, canAdvance, newestReconcileSource, receiptDelivered, receiptNeedsRebuild, stableGateSurfaces, alphaPublicationPending, assertStableVersionAdvance, alphaIOSVersion, internalIOSDistribution, iosOnlyStableScope, releaseTagPrefix } from './release-train-lib.mjs';

const repo = process.env.GITHUB_REPOSITORY ?? 'crmitchelmore/pasta';
const run = runReleaseCommand;
const gh = (...args) => run('gh', args);
const git = (...args) => run('git', args);
const temp = mkdtempSync(join(tmpdir(), 'release-train-'));
const [command, ...args] = process.argv.slice(2);
const option = (name, fallback) => { const index = args.indexOf(`--${name}`); return index < 0 ? fallback : args[index+1]; };
const required = name => { const value=option(name); if(!value) throw Error(`--${name} required`); return value; };
const json = path => JSON.parse(readFileSync(path,'utf8'));
const save = (name, value) => { const path=join(temp,name); writeFileSync(path, typeof value === 'string' ? value : JSON.stringify(value,null,2)+'\n'); return path; };
const api = path => JSON.parse(gh('api', path));
const releases = () => JSON.parse(gh('api','--paginate','--slurp',`repos/${repo}/releases?per_page=100`)).flat();
const internalHold = 'Config/InternalIOSAlpha.json';
function sourceHasInternalHold(source) {
    return git('ls-tree', '--name-only', source, '--', internalHold) === internalHold;
}
function manifestFor(tag, allowInternal = false) {
    if (allowInternal ? !/^(alpha-build|stable-candidate|internal-ios-build)-[1-9][0-9]*$/.test(tag)
                      : !/^(alpha-build|stable-candidate)-[1-9][0-9]*$/.test(tag)) throw Error('Invalid manifest tag');
    const annotation=git('for-each-ref','--format=%(contents)',`refs/tags/${tag}`);
    const manifest=validateManifest(JSON.parse(annotation));
    if(manifest.tag !== tag || git('rev-parse',`${tag}^{commit}`) !== manifest.source) throw Error('Manifest/tag source mismatch');
    return manifest;
}
function upload(tag, name, value, clobber=false) {
    gh('release','upload',tag,save(name,value),'--repo',repo,...(clobber?['--clobber']:[]));
}
function output(name,value) { if(process.env.GITHUB_OUTPUT) writeFileSync(process.env.GITHUB_OUTPUT,`${name}=${value}\n`,{flag:'a'}); else console.log(`${name}=${value}`); }
function ci(source) {
    if(!/^[a-f0-9]{40}$/.test(source)) throw Error('Full source SHA required');
    git('merge-base','--is-ancestor',source,'origin/main');
    const runs=api(`repos/${repo}/actions/workflows/ci.yml/runs?head_sha=${source}&event=push&branch=main&per_page=100`).workflow_runs;
    const latest=runs.sort((a,b)=>b.run_number-a.run_number)[0];
    if(!latest || latest.conclusion !== 'success' || latest.status !== 'completed' || latest.head_repository.full_name !== repo) throw Error(`No successful main CI for ${source}`);
    return {id:latest.id,attempt:latest.run_attempt,url:latest.html_url};
}
function baseline(all, surface) {
    // Only a public non-prerelease receipt advances an Apple boundary. A
    // candidate, upload or review submission never counts as publication.
    if(surface === 'mac-direct') {
        const release=all.find(r=>!r.draft && !r.prerelease && /^v\d+\.\d+\.\d+$/.test(r.tag_name));
        if(release) return git('rev-parse',`${release.tag_name}^{commit}`);
    }
    const receipt=all.find(r=>!r.draft && !r.prerelease && r.tag_name.startsWith(`published-${surface}-`));
    if(receipt) return git('rev-parse',`${receipt.tag_name}^{commit}`);
    const configured=json('Config/ReleasePipeline.json').publishedBaselines[surface];
    if(configured) return git('rev-parse',`${configured}^{commit}`);
    // No version has ever been published on this surface: full initial range.
    return git('rev-list','--max-parents=0','HEAD').split('\n')[0];
}
function ensureRelease(manifest, all) {
    if(all.some(r=>r.tag_name===manifest.tag)) return;
    const bytes=JSON.stringify(manifest,null,2)+'\n';
    const body=`${manifest.tag}\n\nSource: ${manifest.source}\n\nManifest SHA-256: ${digest(bytes)}\n\n${Object.keys(manifest.surfaces).map(s=>`## ${s} ${manifest.surfaces[s].version} (${manifest.surfaces[s].build})\n${manifest.surfaces[s].notes}`).join('\n')}`;
    gh('release','create',manifest.tag,save('release-manifest.json',bytes),'--repo',repo,'--draft','--prerelease','--latest=false','--title',manifest.tag,'--notes-file',save('review.md',body));
}
if(command === 'allocate' || command === 'prepare' || command === 'prepare-ios-stable') {
    const scoped = command === 'prepare-ios-stable';
    if (scoped && (process.env.GITHUB_ACTOR !== repo.split('/')[0] || process.env.GITHUB_REF !== 'refs/heads/main'))
        throw Error('Only the repository owner on main can prepare iOS-only Stable');
    const all=releases();
    const train=command === 'allocate' ? 'alpha' : 'stable';
    const alpha=train === 'stable' ? manifestFor(required('alpha'), scoped) : null;
    const source=alpha?.source ?? required('source');
    const proof=ci(source);
    const internal=train === 'alpha' && sourceHasInternalHold(source);
    if (internal && git('log','-1','--first-parent','--format=%H',source,'--',internalHold) !== source) {
        console.log('Public Alpha is held during iPhone Duo device validation.');
        process.exit(0);
    }
    const distribution=internal ? internalIOSDistribution : undefined;
    const physicalReview = scoped ? json(required('physical-review')) : undefined;
    const replacement = scoped && option('unstarted-replacement') ? json(required('unstarted-replacement')) : undefined;
    if (replacement && (!/^stable-candidate-[1-9]\d*$/.test(replacement.tag) ||
        !/^[a-f0-9]{64}$/.test(replacement.manifestHash) || !/^[a-f0-9]{64}$/.test(replacement.intentHash) ||
        ![replacement.run, replacement.attempt].every(value => Number.isSafeInteger(value) && value > 0)))
        throw Error('Invalid unstarted replacement proof');
    if (scoped && (alpha.train !== 'alpha' || alpha.distribution !== internalIOSDistribution ||
        alpha.surfaces.ios.toolchain !== 'Xcode 27.2' ||
        physicalReview.result !== 'passed' || physicalReview.actor !== process.env.GITHUB_ACTOR ||
        physicalReview.tag !== alpha.tag || physicalReview.source !== source ||
        physicalReview.version !== alpha.surfaces.ios.version || physicalReview.build !== alpha.surfaces.ios.build ||
        !/^[0-9a-f-]{36}$/i.test(physicalReview.appleBuildID) ||
        !/^\d+$/.test(physicalReview.ciRun) || physicalReview.ciRun !== process.env.GITHUB_RUN_ID))
        throw Error('Physical review is not bound to the exact Internal Alpha build');
    if(alpha && !scoped) {
        if(alpha.train !== 'alpha') throw Error('Select an Alpha build');
        const release=all.find(r=>r.tag_name===alpha.tag);
        for(const surface of surfaces) {
            const asset=release?.assets.find(a=>a.name===`${surface}-receipt.json`);
            const receipt=asset ? JSON.parse(gh('api',`repos/${repo}/releases/assets/${asset.id}`,'-H','Accept: application/octet-stream')) : null;
            const verified=receipt?.status === 'verified' && receipt.source === alpha.source && receipt.build === alpha.surfaces[surface].build && receipt.notesHash === alpha.surfaces[surface].notesHash;
            if(verified) continue;
            // Apple beta review must not hold back the Sparkle release.
            if(!stableGateSurfaces.includes(surface)) { console.log(`::warning::Selected Alpha ${surface} is ${receipt?.status ?? 'missing'}; its Stable candidate follows asynchronously`); continue; }
            throw Error(asset ? `Selected Alpha is not verified: ${surface}` : `Selected Alpha has no delivery receipt: ${surface}`);
        }
    }
    const tagNames=git('tag','--list','alpha-build-*','stable-candidate-*','internal-ios-build-*').split('\n').filter(Boolean);
    // Annotated tags are the durable allocation ledger, including a crash
    // between pushing a tag and creating its draft GitHub release. Both trains
    // are read because iOS build numbers share one App Store Connect record.
    const ledger=tagNames.map(tag=>manifestFor(tag,true));
    const manifests=ledger.filter(m=>m.train === train);
    if(train === 'alpha') {
        const same=manifests.filter(m=>m.source === source && m.distribution === distribution).sort((a,b)=>b.ordinal-a.ordinal)[0];
        if(same && option('rebuild','false') !== 'true') {
            if(!internal) ensureRelease(same,all); output('tag',same.tag); output('source',source); process.exit(0);
        }
    }
    if (scoped) {
        const version = required('ios-version');
        const existing = manifests.filter(m => m.publicationScope === iosOnlyStableScope &&
            m.source === source && m.selectedAlpha === alpha.tag && m.surfaces.ios.version === version)
            .sort((a,b) => b.ordinal-a.ordinal)[0];
        if (existing) {
            if (existing.physicalReview.appleBuildID !== physicalReview.appleBuildID)
                throw Error('Existing frozen candidate has different physical review evidence');
            const replacingExisting = replacement && existing.tag === replacement.tag;
            if (replacement) {
                const original = manifests.find(m => m.tag === replacement.tag);
                const newestForVersion = manifests.filter(m => m.surfaces.ios.version === version)
                    .sort((a,b) => b.ordinal-a.ordinal)[0];
                if (!original || digest(JSON.stringify(original,null,2)+'\n') !== replacement.manifestHash ||
                    existing.tag !== newestForVersion?.tag ||
                    (!replacingExisting && JSON.stringify(existing.replacesUnstarted) !== JSON.stringify(replacement)))
                    throw Error('Replacement does not match the current frozen iOS-only allocation');
            }
            if (!replacingExisting) {
                ensureRelease(existing, all);
                output('tag', existing.tag);
                output('source', source);
                process.exit(0);
            }
        } else if (replacement) {
            throw Error('No matching frozen iOS-only allocation to replace');
        }
    }
    const {iosBuild,...allocation}=nextAllocation(ledger,train);
    const tag=`${releaseTagPrefix(train,distribution)}-${allocation.ordinal}`;
    const config=json('Config/ReleasePipeline.json');
    const versions=train === 'alpha'
        ? {mac:config.versions.mac,ios:alphaIOSVersion(config.versions.ios,ledger.filter(m=>m.train === 'stable').map(m=>m.surfaces.ios.version))}
        : {mac:scoped ? undefined : required('mac-version'),ios:required('ios-version')};
    const toolchains = {ios: internal || scoped ? 'Xcode 27.2' : 'Xcode 27.0', mac: 'Xcode 26.3'};
    const manifest={schema:1,train,tag,source,distribution,
        ...allocation,...(scoped ? {publicationScope:iosOnlyStableScope,physicalReview,build:iosBuild} : {}),
        ...(replacement ? {replacesUnstarted: replacement} : {}),createdAt:new Date().toISOString(),ci:proof,
        selectedAlpha:alpha?.tag ?? null,toolchain:scoped ? toolchains.ios : `macOS: ${toolchains.mac}, iOS: ${toolchains.ios}`,dependenciesHash:digest(git('show',`${source}:Package.resolved`)),surfaces:{}};
    for(const surface of scoped ? ['ios'] : surfaces) {
        const platform=surface === 'ios'?'ios':'mac';
        const base=train === 'alpha' ? git('rev-parse', `${source}^1`) : baseline(all,surface);
        git('merge-base','--is-ancestor',base,source);
        const commits=parseCommits(git('log','--first-parent','--reverse','--format=%H%x1f%s%x1f%b%x1e',`${base}..${source}`));
        const notes=notesFor(commits,platform,`https://github.com/${repo}/compare/${base}...${source}`);
        const storeNotes=notes.length <= 4000 ? notes : notes.slice(0,3900)+'\nFull release notes are available in the app.';
        manifest.surfaces[surface]={toolchain:toolchains[platform],build:surface === "mac-direct" ? allocation.build : iosBuild,version:versions[platform],baseline:base,notes,notesHash:digest(notes),storeNotes,storeNotesHash:digest(storeNotes)};
    }
    validateManifest(manifest);
    if(train === 'stable' && !scoped) assertStableVersionAdvance(versions.mac, all.filter(r=>!r.draft && !r.prerelease && /^v\d+\.\d+\.\d+$/.test(r.tag_name)).map(r=>r.tag_name.slice(1)));
    if (scoped) {
        if (manifest.dependenciesHash !== alpha.dependenciesHash) throw Error('Physical review and Stable dependency locks differ');
        const published = all.filter(r => !r.draft && !r.prerelease && /^published-ios-v\d+\.\d+\.\d+-b/.test(r.tag_name));
        assertStableVersionAdvance(versions.ios, published.map(r => r.tag_name.match(/^published-ios-v(.*)-b/)[1]));
    }
    git('config','user.name','github-actions[bot]'); git('config','user.email','github-actions[bot]@users.noreply.github.com');
    git('tag','-a',tag,source,'-F',save('allocation.json',manifest)); git('push','origin',`refs/tags/${tag}`);
    if(!internal) ensureRelease(manifest,all);
    output('tag',tag); output('source',source);
} else if(command === 'configure') {
    const internalWorker=process.env.INTERNAL_IOS_ONLY === 'true';
    const manifest=manifestFor(required('tag'),internalWorker); const surface=required('surface');
    if (internalWorker !== (manifest.distribution === internalIOSDistribution) || (internalWorker && surface !== 'ios')) {
        throw Error('Worker does not match the immutable release distribution');
    }
    const scoped = manifest.publicationScope === iosOnlyStableScope;
    if ((process.env.IOS_ONLY_STABLE === 'true') !== scoped || (scoped && surface !== 'ios'))
        throw Error('Worker does not match the immutable iOS-only Stable scope');
    if(!surfaces.includes(surface)) throw Error('Invalid surface');
    if(git('rev-parse','HEAD') !== manifest.source) throw Error('Worker checked out wrong source');
    if(digest(readFileSync('Package.resolved','utf8').trim()) !== manifest.dependenciesHash) throw Error('Dependency lock does not match tested source');
    const config=json('Sources/PastaCore/Resources/ReleaseTrains.json')[manifest.train];
    const item=manifest.surfaces[surface];
    const values={RELEASE_TRAIN:manifest.train,RELEASE_TAG:manifest.tag,RELEASE_SOURCE:manifest.source,
        RELEASE_SHA:manifest.source,RELEASE_VERSION:item.version,BUILD_NUMBER:item.build,
        DOWNLOAD_TAG:manifest.train === 'alpha' ? manifest.tag : `v${item.version}`,
        BUNDLE_ID:config[surface==='ios'?'iosBundleIdentifier':'macBundleIdentifier'],
        ICLOUD_CONTAINER:config[surface==='ios'?'iosCloudContainer':'cloudContainer'],FEED_URL:config.feedURL,TRAIN_DISPLAY_NAME:config.displayName,
        DMG_NAME:config.displayName,APP_NAME:'PastaApp',ICON_PATH:manifest.train === 'alpha' ? 'Resources/DMG/AppIconAlpha.icns' : 'Resources/DMG/AppIcon.icns'};
    if(!process.env.GITHUB_ENV) throw Error('Configure runs inside a release job');
    for(const [key,value] of Object.entries(values)) writeFileSync(process.env.GITHUB_ENV,`${key}=${value}\n`,{flag:'a'});
    const cataloguePath='Sources/PastaCore/Resources/IOSReleaseNotes.json';
    const old=json(cataloguePath).entries.filter(e=>(e.train??'stable') === manifest.train);
    const entry={train:manifest.train,version:item.version,build:item.build,date:manifest.createdAt.slice(0,10),
        summary:item.storeNotes,markdown:item.notes,changes:item.notes.split('\n').filter(l=>l.startsWith('- ')).map(l=>l.slice(2)),
        sourceCommit:manifest.source,source:`https://github.com/${repo}/commit/${manifest.source}`};
    if(!entry.changes.length) entry.changes=['Maintenance and reliability improvements.'];
    writeFileSync(cataloguePath,JSON.stringify({entries:[entry,...old.filter(e=>e.version!==item.version || e.build!==item.build)].slice(0,40)},null,2)+'\n');
    writeFileSync(join(process.env.RUNNER_TEMP,'release-notes.md'),item.notes);
    writeFileSync(join(process.env.RUNNER_TEMP,'release-notes.html'),notesHTML(manifest,surface));
    writeFileSync(join(process.env.RUNNER_TEMP,'release-manifest.json'),JSON.stringify(manifest,null,2)+'\n');
} else if(command === 'status') {
    const manifest=manifestFor(required('tag')); const surface=required('surface');
    const release=releases().find(r=>r.tag_name===manifest.tag);
    const asset=release?.assets.find(a=>a.name===`${surface}-receipt.json`);
    let status='missing';
    if(asset) {
        const receipt=JSON.parse(gh('api',`repos/${repo}/releases/assets/${asset.id}`,'-H','Accept: application/octet-stream'));
        if(receipt.source === manifest.source && receipt.build === manifest.surfaces[surface].build && receipt.notesHash === manifest.surfaces[surface].notesHash) status=receipt.status;
    }
    output('status',status);
} else if(command === 'plan') {
    // Retries only rebuild surfaces that still need delivery, so an Apple
    // retry never re-signs or republishes an already verified Sparkle build.
    const manifest=manifestFor(required('tag'),true);
    const internal=manifest.distribution === internalIOSDistribution;
    output('internal_ios_only',String(internal));
    if (internal) {
        output('mac_direct','false'); output('publish_alpha','false'); output('ios','true');
        process.exit(0);
    }
    const release=releases().find(r=>r.tag_name===manifest.tag);
    const statusOf=surface=>{
        const asset=release?.assets.find(a=>a.name===`${surface}-receipt.json`);
        if(!asset) return 'missing';
        const receipt=JSON.parse(gh('api',`repos/${repo}/releases/assets/${asset.id}`,'-H','Accept: application/octet-stream'));
        const item=manifest.surfaces[surface];
        return receipt.source === manifest.source && receipt.build === item.build && receipt.notesHash === item.notesHash ? receipt.status : 'missing';
    };
    const mac=statusOf('mac-direct'), ios=statusOf('ios');
    let publish=false;
    if(mac === 'verified' && manifest.train === 'alpha') {
        const pointerAsset=releases().find(r=>r.tag_name==='alpha-latest')?.assets.find(a=>a.name==='alpha-pointer.json');
        const pointer=pointerAsset ? JSON.parse(gh('api',`repos/${repo}/releases/assets/${pointerAsset.id}`,'-H','Accept: application/octet-stream')) : null;
        publish=alphaPublicationPending(release,pointer,manifest);
    }
    if(receiptNeedsRebuild('ios',ios)) console.log(`::warning::${manifest.tag} iOS is ${ios}; dispatch with rebuild=true for a new Apple build`);
    output('mac_direct',String(mac !== 'verified'));
    output('publish_alpha',String(publish));
    output('ios',String(!receiptDelivered('ios',ios) && !receiptNeedsRebuild('ios',ios)));
} else if(command === 'receipt') {
    const manifest=manifestFor(required('tag')); const surface=required('surface');
    const receipt={source:manifest.source,build:manifest.surfaces[surface].build,notesHash:manifest.surfaces[surface].notesHash,run:process.env.GITHUB_RUN_ID,status:required('status'),assets:{}};
    for(const path of args.filter((v,i)=>i>0 && args[i-1]==='--asset')) receipt.assets[path.split('/').at(-1)]=digest(readFileSync(path));
    upload(manifest.tag,`${surface}-receipt.json`,receipt,true);
} else if(command === 'publish-alpha') {
    const manifest=manifestFor(required('tag')); if(manifest.train !== 'alpha') throw Error('Alpha only');
    ci(manifest.source);
    const receiptAsset=releases().find(r=>r.tag_name===manifest.tag)?.assets.find(a=>a.name==='mac-direct-receipt.json');
    if(!receiptAsset) throw Error('No verified direct Alpha receipt');
    const receipt=JSON.parse(gh('api',`repos/${repo}/releases/assets/${receiptAsset.id}`,'-H','Accept: application/octet-stream'));
    if(receipt.status !== 'verified' || receipt.source !== manifest.source || receipt.build !== manifest.surfaces['mac-direct'].build || receipt.notesHash !== manifest.surfaces['mac-direct'].notesHash) throw Error('Direct Alpha is not verified');
    gh('release','edit',manifest.tag,'--repo',repo,'--draft=false','--prerelease','--latest=false');
    // Mutable pointer uses an explicit prerelease, never GitHub Latest.
    const all=releases(); const pointer=all.find(r=>r.tag_name==='alpha-latest');
    let current;
    if(pointer) { const directory=join(temp,'pointer'); mkdirSync(directory); gh('release','download','alpha-latest','--repo',repo,'--pattern','alpha-pointer.json','--dir',directory); current=json(join(directory,'alpha-pointer.json')); }
    if(current) {
        try { git('merge-base','--is-ancestor',current.source,manifest.source); }
        catch { console.log('Older source completed late; keeping newer Alpha pointer'); process.exit(0); }
    }
    if(canAdvance(current,manifest)) {
        if(!pointer) gh('release','create','alpha-latest','--repo',repo,'--target',manifest.source,'--prerelease','--latest=false','--title','Latest Alpha downloads','--notes','Alpha only. Stable downloads remain on the website.');
        // Single JSON pointer is atomically replaced. Website worker resolves
        // all assets against it, so feeds and CLI never mix two releases.
        upload('alpha-latest','alpha-pointer.json',{tag:manifest.tag,build:manifest.build,source:manifest.source,version:manifest.surfaces["mac-direct"].version},true);
    }
} else if(command === 'publish') {
    if(process.env.GITHUB_ACTOR !== repo.split('/')[0]) throw Error('Only the repository owner may approve Stable');
    const manifest=manifestFor(required('tag'));
    if(manifest.train !== 'stable' || manifest.publicationScope !== undefined) throw Error('Coupled Stable candidate required');
    const bytes=JSON.stringify(manifest,null,2)+'\n';
    if(required('approved-hash') !== digest(bytes)) throw Error('Approval does not match the frozen manifest');
    ci(manifest.source);
    const all=releases();
    for(const release of all.filter(r=>r.tag_name.startsWith('stable-candidate-'))) {
        const newer=manifestFor(release.tag_name);
        if(newer.publicationScope === undefined && newer.ordinal > manifest.ordinal && stableGateSurfaces.some(s=>newer.surfaces[s].version === manifest.surfaces[s].version)) {
            throw Error('A newer candidate supersedes this platform/version; prepare it again to select this source explicitly');
        }
    }
    const directory=join(temp,'approved'); mkdirSync(directory);
    gh('release','download',manifest.tag,'--repo',repo,'--dir',directory);
    for(const surface of stableGateSurfaces) {
        const receipt=json(join(directory,`${surface}-receipt.json`));
        if(receipt.source !== manifest.source || receipt.build !== manifest.surfaces[surface].build || receipt.notesHash !== manifest.surfaces[surface].notesHash || receipt.status !== 'verified') throw Error(`Candidate not verified: ${surface}`);
        for(const [asset,hash] of Object.entries(receipt.assets)) {
            if(digest(readFileSync(join(directory,asset))) !== hash) throw Error(`Candidate asset changed: ${asset}`);
        }
    }
    const direct=json(join(directory,'mac-direct-receipt.json'));
    if(!Object.keys(direct.assets).some(a=>a.endsWith('.dmg')) || !direct.assets['appcast.xml']) throw Error('Missing verified DMG or appcast');
    const tag=`v${manifest.surfaces['mac-direct'].version}`;
    const prior=all.find(r=>r.tag_name===tag);
    assertStableVersionAdvance(manifest.surfaces['mac-direct'].version, all.filter(r=>!r.draft && !r.prerelease && /^v\d+\.\d+\.\d+$/.test(r.tag_name)).map(r=>r.tag_name.slice(1)), !!prior);
    if(prior && git('rev-parse',`${tag}^{commit}`) !== manifest.source) throw Error('Stable version already belongs to different source');
    upload(manifest.tag,'approval.json',{manifestHash:digest(bytes),actor:process.env.GITHUB_ACTOR,run:process.env.GITHUB_RUN_ID,approvedAt:new Date().toISOString()},true);
    if(!prior) {
        const existingTag=git('tag','--list',tag);
        if(existingTag && git('rev-parse',`${tag}^{commit}`) !== manifest.source) throw Error('Stable tag belongs to different source');
        if(!existingTag) git('tag',tag,manifest.source);
        git('push','origin',`refs/tags/${tag}`);
        gh('release','create',tag,...Object.keys(direct.assets).map(a=>join(directory,a)),save('release-manifest.json',manifest),
            '--repo',repo,'--draft','--latest=false','--title',tag,'--notes-file',save('notes.md',manifest.surfaces['mac-direct'].notes));
    }
    gh('release','edit',tag,'--repo',repo,'--draft=false','--prerelease=false','--latest=true');
    writeFileSync(join(process.env.RUNNER_TEMP,'release-manifest.json'),bytes);
    console.log(`Published verified Stable ${tag}; Apple review follows independently`);
 } else if(command === 'withdraw') {
    const manifest=manifestFor(required('tag'));
    if(manifest.train !== 'stable' || manifest.publicationScope !== undefined) throw Error('Coupled Stable only');
    const all=releases();
    const approvalAsset=all.find(r=>r.tag_name===manifest.tag)?.assets.find(a=>a.name==='approval.json');
    if(!approvalAsset) process.exit(0);
    const approval=JSON.parse(gh('api',`repos/${repo}/releases/assets/${approvalAsset.id}`,'-H','Accept: application/octet-stream'));
    if(approval.run !== process.env.GITHUB_RUN_ID || approval.manifestHash !== digest(JSON.stringify(manifest,null,2)+'\n')) process.exit(0);
    const tag=`v${manifest.surfaces['mac-direct'].version}`;
    if(all.some(r=>r.tag_name===tag && !r.draft)) gh('release','edit',tag,'--draft=true','--repo',repo);
} else if(command === 'reconcile') {
    const config=json('Config/ReleasePipeline.json');
    if(!config.enabled) { console.log('Alpha activation awaits archive/device verification'); process.exit(0); }
    const adoption=git('log','--first-parent','--diff-filter=A','--format=%H','origin/main','--','scripts/release-train.mjs').split('\n')[0];
    if(!adoption) throw Error('Cannot determine Alpha adoption boundary');
    const runs=JSON.parse(gh('api','--paginate','--slurp',`repos/${repo}/actions/workflows/ci.yml/runs?event=push&branch=main&status=success&per_page=100`)).flatMap(p=>p.workflow_runs);
    const existing=releases();
    const pointerAsset=existing.find(r=>r.tag_name==='alpha-latest')?.assets.find(a=>a.name==='alpha-pointer.json');
    const pointer=pointerAsset ? JSON.parse(gh('api',`repos/${repo}/releases/assets/${pointerAsset.id}`,'-H','Accept: application/octet-stream')) : null;
    const allocated=new Map(existing.filter(r=>r.tag_name.startsWith('alpha-build-')).sort((a,b)=>Number(a.tag_name.split('-').at(-1))-Number(b.tag_name.split('-').at(-1))).map(r=>[git('rev-parse',`${r.tag_name}^{commit}`),r]));
    const active=api(`repos/${repo}/actions/workflows/alpha-release.yml/runs?per_page=100`).workflow_runs.filter(r=>r.status !== 'completed');
    const source=newestReconcileSource(runs,sha=>{try {git('merge-base','--is-ancestor',adoption,sha); return true;} catch {return false;}});
    if(!source) { console.log('No successful main CI after Alpha adoption'); process.exit(0); }
    if(sourceHasInternalHold(source)) {
        console.log('Private iOS Alpha is owned by its exact-source run. Use the existing run to retry it.');
        process.exit(0);
    }
    if(active.some(a=>a.display_title === `Alpha ${source}`)) { console.log(`Alpha ${source} already running`); process.exit(0); }
    const allocatedRelease=allocated.get(source);
    if(allocatedRelease) {
        const allocatedManifest=manifestFor(allocatedRelease.tag_name);
        let complete=true;
        for(const surface of surfaces) {
            const asset=allocatedRelease.assets.find(a=>a.name===`${surface}-receipt.json`);
            if(!asset) {complete=false;break;}
            const receipt=JSON.parse(gh('api',`repos/${repo}/releases/assets/${asset.id}`,'-H','Accept: application/octet-stream'));
            const item=allocatedManifest.surfaces[surface];
            const current=receipt.source === allocatedManifest.source && receipt.build === item.build && receipt.notesHash === item.notesHash;
            if(current && receiptNeedsRebuild(surface,receipt.status)) { console.log(`::warning::${allocatedRelease.tag_name} ${surface} is ${receipt.status}; it needs an explicit rebuild`); continue; }
            if(!receiptDelivered(surface,receipt.status) || !current) {complete=false;break;}
        }
        if(complete && !allocatedRelease.draft && pointer && !canAdvance(pointer,allocatedManifest)) { console.log(`Alpha ${source} is complete`); process.exit(0); }
    }
    gh('workflow','run','alpha-release.yml','--repo',repo,'--ref','main','-f',`source=${source}`);
} else { throw Error(`Unknown command ${command}`); }
