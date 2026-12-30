import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

test('OpenSSH diagnostics distinguish faults from incomplete local checks without changing Windows', {
  skip: process.platform !== 'win32' && 'Windows-only service and firewall checks',
}, t => {
  const fixture = fileURLToPath(new URL('./check-openssh.ps1', import.meta.url));
  const result = spawnSync('pwsh', ['-NoLogo', '-NoProfile', '-NonInteractive', '-File', fixture], {
    encoding: 'utf8', timeout: 15000,
  });
  if (result.error?.code === 'ENOENT') return t.skip('pwsh unavailable');
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout, /OpenSSH diagnostics passed/);
});
