"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { pathToFileURL } = require("node:url");
const { execFileSync } = require("node:child_process");
const { prepare, readSettings } = require("./stack-jsonc-settings.cjs");
const { devspaceEntrypoint } = require("./stack-node-build.cjs");

// Run against a built JSONC runtime, including an independently installed upstream package.
async function verify(root) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "devspace-capability-test-"));
  const file = path.join(dir, "config.jsonc");
  const cli = devspaceEntrypoint(root);
  const env = { ...process.env, HOME: dir, USERPROFILE: dir, DEVSPACE_CONFIG_DIR: dir, DEVSPACE_STATE_DIR: path.join(dir, "state"),
    DEVSPACE_OAUTH_OWNER_TOKEN: "isolated-capabilities-test-token" };
  try {
    const { loadConfig } = await import(pathToFileURL(path.join(root, "dist/config.js")).href);
    async function apply(values) {
      const input = fs.existsSync(file) ? fs.readFileSync(file) : null;
      const result = await prepare(file, cli, { sha256: input && readSettings(file).sha256, ...values });
      if (input) assert.deepEqual(fs.readFileSync(file), input);
      else assert.equal(fs.existsSync(file), false);
      if (result.changed) fs.writeFileSync(file, Buffer.from(result.bytes, "base64"));
      return result.changed;
    }
    const enabled = { skillsEnabled: false, subagentsEnabled: true };
    assert.equal(await apply(enabled), true);
    const runtime = loadConfig(env);
    assert.equal(runtime.skillsEnabled, false);
    assert.equal(runtime.subagents.enabled, true);
    const { LOCAL_AGENT_PROVIDERS } = await import("../../dist/local-agent-profiles.js");
    assert.deepEqual(runtime.subagents.providers.filter(p => p.enabled).map(p => p.id), LOCAL_AGENT_PROVIDERS);
    assert.equal(await apply(enabled), false);
    assert.equal(await apply({ subagentsEnabled: false }), true);
    assert.equal(loadConfig(env).subagents.enabled, false);

    const providers = [{ id: "codex", enabled: false, model: "keep-model" },
      { id: "private-provider", driver: "acp", enabled: true, command: "fixture-only", config: { args: ["--keep"] } }];
    for (const list of [providers, []]) {
      const original = { configVersion: 1, skills: { enabled: false },
        subagents: { enabled: false, instructions: "preload", providers: list } };
      fs.writeFileSync(file, "// user comment\n" + JSON.stringify(original, null, 2));
      assert.equal(await apply(enabled), true);
      const native = JSON.parse(execFileSync(process.execPath, [cli, "config", "get"], { env, cwd: dir, encoding: "utf8", timeout: 30000, windowsHide: true }));
      assert.deepEqual(native.subagents, { ...original.subagents, enabled: true });
      assert.equal(native.skills.enabled, false);
      assert.ok(fs.readFileSync(file, "utf8").includes("// user comment"));
      assert.equal(await apply(enabled), false);
    }
    const before = fs.readFileSync(file);
    await assert.rejects(() => apply({ subagentsEnabled: "false" }), /boolean/);
    assert.deepEqual(fs.readFileSync(file), before);
    console.log("PASS real capability settings, provider preservation and no-op edits: " + root);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

if (!process.argv[2]) throw new Error("Pass the path to a built DevSpace JSONC runtime.");
verify(path.resolve(process.argv[2])).catch(error => { console.error(error.message); process.exitCode = 1; });
