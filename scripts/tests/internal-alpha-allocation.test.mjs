import test from 'node:test';
import assert from 'node:assert/strict';
import {mkdtempSync,writeFileSync,mkdirSync,readFileSync,rmSync} from 'node:fs';
import {join,resolve} from 'node:path';
import {tmpdir} from 'node:os';
import {execFileSync} from 'node:child_process';

test('held source allocates only private iOS and holds its descendants', t => {
  const root=mkdtempSync(join(tmpdir(),'internal-alpha-'));
  t.after(()=>rmSync(root,{recursive:true,force:true}));
  const git=(...args)=>execFileSync('git',args,{cwd:root,encoding:'utf8',stdio:['ignore','pipe','pipe']}).trim();
  git('init'); git('config','user.name','Test'); git('config','user.email','test@example.invalid');
  mkdirSync(join(root,'Config'));
  writeFileSync(join(root,'Config/ReleasePipeline.json'), JSON.stringify({versions:{ios:'1.10.1',mac:'1.11.0'}}));
  writeFileSync(join(root,'Package.resolved'),'lock\n');
  git('add','.'); git('commit','-m','Initial fixture');
  writeFileSync(join(root,'Config/InternalIOSAlpha.json'),'{}\n');
  git('add','Config/InternalIOSAlpha.json'); git('commit','-m','feat(ios): hold the Duo candidate');
  const source=git('rev-parse','HEAD');
  git('commit','--allow-empty','-m','A later unrelated change');
  const descendant=git('rev-parse','HEAD');
  git('update-ref','refs/remotes/origin/main',descendant);
  git('init','--bare','remote.git'); git('remote','add','origin',join(root,'remote.git'));
  const bin=join(root,'bin'); mkdirSync(bin);
  const log=join(root,'gh.log');
  writeFileSync(join(bin,'gh'),`#!/usr/bin/env node
const fs=require('node:fs');const a=process.argv.slice(2);
fs.appendFileSync(process.env.CALL_LOG,JSON.stringify(a)+'\\n');
if(a[0]==='api' && a.includes('--paginate')) console.log('[]');
else if(a[0]==='api' && a[1].includes('workflows/ci.yml/')) console.log(JSON.stringify({workflow_runs:[{status:'completed',conclusion:'success', head_repository:{full_name:'crmitchelmore/pasta'}}]}));
else process.exit(2);
`,{mode:0o755});
  const run=(...args)=>execFileSync(process.execPath,[resolve('scripts/release-train.mjs'),...args],{
    cwd:root,encoding:'utf8',env:{...process.env,PATH:bin+':'+process.env.PATH,CALL_LOG:log,GITHUB_OUTPUT:''},stdio:['ignore','pipe','pipe']
  });
  assert.match(run('allocate','--source',source),/tag=internal-ios-build-1/);
  assert.match(run('allocate','--source',source),/tag=internal-ios-build-1/);
  assert.match(run('allocate','--source',descendant),/Public Alpha is held/);
  assert.equal(git('tag','--list'),'internal-ios-build-1');
  writeFileSync(join(root,'Config/InternalIOSAlpha.json'),'{"candidate":"requalification"}\n');
  git('add','Config/InternalIOSAlpha.json'); git('commit','-m','Update the held candidate');
  const revised=git('rev-parse','HEAD');
  git('update-ref','refs/remotes/origin/main',revised);
  assert.match(run('allocate','--source',revised),/tag=internal-ios-build-2/);
  const plan=run('plan','--tag','internal-ios-build-1');
  for (const line of ['internal_ios_only=true','mac_direct=false','publish_alpha=false','ios=true']) assert.ok(plan.includes(line));
  assert.throws(()=>run('publish-alpha','--tag','internal-ios-build-1'),/Invalid manifest tag/);
  assert.ok(readFileSync(log,'utf8').trim().split('\n').every(line=>JSON.parse(line)[0]==='api'));
});
