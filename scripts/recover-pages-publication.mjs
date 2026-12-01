import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const repository = 'escapecat/gc2cc';
const identity = (value) => JSON.stringify(Object.entries(value).sort(([a], [b]) => a.localeCompare(b)));

export function planPagesRecovery(facts) {
  assert(/^[a-f0-9]{40}$/.test(facts.target), 'Unknown main commit');
  assert(facts.pages.build_type === 'legacy' && facts.pages.source?.branch === 'main'
    && facts.pages.source?.path === '/', 'Pages source is not the reviewed main/root publication');
  assert(Array.isArray(facts.builds) && facts.builds.length > 0, 'Unknown Pages build history');
  const liveMatches = facts.live.kind === 'present' && identity(facts.live.value) === identity(facts.manifest);
  if (facts.builds.some((build) => build.commit === facts.target && build.status === 'built') && liveMatches) return 'noop';
  const latest = facts.builds[0];
  if (['queued', 'building'].includes(latest.status)) return 'wait';
  assert(facts.successfulCi === true, 'Current main has no successful normal CI evidence');
  assert(['built', 'errored'].includes(latest.status) && /^[a-f0-9]{40}$/.test(latest.commit), 'Unknown Pages build state');
  assert(['present', 'missing'].includes(facts.live.kind), 'Unknown online publication outcome');
  assert(!(latest.commit === facts.target && latest.status === 'built'), 'Built current commit has inconsistent online content; manual investigation required');
  assert(!facts.intent, 'The bounded recovery intent is already spent; manual investigation required');
  return 'recover';
}

export async function executePagesRecovery(facts, io) {
  const action = planPagesRecovery(facts);
  if (action !== 'recover') return action;
  const current = await io.reread();
  assert.equal(current.target, facts.target, 'Main changed before publication recovery');
  const checked = planPagesRecovery(current);
  if (checked !== 'recover') return checked;
  await io.createIntent();
  // An uncertain POST is never resent: the durable intent already exists.
  const result = await io.requestBuild();
  assert.equal(result.commit, facts.target, 'Pages accepted a different commit; outcome requires investigation');
  return 'requested';
}

function gh(args) {
  return execFileSync('gh', args, { encoding: 'utf8', windowsHide: true, timeout: 30_000, maxBuffer: 2 * 1024 * 1024 });
}
function api(path, method = 'GET', fields = {}) {
  const args = ['api', path, '--method', method];
  for (const [name, value] of Object.entries(fields)) args.push('-f', `${name}=${value}`);
  return JSON.parse(gh(args));
}
function marker(target) { return `<!-- gc2cc-pages-recovery:${target} -->`; }
function findIntent(target) {
  const issues = api(`repos/${repository}/issues?state=all&per_page=100`);
  const found = issues.find((issue) => typeof issue.body === 'string' && issue.body.includes(marker(target)));
  assert(found || issues.length < 100, 'Recovery ledger listing reached its bound');
  return found;
}
async function onlineManifest(target) {
  try {
    const response = await fetch(`https://escapecat.github.io/gc2cc/proxy-release.json?commit=${target}`, { signal: AbortSignal.timeout(20_000), cache: 'no-store' });
    if (response.status === 404) return { kind: 'missing' };
    if (response.status !== 200) return { kind: 'unknown' };
    return { kind: 'present', value: await response.json() };
  } catch { return { kind: 'unknown' }; }
}
async function readFacts() {
  const target = api(`repos/${repository}/git/ref/heads/main`).object.sha;
  const file = api(`repos/${repository}/contents/proxy-release.json?ref=${target}`);
  const manifest = JSON.parse(Buffer.from(file.content, 'base64').toString('utf8'));
  const runs = api(`repos/${repository}/actions/workflows/ci.yml/runs?head_sha=${target}&per_page=20`).workflow_runs;
  return {
    target, manifest,
    successfulCi: runs.some((run) => run.head_sha === target && run.head_branch === 'main'
      && run.status === 'completed' && run.conclusion === 'success' && ['push', 'workflow_dispatch'].includes(run.event)),
    pages: api(`repos/${repository}/pages`),
    builds: api(`repos/${repository}/pages/builds?per_page=10`),
    live: await onlineManifest(target),
    intent: null,
  };
}
async function main() {
  let facts;
  try {
    facts = await readFacts();
    if (planPagesRecovery(facts) === 'recover') facts.intent = findIntent(facts.target);
    const state = await executePagesRecovery(facts, {
      reread: async () => {
        const current = await readFacts();
        if (planPagesRecovery(current) === 'recover') current.intent = findIntent(current.target);
        return current;
      },
      createIntent: () => api(`repos/${repository}/issues`, 'POST', {
        title: `Bounded Pages publication recovery ${facts.target.slice(0, 12)}`,
        body: `${marker(facts.target)}\nOne automatic publication-only attempt for validated main ${facts.target}. Manifest ${facts.manifest.version}/${facts.manifest.sha256}. No validation job is rerun. If this intent exists and publication remains incomplete, an owner must investigate; do not clear it automatically.`,
      }),
      requestBuild: () => {
        api(`repos/${repository}/pages/builds`, 'POST');
        return api(`repos/${repository}/pages/builds/latest`);
      },
    });
    if (state === 'noop' && facts.intent?.state === 'open') api(`repos/${repository}/issues/${facts.intent.number}`, 'PATCH', { state: 'closed' });
    console.log(JSON.stringify({ state, target: facts.target }));
  } catch {
    // Error details from external tools may contain URLs or raw HTTP bodies.
    throw new Error('Pages publication recovery held; inspect read-only CI/Pages evidence and the durable recovery issue. No uncertain effect is automatically replayed.');
  }
}

if (resolve(process.argv[1] ?? '') === fileURLToPath(import.meta.url)) await main();
