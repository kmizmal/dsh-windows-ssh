import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, writeFileSync, readdirSync, rmSync, existsSync, mkdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, basename } from 'node:path';
import { buildOperation } from '../lib/scripts.mjs';
const pwsh = spawnSync('pwsh', ['-NoProfile', '-Command', '$PSVersionTable.PSVersion.ToString()']).status === 0;
function run(operation, args) {
  const bootstrap = '[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); & ([ScriptBlock]::Create([Console]::In.ReadToEnd()))';
  const p = spawnSync('pwsh', ['-NoLogo', '-NoProfile', '-EncodedCommand', Buffer.from(bootstrap, 'utf16le').toString('base64')], { input: buildOperation(operation, args), encoding: 'utf8', maxBuffer: 8*1024*1024 });
  assert.equal(p.status, 0, p.stderr + p.stdout);
  return JSON.parse(p.stdout.trim());
}
function fixture(fn) {
  const dir = mkdtempSync(join(tmpdir(), 'files-'));
  try { fn(join(dir, '中文 $x [a].txt'), dir); } finally { rmSync(dir, { recursive:true, force:true }); }
}
test('builder injects only base64 JSON data', () => {
  const args = { path: "C:\\中文\\'; Write-Error PWNED; #", content: '$(Get-Secret)\n"quoted"' };
  const script = buildOperation('write', args);
  assert.ok(!script.includes(args.path)); assert.ok(!script.includes(args.content));
  const encoded = script.match(/\$requestBase64 = '([A-Za-z0-9+/=]+)'/)[1];
  assert.deepEqual(JSON.parse(Buffer.from(encoded,'base64').toString('utf8')), {operation:'write',args});
});
test('builder rejects unsupported operations and non-JSON arguments', () => {
  assert.throws(() => buildOperation('evil',{}), /Unsupported operation/);
  assert.throws(() => buildOperation('read',null), /object/);
  assert.throws(() => buildOperation('read',{ x:undefined }), /JSON/);
});
test('huge line pages resume within UTF8 budget', {skip:!pwsh}, () => fixture(path => {
  const content = '头😀'.repeat(100) + '\nsecond\nthird'; writeFileSync(path,content);
  let offset=1,column=0,text='',pages=0;
  do {
    const r=run('readlines',{path,offset,column,limit:2,maxBytes:97});
    assert.equal(r.ok,true,JSON.stringify(r));
    assert.ok(Buffer.byteLength(r.lines.map(x=>x.text).join(''))<=97);
    text+=r.lines.map(x=>x.text+(x.truncated?'':x.newline)).join('');
    offset=r.nextOffset;column=r.nextColumn;pages++;
    if(!r.hasMore)break;
  }while(pages<100);
  assert.equal(text,content);assert.ok(pages>5);
}));
test('strict UTF8, small-read cap and UTF16 BOM preservation', {skip:!pwsh}, () => fixture(path => {
  writeFileSync(path,Buffer.from([255,254,97,0,13,0,10,0,98,0]));
  const r=run('read',{path,encoding:'utf16le'});assert.equal(r.content,'a\r\nb');assert.equal(r.bom,true);
  assert.equal(run('replace',{path,oldString:'a\r\nb',newString:'c\r\nd',expectedVersion:r.version}).ok,true);
  assert.deepEqual(readFileSync(path),Buffer.from([255,254,99,0,13,0,10,0,100,0]));
  writeFileSync(path,Buffer.from([195,40]));assert.equal(run('read',{path}).ok,false);
  writeFileSync(path,'large');assert.equal(run('read',{path,maxBytes:2}).error.code,'FILE_TOO_LARGE');
}));
test('streaming replace crosses chunks and refuses unsafe counts and stale versions', {skip:!pwsh}, () => fixture((path,dir) => {
  const original='x'.repeat(4095)+'needle\nend'+'z'.repeat(5000);writeFileSync(path,original);
  const version=run('readlines',{path,limit:1,maxBytes:8}).version;
  const r=run('replace',{path,oldString:'needle\nend',newString:'changed',expectedVersion:version});
  assert.equal(r.ok,true,JSON.stringify(r));assert.equal(r.count,1);
  assert.equal(readFileSync(path,'utf8'),original.replace('needle\nend','changed'));
  assert.equal(run('replace',{path,oldString:'x',newString:'',expectedVersion:version}).error.code,'VERSION_CONFLICT');
  writeFileSync(path,'aba aba');const v=run('stat',{path}).version;
  for(const extra of [{},{all:true,expectedCount:3}]){
    assert.equal(run('replace',{path,oldString:'aba',newString:'new',expectedVersion:v,...extra}).ok,false);
    assert.equal(readFileSync(path,'utf8'),'aba aba');
  }
  assert.equal(run('replace',{path,oldString:'none',newString:'',expectedVersion:v}).ok,false);
  assert.equal(run('replace',{path,oldString:'aba',newString:'new',expectedVersion:v,all:true,expectedCount:2}).count,2);
  assert.deepEqual(readdirSync(dir),[basename(path)]);
}));
test('write protects existing destination and transfers verify SHA256', {skip:!pwsh}, () => fixture(path => {
  assert.equal(run('write',{path,content:'中文'}).ok,true);
  assert.equal(run('write',{path,content:'bad'}).error.code,'ALREADY_EXISTS');
  const bytes=Buffer.from([0,255,1,128]);const up=run('upload',{path,dataBase64:bytes.toString('base64'),overwrite:true});
  assert.equal(up.ok,true,JSON.stringify(up));
  // The download record describes the file; the bytes travel separately (transport attachment).
  const down=run('download',{path});
  assert.equal(down.sha256,up.sha256);assert.equal(down.dataBase64,undefined,'the record must not carry content');
  assert.equal(down.bytes,bytes.length);
}));
test('line ranges, UTF16BE, missing version and failed upload cleanup', {skip:!pwsh}, () => fixture((path,dir) => {
  writeFileSync(path, 'one\r\ntwo\nthree\rfour');
  let r = run('readlines', {path,offset:2,limit:1});
  assert.deepEqual(r.lines.map(x=>x.text), ['two']); assert.equal(r.nextOffset,3); assert.equal(r.hasMore,true);
  r = run('readlines', {path,offset:100,limit:1}); assert.deepEqual(r.lines,[]); assert.equal(r.hasMore,false);
  assert.equal(run('replace',{path,oldString:'one',newString:'x'}).error.code,'INVALID_ARGUMENT');
  const before = readFileSync(path);
  assert.equal(run('upload',{path,dataBase64:'YWJj',sha256:'0'.repeat(64),overwrite:true}).error.code,'HASH_MISMATCH');
  assert.deepEqual(readFileSync(path),before);assert.deepEqual(readdirSync(dir),[basename(path)]);
  const be=Buffer.from([254,255,0,97,0,13,0,10,0,98]);writeFileSync(path,be);
  r=run('read',{path,encoding:'utf16be'});assert.equal(r.content,'a\r\nb');
  assert.equal(run('read',{path,encoding:'utf8'}).error.code,'ENCODING');
  assert.equal(run('replace',{path,oldString:'a',newString:'z',expectedVersion:r.version,encoding:'utf16be'}).ok,true);
  assert.deepEqual(readFileSync(path),Buffer.from([254,255,0,122,0,13,0,10,0,98]));
}));
// ---- write creates its destination directory on demand (2026-11-17) ----
// A write used to stage its temp file beside a destination directory that might not exist yet,
// so the framework's own DirectoryNotFoundException reached the catch with no "CODE: " prefix and
// was reported as a bare IO_ERROR. These tests pin the four behaviours that must hold: the common
// case now just works, a refusal to create the directory carries its own code, a genuine I/O
// failure still says IO_ERROR, and an existing directory changes nothing.
test('write creates the missing destination directory and lands the bytes', {skip:!pwsh}, () => fixture((path,dir) => {
  const deep = join(dir,'sub','deeper','f.txt');
  const r = run('write',{path:deep,content:'nested 中文'});
  assert.equal(r.ok,true,JSON.stringify(r));
  assert.equal(existsSync(join(dir,'sub','deeper')),true,'the parent directory must be created');
  assert.equal(run('read',{path:deep}).content,'nested 中文','the bytes must land, not just the directory');
  // A second write into the now-existing directory must behave exactly as before.
  assert.equal(run('write',{path:deep,content:'again'}).error.code,'ALREADY_EXISTS');
  assert.equal(run('write',{path:deep,content:'again',overwrite:true}).ok,true);
}));
test('a genuine I/O failure in the destination still says IO_ERROR', {skip:!pwsh}, () => fixture((path,dir) => {
  // A file standing where a directory is needed is an ordinary I/O failure, not a refusal: it must
  // keep the generic code so the new DIR_* codes stay meaningful.
  const blocker = join(dir,'blocker'); writeFileSync(blocker,'occupied');
  const r = run('write',{path:join(blocker,'sub','f.txt'),content:'x'});
  assert.equal(r.ok,false,'the write cannot succeed');
  assert.equal(r.error.code,'IO_ERROR','an occupied path component is a real I/O failure, not a directory refusal');
  // An illegal character in a component is likewise not a directory refusal.
  const bad = run('write',{path:join(dir,'bad|name','f.txt'),content:'x'});
  if (process.platform === 'win32') assert.equal(bad.error.code,'IO_ERROR','illegal characters stay IO_ERROR');
}));
test('the directory failure classification names refusals and misses', {skip:!pwsh}, () => {
  // DirFailureCode decides which directory failures earn their own code. Exercised directly so the
  // mapping is pinned even on a host whose session is too privileged to be refused (an elevated
  // token is never denied, so a live ACL cannot demonstrate this).
  const dir = mkdtempSync(join(tmpdir(),'classify-'));
  try {
    const source = readFileSync(new URL('../lib/remote-files.ps1', import.meta.url),'utf8');
    const helper = source.match(/\$helperSource = @'\r?\n([\s\S]*?)\r?\n'@/)[1];
    const probePath = join(dir,'probe.ps1');
    writeFileSync(probePath,[
      'Add-Type -TypeDefinition @\'',
      helper,
      '\'@',
      'function Code($e) { $c = [DshRemoteFiles]::DirFailureCode($e); if ($null -eq $c) { "null" } else { $c } }',
      '$r = [ordered]@{',
      '  denied = (Code (New-Object System.UnauthorizedAccessException "denied"))',
      '  security = (Code (New-Object System.Security.SecurityException "security"))',
      '  missing = (Code (New-Object System.IO.DirectoryNotFoundException "missing"))',
      '  pathlong = (Code (New-Object System.IO.PathTooLongException "too long"))',
      '  other = (Code (New-Object System.IO.IOException "other"))',
      '}',
      '$r | ConvertTo-Json -Compress'
    ].join('\n'));
    const p = spawnSync('pwsh',['-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',probePath],{encoding:'utf8',maxBuffer:8*1024*1024});
    assert.equal(p.status,0,p.stderr+p.stdout);
    const codes = JSON.parse(p.stdout.trim());
    assert.equal(codes.denied,'DIR_CREATE_FAILED','a refused create must be distinguishable');
    assert.equal(codes.security,'DIR_CREATE_FAILED');
    assert.equal(codes.missing,'DIR_NOT_FOUND','a vanished path must say so');
    assert.equal(codes.pathlong,'null','MAX_PATH stays an ordinary I/O failure');
    assert.equal(codes.other,'null','an unclassified I/O failure stays IO_ERROR');
  } finally { rmSync(dir,{recursive:true,force:true}); }
});
test('writing into an existing directory is unchanged', {skip:!pwsh}, () => fixture((path,dir) => {
  assert.equal(run('write',{path,content:'first'}).ok,true);
  const version = run('read',{path}).version;
  assert.equal(readFileSync(path,'utf8'),'first');
  assert.equal(run('write',{path,content:'second'}).error.code,'ALREADY_EXISTS');
  assert.equal(run('write',{path,content:'second',overwrite:true}).ok,true);
  assert.equal(run('read',{path}).content,'second');
  assert.notEqual(run('read',{path}).version,version,'an overwrite must still change the version');
  // Creating the parent must never invent a sibling: the fixture directory holds the target only.
  assert.deepEqual(readdirSync(dir),[basename(path)]);
}));
test('a restricted token that cannot create the directory gets DIR_CREATE_FAILED', {skip:!pwsh || process.platform!=='win32'}, (t) => {
  // The SSH session runs elevated and holds SeRestorePrivilege, so an ACL denial cannot be produced
  // inside it (measured: even "deny Everyone:F" still allows CreateDirectory). A restricted token
  // (runas /trustlevel:0x20000) is genuinely refused, so this drives the real helper payload as
  // that token and reads back what it reported.
  const dir = mkdtempSync(join(tmpdir(),'deny-'));
  // The locked directory keeps an owner-only ACL that also blocks its own deletion, so the ACL is
  // reset from the fixture root first; without this the teardown fails with EPERM and buries the
  // assertions that actually matter.
  const cleanup = (root) => {
    try { spawnSync('pwsh',['-NoLogo','-NoProfile','-Command',`& icacls '${root}' /reset /T /C /Q 2>&1 | Out-Null`],{encoding:'utf8'}); } catch {}
    try { spawnSync('pwsh',['-NoLogo','-NoProfile','-Command',`& takeown /f '${root}' /r /d Y 2>&1 | Out-Null`],{encoding:'utf8'}); } catch {}
    try { rmSync(root,{recursive:true,force:true,maxRetries:5,retryDelay:200}); } catch {}
  };
  const locked = join(dir,'locked');
  try {
    mkdirSync(locked);
    // Only SYSTEM may write: the restricted token inherits nothing and is refused.
    const acl = spawnSync('pwsh',['-NoLogo','-NoProfile','-Command',`& icacls '${locked}' /inheritance:r /grant 'SYSTEM:(OI)(CI)F'`],{encoding:'utf8'});
    assert.equal(acl.status,0,acl.stderr+acl.stdout);
    const payloadPath = join(dir,'payload.ps1');
    writeFileSync(payloadPath, buildOperation('write',{path:join(locked,'sub','f.txt'),content:'x',overwrite:true}));
    const resultPath = join(dir,'result.txt');
    const runnerPath = join(dir,'runner.ps1');
    // Redirection through Start-Process copies bytes, so the payload's UTF-8 output is not
    // re-encoded on the way to disk (Set-Content re-encoding broke the JSON).
    writeFileSync(runnerPath,[
      `$pwsh = (Get-Command pwsh).Source`,
      `Start-Process -FilePath $pwsh -ArgumentList @('-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File','${payloadPath}') -RedirectStandardOutput '${resultPath}' -WindowStyle Hidden -Wait`
    ].join('\n'));
    const pwshPath = spawnSync('pwsh',['-NoLogo','-NoProfile','-Command','(Get-Command pwsh).Source'],{encoding:'utf8'}).stdout.trim();
    assert.ok(pwshPath,'pwsh must be locatable');
    const run = spawnSync('runas',['/trustlevel:0x20000',`"${pwshPath}" -NoProfile -ExecutionPolicy Bypass -File "${runnerPath}"`],{encoding:'utf8'});
    if (run.status !== 0) { t.skip('runas /trustlevel unavailable: '+(run.stderr||'').trim().slice(0,120)); return; }
    let raw = '';
    let waited = 0;
    // Start-Process creates the redirect target before the child writes to it, so existence alone
    // is not completion: poll until the file holds a parseable record.
    while (waited < 60000) {
      if (existsSync(resultPath)) {
        raw = readFileSync(resultPath,'utf8').trim();
        if (raw.startsWith('{') && raw.endsWith('}')) break;
      }
      spawnSync('pwsh',['-NoLogo','-NoProfile','-Command','Start-Sleep -Milliseconds 200']);
      waited += 200;
    }
    assert.ok(raw,'the restricted run must produce a result');
    const result = JSON.parse(raw);
    assert.equal(result.ok,false,'the restricted token cannot write there');
    assert.equal(result.error.code,'DIR_CREATE_FAILED','a refused directory create must not be IO_ERROR');
    assert.match(result.error.message,/cannot be created/);
  } finally { cleanup(dir); }
});
test('bounded page reads a multi-megabyte line without returning the tail', {skip:!pwsh}, () => fixture(path => {
  writeFileSync(path,'x'.repeat(8*1024*1024)+'\nend');
  const r=run('readlines',{path,limit:1,maxBytes:128});
  assert.equal(r.lines[0].text.length,128);assert.equal(r.nextOffset,1);assert.equal(r.nextColumn,128);
  assert.equal(r.truncated,true);assert.equal(r.hasMore,true);assert.equal(r.versionKind,'metadata-v1');
}));
