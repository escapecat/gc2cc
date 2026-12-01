import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const readJson = (path) => JSON.parse(readFileSync(path, 'utf8'));
const packageName = '@jeffreycao/copilot-api';

export function verifyInstalledRuntime(root, version) {
  const pkg = readJson(join(root, 'package.json'));
  const lock = readJson(join(root, 'npm-shrinkwrap.json'));
  assert.equal(pkg.name, packageName, 'Unexpected installed package identity');
  assert.equal(pkg.version, version, 'Installed version differs from the release');
  assert.equal(lock.name, pkg.name, 'Packaged lock identity differs from package');
  assert.equal(lock.version, version, 'Packaged lock version differs from release');
  assert(lock.lockfileVersion >= 2 && lock.packages, 'Packaged consumer lock missing');
  assert(Array.isArray(pkg.bundledDependencies), 'Runtime dependencies are not bundled');
  const direct = Object.keys(pkg.dependencies ?? {}).sort();
  assert(direct.length > 0, 'No direct runtime dependencies declared');
  assert.deepEqual([...pkg.bundledDependencies].sort(), direct, 'Incomplete bundled runtime roots');
  const expected = Object.fromEntries(Object.entries(lock.packages)
    .filter(([path, entry]) => path && !entry.dev));
  for (const [path, entry] of Object.entries(expected)) {
    assert(path.startsWith('node_modules/') && !path.includes('\\')
      && !path.split('/').includes('..'), 'Unsafe packaged runtime path');
    assert(typeof entry.version === 'string' && entry.version, `Unversioned runtime node: ${path}`);
  }
  for (const name of direct) assert(expected[`node_modules/${name}`], `Missing locked direct dependency: ${name}`);
  const found = {};
  function visit(directory) {
    if (!existsSync(directory)) return;
    for (const child of readdirSync(directory, { withFileTypes: true })) {
      if (child.name.startsWith('.')) continue;
      const path = join(directory, child.name);
      assert(child.isDirectory() && !child.isSymbolicLink(), 'Unexpected linked/non-directory runtime node');
      if (child.name.startsWith('@')) { visit(path); continue; }
      const key = relative(root, path).replaceAll('\\', '/');
      assert(expected[key], `Extra installed runtime node: ${key}`);
      const installed = readJson(join(path, 'package.json'));
      assert.equal(installed.version, expected[key].version, `Runtime version drift: ${key}`);
      found[key] = installed.version;
      visit(join(path, 'node_modules'));
    }
  }
  visit(join(root, 'node_modules'));
  assert.deepEqual(Object.keys(found).sort(), Object.keys(expected).sort(), 'Missing installed runtime nodes');
  return { version, direct_roots: direct.length, runtime_nodes: Object.keys(found).length };
}

export function verifyArchiveDigest(archive, expected) {
  assert(/^[a-f0-9]{64}$/.test(expected), 'Invalid release asset SHA-256');
  assert.equal(createHash('sha256').update(readFileSync(archive)).digest('hex'), expected,
    'Downloaded release asset SHA-256 mismatch');
}

export function verifyGlobalConsumer(archive, version, digest) {
  assert.equal(process.platform, 'win32', 'Promotion requires a real Windows consumer');
  assert(/^v22\./.test(process.version), 'Promotion requires the selected stable Node22 runtime');
  assert(/^\d+\.\d+\.\d+-gc2cc\.\d+$/.test(version), 'Invalid owned release version');
  verifyArchiveDigest(archive, digest);
  const npm = join(dirname(process.execPath), 'node_modules/npm/bin/npm-cli.js');
  const npmVersion = execFileSync(process.execPath, [npm, '--version'], { encoding: 'utf8', windowsHide: true }).trim();
  assert(/^10\./.test(npmVersion), 'Promotion requires npm10, matching deployed consumers');
  const temporary = mkdtempSync(join(tmpdir(), 'gc2cc-windows-consumer-'));
  try {
    const prefix = join(temporary, 'global');
    execFileSync(process.execPath, [npm, 'install', '--global', '--prefix', prefix,
      '--cache', join(temporary, 'empty-cache'), '--offline', '--registry', 'http://127.0.0.1:9/',
      '--ignore-scripts', '--engine-strict', '--no-audit', '--no-fund', '--update-notifier=false', resolve(archive)], {
      cwd: temporary, timeout: 600_000, windowsHide: true, stdio: 'pipe', maxBuffer: 8 * 1024 * 1024,
    });
    const root = join(prefix, 'node_modules', ...packageName.split('/'));
    const result = verifyInstalledRuntime(root, version);
    execFileSync(process.execPath, [join(root, 'dist/main.js'),
      `--api-home=${join(temporary, 'api-home')}`, '--help'], {
      cwd: temporary, timeout: 30_000, windowsHide: true, stdio: 'pipe',
    });
    return { ...result, sha256: digest, node: process.version, npm: npmVersion };
  } finally {
    assert.equal(dirname(temporary), resolve(tmpdir()), 'Unsafe consumer fixture cleanup');
    rmSync(temporary, { recursive: true, force: true });
  }
}

if (resolve(process.argv[1] ?? '') === fileURLToPath(import.meta.url)) {
  console.log(JSON.stringify(verifyGlobalConsumer(process.argv[2], process.argv[3], process.argv[4])));
}
