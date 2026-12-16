"use strict";
const fs = require("node:fs");
const path = require("node:path");
const { createHash } = require("node:crypto");

function readReleasePolicy(directory = __dirname) {
  const policy = JSON.parse(fs.readFileSync(path.join(directory, "stack-release-manifest.json"), "utf8").replace(/^\uFEFF/, ""));
  if (policy.schemaVersion !== 1 || policy.channel !== "candidate") throw new Error("Stable promotion evidence must be external to the immutable candidate artifact.");
  for (const id of ["devspace-official", "hermes-gpt", "hermes-agent"]) {
    const component = policy.components?.[id];
    if (!component || !/^[\w.-]+\/[\w.-]+$/.test(component.repository) || !/^[a-f0-9]{40}$/.test(component.revision))
      throw new Error(`Release component ${id} requires a repository and fixed revision.`);
    if (!/^\d+\.\d+\.\d+(?:-[\w.-]+)?$/.test(component.version)) throw new Error(`Invalid component version: ${id}`);
    if (id !== "devspace-official" && (!/^[\w./-]+$/.test(component.ref || "") || !/^[\w./-]+$/.test(component.updateBranch || ""))) throw new Error("Invalid component ref/update channel.");
  }
  if (!/^sha512-[A-Za-z0-9+/=]+$/.test(policy.components["devspace-official"].integrity)) throw new Error("Missing npm integrity.");
  if (!/^[a-f0-9]{64}$/.test(policy.components["hermes-gpt"].wheelSha256 || "")) throw new Error("Missing Hermes GPT wheel digest.");
  const minimumPython = policy.components["hermes-gpt"].minimumPythonVersion;
  if (minimumPython !== undefined && (typeof minimumPython !== "string" || !/^3\.\d+$/.test(minimumPython))) throw new Error("Invalid Hermes GPT minimum Python version.");
  return policy;
}

function checkHermesBundle(directory = __dirname) {
  const policy = readReleasePolicy(directory);
  const pin = policy.components["hermes-gpt"];
  for (const file of ["stack_hermes_wheel.py", "stack-hermes-ui-smoke.py", "stack-hermes-mcp-smoke.py"]) {
    const info = fs.statSync(path.join(directory, file), { throwIfNoEntry: false });
    if (!info?.isFile() || !info.size) throw new Error(`Missing Hermes GPT verifier: ${file}`);
  }
  const wheel = path.join(directory, "wheels", `hermes_gpt-${pin.version}-py3-none-any.whl`);
  if (createHash("sha256").update(fs.readFileSync(wheel)).digest("hex") !== pin.wheelSha256)
    throw new Error("Bundled Hermes GPT wheel digest mismatch.");
  return policy;
}

function installationTarget(id) {
  const pin = readReleasePolicy().components[id];
  if (!pin) throw new Error("Component has no release pin.");
  return { kind: id === "devspace-official" ? "npm" : "git", repository: pin.repository, branch: pin.updateBranch || "main", commit: pin.revision, version: pin.version, tag: pin.ref || null, integrity: pin.integrity || null };
}

if (require.main === module) {
  try {
    const policy = process.argv[2] === "--check-hermes-bundle" ? checkHermesBundle() : readReleasePolicy();
    process.stdout.write(JSON.stringify(policy));
  }
  catch (error) { console.error(error.message); process.exitCode = 1; }
}
module.exports = { readReleasePolicy, installationTarget, checkHermesBundle };
