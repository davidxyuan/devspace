"use strict";
const assert = require("node:assert/strict");
const { createHash } = require("node:crypto");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { readReleasePolicy, installationTarget, checkHermesBundle } = require("./stack-release-policy.cjs");
const root = fs.mkdtempSync(path.join(os.tmpdir(), "release-policy-"));
try {
  const policy = readReleasePolicy(__dirname);
  assert.equal(policy.channel, "candidate", "unverified release must remain a candidate");
  assert.match(policy.components["hermes-gpt"].revision, /^[a-f0-9]{40}$/);
  const hermes = policy.components["hermes-gpt"];
  const wheel = path.join(__dirname, "wheels", `hermes_gpt-${hermes.version}-py3-none-any.whl`);
  assert.equal(createHash("sha256").update(fs.readFileSync(wheel)).digest("hex"), hermes.wheelSha256);
  const file = path.join(root, "stack-release-manifest.json");
  fs.writeFileSync(file, JSON.stringify(policy));
  const copy = path.join(root, "wheels", path.basename(wheel));
  fs.mkdirSync(path.dirname(copy));
  for (const name of ["stack_hermes_wheel.py", "stack-hermes-mcp-smoke.py", "stack-hermes-ui-smoke.py"]) {
    assert.throws(() => checkHermesBundle(root), /Missing Hermes GPT verifier/);
    fs.copyFileSync(path.join(__dirname, name), path.join(root, name));
  }
  assert.throws(() => checkHermesBundle(root), /ENOENT/);
  fs.writeFileSync(copy, "different build, same version");
  assert.throws(() => checkHermesBundle(root), /digest mismatch/);
  fs.copyFileSync(wheel, copy);
  assert.deepEqual(checkHermesBundle(root), policy);
  const changed = structuredClone(policy);
  changed.components["hermes-gpt"].revision = "master";
  fs.writeFileSync(file, JSON.stringify(changed));
  assert.throws(() => readReleasePolicy(root), /fixed revision/);
  changed.components["hermes-gpt"].revision = policy.components["hermes-gpt"].revision;
  changed.channel = "stable";
  fs.writeFileSync(file, JSON.stringify(changed));
  assert.throws(() => readReleasePolicy(root), /promotion evidence/);
  const missingWheel = structuredClone(policy);
  delete missingWheel.components["hermes-gpt"].wheelSha256;
  fs.writeFileSync(file, JSON.stringify(missingWheel));
  assert.throws(() => readReleasePolicy(root), /wheel digest/);
  const legacy = structuredClone(policy);
  delete legacy.components["hermes-gpt"].minimumPythonVersion;
  fs.writeFileSync(file, JSON.stringify(legacy));
  assert.deepEqual(readReleasePolicy(root), legacy);
  legacy.components["hermes-gpt"].minimumPythonVersion = "3.11+";
  fs.writeFileSync(file, JSON.stringify(legacy));
  assert.throws(() => readReleasePolicy(root), /minimum Python version/);
  for (const [id, pin] of Object.entries(policy.components)) {
    const target = installationTarget(id);
    assert.equal(target.commit, pin.revision);
    assert.equal(target.version, pin.version);
    assert.equal(target.repository, pin.repository);
  }
  console.log("Release policy rejects floating pins and unsupported stable claims.");
} finally { fs.rmSync(root, { recursive: true, force: true }); }
