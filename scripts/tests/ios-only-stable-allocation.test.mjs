import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { digest } from '../release-train-lib.mjs';

const allocator = fileURLToPath(new URL('../release-train.mjs', import.meta.url));

function assertScopedAllocation(t, tagOrder) {
    const dir = mkdtempSync(join(tmpdir(), 'pasta-scoped-'));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const git = (...args) => execFileSync('git', args, {cwd:dir, encoding:'utf8', stdio:['ignore','pipe','pipe']}).trim();
    git('init', '-q');
    git('config', 'user.name', 'Fixture');
    git('config', 'user.email', 'fixture@example.invalid');
    git('config', 'tag.sort', tagOrder);
    const assertTags = (...expected) => {
        // The ledger contents are the contract. Verify Git enumerates in the
        // selected order, then compare membership without losing duplicates.
        const tags = git('tag', '--list').split('\n');
        assert.equal(tags[0], tagOrder === 'refname' ? expected[0] : expected.at(-1));
        assert.deepEqual(tags.sort(), expected);
    };
    mkdirSync(join(dir, 'Config'));
    writeFileSync(join(dir,'Package.resolved'), 'fixture\n');
    writeFileSync(join(dir, 'Config/ReleasePipeline.json'), JSON.stringify({publishedBaselines:{ios:null}}));
    git('add', '.'); git('commit', '-qm', 'Initial fixture');
    const baseline = git('rev-parse', 'HEAD');
    git('commit', '--allow-empty', '-qm', 'fix(ios): qualify Duo');
    const source = git('rev-parse', 'HEAD');
    git('update-ref', 'refs/remotes/origin/main', source);
    git('init', '--bare', '-q', 'remote.git');
    git('remote', 'add', 'origin', join(dir, 'remote.git'));

    const note = 'Fixture';
    const ios = {toolchain:'Xcode 27.2', build:'1060', version:'1.10.1', baseline,
        notes:note, notesHash:digest(note), storeNotes:note, storeNotesHash:digest(note)};
    const alpha = {schema:1, train:'alpha', distribution:'internal-testflight-only', tag:'internal-ios-build-59',
        ordinal:59, source, build:'202612031821', dependenciesHash:digest('fixture'),
        surfaces:{'mac-direct':{...ios,build:'202612031821'},ios}};
    git('tag', '-a', alpha.tag, '-m', JSON.stringify(alpha));
    const review = {tag:alpha.tag, source, version:ios.version, build:ios.build, result:'passed', actor:'owner',
        appleBuildID:'11111111-2222-3333-4444-555555555555', ciRun:'42'};
    const proof = join(dir,'physical.json');
    writeFileSync(proof, JSON.stringify(review));
    const bin = join(dir, 'bin');
    mkdirSync(bin);
    const callLog = join(dir,'calls');
    writeFileSync(join(bin,'gh'), `#!/usr/bin/env node
const fs = require('node:fs'); const a = process.argv.slice(2);
fs.appendFileSync(process.env.CALL_LOG, JSON.stringify(a) + '\\n');
if (a[0] === 'api' && a.includes('--paginate')) console.log('[]');
else if (a[0] === 'api' && a[1].includes('/actions/workflows/ci.yml/')) {
    console.log(JSON.stringify({workflow_runs:[{id:99,run_attempt:2,run_number:99,status:'completed',conclusion:'success',head_repository:{full_name:'owner/pasta'}}]}));
} else if (a[0] === 'release' && a[1] === 'create' && ['stable-candidate-1','stable-candidate-2'].includes(a[2]) && a.includes('--draft')) {
    process.exit(0);
} else process.exit(4);
`, {mode:0o755});
    const run = (...args) => execFileSync(process.execPath, [allocator,...args], {
        cwd:dir, encoding:'utf8', stdio:['ignore','pipe','pipe'],
        env:{...process.env, PATH:bin+':'+process.env.PATH, CALL_LOG:callLog, GITHUB_REPOSITORY:'owner/pasta',
            GITHUB_ACTOR:'owner', GITHUB_REF:'refs/heads/main', GITHUB_RUN_ID:'42', GITHUB_OUTPUT:''}
    });
    const prepare = ['prepare-ios-stable','--alpha',alpha.tag,'--ios-version','1.10.1','--physical-review',proof];
    writeFileSync(proof, JSON.stringify({...review, build:'1059'}));
    assert.throws(() => run(...prepare), /Physical review/);
    writeFileSync(proof, JSON.stringify(review));
    assert.match(run(...prepare), /tag=stable-candidate-1/);
    const candidate = JSON.parse(git('for-each-ref','--format=%(contents)','refs/tags/stable-candidate-1'));
    assert.equal(candidate.publicationScope, 'ios-only');
    assert.equal(candidate.source, source);
    assert.deepEqual(Object.keys(candidate.surfaces), ['ios']);
    assert.deepEqual(candidate.physicalReview, review);
    assert.equal(candidate.surfaces.ios.build, '1061');
    assert.match(run(...prepare), /tag=stable-candidate-1/);
    assertTags('internal-ios-build-59', 'stable-candidate-1');
    assert.throws(() => run('publish','--tag','stable-candidate-1','--approved-hash','f'.repeat(64)), /Coupled Stable/);
    assert.throws(() => run('withdraw','--tag','stable-candidate-1'), /Coupled Stable/);
    const original = git('for-each-ref','--format=%(contents)','refs/tags/stable-candidate-1');
    const replacementProof = join(dir, 'unstarted.json');
    const replacement = [...prepare, '--unstarted-replacement', replacementProof];
    const link = {tag:candidate.tag, manifestHash:digest(JSON.stringify(candidate,null,2)+'\n'),
        intentHash:'d'.repeat(64), run:42, attempt:1};
    writeFileSync(replacementProof, JSON.stringify({...link, manifestHash:'b'.repeat(64)}));
    assert.throws(() => run(...replacement), /current frozen iOS-only allocation/);
    writeFileSync(replacementProof, JSON.stringify(link));
    assert.match(run(...replacement), /tag=stable-candidate-2/);
    assert.match(run(...replacement), /tag=stable-candidate-2/);
    writeFileSync(replacementProof, JSON.stringify({...link, attempt:2}));
    assert.throws(() => run(...replacement), /current frozen iOS-only allocation/);
    assert.match(run(...prepare), /tag=stable-candidate-2/);
    assert.equal(git('for-each-ref','--format=%(contents)','refs/tags/stable-candidate-1'), original);
    const replacementCandidate = JSON.parse(git('for-each-ref','--format=%(contents)','refs/tags/stable-candidate-2'));
    assert.equal(replacementCandidate.surfaces.ios.build, '1062');
    assert.deepEqual(replacementCandidate.replacesUnstarted, link);
    assertTags('internal-ios-build-59', 'stable-candidate-1', 'stable-candidate-2');
    const mutations = readFileSync(callLog,'utf8').trim().split('\n').map(JSON.parse)
        .filter(([command]) => command !== 'api');
    assert.ok(mutations.length > 0);
    assert.ok(mutations.every(([command,action,tag,...options]) =>
        command === 'release' && action === 'create' && ['stable-candidate-1','stable-candidate-2'].includes(tag) &&
        options.includes('--draft') && options.includes('--latest=false')));
}

