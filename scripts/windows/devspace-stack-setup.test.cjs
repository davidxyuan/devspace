"use strict";

const assert = require("node:assert/strict");
const http = require("node:http");
const path = require("node:path");
const { spawn, spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");

function request(url, options = {}, body = "") {
  return new Promise((resolve, reject) => {
    const target = new URL(url);
    const req = http.request({
      host: target.hostname,
      port: target.port,
      path: target.pathname + target.search,
      method: options.method || "GET",
      headers: options.headers || {},
    }, (res) => {
      let text = "";
      res.setEncoding("utf8");
      res.on("data", (chunk) => { text += chunk; });
      res.on("end", () => resolve({ status: res.statusCode, body: text, headers: res.headers }));
    });
    req.on("error", reject);
    if (body) req.write(body);
    req.end();
  });
}

async function main() {
  const repoRoot = path.resolve(__dirname, "..", "..");
  const packageJson = JSON.parse(fs.readFileSync(path.join(repoRoot, "package.json"), "utf8"));
  assert.equal(packageJson.bin?.["devspace-stack"], "scripts/windows/devspace-stack-setup.cjs");

  const { probeDevspaceHelp } = require("./stack-node-build.cjs");
  const cliHelp = await probeDevspaceHelp(process.execPath, path.join(repoRoot, "dist", "cli.js"),
    (node, args, options) => spawnSync(node, args, { ...options, encoding: "utf8" }));
  assert.equal(cliHelp.status, 0, cliHelp.stderr || "devspace help failed");
  assert.match(cliHelp.stdout, /devspace stack\s+Open the Windows Stack Setup \/ Update Dashboard/);

  const script = path.join(__dirname, "devspace-stack-setup.cjs");
  const setupSource = fs.readFileSync(script, "utf8");
  assert.doesNotMatch(setupSource, /devspace-watchdog-tray-launcher\.exe/);
  const trayFiles = [
    "devspace-watchdog-bootstrap.ps1",
    "devspace-watchdog-tray.ps1",
    "devspace-watchdog-tray-ui.ps1",
    "run-devspace-watchdog-tray-hidden.vbs",
  ];
  for (const requiredTrayFile of trayFiles) assert.match(setupSource, new RegExp(requiredTrayFile.replaceAll(".", "\\.")));
  assert.doesNotMatch(setupSource, /-ExecutionPolicy["', ]+Bypass/);

  const invalidTarget = fs.mkdtempSync(path.join(os.tmpdir(), "devspace-setup-args-"));
  try {
    for (const args of [
      ["--install-dir"], ["--install-dir", ""], ["--install-dir", "   "], ["--install-dir="],
      ["--install-dir", "--no-open"], ["--install-dir", "first", "--install-dir", "second"],
      ["--install-dri", "typo"],
    ]) {
      const result = spawnSync(process.execPath, [script, "--no-open", ...args], {
        cwd: invalidTarget, timeout: 5000, windowsHide: true, encoding: "utf8",
        env: { ...process.env, DEVSPACE_STACK_INSTALL_DIR: path.join(invalidTarget, "fallback") },
      });
      assert.ifError(result.error);
      assert.equal(result.status, 1, JSON.stringify(args));
      assert.match(result.stderr, /--install-dir|--install-dri/);
      assert.deepEqual(fs.readdirSync(invalidTarget), [], "invalid arguments must not create Setup files");
    }
  } finally {
    fs.rmSync(invalidTarget, { recursive: true, force: true });
  }

  const isolated = fs.mkdtempSync(path.join(os.tmpdir(), "devspace setup http-"));
  const watchdogConfig = path.join(isolated, "devspace-watchdog.config.json");
  fs.writeFileSync(watchdogConfig, JSON.stringify({ managementPackageRoot: path.join(isolated, "previous-package") }));
  fs.writeFileSync(path.join(isolated, "config.json"), "{}");
  const child = spawn(process.execPath, [script, "--no-open", "--install-dir", isolated], { stdio: ["ignore", "pipe", "pipe"] });
  let stderr = "";
  child.stderr.on("data", (chunk) => { stderr += chunk.toString("utf8"); });
  const baseUrl = await new Promise((resolve, reject) => {
    let stdout = "";
    const timer = setTimeout(() => reject(new Error(`setup server did not announce URL: ${stderr}`)), 6000);
    child.stdout.on("data", (chunk) => {
      stdout += chunk.toString("utf8");
      const match = stdout.match(/DevSpace Stack Setup:\s+(http:\/\/127\.0\.0\.1:\d+\/)/);
      if (match) { clearTimeout(timer); resolve(match[1]); }
    });
    child.once("error", (error) => { clearTimeout(timer); reject(error); });
    child.once("exit", (code) => {
      if (code !== null && code !== 0) { clearTimeout(timer); reject(new Error(`setup server exited ${code}: ${stderr}`)); }
    });
  });

  try {
    const statusResponse = await request(`${baseUrl}api/status`);
    assert.equal(statusResponse.status, 200);
    const status = JSON.parse(statusResponse.body);
    assert.equal(status.ok, true);
    assert.ok(["Fresh", "Existing", "Partial"].includes(status.state));
    assert.equal(typeof status.packageVersion, "string");
    assert.equal(status.defaults.installTray, true);
    assert.equal(status.defaults.userMode, true);
    assert.equal(status.defaults.noLegacyPoller, true);
    assert.equal(status.defaults.ngrokAuthTokenConfigured, false, "fresh/no-credential setup must report ngrok token as not stored");

    const htmlResponse = await request(baseUrl);
    assert.equal(htmlResponse.status, 200);
    assert.match(htmlResponse.body, /DevSpace Stack Setup/);
    assert.match(htmlResponse.body, /Install \/ Update/);
    assert.match(htmlResponse.body, /User Mode/);
    assert.match(htmlResponse.body, /Tray-only/);

    const badOrigin = await request(`${baseUrl}api/apply`, {
      method: "POST",
      headers: { "content-type": "application/json", origin: "https://evil.invalid", host: new URL(baseUrl).host },
    }, "{}");
    assert.equal(badOrigin.status, 400);
    assert.match(badOrigin.body, /Invalid Origin header/);

    const badToken = await request(`${baseUrl}api/apply`, {
      method: "POST",
      headers: { "content-type": "application/json", origin: baseUrl.replace(/\/$/, ""), host: new URL(baseUrl).host, "x-devspace-setup-token": "wrong" },
    }, "{}");
    assert.equal(badToken.status, 400);
    assert.match(badToken.body, /Invalid setup token/);

    const token = htmlResponse.body.match(/const setupToken="([^"]+)"/)[1];
    const mutationOptions = { method: "POST", headers: { "content-type": "application/json", origin: baseUrl.replace(/\/$/, ""), "x-devspace-setup-token": token } };
    const blankCredentialApply = await request(baseUrl + "api/apply", mutationOptions, JSON.stringify({
      ...status.defaults,
      configurationFingerprint: status.configurationFingerprint,
      publicDomain: "https://fixture.example.test",
      endpointMode: "AgentEndpoint",
      ngrokAuthToken: "",
      devspaceOwnerToken: "",
    }));
    assert.equal(blankCredentialApply.status, 400);
    assert.match(blankCredentialApply.body, /ngrok Auth Token is required/);
    const inconsistentMode = await request(baseUrl + "api/apply", mutationOptions, JSON.stringify({
      ...status.defaults, configurationFingerprint: status.configurationFingerprint,
      publicDomain: "https://fixture.example.test", endpointMode: "AgentEndpoint", userMode: false,
    }));
    assert.equal(inconsistentMode.status, 400);
    assert.match(inconsistentMode.body, /Tray-only mode requires User Mode/);
    const getStatus = async () => JSON.parse((await request(baseUrl + "api/status")).body);
    // Use an exited Windows process as well as this live test runner. No Tray is started.
    const heartbeat = path.join(isolated, "watchdog-tray-heartbeat.json");
    const exited = spawnSync(process.execPath, ["-e", ""], { windowsHide: true });
    assert.equal(exited.status, 0);
    assert.ok(exited.pid > 0);
    const now = Date.now();
    const beat = {
      role: "tray-ui", pid: process.pid, sessionId: 1, processStartUtc: new Date(now - 30000).toISOString(),
      timestamp: new Date(now - 4000).toISOString(), dashboard: "http://127.0.0.1:8777/",
    };
    const observe = async (fields = {}) => {
      fs.writeFileSync(heartbeat, "\uFEFF" + JSON.stringify({ ...beat, ...fields }));
      return (await getStatus()).tray;
    };
    for (const file of trayFiles) fs.writeFileSync(path.join(isolated, file), "");
    assert.equal((await observe({ pid: exited.pid })).running, false, "fresh file survived an exited process");
    for (const bad of [
      { timestamp: new Date(now + 60000).toISOString() }, { timestamp: new Date(now - 20000).toISOString() },
      { timestamp: "bad" }, { role: "host" }, { sessionId: -1 }, { pid: 0 }, { pid: -1 }, { pid: "12" },
      { processStartUtc: "" }, { processStartUtc: new Date(now).toISOString() },
      { dashboard: "https://example.invalid/" }, { dashboard: "http://127.0.0.1:8888/" },
    ]) {
      const result = await observe(bad);
      assert.equal(result.running, false);
      assert.equal(result.checking, false);
      assert.equal(result.dashboard, "");
    }
    const tick = { timestamp: new Date(now - 1000).toISOString() };
    assert.equal((await observe()).checking, true);
    assert.equal((await observe()).running, false, "one live PID and an unchanged file are insufficient");
    assert.equal((await observe(tick)).running, true);
    assert.equal((await getStatus()).tray.dashboard, beat.dashboard);
    assert.equal((await observe()).checking, true, "clock moved backwards");
    assert.equal((await observe({ ...tick, sessionId: 2 })).checking, true);
    const restarted = { sessionId: 2, processStartUtc: new Date(now - 28000).toISOString(), timestamp: new Date(now).toISOString() };
    assert.equal((await observe(restarted)).checking, true);
    fs.unlinkSync(heartbeat);
    assert.equal((await getStatus()).tray.running, false);
    const originalWatchdog = fs.readFileSync(watchdogConfig);
    fs.writeFileSync(watchdogConfig, JSON.stringify({ controlCenter: { dashboardPort: 8888 } }));
    assert.equal((await observe()).checking, false);
    const custom = { dashboard: "http://127.0.0.1:8888/" };
    assert.equal((await observe(custom)).checking, true);
    assert.equal((await observe({ ...custom, ...tick })).dashboard, custom.dashboard);
    for (const file of trayFiles) fs.unlinkSync(path.join(isolated, file));
    assert.equal((await observe({ ...custom, ...tick })).running, false);
    fs.unlinkSync(heartbeat);
    fs.writeFileSync(watchdogConfig, originalWatchdog);
    const jsonc = path.join(isolated, "config.jsonc");
    const active = '{ // keep this comment\n "configVersion":1, "workspaces":{"allowedRoots":["C:/專案"]}, }';
    fs.writeFileSync(jsonc, active);
    const modern = await getStatus();
    assert.equal(modern.state, "Existing");
    assert.equal(modern.defaults.allowedRoots, "C:/專案");
    assert.notEqual(modern.configurationFingerprint, status.configurationFingerprint);
    fs.appendFileSync(jsonc, "\n");
    const staleForm = await request(baseUrl + "api/apply", mutationOptions, JSON.stringify(modern));
    assert.equal(staleForm.status, 400);
    assert.match(staleForm.body, /Configuration changed/);
    fs.writeFileSync(jsonc, "invalid");
    assert.equal((await getStatus()).state, "Ambiguous", "a broken active file cannot fall back to legacy settings");
    fs.writeFileSync(jsonc, active);
    const oldWatchdog = fs.readFileSync(watchdogConfig);
    fs.unlinkSync(watchdogConfig);
    fs.unlinkSync(path.join(isolated, "config.json"));
    assert.equal((await getStatus()).state, "Partial");
    fs.unlinkSync(jsonc);
    for (const name of ["auth.json", "config.json.v1.0.bak"]) {
      const file = path.join(isolated, name);
      fs.writeFileSync(file, "{}");
      assert.equal((await getStatus()).state, "Partial");
      fs.unlinkSync(file);
    }
    assert.equal((await getStatus()).state, "Fresh");
    fs.writeFileSync(watchdogConfig, oldWatchdog);
    fs.writeFileSync(path.join(isolated, "config.json"), "{}");
    const currentInstaller = await request(`${baseUrl}api/components/action`, mutationOptions, "{}");
    assert.equal(currentInstaller.status, 400);
    assert.doesNotMatch(currentInstaller.body, /management package changed/, "A newly opened installer may replace the previous management package");
    fs.writeFileSync(watchdogConfig, JSON.stringify({ managementPackageRoot: path.join(isolated, "newer-package") }));
    const staleInstaller = await request(`${baseUrl}api/components/action`, mutationOptions, "{}");
    assert.equal(staleInstaller.status, 400);
    assert.match(staleInstaller.body, /management package changed/, "An older tab cannot change an installation updated after the tab opened");

    console.log("PASS: Stack Setup CLI, advancing Tray heartbeat, loopback dashboard, User Mode/Tray-only and unauthorized mutation checks.");
  } finally {
    child.kill();
    await new Promise(resolve => child.once("exit", resolve));
    fs.rmSync(isolated, {recursive:true,force:true});
  }
}

main().catch((error) => {
  console.error(error.stack || error.message || String(error));
  process.exitCode = 1;
});
