import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

test('OpenSSH setup: dry run, service lifecycle and scoped firewall rules', {
  skip: process.platform !== 'win32' && 'Windows-only administrator commands',
}, t => {
  const fixture = fileURLToPath(new URL('./enable-openssh.ps1', import.meta.url));
  const result = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File', fixture], {
    encoding: 'utf8', timeout: 15000,
  });
  if (result.error?.code === 'ENOENT') return t.skip('pwsh unavailable');
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stdout + result.stderr);
});