for (const tagOrder of ['refname', '-refname']) {
    test(`scoped allocation freezes only iOS, reuses its number and cannot invoke coupled publication (${tagOrder})`,
        t => assertScopedAllocation(t, tagOrder));
}

test('the native preflight runtime reads the created Duo and rejects proxy devices', () => {
    const workflow = readFileSync(new URL('../../.github/workflows/release-ios.yml', import.meta.url), 'utf8');
    const pattern = workflow.match(/jq -er --arg id "\$SIM_UDID" '([\s\S]*?)'\)/)?.[1];
    assert.ok(pattern, 'missing native Duo readback');
    const runtime = 'com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4';
    const device = {udid:'fixture', deviceTypeIdentifier:'com.apple.CoreSimulator.SimDeviceType.iPhone-Duo'};
    const read = (id, wanted) => execFileSync('jq', ['-er','--arg','id','fixture',pattern], {
        input:JSON.stringify({devices:{[id]:[wanted]}}), encoding:'utf8', stdio:['pipe','pipe','pipe']
    }).trim();
    assert.equal(read(runtime, device), '27.2');
    assert.throws(() => read(runtime, {...device,deviceTypeIdentifier:'com.apple.CoreSimulator.SimDeviceType.iPhone-17'}));
    assert.throws(() => read(runtime.replace('27-2','27-0'), device));
});
