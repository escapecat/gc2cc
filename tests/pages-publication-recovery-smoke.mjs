import assert from 'node:assert/strict';
import { executePagesRecovery, planPagesRecovery } from '../scripts/recover-pages-publication.mjs';

const target = 'a'.repeat(40);
const manifest = { version: '2.10.1-gc2cc.3', sha256: 'b'.repeat(64), schema_version: 1 };
const facts = {
  target, manifest, successfulCi: true, intent: null,
  pages: { build_type: 'legacy', source: { branch: 'main', path: '/' } },
  builds: [{ commit: target, status: 'built' }], live: { kind: 'present', value: manifest },
};
assert.equal(planPagesRecovery(facts), 'noop');
const stale = { ...facts, builds: [{ commit: 'c'.repeat(40), status: 'built' }], live: { kind: 'missing' } };
assert.equal(planPagesRecovery(stale), 'recover');
assert.equal(planPagesRecovery({ ...stale, builds: [{ commit: target, status: 'building' }] }), 'wait');
assert.throws(() => planPagesRecovery({ ...stale, successfulCi: false }), /successful normal CI/);
assert.throws(() => planPagesRecovery({ ...stale, live: { kind: 'unknown' } }), /Unknown online/);
assert.throws(() => planPagesRecovery({ ...stale, intent: { number: 1, state: 'closed' } }), /already spent/);
assert.throws(() => planPagesRecovery({ ...facts, live: { kind: 'missing' } }), /inconsistent online/);
assert.throws(() => planPagesRecovery({ ...stale, pages: { build_type: 'workflow' } }), /reviewed main/);
let events = [];
const io = {
  reread: async () => stale,
  createIntent: async () => { events.push('durable-intent'); },
  requestBuild: async () => { events.push('post'); return { commit: target }; },
};
assert.equal(await executePagesRecovery(stale, io), 'requested');
assert.deepEqual(events, ['durable-intent', 'post']);
events = [];
await assert.rejects(executePagesRecovery(stale, { ...io, reread: async () => ({ ...stale, target: 'd'.repeat(40) }) }), /Main changed/);
assert.deepEqual(events, []);
await assert.rejects(executePagesRecovery(stale, { ...io, createIntent: async () => { throw new Error('unknown ledger response'); } }));
assert.deepEqual(events, []);
await assert.rejects(executePagesRecovery(stale, { ...io, requestBuild: async () => { events.push('unknown-post'); throw new Error('unknown response'); } }));
assert.deepEqual(events, ['durable-intent', 'unknown-post']);
console.log('bounded Pages recovery unit fixtures passed; no API/build/validation effect was issued');
