"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const {
  PAYLOAD_FILES,
  BACKEND_FILES,
  sha256File,
  contentEqual,
  supervisorTaskName,
  kasperskyEndpointSecurityActive,
  autostartRestriction,
  buildPlan,
  serviceAcceptable,
  stableHealth,
  parseArgs,
  trayPlanSha256,
  catalogReview,
  stageSigning,
} = require("./update-installed-watchdog-runtime.cjs");
const updaterSource = fs.readFileSync(path.join(__dirname, "update-installed-watchdog-runtime.cjs"), "utf8");


const root = fs.mkdtempSync(path.join(os.tmpdir(), "devspace-node-runtime-update-test-"));
const installDir = path.join(root, "installed");
const sourceDir = path.join(root, "source");
fs.mkdirSync(installDir, { recursive: true });
fs.mkdirSync(sourceDir, { recursive: true });
try {
  if (process.platform === "win32" && kasperskyEndpointSecurityActive()) {
    console.log("SKIP: PowerShell updater smoke test on a restricted computer.");
  } else if (process.platform === "win32") {
    const { spawnSync } = require("node:child_process");
    const shell = path.join(process.env.SystemRoot, "System32", "WindowsPowerShell", "v1.0", "powershell.exe");
    const script = path.join(__dirname, "update-installed-watchdog-runtime.ps1");
    const preview = spawnSync(shell, ["-NoProfile", "-NonInteractive", "-File", script, "-InstallDir", installDir],
      { cwd: root, encoding: "utf8", windowsHide: true });
    assert.ifError(preview.error);
    assert.equal(preview.status, 1);
    assert.match(preview.stderr.replace(/\s+/g, ""), /requiresanexistingverifiedWatchdogTrayinstallation/,
      "without -SourceDir the updater must load the packaged scripts before checking the empty installation");
  }
  for (const name of [...PAYLOAD_FILES, ...BACKEND_FILES]) {
    const text = `fixture ${name}\r\nline two\r\n`;
    fs.writeFileSync(path.join(installDir, name), text, "utf8");
    fs.writeFileSync(path.join(sourceDir, name), text.replace(/\r\n/g, "\n"), "utf8");
  }
  fs.writeFileSync(path.join(sourceDir, "mcp-router.cjs"), "fixture mcp-router.cjs\nline two\nnew router line\n", "utf8");
  const router = "mcp-router.cjs";
  const routerPath = path.join(installDir, router);
  const originalRouter = fs.readFileSync(routerPath);
  const previousPackage = path.join(root, "previous-package");
  fs.mkdirSync(previousPackage);
  const baselineHash = sha256File(routerPath);
  fs.writeFileSync(path.join(previousPackage, "oneclick-payload.json"), JSON.stringify({
    files: [{path: "scripts/windows/" + router, sha256: baselineHash.toLowerCase()}],
  }));
  const config = { stateDir: installDir, managementPackageRoot: previousPackage, machineSlug: "fixture", controlCenter: { dashboardPort: 18777 } };
  fs.writeFileSync(path.join(installDir, "devspace-watchdog.config.json"), JSON.stringify(config), "utf8");
  const record = {
    installDir,
    installedFiles: PAYLOAD_FILES.map(name => ({ name, sha256: sha256File(path.join(installDir, name)) })),
  };
  fs.writeFileSync(path.join(installDir, "watchdog-tray-install.json"), JSON.stringify(record), "utf8");

  assert.equal(contentEqual(path.join(installDir, "devspace-watchdog-tray.ps1"), path.join(sourceDir, "devspace-watchdog-tray.ps1")), true,
    "line-ending-only differences should be ignored");
  const plan = buildPlan({ installDir, sourceDir, expectedMachineSlug: "fixture" });
  assert.match(plan.autostartRestriction, /autostart record/);
  const runName = supervisorTaskName(installDir).replace("Supervisor", "Tray");
  const login = { runName, runValue: '"local app" -watch', previousRunValue: null };
  const output = "\r\nHKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Run\r\n    " +
    runName + "    REG_SZ    " + login.runValue + "\r\n\r\n";
  const read = (stdout, status = 0) => (command, args, options) => {
    assert.equal(path.basename(command), "reg.exe");
    assert.deepEqual(args, ["query", "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Run", "/v", runName]);
    assert.equal(options.shell, false);
    return { status, stdout };
  };
  assert.equal(autostartRestriction(installDir, login, read(output)), null);
  for (const schemaVersion of [3, "1", "2"]) {
    assert.match(autostartRestriction(installDir, {...login, schemaVersion}, read(output)), /autostart record/);
  }
  const noLogin = {schemaVersion: 2, runName, runValue: null, previousRunValue: null, supervisorTask: supervisorTaskName(installDir)};
  const nativeCheck = {};
  const noQuery = () => assert.fail("reg.exe cannot distinguish access denial from an absent startup entry");
  assert.equal(autostartRestriction(installDir, noLogin, noQuery, sourceDir, nativeCheck), null);
  assert.equal(nativeCheck.requireNativeLoginCheck, true);
  for (const field of ["runValue", "previousRunValue", "supervisorTask", "runName", "schemaVersion"]) {
    for (const value of [undefined, "unexpected"]) {
      assert.match(autostartRestriction(installDir, {...noLogin, [field]:value}, noQuery), /autostart record/);
    }
  }
  for (const response of [output.replace("REG_SZ", "REG_EXPAND_SZ"), output.replace("-watch", "-watch "),
    output.replace("local", "Local"), output.replace("local", " local"), output + output, output.replace("local", "\uFFFD")]) {
    assert.match(autostartRestriction(installDir, login, read(response)), /autostart/);
  }
  for (const invalid of [{runName: "other"}, {runValue: []}, {runValue: " "}, {previousRunValue: []}]) {
    assert.match(autostartRestriction(installDir, {...login, ...invalid}, () => assert.fail("unexpected read")), /autostart record/);
  }
  assert.match(autostartRestriction(installDir, login, read(output, 1)), /not be verified/);
  if (process.platform === "win32") {
    const dir = path.join(root, "prior install");
    const backupPath = path.join(dir, "configuration-backups", "tray-install-20260910-062538-20c3b246");
    fs.mkdirSync(backupPath, { recursive: true });
    const launcher = "run-devspace-watchdog-tray-hidden.vbs";
    const file = path.join(dir, launcher);
    fs.copyFileSync(path.join(__dirname, launcher), file);
    const tracked = { name: launcher, sha256: sha256File(file) };
    const old = '"' + path.join(process.env.SystemRoot, 'System32/WindowsPowerShell/v1.0/powershell.exe') +
      '" -NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -File "' + path.join(dir,'devspace-watchdog-bootstrap.ps1') +
      '" -Mode Watch -ConfigPath "' + path.join(dir,'devspace-watchdog.config.json') + '"';
    const current = '"' + path.join(process.env.SystemRoot, 'System32/wscript.exe') + '" //B //NoLogo "' + file + '"';
    const receipt = { schemaVersion:1, installDir:dir, backupPath, installedFiles:[tracked],
      runName:supervisorTaskName(dir).replace("Supervisor","Tray"), runValue:old, previousRunValue:old };
    const manifest = path.join(backupPath,"manifest.json");
    const inspect = (value = current, patch = {}, source = __dirname) =>
      autostartRestriction(dir, {...receipt, ...patch}, () => ({status:0,stdout:
        output.replace(runName, receipt.runName).replace(login.runValue, value)}), source);
    assert.match(inspect(), /autostart/);
    fs.writeFileSync(manifest, JSON.stringify(receipt));
    assert.equal(inspect(), null, "runtime-only update can retain the verified historical launcher");
    assert.match(inspect(current + " "), /autostart/);
    assert.match(inspect(current, {previousRunValue:null}), /autostart/);
    assert.match(inspect(current, {installedFiles:[tracked,tracked]}), /autostart/);
    assert.match(inspect(current, {backupPath:path.join(dir,"other")}), /autostart/);
    assert.match(inspect(current, {}, sourceDir), /autostart/);
    fs.writeFileSync(manifest, JSON.stringify({...receipt,runValue:current}));
    assert.match(inspect(), /autostart/);
    fs.writeFileSync(manifest, JSON.stringify(receipt));
    fs.appendFileSync(file, "\n");
    assert.match(inspect(), /autostart/);
  }
  assert.deepEqual(plan.changes.map(item => item.name), ["mcp-router.cjs"], "only semantic runtime changes should be planned");
  const scoped = { installDir, sourceDir, trayOnly: true };
  assert.deepEqual(buildPlan(scoped).changes, [], "Tray-only must never replace the Router");
  const ui = path.join(sourceDir, "devspace-control-center.html");
  const before = fs.readFileSync(ui);
  fs.appendFileSync(ui, "changed");
  assert.deepEqual(buildPlan(scoped).changes.map(item => item.name), ["devspace-control-center.html"]);
  fs.writeFileSync(ui, before);
  fs.appendFileSync(routerPath, "independent edit");
  assert.throws(() => buildPlan(scoped), /Cannot verify installed backend/);
  fs.writeFileSync(routerPath, originalRouter);
  if (process.platform === "win32") {
    const alternateCase = path.join(root, "INSTALLED");
    if (fs.existsSync(alternateCase)) {
      assert.deepEqual(buildPlan({ installDir: alternateCase, sourceDir }).changes, plan.changes);
    }
  }
  const recordPath = path.join(installDir, "watchdog-tray-install.json");
  fs.writeFileSync(recordPath, JSON.stringify({ ...record, backendFileHashes: { "devspace-watchdog.ps1": "wrong" } }));
  assert.throws(() => buildPlan(scoped), /Cannot verify installed backend.*devspace-watchdog.ps1/);
  fs.writeFileSync(recordPath, JSON.stringify({ ...record, installDir: sourceDir }));
  assert.throws(() => buildPlan({ installDir, sourceDir }), /install record belongs to another installation/);
  fs.writeFileSync(recordPath, JSON.stringify(record));
  const archived = path.join(previousPackage, "scripts", "windows", router);
  fs.mkdirSync(path.dirname(archived), { recursive: true });
  fs.writeFileSync(archived, originalRouter);
  fs.writeFileSync(routerPath, originalRouter.toString().replace(/\r\n/g, "\n"));
  assert.deepEqual(buildPlan({ installDir, sourceDir }).changes.map(c => c.name), [router]);
  fs.writeFileSync(archived, fs.readFileSync(routerPath));
  assert.throws(() => buildPlan({ installDir, sourceDir }), /Cannot verify installed backend.*mcp-router/);
  fs.writeFileSync(archived, originalRouter);
  fs.appendFileSync(routerPath, "local customization\n");
  assert.throws(() => buildPlan({ installDir, sourceDir }), /Cannot verify installed backend.*mcp-router/);
  fs.writeFileSync(routerPath, originalRouter);
  fs.unlinkSync(path.join(previousPackage, "oneclick-payload.json"));
  assert.throws(() => buildPlan({ installDir, sourceDir }), /Cannot verify installed backend.*mcp-router/);
  record.backendFileHashes = { [router]: baselineHash };
  fs.writeFileSync(path.join(installDir, "watchdog-tray-install.json"), JSON.stringify(record));
  assert.deepEqual(buildPlan({ installDir, sourceDir }).changes.map(c => c.name), [router]);
  const legacy = "devspace-watchdog-legacy.ps1";
  fs.unlinkSync(path.join(installDir, legacy));
  assert.equal(buildPlan({ installDir, sourceDir }).changes.find(c => c.name === legacy).targetHash, null);
  record.backendFileHashes[legacy] = sha256File(path.join(sourceDir, legacy));
  fs.writeFileSync(path.join(installDir, "watchdog-tray-install.json"), JSON.stringify(record));
  assert.throws(() => buildPlan({ installDir, sourceDir }), /Cannot verify installed backend.*watchdog-legacy/);
  fs.copyFileSync(path.join(sourceDir, legacy), path.join(installDir, legacy));
  assert.match(supervisorTaskName(installDir), /^DevSpaceWatchdogSupervisor-[a-f0-9]{12}$/, "supervisor task name should be stable and bounded");

  for (const service of [undefined, null, {}, { healthy: true }, { enabled: null }, { enabled: 0 }, { enabled: "false", healthy: true }, { enabled: true, healthy: "false" }, { enabled: true, healthy: 1 }]) {
    assert.equal(serviceAcceptable("devspace", service, false), false, "missing or invalid service state must block updates");
  }
  for (const field of ["processFound", "listenerFound", "busyIndeterminate"]) {
    const busy = { enabled: true, healthy: false, processFound: true, listenerFound: true, busyIndeterminate: true };
    assert.equal(serviceAcceptable("hermes", { ...busy, [field]: "false" }, true), false, field);
  }
  assert.equal(serviceAcceptable("devspace", { enabled: false }, false), true, "explicitly disabled services remain supported");
  assert.equal(serviceAcceptable("devspace", { enabled: true, healthy: true }, false), true);

  assert.equal(serviceAcceptable("hermes", { enabled: true, healthy: false, busyIndeterminate: true, processFound: true, listenerFound: true, identityConflict: false }, true), true,
    "active Hermes transport may be accepted only with proven process/listener identity");
  assert.equal(serviceAcceptable("hermes", { enabled: true, healthy: false, busyIndeterminate: true, processFound: true, listenerFound: false, identityConflict: false }, true), false,
    "busy Hermes without a listener must fail closed");
  assert.equal(serviceAcceptable("hermes", { enabled: true, healthy: false, busyIndeterminate: true, processFound: true, listenerFound: true, identityConflict: true }, true), false,
    "identity conflict must always fail closed");

  const parsed = parseArgs(["--install-dir", installDir, "--source-dir", sourceDir, "--expected-machine-slug", "fixture", "--allow-hermes-busy", "--apply"]);
  assert.equal(parsed.apply, true);
  assert.equal(parsed.allowHermesBusy, true);
  assert.equal(parsed.expectedMachineSlug, "fixture");
  const requiredPaths = ["--install-dir", installDir, "--source-dir", sourceDir];
  const missingCatalog = catalogReview(sourceDir, true);
  assert.deepEqual(missingCatalog, { requiresApprovedCatalog: true, sourceCatalogPresent: false,
    catalogRequirementSource: "DevSpace updater", endpointVerdict: "not queried", companySigningPolicy: "not assessed" });
  assert.equal(catalogReview(sourceDir, false).requiresApprovedCatalog, false);
  fs.writeFileSync(path.join(sourceDir, "devspace-watchdog-runtime.cat"), "fixture is not a signature");
  const suppliedCatalog = catalogReview(sourceDir, false);
  assert.equal(suppliedCatalog.requiresApprovedCatalog, true);
  assert.equal(suppliedCatalog.sourceCatalogPresent, true);
  assert.equal(parseArgs(requiredPaths).expectedMachineSlug, undefined);
  const review = ["--review-archive", "release.zip", "--commit", "a".repeat(40), "--sha256", "0".repeat(64)];
  const stage = ["--stage-signing", path.join(root, "prepared")];
  const tray = [...requiredPaths, "--tray-only", "--expected-machine-slug", "fixture"];
  const personalReview = [...tray, ...review], sign = "--sign-archive-review";
  const github = "--verify-github-build";
  assert.equal(parseArgs([...personalReview, github]).verifyGitHubBuild, true);
  assert.throws(() => parseArgs([...tray, github]), /GitHub build/);
  assert.throws(() => parseArgs([...personalReview, github, github]), /Duplicate/);
  const proof = ["--archive-review-signature", Buffer.alloc(64).toString("base64")];
  assert.throws(() => parseArgs([...personalReview, sign]), /requires --verify-github-build/);
  assert.throws(() => parseArgs([...personalReview, ...proof]), /requires --verify-github-build/);
  assert.equal(parseArgs([...personalReview, github, sign]).signReview, true);
  assert.equal(parseArgs([...personalReview, github, ...proof]).reviewSignature, proof[1]);
  for (const invalid of [[...tray, sign], [...personalReview, sign, ...proof],
    [...personalReview, sign, "--apply"], [...personalReview, ...proof, "--apply"],
    [...personalReview, sign, ...stage], [...personalReview, sign, "--allow-hermes-busy"],
    [...personalReview, proof[0], "short"], [...requiredPaths, "--tray-only", ...review, sign]]) {
    assert.throws(() => parseArgs(invalid), /Personal archive review/);
  }
  assert.throws(() => parseArgs([...tray, ...stage]), /Archive review requires/);
  assert.throws(() => parseArgs([...tray, ...review, ...stage, "--apply"]), /cannot use --apply/);
  assert.throws(() => parseArgs([...requiredPaths, "--tray-only", ...review, ...stage]), /expected-machine-slug/);
  assert.equal(parseArgs([...tray, ...review, ...stage]).stageSigning, stage[1]);
  const consent = ["--approve-tray-catalog-sha256", "C".repeat(64), "--reviewed-tray-plan-sha256", "A".repeat(64)];
  const reviewedApply = [...personalReview, ...proof, "--apply", ...consent.slice(2)];
  assert.equal(parseArgs([...reviewedApply, github]).verifyGitHubBuild, true);
  assert.throws(() => parseArgs(reviewedApply), /requires --verify-github-build/);
  assert.equal(parseArgs([...reviewedApply, github]).reviewedPlan, consent[3]);
  assert.equal(parseArgs([...reviewedApply, github, ...consent.slice(0, 2)]).approveCatalog, consent[1]);
  for (const bad of [[...reviewedApply, ...stage], [...reviewedApply, sign], [...reviewedApply, "--allow-hermes-busy"],
    [...reviewedApply.slice(0, -1), "wrong"], [...personalReview, "--apply", ...consent],
    [...personalReview, ...proof, ...consent.slice(2)]]) assert.throws(() => parseArgs([...bad, github]));
  for (const invalid of [[...tray], [...requiredPaths, "--apply"], [...tray, "--apply", "--allow-hermes-busy"]]) {
    assert.throws(() => parseArgs([...invalid, ...consent]), /Owner approval/);
  }
  assert.throws(() => parseArgs([...tray, "--apply", ...consent.slice(0, 2)]), /Owner approval/);
  assert.equal(parseArgs([...tray, "--apply", ...consent]).reviewedPlan, consent[3]);
  const personal = {sourceDir, changes: [{name: PAYLOAD_FILES[0]}]};
  assert.throws(() => stageSigning(stage[1], {...personal, autostartRestriction: "drift"}, {}), /valid, nonempty/);
  assert.throws(() => stageSigning(stage[1], personal, {sourceHashes:{}}), /Reviewed file changed/);
  assert.equal(fs.existsSync(stage[1]), false);
  if (process.platform === "win32") {
    const sourceHashes = Object.fromEntries([...PAYLOAD_FILES, ...BACKEND_FILES].map(name => [name, sha256File(path.join(sourceDir, name))]));
    const attested = { sourceHashes: {...sourceHashes}, verifiedGitHubBuildCommit: "e".repeat(40) };
    for (const name of ["update-installed-watchdog-runtime.ps1", "update-installed-watchdog-runtime.cjs"]) {
      assert.throws(() => stageSigning(stage[1], personal, attested), /Updater differs/);
      assert.equal(fs.existsSync(stage[1]), false);
      attested.sourceHashes[name] = sha256File(path.join(__dirname, name));
    }
    const prepared = stageSigning(stage[1], personal, {sourceHashes});
    assert.equal(Object.keys(prepared.fileHashes).length, 16);
    assert.equal(prepared.unsignedCatalogSha256, sha256File(path.join(stage[1], "devspace-watchdog-runtime.unsigned.cat")));
    assert.equal(fs.existsSync(path.join(stage[1], "devspace-watchdog-runtime.cat")), false);
    assert.throws(() => stageSigning(stage[1], personal, {sourceHashes}), /EEXIST/);
    const shell = path.join(process.env.SystemRoot, "System32", "WindowsPowerShell", "v1.0", "powershell.exe");
    const refuseSign = (digest, reason) => {
      const result = require("node:child_process").spawnSync(shell, ["-NoProfile", "-NonInteractive", "-File",
        path.join(__dirname, "update-installed-watchdog-runtime.ps1"), "-SourceDir", stage[1],
        "-SignTrayCatalogWith", "0".repeat(40), "-UnsignedCatalogSHA256", digest], {encoding:"utf8", windowsHide:true});
      assert.ifError(result.error);
      assert.equal(result.status, 1);
      assert.match(result.stderr.replace(/\s+/g, ""), reason);
      assert.equal(fs.existsSync(path.join(stage[1], "devspace-watchdog-runtime.cat")), false);
    };
    refuseSign("0".repeat(64), /Unsignedcatalogdiffersfromtherevieweddigest/);
    fs.appendFileSync(path.join(stage[1], PAYLOAD_FILES[0]), "changed");
    refuseSign(prepared.unsignedCatalogSha256, /Expectedanexact,unsignedSHA-256catalog/);
    console.log("PASS: staged a separate unsigned Windows catalog without signing, overwriting or applying.");
  }
  const file = {name: "watchdog-control-core.ps1", targetHash: "A".repeat(64), sourceHash: "B".repeat(64)};
  const reviewPlan = {config: {machineSlug: "fixture"}, installDir: "C:\\Tray", changes: [file]};
  const hashes = {[file.name]: file.sourceHash.toLowerCase()};
  const digest = trayPlanSha256(reviewPlan, hashes);
  assert.equal(digest, "3b41afa21a04c6c1fcbbe05c987168ab99e8467e3bef8517bd8d818a639dc222");
  assert.notEqual(trayPlanSha256({...reviewPlan, installDir: "D:\\Tray"}, hashes), digest);
  assert.throws(() => trayPlanSha256(reviewPlan, {}), /Source changed/);
  assert.equal(parseArgs([...requiredPaths, "--tray-only", ...review]).reviewArchive, "release.zip");
  for (const options of [review, ["--tray-only", ...review, "--apply"], ["--tray-only", ...review.slice(0, 4)],
    ["--tray-only", ...review.slice(2)], ["--tray-only", ...review, "--commit", "b".repeat(40)]]) {
    assert.throws(() => parseArgs([...requiredPaths, ...options]), /archive review/i);
  }
  for (const option of ["--expected-machine-slug", "--install-dir", "--source-dir"]) {
    for (const suffix of [[], [""], ["   "], ["--apply"]]) {
      assert.throws(() => parseArgs([...requiredPaths, option, ...suffix]),
        { message: `Missing value for ${option}.` });
    }
  }

  fs.appendFileSync(path.join(installDir, "devspace-watchdog-tray.ps1"), "tampered\n");
  assert.throws(() => buildPlan({ installDir, sourceDir, expectedMachineSlug: "fixture" }), /Installed payload changed since the install record/,
    "recorded payload tampering must block the update before mutation");

  console.log("PASS: Node runtime updater provenance, semantic diff, task identity, and Hermes-busy safety checks.");
} finally {
  fs.rmSync(root, { recursive: true, force: true });
}

