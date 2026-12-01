import test from 'node:test';
import assert from 'node:assert/strict';
import {digest, validateManifest, nextAllocation, effectiveCommits, notesFor, canAdvance, newestReconcileSource, receiptDelivered, receiptNeedsRebuild, stableGateSurfaces, alphaPublicationPending, alphaIOSVersion} from '../release-train-lib.mjs';
const source='a'.repeat(40), prior='b'.repeat(40);
test('manifest rejects changed frozen notes and moving source refs',()=>{
 const entry={version:'3.2.0',build:'1001',baseline:prior,notes:'Frozen',notesHash:digest('Frozen'),storeNotes:'Short',storeNotesHash:digest('Short')};
 const m={schema:1,train:'stable',tag:'stable-candidate-1',source,ordinal:1,dependenciesHash:digest('lock'),build:'202609091400',surfaces:Object.fromEntries(['mac-direct','ios'].map(s=>[s,{...entry}]))};
 m.surfaces['mac-direct'].build=m.build;
 assert.equal(validateManifest(m),m); m.surfaces.ios.notes='Later change';assert.throws(()=>validateManifest(m),/hash/);
 m.surfaces.ios.notes='Frozen';m.source='main';assert.throws(()=>validateManifest(m),/immutable/);
});
test('allocation advances despite same minute retries and never uses Alpha ordinal for Stable',()=>{
 const old={train:'alpha',ordinal:42,build:'202609091400'};
 const next=nextAllocation([old],'alpha',Date.parse('2026-09-09T14:00:01Z'));
 assert.equal(next.ordinal,43);assert.equal(next.build,'202609091401');
 assert.equal(nextAllocation([old],'stable').ordinal,1);
 assert.equal(canAdvance(old,{build:'202609091359'}),false);
});
test('Alpha and Stable iOS builds share one increasing counter on the one App Store Connect record',()=>{
 const at=Date.parse('2026-11-13T12:00:00Z');
 const ledger=[
  {train:'stable',ordinal:2,build:'202611010000',surfaces:{ios:{build:'1002'}}},
  {train:'alpha',ordinal:41,build:'202611120000',surfaces:{ios:{build:'1041'}}},
 ];
 const stable=nextAllocation(ledger,'stable',at);
 assert.equal(stable.ordinal,3);assert.equal(stable.iosBuild,'1042');
 // The direct-Mac build still follows only its own train.
 assert.equal(stable.build,'202611131200');
 ledger.push({train:'stable',ordinal:3,build:stable.build,surfaces:{ios:{build:stable.iosBuild}}});
 const alpha=nextAllocation(ledger,'alpha',at);
 assert.equal(alpha.ordinal,42);assert.equal(alpha.iosBuild,'1043');
 assert.equal(nextAllocation([],'alpha',at).iosBuild,'1001');
});
test('iOS Alpha versions stay above every Stable candidate on the shared record',()=>{
 assert.equal(alphaIOSVersion('1.9.0',['1.9.0','1.10.0']),'1.10.1');
 assert.equal(alphaIOSVersion('1.9.0',[]),'1.9.0');
 assert.equal(alphaIOSVersion('2.0.0',['1.10.0']),'2.0.0');
});
test('cumulative notes remove paired reverts, preserve reverts of published behaviour and platform scope',()=>{
 const added={sha:source,subject:'feat(mac): transient feature',body:''};
 const revert={sha:'c'.repeat(40),subject:'revert: remove transient feature',body:`This reverts commit ${source}.`};
 assert.equal(effectiveCommits([added,revert]).length,0);
 assert.equal(effectiveCommits([revert]).length,1);
 const notes=notesFor([added,{sha:prior,subject:'fix(ios): keyboard',body:''},{sha:'d'.repeat(40),subject:'fix: shared credentials',body:''}],'mac');
 assert.match(notes,/shared credentials/);assert.doesNotMatch(notes,/keyboard/);
});

