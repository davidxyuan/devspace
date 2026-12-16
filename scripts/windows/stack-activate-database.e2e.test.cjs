"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const os = require("node:os");
const { spawnSync } = require("node:child_process");
const Database = require("better-sqlite3");

const temp = fs.mkdtempSync(path.join(os.tmpdir(), "stack-database-e2e-"));
const write = (p, s) => { fs.mkdirSync(path.dirname(p), { recursive: true }); fs.writeFileSync(p, s); };
const ps = s => "'" + s.replaceAll("'", "''") + "'";
try {
  const scripts = path.join(temp, "scripts"), install = path.join(temp, "install");
  const oldRoot = path.join(temp, "old"), candidateRoot = path.join(temp, "candidate");
  // Data lives outside the watchdog installation. This must follow the runtime's
  // configuration contract, not assume InstallDir contains the SQLite database.
  const state = path.join(temp, "custom-data"), dbPath = path.join(state, "devspace.sqlite");
  fs.mkdirSync(state, { recursive: true });
  let db = new Database(dbPath);
  db.pragma("journal_mode = WAL");
  db.exec("CREATE TABLE marker(value TEXT); INSERT INTO marker VALUES('original');");
  db.close();
  // Exit without closing SQLite, leaving committed data in a real WAL. The
  // snapshot must preserve that data, not only the main database file.
  const walWriter = path.join(temp, "wal.cjs");
  write(walWriter, `const D=require(${JSON.stringify(require.resolve("better-sqlite3"))}); const d=new D(${JSON.stringify(dbPath)}); d.pragma('wal_autocheckpoint=0'); d.exec("INSERT INTO marker VALUES('committed-in-wal')"); process.exit(0);`);
  const walRun = spawnSync(process.execPath, [walWriter], { encoding: "utf8" });
  assert.equal(walRun.status, 0, walRun.stderr);
  assert.ok(fs.statSync(dbPath + "-wal").size > 32, "fixture contains committed WAL frames");
  const before = fs.readFileSync(dbPath);
  fs.mkdirSync(scripts, { recursive: true });
  for (const name of fs.readdirSync(__dirname).filter(n => /\.(ps1|cjs)$/.test(n) && !n.includes("test")))
    fs.copyFileSync(path.join(__dirname, name), path.join(scripts, name));
  write(path.join(scripts, "devspace-watchdog-bootstrap.ps1"), "param($Mode,$ConfigPath,$RuntimeDirectory)");
  for (const root of [oldRoot, candidateRoot]) {
    write(path.join(root, "package.json"), JSON.stringify({ name: "@waishnav/devspace", type: "module", bin: "dist/cli.js" }));
    write(path.join(root, "dist/cli.js"), "// stopped fixture runtime");
    write(path.join(root, "dist/config.js"), `export function loadConfig() { return { stateDir: ${JSON.stringify(state)} }; }`);
    write(path.join(root, "dist/db/client.js"), "import {join} from 'node:path'; export const databasePath = dir => join(dir, 'devspace.sqlite');");
    write(path.join(root, "dist/user-config.js"), `import { readFileSync } from "node:fs"; import { join } from "node:path";
      export const devspaceConfigDir = env => env.DEVSPACE_CONFIG_DIR || ${JSON.stringify(install)};
      export const devspaceConfigPath = env => join(devspaceConfigDir(env), "config.json");
      export const loadDevspaceFiles = env => ({config:JSON.parse(readFileSync(devspaceConfigPath(env),"utf8"))});`);
    for (const name of ["devspace-stack-setup.cjs", "stack-management.cjs", "stack-host-management.ps1", "install-devspace-watchdog-tray.ps1"])
      write(path.join(root, "scripts/windows", name), "// fixture");
  }
  const configPath = path.join(install, "devspace-watchdog.config.json");
  write(configPath, JSON.stringify({ stateDir: install, cliPath: path.join(oldRoot, "dist/cli.js"), nodePath: process.execPath, port: 49123, devspaceEnabled: false, custom: "keep" }));
  const configBefore = fs.readFileSync(configPath);
  const mutate = path.join(temp, "migrate.cjs");
  write(mutate, `const Database = require(${JSON.stringify(require.resolve("better-sqlite3"))}); const d=new Database(${JSON.stringify(dbPath)}); d.exec("ALTER TABLE marker ADD COLUMN new_schema TEXT; UPDATE marker SET value='candidate';"); d.close();`);
  const installer = path.join(candidateRoot, "fail-installer.ps1");
  write(installer, `param($InstallDir,$OriginalTransactionPath,[switch]$Confirm)\n& ${ps(process.execPath)} ${ps(mutate)}\nif ($LASTEXITCODE -ne 0) { throw 'fixture mutation failed' }\n[IO.File]::WriteAllText(${ps(path.join(temp, "mutated"))},'yes')\nthrow 'candidate failed after database migration'`);
  const candidatePath = path.join(temp, "candidate.json");
  write(candidatePath, JSON.stringify({ kind: "devspace", componentId: "devspace-tray-fork", action: "update", root: candidateRoot, cliPath: path.join(candidateRoot, "dist/cli.js"), installerPath: installer }));
  const harness = path.join(temp, "run.ps1");
  write(harness, `$ErrorActionPreference='Stop'
function Get-ScheduledTask { [CmdletBinding()]param($TaskName,$TaskPath) return @() }
function Get-CimInstance { [CmdletBinding()]param($ClassName,$Filter) return @() }
function Get-NetTCPConnection { [CmdletBinding()]param($LocalPort,$State) return @() }
try { & ${ps(path.join(scripts, "stack-activate.ps1"))} -InstallDir ${ps(install)} -CandidatePath ${ps(candidatePath)}; throw 'unexpected success' }
catch { if ($_.Exception.Message -notmatch 'original configuration restored') { throw }; Write-Output $_.Exception.Message }
`);
  const routedConfig = JSON.stringify({ ...JSON.parse(configBefore), publicBaseUrl: "https://fixture.invalid/tyo/devspace_chatgpt" });
  write(configPath, routedConfig);
  write(path.join(candidateRoot, "dist/cli.js"), `import {createServer} from "node:http";
    if (process.env.HERMES_TEST_SECRET) throw Error("inherited production environment");
    const base = "http://127.0.0.1:" + process.env.PORT;
    createServer((req, res) => {
      if (req.url === "/mcp") res.writeHead(401, {"WWW-Authenticate": 'Bearer resource_metadata="' + base + '/.well-known/oauth-protected-resource/mcp"'});
      res.end(JSON.stringify({token_endpoint: base + "/token"}));
    }).listen(Number(process.env.PORT), "127.0.0.1");`);
  const routed = spawnSync("powershell.exe", ["-NoProfile", "-File", harness], { env: { ...process.env, DEVSPACE_CONFIG_DIR: install, HERMES_TEST_SECRET: "test" }, encoding: "utf8", windowsHide: true, timeout: 60000 });
  assert.equal(routed.status, 1, "a candidate that cannot serve the configured route must be refused");
  assert.match(routed.stderr, /candidate.*routed MCP/i);
  assert.match(routed.stderr, /MCP challenge must advertise the configured route/);
  assert.ok(!fs.existsSync(path.join(temp, "mutated")), "the installer must not run");
  assert.equal(fs.readFileSync(configPath, "utf8"), routedConfig);
  write(path.join(candidateRoot, "dist/cli.js"), "// stopped fixture runtime");
  write(configPath, configBefore);
  const run = spawnSync("powershell.exe", ["-NoProfile", "-File", harness], { env: { ...process.env, DEVSPACE_CONFIG_DIR: install }, encoding: "utf8", windowsHide: true, timeout: 30000 });
  assert.equal(run.status, 0, run.stdout + run.stderr);
  assert.equal(fs.readFileSync(path.join(temp, "mutated"), "utf8"), "yes", "failure occurs after the candidate migrated the database");
  assert.deepEqual(fs.readFileSync(configPath), configBefore, "restore original runtime configuration");
  assert.deepEqual(fs.readFileSync(dbPath), before, "restore the database from before candidate migration");
  db = new Database(dbPath, { readonly: true });
  assert.deepEqual(db.prepare("SELECT * FROM marker").all(), [{ value: "original" }, { value: "committed-in-wal" }]);
  db.close();
  const safety = path.join(temp, "database-safety.ps1");
  write(safety, `$ErrorActionPreference='Stop'
. ${ps(path.join(scripts, "watchdog-install-transaction.ps1"))}
$data = ${ps(dbPath)}
$ownerSid = [Security.Principal.WindowsIdentity]::GetCurrent().User
$originalAcl = [Security.AccessControl.FileSecurity]::new()
$originalAcl.SetAccessRuleProtection($true, $false)
$originalAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($ownerSid, 'FullControl', 'Allow'))
$systemSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
$originalAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($systemSid, 'Read', 'Allow'))
[IO.File]::SetAccessControl($data, $originalAcl)
$originalDacl = (Get-Acl -LiteralPath $data).GetSecurityDescriptorSddlForm('Access')
$tx = Start-InstallTransaction ${ps(install)} @() @() @()
$held = [IO.File]::Open($data,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::None)
try {
  try { Add-InstallDatabaseSnapshot $tx $data; throw 'unexpected snapshot' }
  catch { if ($_.Exception.Message -eq 'unexpected snapshot') { throw } }
  if ($tx.files.Count -ne 0) { throw 'A locked database recorded a usable backup' }
} finally { $held.Dispose() }
Add-InstallDatabaseSnapshot $tx $data
$backupAcl = Get-Acl -LiteralPath $tx.backupPath
if (-not $backupAcl.AreAccessRulesProtected) { throw 'Transaction backup inherits permissions from the installation directory' }
foreach ($entry in @($tx.backupPath, (Join-Path $tx.backupPath 'transaction.json')) + @($tx.files | Where-Object existed | ForEach-Object backup)) {
  $rules = (Get-Acl -LiteralPath $entry).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
  if ($rules.Count -ne 1 -or $rules[0].IdentityReference -ne $ownerSid -or $rules[0].AccessControlType -ne 'Allow' -or $rules[0].FileSystemRights -ne 'FullControl') {
    throw "Expected only the current user to have file access: $entry"
  }
}
$before = Get-WatchdogFileSha256 $data
[IO.File]::Move($data, ($data + '.original'))
$journal = $data + '-journal'
$held = [IO.File]::Open($journal, 'CreateNew', 'Write', 'None')
try {
  try { Undo-InstallTransaction $tx; throw 'unexpected rollback of locked database set' }
  catch { if ($_.Exception.GetBaseException() -isnot [IO.IOException]) { throw } }
  if ([IO.File]::Exists($data)) { throw 'Rollback created an empty database before locking the journal' }
} finally { $held.Dispose(); [IO.File]::Delete($journal) }
Undo-InstallTransaction $tx
if ((Get-WatchdogFileSha256 $data) -ne $before -or (Get-Acl -LiteralPath $data).GetSecurityDescriptorSddlForm('Access') -cne $originalDacl) {
  throw 'Recreated database must retain both its bytes and its original access rules'
}
[IO.File]::Move($data, ($data + '.recovered'))
[IO.File]::WriteAllText($data, 'replacement with different permissions')
try { Undo-InstallTransaction $tx; throw 'unexpected replacement restore' }
catch { if ($_.Exception.Message -notmatch 'permissions changed') { throw } }
if ([IO.File]::ReadAllText($data) -cne 'replacement with different permissions') { throw 'Rollback modified the replacement file' }
$tx.files[0].PSObject.Properties.Remove('accessSddl')
try { Undo-InstallTransaction $tx; throw 'Legacy database restore accepted unverified access' }
catch { if ($_.Exception.Message -notmatch 'permissions changed') { throw } }
if ([IO.File]::ReadAllText($data) -cne 'replacement with different permissions') { throw 'Legacy rollback modified the replacement file' }
[IO.File]::Move($data, ($data + '.replacement'))
Undo-InstallTransaction $tx
$legacyAcl = Get-Acl -LiteralPath $data
$rules = $legacyAcl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
if (-not $legacyAcl.AreAccessRulesProtected -or $rules.Count -ne 1 -or $rules[0].IdentityReference -ne $ownerSid) {
  throw 'Legacy snapshot restored a missing database with unverified permissions'
}
[IO.File]::WriteAllText($tx.files[0].backup,'corrupt')
try { Undo-InstallTransaction $tx; throw 'unexpected restore' }
catch { if ($_.Exception.Message -notmatch 'missing or corrupt') { throw } }
if ((Get-WatchdogFileSha256 $data) -ne $before) { throw 'Corrupt backup changed live bytes' }
$absent = Join-Path ${ps(state)} 'originally-absent.sqlite'
$tx2 = Start-InstallTransaction ${ps(install)} @() @() @()
Add-InstallDatabaseSnapshot $tx2 $absent
[IO.File]::WriteAllText($absent,'candidate data')
Undo-InstallTransaction $tx2
if ([IO.File]::Exists($absent)) { throw 'Candidate database survived rollback of absent original' }
`);
  const safetyRun = spawnSync("powershell.exe", ["-NoProfile", "-File", safety], { encoding: "utf8", windowsHide: true, timeout: 30000 });
  assert.equal(safetyRun.status, 0, safetyRun.stdout + safetyRun.stderr);
  // First installation has no previous CLI, but must still preserve any existing database.
  const freshConfig = JSON.parse(configBefore);
  freshConfig.cliPath = "";
  write(configPath, JSON.stringify(freshConfig));
  write(path.join(install, "config.json"), JSON.stringify({ allowedRoots: [temp] }));
  write(path.join(install, "watchdog-tray-state.json"), JSON.stringify({ desired: { devspace: "stopped_by_user" } }));
  const firstInstall = JSON.parse(fs.readFileSync(candidatePath));
  firstInstall.action = "install";
  write(candidatePath, JSON.stringify(firstInstall));
  const unrelated = path.join(temp, "unrelated profile");
  fs.mkdirSync(unrelated);
  const otherEnv = { ...process.env, DEVSPACE_CONFIG_DIR: unrelated };
  const freshRun = spawnSync("powershell.exe", ["-NoProfile", "-File", harness], { env: otherEnv, encoding: "utf8", windowsHide: true, timeout: 30000 });
  assert.equal(freshRun.status, 0, freshRun.stdout + freshRun.stderr);
  assert.deepEqual(JSON.parse(fs.readFileSync(configPath)), freshConfig);
  db = new Database(dbPath, { readonly: true });
  assert.deepEqual(db.prepare("SELECT * FROM marker").all(), [{ value: "original" }, { value: "committed-in-wal" }]);
  db.close();
  const resolver = path.join(scripts, "stack-database-path.cjs");
  const legacyPath = path.join(install, "config.json"), legacyBytes = fs.readFileSync(legacyPath);
  for (const [allowedRoots, expected] of [[undefined, 1], [null, 1], [" , ", 1], [temp + ",", 0]]) {
    write(legacyPath, JSON.stringify({ allowedRoots }));
    const result = spawnSync(process.execPath, [resolver, firstInstall.cliPath, install, "--managed-profile", "install"], { env: otherEnv, encoding: "utf8" });
    assert.equal(result.status, expected, result.stderr);
  }
  write(legacyPath, legacyBytes);
  const oldPath = spawnSync(process.execPath, [resolver, path.join(oldRoot, "dist/cli.js"), install], { env: otherEnv, encoding: "utf8" });
  assert.equal(oldPath.status, 1, "an unknown pre-existing profile must not be silently redirected");
  const jsoncPath = path.join(install, "config.jsonc");
  write(jsoncPath, '{"configVersion":1}');
  const downgrade = spawnSync(process.execPath, [resolver, firstInstall.cliPath, install, "--managed-profile"], { env: otherEnv, encoding: "utf8" });
  assert.equal(downgrade.status, 1, "a legacy candidate must not select an inactive config.json");
  assert.equal(fs.readFileSync(jsoncPath, "utf8"), '{"configVersion":1}');
  fs.unlinkSync(jsoncPath);
  // A source launcher may ship beside a stale dist tree that still advertises legacy JSON.
  const sourceCli = path.join(candidateRoot, "bin/devspace.js");
  write(sourceCli, "// source launcher");
  write(path.join(candidateRoot, "package.json"), JSON.stringify({ name: "@waishnav/devspace", type: "module", bin: "bin/devspace.js" }));
  write(path.join(candidateRoot, "src/cli.ts"), "// source entry");
  const sourceRead = path.join(temp, "source-read");
  write(path.join(candidateRoot, "src/user-config.ts"), `import {writeFileSync} from "node:fs"; import {join} from "node:path";
    export const devspaceConfigDir = env => env.DEVSPACE_CONFIG_DIR;
    export function devspaceConfigPath(env) { writeFileSync(${JSON.stringify(sourceRead)}, "yes"); return join(devspaceConfigDir(env), "config.jsonc"); }`);
  const sourcePreview = spawnSync(process.execPath, [resolver, sourceCli, install, "--managed-profile"],
    { env: { ...otherEnv, NODE_PATH: path.dirname(path.dirname(require.resolve("tsx/package.json"))) }, encoding: "utf8" });
  assert.ok(fs.existsSync(sourceRead), sourcePreview.stderr || "The source runtime did not read the configuration path.");
  assert.equal(fs.readFileSync(sourceRead, "utf8"), "yes", sourcePreview.stderr);
  assert.equal(sourcePreview.status, 1, "stale dist must not authorize a cross-format update");
  // The newer runtime migrates the legacy file even on a configuration read.
  write(path.join(candidateRoot, "dist/user-config.js"), `export const devspaceConfigDir = () => ${JSON.stringify(install)}; export const devspaceConfigPath = () => ${JSON.stringify(path.join(install, "config.jsonc"))};`);
  write(path.join(candidateRoot, "dist/config.js"), `import fs from "node:fs"; export function loadConfig() { fs.renameSync(${JSON.stringify(legacyPath)}, ${JSON.stringify(legacyPath + ".v1.0.bak")}); return { stateDir: ${JSON.stringify(state)} }; }`);
  const preview = spawnSync(process.execPath, [path.join(scripts, "stack-database-path.cjs"), firstInstall.cliPath, install], { encoding: "utf8" });
  assert.equal(preview.status, 1, preview.stdout + preview.stderr);
  assert.deepEqual(fs.readFileSync(legacyPath), legacyBytes);
  assert.ok(!fs.existsSync(legacyPath + ".v1.0.bak"));
  // With an existing JSONC, first installation must validate its roots and leave the inactive JSON alone.
  write(path.join(candidateRoot, "dist/user-config.js"), `import fs from "node:fs"; import path from "node:path";
    export const devspaceConfigDir = env => env.DEVSPACE_CONFIG_DIR;
    export const devspaceConfigPath = env => path.join(devspaceConfigDir(env), "config.jsonc");
    export const loadDevspaceFiles = env => ({config:JSON.parse(fs.readFileSync(devspaceConfigPath(env), "utf8"))});`);
  write(path.join(candidateRoot, "dist/config.js"), `import fs from "node:fs"; import {devspaceConfigDir, loadDevspaceFiles} from "./user-config.js";
    export function loadAgentConfig(env) {
      if (devspaceConfigDir(env) === ${JSON.stringify(install)} || fs.existsSync(devspaceConfigDir(env) + "/auth.json")) throw new Error("Expected a private settings copy");
      return loadDevspaceFiles(env).config.storage;
    }`);
  for (const allowedRoots of [undefined, [], ["   "], [null]]) {
    write(jsoncPath, JSON.stringify({ workspaces: { allowedRoots }, storage: { stateDir: state } }));
    const invalid = spawnSync(process.execPath, [resolver, firstInstall.cliPath, install, "--managed-profile", "install"], { env: otherEnv });
    assert.equal(invalid.status, 1, "inactive legacy roots cannot authorize an unconfigured JSONC workspace");
  }
  const activeBytes = JSON.stringify({ workspaces: { allowedRoots: [temp] }, storage: { stateDir: state } });
  write(jsoncPath, activeBytes);
  const jsoncRun = spawnSync("powershell.exe", ["-NoProfile", "-File", harness], { env: otherEnv, encoding: "utf8", windowsHide: true, timeout: 30000 });
  assert.equal(jsoncRun.status, 0, jsoncRun.stdout + jsoncRun.stderr);
  // Update must compare both runtimes before any installer runs, then restore even a modified active JSONC.
  write(configPath, configBefore);
  write(candidatePath, JSON.stringify({ ...firstInstall, action: "update" }));
  const runtimeConfig = path.join(candidateRoot, "dist/config.js");
  for (const file of ["config.js", "user-config.js"])
    fs.copyFileSync(path.join(candidateRoot, "dist", file), path.join(oldRoot, "dist", file));
  write(runtimeConfig, `export function loadAgentConfig() { return { stateDir: ${JSON.stringify(path.join(temp, "other-data"))} }; }`);
  const updateOptions = { env: { ...process.env, DEVSPACE_CONFIG_DIR: install }, encoding: "utf8", windowsHide: true, timeout: 30000 };
  fs.unlinkSync(path.join(temp, "mutated"));
  const rejected = spawnSync("powershell.exe", ["-NoProfile", "-File", harness], updateOptions);
  assert.equal(rejected.status, 1, rejected.stderr);
  assert.match(rejected.stderr, /Candidate changes the DevSpace database location/);
  assert.ok(!fs.existsSync(path.join(temp, "mutated")));
  fs.copyFileSync(path.join(oldRoot, "dist/config.js"), runtimeConfig);
  fs.appendFileSync(mutate, `\nrequire("node:fs").writeFileSync(${JSON.stringify(jsoncPath)}, "{}");`);
  const update = spawnSync("powershell.exe", ["-NoProfile", "-File", harness], updateOptions);
  assert.equal(update.status, 0, update.stdout + update.stderr);
  assert.ok(fs.existsSync(path.join(temp, "mutated")), "the update reached the failing installer");
  assert.deepEqual(fs.readFileSync(configPath), configBefore);
  assert.deepEqual(fs.readFileSync(legacyPath), legacyBytes);
  assert.equal(fs.readFileSync(jsoncPath, "utf8"), activeBytes);
  db = new Database(dbPath, { readonly: true });
  assert.deepEqual(db.prepare("SELECT * FROM marker").all(), [{ value: "original" }, { value: "committed-in-wal" }]);
  db.close();
  console.log("Activation rollback restores both configuration and the custom-state database.");
} finally {
  fs.rmSync(temp, { recursive: true, force: true });
}