// Apply must use the same locked transaction as the PowerShell entry point.
async function delegationChecks() {
  const vm = require("node:vm");
  const installDir = path.resolve(os.tmpdir(), "runtime fixture-'$();-測試");
  const sourceDir = path.resolve(__dirname);
  const cases = ["absent-preview", "absent-guard", "catalog-preview", "catalog-rejected", "preview", "guarded-preview", "drift-preview", "drift", "healthy", "invalid-port", "guard", "health", "child-failure", "spawn-failure"];
  for (const [scenario, trayOnly] of [...cases.map(name => [name, false]), ["catalog-preview", true], ["catalog-rejected", true], ["guard", true], ["catalog-owner", true], ["missing-owner", true]]) {
    const invocations = [];
    const messages = [];
    const preview = scenario.endsWith("preview");
    const config = {machineSlug: "fixture"};
    if (scenario === "preview") config.controlCenter = {dashboardPort: "18777"};
    if (scenario === "invalid-port") config.controlCenter = {dashboardPort: 0};
    const fixture = {
      plan: () => ({installDir, sourceDir, config, changes: [{name: "mcp-router.cjs"}], preserveHistoricalLogin: scenario === "preview",
        requireNativeLoginCheck: scenario.startsWith("absent-"),
        autostartRestriction: scenario.startsWith("drift") || scenario === "guarded-preview" ? "Tray autostart mismatch." : null}),
      health: async port => {
        assert.equal(port, scenario === "preview" ? 18777 : 8777);
        if (scenario === "health") throw new Error("fixture unhealthy");
        if (scenario === "guarded-preview") return {services:{router:{enabled:true, connections:{}}}};
      },
      guarded: () => scenario.startsWith("catalog-") || scenario === "guard" || scenario === "guarded-preview" || scenario === "absent-guard",
    };
    const context = vm.createContext({module: {exports: {}}, __dirname, process, Buffer, console: {log: message => messages.push(message)}, fixture,
      require: name => name === "node:fs" ? { ...fs, existsSync: file => {
        assert.equal(file, path.join(__dirname, "devspace-watchdog-runtime.cat"));
        return scenario.startsWith("catalog-");
      }} : name === "node:child_process" ? {spawnSync(command, args, options) {
        invocations.push({command, args: Array.from(args), options});
        return scenario === "spawn-failure" ? {error: new Error("fixture cannot spawn")}
          : {status: ["child-failure", "catalog-rejected"].includes(scenario) ? 7 : 0};
      }} : require(name)});
    vm.runInContext(updaterSource + "\nbuildPlan=fixture.plan; stableHealth=fixture.health; kasperskyEndpointSecurityActive=fixture.guarded; module.exports.main=main;", context);
    if (scenario === "child-failure") {
      const review = { installDir, sourceDir, trayOnly: true, expectedMachineSlug: "fixture",
        reviewArchive: path.join(installDir, "test.zip"), sha256: "A".repeat(64), reviewedPlan: "B".repeat(64),
        verifyGitHubBuild: true, commit: "e".repeat(40) };
      const reviewSignature = Buffer.alloc(64).toString("base64");
      assert.throws(() => context.module.exports.applyWithPowerShell({...review, reviewSignature,
        apply: true, approveCatalog: "C".repeat(64)}), /runtime update failed/);
      const passed = invocations.pop().args;
      assert.equal(passed[passed.indexOf("-GitHubBuildCommit") + 1], review.commit);
      for (const flag of ["-Apply", "-ApproveArchive", "-ReviewedTrayPlanSHA256", "-ApproveTrayCatalogSHA256",
        "-ReviewedArchive", "-ReviewedArchiveSHA256", "-TrayPlanSignature"]) {
        assert.equal(passed.filter(arg => arg === flag).length, 1, flag);
      }
      assert.ok(!passed.includes("-SignTrayPlan"));
      for (const action of [{signReview: true}, {reviewSignature}]) {
        assert.throws(() => context.module.exports.applyWithPowerShell({...review, ...action}), /No update was attempted/);
        const {args} = invocations.pop();
        assert.ok(!args.includes("-Apply"));
        for (const [flag, value] of [["-GitHubBuildCommit", review.commit], ["-ReviewedArchive", review.reviewArchive], ["-ReviewedArchiveSHA256", review.sha256],
          ["-ReviewedTrayPlanSHA256", review.reviewedPlan], ["-ExpectedMachineSlug", "fixture"]]) {
          assert.equal(args[args.indexOf(flag) + 1], value);
        }
        if (action.signReview) assert.ok(args.includes("-SignTrayPlan"));
        else assert.equal(args[args.indexOf("-TrayPlanSignature") + 1], reviewSignature);
      }
    }
    const argv = ["--install-dir", installDir, "--source-dir", sourceDir, "--expected-machine-slug", "fixture", "--allow-hermes-busy"];
    if (scenario.endsWith("-owner")) {
      argv.pop();
      argv.push("--approve-tray-catalog-sha256", "A".repeat(64), "--reviewed-tray-plan-sha256", "B".repeat(64));
    }
    if (!preview) argv.push("--apply");
    if (trayOnly) argv.push("--tray-only");
    let failure, result;
    try { result = await context.module.exports.main(argv); } catch (error) { failure = error; }
    if (scenario === "absent-preview") {
      assert.ifError(failure);
      assert.equal(invocations.length, 1);
      assert.ok(!invocations[0].args.includes("-Apply"));
      continue;
    }
    if (scenario === "absent-guard") {
      assert.equal(invocations.length, 0);
      assert.match(failure?.message || "", /Kaspersky.*disabled.*absence has not been verified/);
      continue;
    }
    if (scenario === "missing-owner") {
      assert.match(failure?.message || "", /requires a signed catalog/);
      assert.equal(invocations.length, 0);
      continue;
    }
    if (scenario.startsWith("catalog-")) {
      assert.equal(invocations.length, 1);
      const {args} = invocations[0];
      assert.ok(args.includes("-RequireSignedCatalog"));
      assert.equal(args.includes("-TrayOnly"), trayOnly);
      assert.equal(args.includes("-Apply"), !preview);
      if (scenario === "catalog-owner") {
        assert.ifError(failure);
        assert.equal(args[args.indexOf("-ApproveTrayCatalogSHA256") + 1], "A".repeat(64));
        assert.equal(args[args.indexOf("-ReviewedTrayPlanSHA256") + 1], "B".repeat(64));
      } else if (preview) assert.ifError(failure);
      else assert.match(failure?.message || "", /exit 7/);
      continue;
    }
    if (scenario === "invalid-port") {
      assert.match(failure?.message || "", /Dashboard Port/);
      assert.equal(invocations.length, 0);
      continue;
    }
    if (preview) {
      assert.ifError(failure);
      assert.equal(result.changed, 1);
      assert.equal(result.routerRestartRequired, true);
      assert.equal(invocations.length, 0);
      if (scenario !== "preview") {
        if (scenario === "guarded-preview") assert.match(messages.at(-1), /Kaspersky.*disabled.*graceful shutdown/);
        assert.match(messages.at(-1), /autostart mismatch/);
        assert.doesNotMatch(messages.join("\n"), /Re-run with --apply/i);
      } else {
        assert.match(messages.at(-1), /Re-run with --apply/);
        assert.match(messages.join("\n"), /Login startup was not tested/);
      }
      continue;
    }
    if (scenario === "drift") {
      assert.match(failure?.message || "", /autostart mismatch/);
      assert.equal(invocations.length, 0);
      continue;
    }
    if (["guard", "health"].includes(scenario)) {
      assert.equal(invocations.length, 0, `${scenario}: must not invoke a mutation`);
      assert.match(failure?.message || "", scenario === "guard" ? /Kaspersky.*disabled/ : /fixture unhealthy/);
      if (scenario === "guard") assert.match(failure.message, /DevSpace updater rule.*No file verdict was queried.*Company signing policy was not assessed/);
      continue;
    }
    assert.equal(invocations.length, 1);
    const call = invocations[0];
    assert.equal(path.basename(call.command), "powershell.exe");
    assert.deepEqual(call.args, ["-NoProfile", "-File", path.join(__dirname, "update-installed-watchdog-runtime.ps1"),
      "-InstallDir", installDir, "-SourceDir", sourceDir, "-Apply", "-ExpectedMachineSlug", "fixture", "-AllowHermesBusyTransport"]);
    assert.equal(call.options.windowsHide, true);
    assert.equal(call.options.shell, undefined, "paths must remain literal arguments");
    assert.equal(call.options.timeout, undefined, "the lock owner must not be killed midway through rollback");
    if (scenario === "healthy") {
      assert.equal(failure, undefined);
      assert.equal(result.routerRestartRequired, false, "the shared transaction handles its router restart");
    } else assert.match(failure?.message || "", scenario === "child-failure" ? /exit 7/ : /fixture cannot spawn/);
  }
  console.log("PASS: preview, guarded apply, shared PowerShell delegation, literal paths, and child failure propagation.");
}
async function healthRetryChecks() {
  const http = require("node:http");
  const { once } = require("node:events");
  const services = Object.fromEntries(["devspace", "hermes", "router", "ngrok"]
    .map(name => [name, { enabled: true, healthy: true }]));
  let replies = ["healthy", "timeout", "healthy", "healthy"];
  const server = http.createServer((request, response) => {
    const reply = replies.shift();
    if (reply === "timeout") return;
    if (reply === "disconnect") return request.socket.destroy();
    response.end(reply === "healthy" ? JSON.stringify({ services }) : "invalid status");
  });
  server.listen(0, "127.0.0.1");
  try {
    await once(server, "listening");
    const port = server.address().port;
    assert.deepEqual((await stableHealth(port, false, 4)).services, services);
    assert.deepEqual(replies, [], "a timeout must break consecutive healthy readings");
    replies = ["disconnect", "disconnect", "healthy"];
    await assert.rejects(stableHealth(port, false, 2), { code: "ECONNRESET" });
    assert.equal(replies.length, 1, "retries must stop at the configured limit");
    replies = ["invalid", "healthy", "healthy"];
    await assert.rejects(stableHealth(port, false, 3), /invalid JSON/);
    assert.equal(replies.length, 2, "an invalid dashboard response must be reported immediately");
  } finally {
    server.close();
  }
}
delegationChecks().then(healthRetryChecks).catch(error => { console.error(error); process.exitCode = 1; });
