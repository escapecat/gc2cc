import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { verifyArchiveDigest, verifyInstalledRuntime } from '../scripts/verify-owned-proxy-consumer.mjs';

const root = mkdtempSync(join(tmpdir(), 'gc2cc-consumer-unit-'));
const version = '2.10.1-gc2cc.3';
const pkg = { name: '@jeffreycao/copilot-api', version, dependencies: { hono: '^4.13.11' }, bundledDependencies: ['hono'] };
const lock = { name: pkg.name, version, lockfileVersion: 3, packages: {
  '': { version },
  'node_modules/hono': { version: '4.13.23' },
  'node_modules/hono/node_modules/@scope/leaf': { version: '1.0.0' },
  'node_modules/dev-only': { version: '1.0.0', dev: true },
} };
const write = (path, data) => writeFileSync(join(root, path), JSON.stringify(data));
try {
  mkdirSync(join(root, 'node_modules/hono/node_modules/@scope/leaf'), { recursive: true });
  write('package.json', pkg);
  write('npm-shrinkwrap.json', lock);
  write('node_modules/hono/package.json', { version: '4.13.23' });
  write('node_modules/hono/node_modules/@scope/leaf/package.json', { version: '1.0.0' });
  assert.deepEqual(verifyInstalledRuntime(root, version), { version, direct_roots: 1, runtime_nodes: 2 });
  write('node_modules/hono/package.json', { version: '4.13.21' });
  assert.throws(() => verifyInstalledRuntime(root, version), /Runtime version drift/);
  write('node_modules/hono/package.json', { version: '4.13.23' });
  rmSync(join(root, 'node_modules/hono/node_modules/@scope/leaf'), { recursive: true });
  assert.throws(() => verifyInstalledRuntime(root, version), /Missing installed runtime nodes/);
  mkdirSync(join(root, 'node_modules/hono/node_modules/@scope/leaf'), { recursive: true });
  write('node_modules/hono/node_modules/@scope/leaf/package.json', { version: '1.0.0' });
  mkdirSync(join(root, 'node_modules/extra'));
  write('node_modules/extra/package.json', { version: '1.0.0' });
  assert.throws(() => verifyInstalledRuntime(root, version), /Extra installed runtime node/);
  rmSync(join(root, 'node_modules/extra'), { recursive: true });
  write('package.json', { ...pkg, bundledDependencies: [] });
  assert.throws(() => verifyInstalledRuntime(root, version), /Incomplete bundled runtime roots/);
  write('package.json', { ...pkg, bundledDependencies: undefined });
  assert.throws(() => verifyInstalledRuntime(root, version), /not bundled/);
  write('package.json', { ...pkg, version: '2.10.1-gc2cc.2' });
  assert.throws(() => verifyInstalledRuntime(root, version), /Installed version differs/);
  write('package.json', pkg);
  write('npm-shrinkwrap.json', { ...lock, version: '2.10.1-gc2cc.2' });
  assert.throws(() => verifyInstalledRuntime(root, version), /Packaged lock version/);
  const archive = join(root, 'fixture.tgz');
  writeFileSync(archive, 'fixture bytes, not a real consumer artifact');
  const digest = createHash('sha256').update(readFileSync(archive)).digest('hex');
  verifyArchiveDigest(archive, digest);
  assert.throws(() => verifyArchiveDigest(archive, '0'.repeat(64)), /SHA-256 mismatch/);
  if (process.platform === 'win32') {
    write('package.json', { ...pkg, engines: { node: '>=999.0.0' } });
    write('npm-shrinkwrap.json', lock);
    const npm = join(dirname(process.execPath), 'node_modules/npm/bin/npm-cli.js');
    const packed = JSON.parse(execFileSync(process.execPath, [npm, 'pack', '--ignore-scripts', '--json', '--offline',
      '--update-notifier=false', '--cache', join(root, 'pack-cache')], { cwd: root, encoding: 'utf8', windowsHide: true, timeout: 30_000 }));
    assert.throws(() => execFileSync(process.execPath, [npm, 'install', '--global', '--prefix', join(root, 'isolated-global'),
      '--cache', join(root, 'empty-cache'), '--offline', '--registry', 'http://127.0.0.1:9/', '--ignore-scripts',
      '--engine-strict', '--no-fund', '--no-audit', join(root, packed[0].filename)], {
      cwd: root, encoding: 'utf8', stdio: 'pipe', windowsHide: true, timeout: 30_000,
    }), (error) => String(error.stderr).includes('EBADENGINE'));
  }
  console.log('Windows promotion verifier unit fixtures passed (not an actual release consumer gate)');
} finally {
  assert.equal(dirname(root), resolve(tmpdir()), 'Unsafe fixture cleanup');
  rmSync(root, { recursive: true, force: true });
}
