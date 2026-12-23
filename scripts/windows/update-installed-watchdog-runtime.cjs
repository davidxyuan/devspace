"use strict";
const fs = require("node:fs");
const path = require("node:path");
const crypto = require("node:crypto");
const http = require("node:http");
const { spawnSync } = require("node:child_process");

const PAYLOAD_FILES = [
  "watchdog-control-core.ps1",
  "stack-operation.ps1",
  "stack-host-management.ps1",
  "watchdog-install-transaction.ps1",
  "devspace-watchdog-tray.ps1",
  "devspace-watchdog-tray-ui.ps1",
  "devspace-watchdog-bootstrap.ps1",
  "devspace-control-center.html",
  "run-devspace-watchdog-tray-hidden.vbs",
  "uninstall-devspace-watchdog-tray.ps1",
  "restore-old-watchdog.ps1",
];
const BACKEND_FILES = ["devspace-watchdog.ps1", "devspace-watchdog-legacy.ps1", "mcp-router.cjs"];
const ALL_FILES = [...PAYLOAD_FILES, ...BACKEND_FILES];

function sha256File(file) {
  return crypto.createHash("sha256").update(fs.readFileSync(file)).digest("hex").toUpperCase();
}
function normalizedText(file) {
  return fs.readFileSync(file, "utf8").replace(/^\uFEFF/, "").replace(/\r\n/g, "\n");
}
function contentEqual(left, right) {
  return sha256File(left) === sha256File(right) || normalizedText(left) === normalizedText(right);
}
function readJson(file) {
  return JSON.parse(fs.readFileSync(file, "utf8").replace(/^\uFEFF/, ""));
}
function backendMatchesBaseline(name, target, actual, record, config) {
  if (Object.hasOwn(record.backendFileHashes || {}, name)) {
    return actual !== null && actual === String(record.backendFileHashes[name]).toUpperCase();
  }
  if (actual === null) return name === "devspace-watchdog-legacy.ps1";
  const root = config.managementPackageRoot;
  if (!root || !path.isAbsolute(root)) return false;
  const manifest = path.join(root, "oneclick-payload.json");
  if (!fs.existsSync(manifest)) return false;
  const relative = "scripts/windows/" + name;
  const entries = readJson(manifest).files.filter(entry => entry.path === relative);
  if (entries.length !== 1 || !/^[0-9a-f]{64}$/i.test(entries[0].sha256)) return false;
  const expected = entries[0].sha256.toUpperCase();
  if (actual === expected) return true;
  const original = path.join(root, relative);
  return fs.existsSync(original) && sha256File(original) === expected && contentEqual(target, original);
}
function supervisorTaskName(installDir) {
  const hash = crypto.createHash("sha256").update(path.resolve(installDir).toLowerCase(), "utf8").digest("hex").slice(0, 12);
  return `DevSpaceWatchdogSupervisor-${hash}`;
}
// Runtime updates never own the Run key. Recognize only the two exact forms
// on either side of 58d5439, with an independent original installation record.
function historicalLoginMatches(installDir, record, value, sourceDir) {
  if (!sourceDir || process.platform !== "win32" || !process.env.SystemRoot ||
      !/^[a-z]:\\/i.test(installDir) || record.installDir !== installDir || record.schemaVersion !== 1 ||
      record.previousRunValue !== record.runValue || typeof record.backupPath !== "string") return false;
  const launcher = "run-devspace-watchdog-tray-hidden.vbs";
  const sys = path.join(process.env.SystemRoot, "System32");
  const old = '"' + path.join(sys, "WindowsPowerShell/v1.0/powershell.exe") +
    '" -NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -File "' + path.join(installDir, "devspace-watchdog-bootstrap.ps1") +
    '" -Mode Watch -ConfigPath "' + path.join(installDir, "devspace-watchdog.config.json") + '"';
  const target = path.join(installDir, launcher);
  if (record.runValue !== old || value !== '"' + path.join(sys,"wscript.exe") + '" //B //NoLogo "' + target + '"') return false;
  const parent = path.join(installDir, "configuration-backups");
  const leaf = path.basename(record.backupPath);
  if (!/^tray-install-\d{8}-\d{6}-[a-f0-9]{8}$/.test(leaf) || record.backupPath !== path.join(parent, leaf)) return false;
  try {
    const original = path.join(record.backupPath, "manifest.json");
    const source = path.join(sourceDir, launcher);
    for (const dir of [installDir, parent, record.backupPath]) if (!fs.lstatSync(dir).isDirectory()) return false;
    for (const file of [original, target, source]) if (!fs.lstatSync(file).isFile()) return false;
    const saved = readJson(original);
    if (["schemaVersion","installDir","backupPath","runName","runValue","previousRunValue"].some(k => saved[k] !== record[k])) return false;
    const tracked = record.installedFiles.filter(item => item.name.toLowerCase() === launcher);
    const digest = sha256File(target);
    // The same historical Git blob checked out with LF or CRLF. The two
    // copies must be byte-identical, so the launcher cannot be replaced.
    return tracked.length === 1 && tracked[0].name === launcher && tracked[0].sha256.toUpperCase() === digest &&
      ["A4308DA946A4A6F6667A6DE1891387162684B450080E9A5ADAD765E88CB22C64",
       "02CD05D3F1405F4B38908ACDE3A87711BC15A19927F9B31FC13ADFFE40E438AF"].includes(digest) &&
      sha256File(source) === digest;
  } catch { return false; }
}
function autostartRestriction(installDir, record, query = spawnSync, sourceDir, observation = {}) {
  const name = supervisorTaskName(installDir).replace("Supervisor", "Tray");
  if (record.schemaVersion === 2) {
    if (record.runName !== name || record.supervisorTask !== supervisorTaskName(installDir) ||
        record.runValue !== null || record.previousRunValue !== null) {
      return "Invalid Tray autostart record for this installation.";
    }
    // reg.exe returns the same failure for missing values and denied reads.
    observation.requireNativeLoginCheck = true;
    return null;
  }
  if ((record.schemaVersion != null && record.schemaVersion !== 1) ||
      record.runName !== name || typeof record.runValue !== "string" || !record.runValue.trim() ||
      /[\0\r\n]/.test(record.runValue) || (record.previousRunValue != null && typeof record.previousRunValue !== "string")) {
    return "Invalid Tray autostart record for this installation.";
  }
  // Only query the installation-specific value. Never echo the command, pass it
  // as an argument, or infer that an inaccessible entry has been deleted.
  const unknown = "Tray autostart could not be verified. Review recovery before updating.";
  if (process.platform !== "win32" && query === spawnSync) return unknown;
  const reg = path.join(process.env.SystemRoot || "C:\\Windows", "System32", "reg.exe");
  const key = "\\Software\\Microsoft\\Windows\\CurrentVersion\\Run";
  const result = query(reg, ["query", "HKCU" + key, "/v", name],
    { encoding: "utf8", timeout: 5000, windowsHide: true, shell: false });
  if (result.error || result.status !== 0 || !result.stdout || result.stdout.includes("\uFFFD")) return unknown;
  const lines = result.stdout.split(/\r?\n/).filter(line => line.length);
  if (lines.length !== 2 || lines[0] !== "HKEY_CURRENT_USER" + key) return unknown;
  // Preserve whitespace in the value. The native transaction rechecks the raw
  // registry string under its lease, including after backup.
  const prefix = "    " + name + "    REG_SZ    ";
  if (lines[1] === prefix + record.runValue) return null;
  if (lines[1].startsWith(prefix) && historicalLoginMatches(installDir, record, lines[1].slice(prefix.length), sourceDir)) {
    observation.preserveHistoricalLogin = true;
    return null;
  }
  return "Tray autostart differs from the install record. Review recovery before updating.";
}
function matchesInstallDirectory(recorded, installDir) {
  if (typeof recorded !== "string" || !path.isAbsolute(recorded)) return false;
  const stored = path.resolve(recorded);
  if (stored === installDir) return true;
  if (process.platform !== "win32" || stored.toLowerCase() !== installDir.toLowerCase()) return false;
  // Individual Windows directories can be case-sensitive. Ask the filesystem before accepting a variant.
  try {
    return fs.realpathSync.native(stored) === fs.realpathSync.native(installDir);
  } catch {
    return false;
  }
}
function buildPlan({ installDir, sourceDir, expectedMachineSlug = "", trayOnly = false }) {
  installDir = path.resolve(installDir);
  sourceDir = path.resolve(sourceDir);
  const configPath = path.join(installDir, "devspace-watchdog.config.json");
  const recordPath = path.join(installDir, "watchdog-tray-install.json");
  if (!fs.existsSync(configPath) || !fs.existsSync(recordPath)) throw new Error("This updater requires an existing verified Watchdog Tray installation.");
  for (const name of ALL_FILES) {
    if (!fs.existsSync(path.join(sourceDir, name))) throw new Error(`Update source is missing: ${name}`);
    if (name !== "devspace-watchdog-legacy.ps1" && !fs.existsSync(path.join(installDir, name))) throw new Error(`Installed runtime file is missing: ${name}`);
  }
  const config = readJson(configPath);
  const record = readJson(recordPath);
  if (!matchesInstallDirectory(config.stateDir, installDir)) throw new Error("Watchdog stateDir does not match InstallDir.");
  if (expectedMachineSlug && String(config.machineSlug) !== expectedMachineSlug) throw new Error(`Machine slug mismatch: expected ${expectedMachineSlug}, found ${config.machineSlug}.`);
  if (!matchesInstallDirectory(record.installDir, installDir)) throw new Error("Tray install record belongs to another installation directory.");
  const installedMap = new Map((record.installedFiles || []).map(item => [String(item.name), item]));
  for (const name of PAYLOAD_FILES) {
    const entry = installedMap.get(name);
    if (!entry) throw new Error(`Tray install record does not track ${name}; use the full installer instead.`);
    const actual = sha256File(path.join(installDir, name));
    if (actual !== String(entry.sha256 || "").toUpperCase()) throw new Error(`Installed payload changed since the install record: ${name}`);
  }
  const changes = [];
  for (const name of ALL_FILES) {
    const source = path.join(sourceDir, name), target = path.join(installDir, name);
    const exists = fs.existsSync(target);
    const matches = exists && contentEqual(source, target);
    const recorded = Object.hasOwn(record.backendFileHashes || {}, name);
    if (matches && !(trayOnly && recorded && BACKEND_FILES.includes(name))) continue;
    const targetHash = exists ? sha256File(target) : null;
    if (BACKEND_FILES.includes(name) && !backendMatchesBaseline(name, target, targetHash, record, config)) {
      throw new Error(`Cannot verify installed backend against its previous version: ${name}. Preserve the current file and review its changes.`);
    }
    if (trayOnly && BACKEND_FILES.includes(name)) {
      if (!exists) throw new Error(`Cannot retain missing backend: ${name}`);
      continue;
    }
    if (trayOnly && name === "run-devspace-watchdog-tray-hidden.vbs") throw new Error("Tray-only cannot replace the login launcher.");
    changes.push({ name, sourceHash: sha256File(source), targetHash });
  }
  const observation = {};
  const restriction = autostartRestriction(installDir, record, spawnSync, sourceDir, observation);
  return { installDir, sourceDir, configPath, recordPath, config, record, installedMap, changes,
    autostartRestriction: restriction, preserveHistoricalLogin: Boolean(observation.preserveHistoricalLogin),
    requireNativeLoginCheck: Boolean(observation.requireNativeLoginCheck) };
}
function httpJson({ port, method = "GET", pathname = "/api/status", body, timeoutMs = 5000 }) {
  return new Promise((resolve, reject) => {
    const payload = body === undefined ? null : Buffer.from(JSON.stringify(body));
    const request = http.request({ hostname: "127.0.0.1", port, path: pathname, method, timeout: timeoutMs,
      headers: payload ? { "content-type": "application/json", "content-length": payload.length } : undefined }, response => {
      const chunks = [];
      response.on("error", reject);
      response.on("data", chunk => chunks.push(chunk));
      response.on("end", () => {
        const text = Buffer.concat(chunks).toString("utf8");
        if ((response.statusCode || 500) >= 400) return reject(new Error(`${method} ${pathname} returned HTTP ${response.statusCode}: ${text.slice(0, 500)}`));
        try { resolve(JSON.parse(text)); } catch { reject(new Error(`${method} ${pathname} returned invalid JSON.`)); }
      });
    });
    request.on("timeout", () => request.destroy(Object.assign(new Error(`${method} ${pathname} timed out.`), { code: "ETIMEDOUT" })));
    request.on("error", reject);
    if (payload) request.write(payload);
    request.end();
  });
}
function serviceAcceptable(name, service, allowHermesBusy) {
  if (!service || typeof service.enabled !== "boolean") return false;
  if (!service.enabled) return true;
  if (service.identityConflict || typeof service.healthy !== "boolean") return false;
  if (service.healthy) return true;
  return name === "hermes" && allowHermesBusy === true &&
    service.busyIndeterminate === true && service.processFound === true && service.listenerFound === true;
}
async function stableHealth(port, allowHermesBusy, attempts = 5) {
  let consecutive = 0;
  let last;
  for (let i = 0; i < attempts; i++) {
    try {
      last = await httpJson({ port });
    } catch (error) {
      if (!["ETIMEDOUT", "ECONNRESET", "ECONNREFUSED"].includes(error.code) || i + 1 === attempts) throw error;
      last = undefined;
    }
    const ok = last !== undefined && ["devspace", "hermes", "router", "ngrok"].every(name => serviceAcceptable(name, last.services?.[name], allowHermesBusy));
    if (ok) { consecutive++; if (consecutive >= 2) return last; }
    else consecutive = 0;
    if (i + 1 < attempts) await new Promise(resolve => setTimeout(resolve, 500));
  }
  throw new Error(`Watchdog services did not remain healthy for two consecutive checks. Last overall=${last?.overall?.label || "unknown"}`);
}
function kasperskyEndpointSecurityActive() {
  const roots = [process.env["ProgramFiles(x86)"], process.env.ProgramFiles]
    .filter(Boolean)
    .map(root => path.join(root, "Kaspersky Lab"));
  if (roots.some(root => fs.existsSync(root))) return true;
  const tasklist = path.join(process.env.WINDIR || "C:\\Windows", "System32", "tasklist.exe");
  try {
    const result = spawnSync(tasklist, ["/FI", "IMAGENAME eq avp.exe", "/FO", "CSV", "/NH"], { windowsHide: true, encoding: "utf8", timeout: 5000 });
    return result.status === 0 && /"avp\.exe"/i.test(String(result.stdout || ""));
  } catch { return false; }
}
function parseArgs(argv) {
  const args = { apply: false, allowHermesBusy: false };
  const reviewOptions = new Map([["--review-archive", "reviewArchive"], ["--commit", "commit"], ["--sha256", "sha256"],
    ["--stage-signing", "stageSigning"], ["--approve-tray-catalog-sha256", "approveCatalog"],
    ["--reviewed-tray-plan-sha256", "reviewedPlan"], ["--archive-review-signature", "reviewSignature"]]);
  const valueFor = index => {
    const value = argv[index];
    if (!value?.trim() || value.startsWith("--")) throw new Error(`Missing value for ${argv[index - 1]}.`);
    return value;
  };
  for (let i = 0; i < argv.length; i++) {
    const key = argv[i];
    if (key === "--apply") args.apply = true;
    else if (key === "--verify-github-build") {
      if (args.verifyGitHubBuild) throw new Error("Duplicate GitHub build check.");
      args.verifyGitHubBuild = true;
    }
    else if (key === "--sign-archive-review") args.signReview = true;
    else if (key === "--tray-only") args.trayOnly = true;
    else if (key === "--allow-hermes-busy") args.allowHermesBusy = true;
    else if (key === "--install-dir") args.installDir = valueFor(++i);
    else if (key === "--source-dir") args.sourceDir = valueFor(++i);
    else if (key === "--expected-machine-slug") args.expectedMachineSlug = valueFor(++i);
    else if (reviewOptions.has(key)) {
      const name = reviewOptions.get(key);
      if (args[name]) throw new Error(`Duplicate archive review option: ${key}`);
      args[name] = valueFor(++i);
    } else throw new Error(`Unknown argument: ${key}`);
  }
  if (!args.installDir || !args.sourceDir) throw new Error("--install-dir and --source-dir are required.");
  if (args.verifyGitHubBuild && !args.reviewArchive) throw new Error("GitHub build verification requires a ZIP review.");
  const useReview = args.apply && !!args.reviewSignature;
  if (args.signReview || args.reviewSignature) {
    if (!args.reviewArchive || !args.trayOnly || !args.expectedMachineSlug || args.allowHermesBusy || args.stageSigning ||
        (useReview ? !/^[a-f0-9]{64}$/i.test(args.reviewedPlan) : args.apply || args.approveCatalog || args.reviewedPlan) ||
        (args.reviewSignature && (args.signReview || !/^[A-Za-z0-9+/]{86}==$/.test(args.reviewSignature)))) {
      throw new Error("Personal archive review requires a Tray-only ZIP and machine slug. Apply requires a prior signature and an explicit reviewed plan.");
    }
  }
  if ((args.signReview || args.reviewSignature) && !args.verifyGitHubBuild) {
    throw new Error("Personal archive review requires --verify-github-build for both GitHub checks.");
  }
  if (args.approveCatalog || (args.reviewedPlan && !useReview)) {
    if (!args.trayOnly || !args.apply || !args.expectedMachineSlug || args.allowHermesBusy ||
        !/^[a-f0-9]{64}$/i.test(args.approveCatalog) || !/^[a-f0-9]{64}$/i.test(args.reviewedPlan)) {
      throw new Error("Owner approval requires --tray-only --apply, the machine slug and both catalog and plan SHA-256 digests.");
    }
  }
  if (args.stageSigning && (!args.expectedMachineSlug || args.allowHermesBusy)) {
    throw new Error("Signing preparation requires --expected-machine-slug and a normal Tray archive review.");
  }
  if (args.reviewArchive || args.commit || args.sha256 || args.stageSigning) {
    if ((args.apply && !useReview) || !args.trayOnly || !args.reviewArchive || !/^[a-f0-9]{40}$/.test(args.commit) || !/^[a-f0-9]{64}$/i.test(args.sha256)) {
      throw new Error("Archive review requires --tray-only --review-archive ZIP --commit FULL_ID --sha256 DIGEST and cannot use --apply without a signed review.");
    }
  }
  return args;
}
function archiveParameters(args) {
  const parameters = ["-ReviewedArchive", path.resolve(args.reviewArchive), "-ReviewedArchiveSHA256", args.sha256];
  if (args.verifyGitHubBuild) parameters.push("-GitHubBuildCommit", args.commit);
  return parameters;
}
function reviewArchive(args) {
  // Run only the checkout's verifier. The extracted scripts are inputs, never commands.
  const root = path.resolve(__dirname, "../..");
  const checker = path.join(root, ".github", "tests", "verify_tray_archive.py");
  if (!fs.existsSync(path.join(root, ".git")) || !fs.existsSync(checker)) {
    throw new Error("Run archive review from a trusted Git checkout.");
  }
  const launcher = path.join(process.env.SystemRoot || "C:\\Windows", "py.exe");
  const result = spawnSync(launcher, ["-3", "-I", "-B", checker, path.resolve(args.reviewArchive),
    "--commit", args.commit, "--sha256", args.sha256, "--source-dir", path.resolve(args.sourceDir)],
    { cwd: root, encoding: "utf8", windowsHide: true, timeout: 60000 });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(result.stderr.trim() || "Archive review failed.");
  const review = JSON.parse(result.stdout);
  if (review.commit !== args.commit || review.archiveSha256 !== args.sha256.toLowerCase() || review.extractedFilesMatch !== true) {
    throw new Error("Incomplete archive review.");
  }
  // For owner operations the native transaction verifies provenance while holding the ZIP open.
  if (args.verifyGitHubBuild && !args.signReview && !args.reviewSignature) {
    const proof = spawnSync(nativePowerShell(), ["-NoProfile", "-NonInteractive", "-File",
      path.join(__dirname, "update-installed-watchdog-runtime.ps1"), "-VerifyBuildOnly",
      "-SourceDir", path.resolve(args.sourceDir), ...archiveParameters(args)],
      { cwd: root, encoding: "utf8", windowsHide: true, timeout: 60000 });
    if (proof.error) throw proof.error;
    if (proof.status !== 0 || proof.stdout.trim() !== review.commit) {
      throw new Error(proof.stderr.trim() || "GitHub build verification failed.");
    }
    review.verifiedGitHubBuildCommit = review.commit;
  }
  return review;
}
function catalogReview(sourceDir, restricted) {
  // This is evidence about the extracted source, never a trust decision.
  const sourceCatalogPresent = fs.existsSync(path.join(sourceDir, "devspace-watchdog-runtime.cat"));
  const requiresApprovedCatalog = restricted || sourceCatalogPresent;
  return { requiresApprovedCatalog, sourceCatalogPresent,
    catalogRequirementSource: requiresApprovedCatalog ? "DevSpace updater" : null,
    endpointVerdict: "not queried", companySigningPolicy: "not assessed" };
}
function trayPlanSha256(plan, sourceHashes) {
  // Match the native pre-backup check. NUL separates Windows paths and fixed file names.
  const fields = ["TrayOnly/v1", plan.config.machineSlug, plan.installDir];
  for (const { name, targetHash, sourceHash } of plan.changes) {
    if (sourceHashes[name]?.toUpperCase() !== sourceHash) throw new Error(`Source changed after review: ${name}`);
    fields.push(name, targetHash, sourceHash);
  }
  return crypto.createHash("sha256").update(fields.join("\0"), "utf8").digest("hex");
}
function stageSigning(directory, plan, review) {
  // Use only the two updater programs from this trusted checkout. Never execute
  // or sign an updater supplied by the archive during preparation.
  if (plan.autostartRestriction || !plan.changes.length) throw new Error("Expected a valid, nonempty Tray plan.");
  const dest = path.resolve(directory);
  const names = [...ALL_FILES, "update-installed-watchdog-runtime.ps1", "update-installed-watchdog-runtime.cjs"];
  const sources = names.map(name => {
    const runtime = ALL_FILES.includes(name);
    const file = path.join(runtime ? plan.sourceDir : __dirname, name);
    if (!fs.lstatSync(file).isFile()) throw new Error("Expected a regular file: " + name);
    const data = fs.readFileSync(file);
    const sha256 = crypto.createHash("sha256").update(data).digest("hex");
    if (runtime && sha256 !== review.sourceHashes[name]?.toLowerCase()) throw new Error("Reviewed file changed: " + name);
    if (!runtime && review.verifiedGitHubBuildCommit && sha256 !== review.sourceHashes[name]?.toLowerCase()) {
      throw new Error("Use the trusted checkout matching the attested ZIP. Updater differs: " + name);
    }
    return {name, data, sha256};
  });
  fs.mkdirSync(dest, {mode: 0o700}); // exclusive, never replace a previous release
  for (const {name, data} of sources) fs.writeFileSync(path.join(dest, name), data, {flag: "wx"});
  const exe = path.join(process.env.SystemRoot || "C:\\Windows", "System32", "WindowsPowerShell", "v1.0", "powershell.exe");
  const proc = spawnSync(exe, ["-NoProfile", "-NonInteractive", "-File", path.join(__dirname, "update-installed-watchdog-runtime.ps1"),
    "-PrepareTrayCatalog", "-SourceDir", dest], {encoding: "utf8", windowsHide: true});
  if (proc.error) throw proc.error;
  if (proc.status !== 0) throw new Error(proc.stderr.trim() || "Catalog preparation failed.");
  const digest = proc.stdout.trim();
  if (!/^[a-f0-9]{64}$/i.test(digest) || sha256File(path.join(dest, "devspace-watchdog-runtime.unsigned.cat")) !== digest.toUpperCase()) {
    throw new Error("Prepared catalog changed.");
  }
  for (const {name, sha256} of sources) {
    if (sha256File(path.join(dest, name)) !== sha256.toUpperCase()) throw new Error("Staged file changed: " + name);
  }
  return {directory: dest, unsignedCatalogSha256: digest, updaterSource: "trusted checkout",
    fileHashes: Object.fromEntries(sources.map(({name, sha256}) => [name, sha256]))};
}
function nativePowerShell() {
  return path.join(process.env.WINDIR || "C:\\Windows", "System32", "WindowsPowerShell", "v1.0", "powershell.exe");
}
function applyWithPowerShell(args) {
  const powershell = nativePowerShell();
  const parameters = ["-NoProfile", "-File", path.join(__dirname, "update-installed-watchdog-runtime.ps1"),
    "-InstallDir", path.resolve(args.installDir), "-SourceDir", path.resolve(args.sourceDir)];
  if (args.apply) parameters.push("-Apply");
  if (args.trayOnly) parameters.push("-TrayOnly");
  if (args.requireSignedCatalog) parameters.push("-RequireSignedCatalog");
  if (args.approveCatalog) parameters.push("-ApproveTrayCatalogSHA256", args.approveCatalog);
  if (args.reviewedPlan) parameters.push("-ReviewedTrayPlanSHA256", args.reviewedPlan);
  if (args.signReview || args.reviewSignature) {
    parameters.push(...archiveParameters(args));
    if (args.apply) parameters.push("-ApproveArchive");
    if (args.signReview) parameters.push("-SignTrayPlan");
    else parameters.push("-TrayPlanSignature", args.reviewSignature);
  }
  if (args.expectedMachineSlug) parameters.push("-ExpectedMachineSlug", args.expectedMachineSlug);
  if (args.allowHermesBusy) parameters.push("-AllowHermesBusyTransport");
  // The shared transaction owns its OS-held lease through validation and rollback.
  // Do not kill that owner on a Node-side timeout during a file replacement.
  const result = spawnSync(powershell, parameters, { windowsHide: true, stdio: "inherit" });
  if (result.error) throw result.error;
  if (result.status !== 0 && args.reviewArchive && !args.apply) throw new Error("Personal archive review failed. No update was attempted.");
  if (result.status !== 0) throw new Error(`PowerShell runtime update failed (exit ${result.status}, signal ${result.signal || "none"}); inspect its diagnostics and backup.`);
}
async function main(argv = process.argv.slice(2)) {
  const args = parseArgs(argv);
  const review = args.reviewArchive ? reviewArchive(args) : null;
  const plan = buildPlan(args);
  if (review) {
    const digest = trayPlanSha256(plan, review.sourceHashes);
    if (args.signReview || args.reviewSignature) {
      if (plan.autostartRestriction || !plan.changes.length) throw new Error("Expected a valid, nonempty Tray plan.");
      if (!args.apply) {
        console.log("Reviewing ZIP from Git commit " + review.commit + ". This does not authorize deployment.");
        return applyWithPowerShell({ ...args, reviewedPlan: digest });
      }
      if (digest !== args.reviewedPlan.toLowerCase()) throw new Error("Tray changes differ from the reviewed plan.");
      // Continue through the same health, release and transaction checks as every other update.
    } else {
      const signing = args.stageSigning ? stageSigning(args.stageSigning, plan, review) : undefined;
      console.log(JSON.stringify({ ...review, machine: plan.config.machineSlug, installDir: plan.installDir,
        trayPlanSha256: digest, signing,
        trayOnly: true, changes: plan.changes, autostartRestriction: plan.autostartRestriction,
        ...catalogReview(plan.sourceDir, kasperskyEndpointSecurityActive()), nativeChecks: "not run" }, null, 2));
      return;
    }
  }
  const setting = plan.config.controlCenter?.dashboardPort ?? 8777;
  const port = Number(setting);
  if (!["string", "number"].includes(typeof setting) || !/^\+?\d+$/.test(String(setting).trim()) || port < 1 || port > 65535) {
    throw new Error("Dashboard Port must be an integer from 1 through 65535.");
  }
  const health = await stableHealth(port, args.allowHermesBusy);
  // Only the native transaction can verify Windows publisher trust and hold the files open.
  const catalog = fs.existsSync(path.join(__dirname, "devspace-watchdog-runtime.cat"));
  if (args.approveCatalog && !catalog) throw new Error("Owner approval requires a signed catalog beside this updater.");
  const restricted = kasperskyEndpointSecurityActive();
  if ((catalog || ((plan.requireNativeLoginCheck || args.trayOnly) && !restricted)) && !plan.autostartRestriction) {
    applyWithPowerShell({ ...args, requireSignedCatalog: catalog });
    return { changed: plan.changes.length, routerRestartRequired: !args.apply && plan.changes.some(x => x.name === "mcp-router.cjs") };
  }
  console.log(`Machine: ${plan.config.machineSlug}`);
  console.log(`InstallDir: ${plan.installDir}`);
  if (args.trayOnly) console.log("Tray only. Keep the Router, backend files and startup settings. Native continuity checks pending.");
  console.log(`Changed runtime files: ${plan.changes.length}`);
  for (const change of plan.changes) console.log(` - ${change.name}`);
  if (plan.preserveHistoricalLogin) console.log("Historical Tray login entry and file match. Login startup was not tested. Preserve the entry for runtime updates only. Uninstall and legacy restore still require review.");
  const restrictions = [];
  if (restricted) restrictions.push("DevSpace updater rule triggered by Kaspersky installation indicators. Batch updates are disabled without an approved signed runtime catalog. No file verdict was queried. Company signing policy was not assessed.");
  if (plan.requireNativeLoginCheck) restrictions.push("Windows login entry absence has not been verified.");
  const router = health?.services?.router;
  if (!args.apply && plan.changes.some(x => x.name === "mcp-router.cjs") && router?.enabled &&
      !/^[a-f0-9]{32}$/.test(router.connections?.shutdownId)) {
    restrictions.push("The running Router lacks confirmed graceful shutdown. Keep it running.");
  }
  if (plan.autostartRestriction) restrictions.push(plan.autostartRestriction);
  const applyRestriction = restrictions.join(" ");
  if (args.apply && applyRestriction) throw new Error(applyRestriction);
  if (!plan.changes.length) {
    console.log(args.trayOnly ? "Tray files already match. Backend updates excluded." : "Installed Watchdog runtime already matches this source.");
    if (applyRestriction) console.log("Preview only. " + applyRestriction);
    return { changed: 0, routerRestartRequired: false };
  }
  if (!args.apply) {
    console.log("Preview only. " + (applyRestriction || "Re-run with --apply to update this verified installation."));
    return { changed: plan.changes.length, routerRestartRequired: plan.changes.some(x => x.name === "mcp-router.cjs") };
  }
  applyWithPowerShell(args);
  return { changed: plan.changes.length, routerRestartRequired: false };
}

if (require.main === module) {
  main().catch(error => { console.error(error?.stack || String(error)); process.exitCode = 1; });
}
module.exports = { PAYLOAD_FILES, BACKEND_FILES, ALL_FILES, sha256File, contentEqual, supervisorTaskName, autostartRestriction, buildPlan, serviceAcceptable, stableHealth, parseArgs, trayPlanSha256, catalogReview, stageSigning, kasperskyEndpointSecurityActive, applyWithPowerShell };
