# Change notes

## Unreleased — `windows_write` no longer reports a missing destination directory as `IO_ERROR`

### The defect

`windows_write` staged its payload in a temp file **beside the target** (`DshRemoteFiles.Temp`), so
writing into a directory that did not exist yet threw the framework's own
`DirectoryNotFoundException`:

```
IO_ERROR: 调用"Write"并传入"5"个参数时发生异常："Could not find a part of the path
          'C:\...\nested\.dsh-296cffd1842e4dd4828d2e2f19a73e6f.tmp'."
```

That message named a temp file the caller never asked for, and `IO_ERROR` said nothing about the
real problem. The code was lost because every helper error carries its code as a `CODE: message`
prefix (`Fail()` at `lib/remote-files.ps1:13` returns `new IOException(code + ": " + message)`),
and the top-level catch only overrides its `IO_ERROR` default when that prefix is present
(`$message -match '([A-Z_]+): ([^\r\n]*)'`). A bare framework exception has no prefix, so it fell
through to the default.

### What changed

| Location | Change |
| --- | --- |
| `lib/remote-files.ps1` `DshRemoteFiles.DirFailureCode` | New. Maps a directory-creation failure to its own code, or `null` for ordinary I/O. |
| `lib/remote-files.ps1` `DshRemoteFiles.EnsureParent` | New. Creates the destination's parent directories on demand; a no-op when they already exist. |
| `lib/remote-files.ps1` `DshRemoteFiles.Write` | Calls `EnsureParent(path)` before staging. |
| `lib/remote-files.ps1` top-level catch | Classifies a `DirectoryNotFoundException` as `DIR_NOT_FOUND`, for `write` only, only when the helper supplied no code. |

`EnsureParent` early-returns when `Directory.Exists(dir)` is already true, so **every write into an
existing directory behaves exactly as before**. It sits on `Write` rather than `Put`/`Commit`
deliberately: `Commit` is shared with `replace` and `upload`, and manufacturing a destination there
would change their contracts. `replace` cannot reach this case anyway — `Replace` calls `Version`
first, which throws `NOT_FOUND` when the file is absent.

### Error-mapping rules

An explicit `CODE: message` from the helper always wins, so **every pre-existing code keeps its
exact meaning and wording**. Only codes new to this change:

| Code | Raised when | Message |
| --- | --- | --- |
| `DIR_CREATE_FAILED` | The directory could not be created: `UnauthorizedAccessException`, `SecurityException`, or HResult `0x80070005` (`ERROR_ACCESS_DENIED`). | `Destination directory cannot be created: <cause>` |
| `DIR_NOT_FOUND` | The destination's parent is gone: `DirectoryNotFoundException` or HResult `0x80070003` (`ERROR_PATH_NOT_FOUND`); also if the directory still does not exist after a create that did not throw. | `Destination path cannot be resolved: <cause>` / `Destination directory does not exist` |

Still `IO_ERROR`, unchanged: illegal characters in a component, a path component that is already a
file, MAX_PATH overflow, and any I/O failure not classified above. `DirFailureCode` returns `null`
for those so the caller rethrows and keeps reporting `IO_ERROR`.

Two measured edge cases worth knowing, both of which report a directory code rather than
`IO_ERROR` because the framework itself classifies them as `DirectoryNotFoundException`:

- A nonexistent drive (`Q:\nope\sub`) → `DIR_NOT_FOUND`.
- A UNC path to an unreachable host (`\\no-such-host\share`) → `DIR_NOT_FOUND`.

The second is really a connection failure wearing a directory-failure label. It still satisfies
the rule that says such failures must be distinguishable from `IO_ERROR`, and it is inherited
from the framework's own classification rather than invented here; splitting it into a separate
connection code would mean inspecting HResults that `DirectoryNotFoundException` does not
preserve on this host.

Unchanged outside `write`: `upload` is routed by `lib/service.mjs` to `lib/transfers.mjs` and
reports `TRANSFER_ERROR` when the destination is missing; it does not create directories.
`download` refuses a missing directory by design (`lib/download.mjs`). Neither is affected by this
change, and making them create directories would be a separate decision.

### Compatibility notes

- No public API, tool signature, argument, log format, or existing error code changed.
- `Add-Type` compiles the helper once per remote call (each invocation spawns a fresh `pwsh`), so
  the new code takes effect on the next call. A long-lived process that somehow loaded the old
  helper needs a restart — `lib/scripts.mjs` reads `remote-files.ps1` at module load.
- Root-path quirk preserved deliberately: `Path.GetDirectoryName('C:\')` is `null`, and the
  pre-existing `Temp()` stages such a write into the process working directory. `EnsureParent`
  returns early on a null/empty parent rather than turning that into a new error.

### Tests

`test/scripts.test.mjs` gained five tests that skip when `pwsh` is unavailable (the same gate the
rest of that file uses), so they only assert where PowerShell exists:

| Test | Covers |
| --- | --- |
| `write creates the missing destination directory and lands the bytes` | (a) auto-create, and that the **bytes** land (not just the directory) |
| `write ... a genuine I/O failure still says IO_ERROR` | (c) file-as-ancestor and illegal-character components stay `IO_ERROR` |
| `the directory failure classification names refusals and misses` | the `DirFailureCode` mapping directly, table-driven |
| `writing into an existing directory is unchanged` | (d) `ALREADY_EXISTS`, overwrite, version change, no stray siblings |
| `a restricted token that cannot create the directory gets DIR_CREATE_FAILED` | (b) a real refusal, via `runas /trustlevel:0x20000` |

Scenario (b) needs a note: the SSH session on the test host runs **elevated** and holds
`SeRestorePrivilege`/`SeBackupPrivilege`/`SeTakeOwnershipPrivilege`, so no ACL denial works there —
even `icacls /deny Everyone:F` still allows `CreateDirectory`. The deterministic refusal is a
restricted token (`runas /trustlevel:0x20000`), which yields
`UnauthorizedAccessException` / `HRESULT 0x80070005`. The test drives the real helper payload as
that token and reads back what it reported.

Results, measured rather than assumed:

| Environment | Command | Result |
| --- | --- | --- |
| Linux dev host (no `pwsh`) | `npm test` | 58 tests, 46 pass, 0 fail, 12 skip — the `pwsh`-gated tests skip, so this run does **not** exercise the fix |
| ZMAL-PC, pwsh 7.6.10 | `node --test test/scripts.test.mjs` | 13 tests, **13 pass, 0 fail** |
| ZMAL-PC, pwsh 7.6.10, **old** helper + new tests | same | 13 tests, 10 pass, **3 fail** — the three new behaviour tests fail with exactly the reported `code:"IO_ERROR"` and the `.dsh-<guid>.tmp` message, confirming they are real gates |
| ZMAL-PC, whole suite | `node --test test/*.test.mjs` | 58 tests, 45 pass, 13 fail — all 13 failures are `test/transport.test.mjs`, which spawns a **bash** fake-`ssh` fixture (`ENOENT`/`EFTYPE` on Windows). Pre-existing and unrelated; the two touched files' tests are green |

End-to-end through `createService().execute()` against a live host: a write into
`...\dsh-dirfix-final-303\deep\nested\probe.txt` returns `ok:true` with 11 bytes and reads back
`hello-final`; an overwrite reads back `second-value`; an illegal-character component and a
file-as-ancestor component both still return `IO_ERROR`.