test('reverting a revert restores the original release note',()=>{
 const original={sha:source,subject:'feat(mac): restored feature',body:''};
 const revert={sha:prior,subject:'revert: feature',body:`This reverts commit ${source}.`};
 const restored={sha:'c'.repeat(40),subject:'revert: restore feature',body:`This reverts commit ${prior}.`};
 assert.deepEqual(effectiveCommits([original,revert,restored]),[original]);
});

test('cumulative platform notes respect legacy bracket tags',()=>{
 const notes=notesFor([{sha:source,subject:'fix: [ios] keyboard handoff',body:''},
  {sha:prior,subject:'fix: [mac] desktop capture',body:''}],'mac');
 assert.doesNotMatch(notes,/keyboard handoff/);assert.match(notes,/desktop capture/);
});

test('reconciliation retries only the newest eligible main source',()=>{
 const runs=[{head_sha:'old',run_number:3},{head_sha:'newest',run_number:9},{head_sha:'pre-adoption',run_number:1},{head_sha:'mid',run_number:5}];
 assert.equal(newestReconcileSource(runs),'newest');
 assert.equal(newestReconcileSource(runs,sha=>sha!=='newest'),'mid');
 assert.equal(newestReconcileSource(runs,()=>false),null);
 assert.equal(newestReconcileSource([]),null);
});
test('reconciliation leaves Apple review states to the Apple reconciler',()=>{
 for(const status of ['processing','beta_processing','waiting_for_beta_review_slot','beta_review_pending']) assert.equal(receiptDelivered('ios',status),true);
 for(const status of ['failed','invalid','beta_rejected']) assert.equal(receiptDelivered('ios',status),false);
 assert.equal(receiptDelivered('mac-direct','verified'),true);
 assert.equal(receiptDelivered('mac-direct','beta_review_pending'),false);
});
test('Apple-refused iOS uploads wait for an explicit rebuild instead of hourly retries',()=>{
 for(const status of ['invalid','beta_rejected']) assert.equal(receiptNeedsRebuild('ios',status),true);
 for(const status of ['failed','missing','processing','verified']) assert.equal(receiptNeedsRebuild('ios',status),false);
 assert.equal(receiptNeedsRebuild('mac-direct','invalid'),false);
});
test('only the direct Sparkle app gates Stable publication',()=>{
 assert.deepEqual(stableGateSurfaces,['mac-direct']);
});

test('a verified Alpha interrupted before publication is repaired, not rebuilt', () => {
 const manifest={build:'202610080900'};
 assert.equal(alphaPublicationPending({draft:false},{build:'202610080900'},manifest),false);
 assert.equal(alphaPublicationPending({draft:false},{build:'202610081000'},manifest),false);
 assert.equal(alphaPublicationPending({draft:false},{build:'202610070900'},manifest),true);
 assert.equal(alphaPublicationPending({draft:false},null,manifest),true);
 assert.equal(alphaPublicationPending({draft:true},{build:'202610080900'},manifest),true);
});

test('internal iOS manifests use a separate namespace and reserve shared build numbers',()=>{
 const entry={version:'1.10.1',build:'1056',baseline:prior,notes:'Frozen',notesHash:digest('Frozen'),storeNotes:'Short',storeNotesHash:digest('Short')};
 const manifest={schema:1, train:'alpha', distribution:'internal-testflight-only', tag:'internal-ios-build-55',
   source, ordinal:55, dependenciesHash:digest('lock'), build:'202612011545',
   surfaces:{'mac-direct':{...entry,build:'202612011545'},ios:entry}};
 assert.equal(validateManifest(manifest),manifest);
 assert.throws(()=>validateManifest({...manifest,tag:'alpha-build-55'}),/mismatch/);
 assert.throws(()=>validateManifest({...manifest,distribution:undefined}),/mismatch/);
 assert.throws(()=>validateManifest({...manifest,train:'stable'}),/distribution/);
 assert.equal(nextAllocation([manifest],'alpha').iosBuild,'1057');
 assert.equal(nextAllocation([manifest],'stable').iosBuild,'1057');
});
