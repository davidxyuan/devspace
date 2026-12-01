"use strict";

const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const crypto = require("node:crypto");
const { pathToFileURL } = require("node:url");

function readSettings(file) {
  const bytes = fs.readFileSync(file);
  const errors = [];
  const data = require("jsonc-parser").parse(bytes.toString("utf8"), errors, { allowTrailingComma: true });
  if (errors.length || data?.configVersion !== 1) throw new Error("Invalid or unsupported DevSpace config.jsonc.");
  for (const group of ["server", "workspaces", "skills", "subagents"]) {
    if (group in data && (!data[group] || typeof data[group] !== "object" || Array.isArray(data[group]))) {
      throw new Error("Invalid DevSpace settings group: " + group);
    }
  }
  const { port = 7676, publicBaseUrl = null } = data.server ?? {};
  if (!Number.isInteger(port) || port < 1 || port > 65535 ||
      (publicBaseUrl !== null && (typeof publicBaseUrl !== "string" || !URL.canParse(publicBaseUrl)))) {
    throw new Error("Invalid DevSpace server settings.");
  }
  const { allowedRoots = [] } = data.workspaces ?? {};
  if (!Array.isArray(allowedRoots) || !allowedRoots.every(root => typeof root === "string" && root.trim())) {
    throw new Error("Invalid DevSpace workspace roots.");
  }
  for (const group of [data.skills, data.subagents]) {
    if (group && Object.hasOwn(group, "enabled") && typeof group.enabled !== "boolean") {
      throw new Error("Invalid DevSpace capability switch.");
    }
  }
  return { allowedRoots, publicBaseUrl, port, skillsEnabled: data.skills?.enabled ?? null,
    subagentsEnabled: data.subagents?.enabled ?? null,
    sha256: crypto.createHash("sha256").update(bytes).digest("hex") };
}

async function settingsApi(cli) {
  const entry = fs.realpathSync(cli);
  let root = path.dirname(entry);
  while (!fs.existsSync(path.join(root, "package.json"))) {
    const parent = path.dirname(root);
    if (parent === root) throw new Error("Cannot identify the installed DevSpace package.");
    root = parent;
  }
  const launcher = require("./stack-node-build.cjs").devspaceEntrypoint(root);
  if (entry !== fs.realpathSync(launcher) && entry !== path.join(root, "dist", "cli.js")) {
    throw new Error("Unexpected DevSpace package entrypoint.");
  }
  if (entry === path.join(root, "bin", "devspace.js") && fs.existsSync(path.join(root, "src", "cli.ts"))) {
    const requireRuntime = require("node:module").createRequire(entry);
    const { tsImport } = requireRuntime("tsx/esm/api");
    return tsImport(pathToFileURL(path.join(root, "src", "user-config.ts")).href, pathToFileURL(entry).href);
  }
  return import(pathToFileURL(path.join(root, "dist", "user-config.js")).href);
}

async function prepare(file, cli, request) {
  const api = await settingsApi(cli);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "devspace-setup-jsonc-"));
  const staged = path.join(dir, "config.jsonc");
  try {
    const env = { ...process.env, DEVSPACE_CONFIG_DIR: dir };
    if (api.devspaceConfigPath(env) !== staged || typeof api.setDevspaceConfigValues !== "function") {
      throw new Error("The selected DevSpace runtime cannot manage config.jsonc.");
    }
    const fresh = request.sha256 === null;
    if (fresh) {
      if (fs.existsSync(file)) throw new Error("DevSpace settings appeared during setup.");
      api.writeDevspaceConfig(api.loadDevspaceFiles(env).config, env);
    } else {
      fs.copyFileSync(file, staged);
      if (readSettings(staged).sha256 !== request.sha256) throw new Error("DevSpace settings changed during setup.");
    }
    const settings = api.loadDevspaceFiles(env).config;
    const stored = readSettings(staged);
    const edits = [];
    for (const [group, key, input = key] of [["server", "port"], ["server", "publicBaseUrl"],
      ["workspaces", "allowedRoots"], ["skills", "enabled", "skillsEnabled"], ["subagents", "enabled", "subagentsEnabled"]]) {
      if (!Object.hasOwn(request, input)) continue;
      if (key === "enabled" && typeof request[input] !== "boolean") throw new Error("Expected a boolean capability switch.");
      if (group === "subagents" && !settings.subagents) {
        // Seed only the providers supported by the legacy managed switch. Keep any existing list, including an empty one.
        const providers = ["codex", "claude", "opencode", "pi", "cursor", "copilot", "grok"];
        edits.push({ path: [group, "providers"], value: providers.map(id => ({ id, enabled: true })) });
      }
      if ((key === "enabled" && stored[input] === null) || JSON.stringify(request[input]) !== JSON.stringify(settings[group]?.[key])) {
        edits.push({ path: [group, key], value: request[input] });
      }
    }
    if (!edits.length && !fresh) return { changed: false };
    if (edits.length) api.setDevspaceConfigValues(edits, env);
    const updated = api.loadDevspaceFiles(env).config;
    for (const { path: [group, key], value } of edits) {
      if (JSON.stringify(updated[group][key]) !== JSON.stringify(value)) throw new Error("DevSpace did not confirm the edited setting.");
    }
    return { changed: true, bytes: fs.readFileSync(staged).toString("base64") };
  } finally {
    fs.rmSync(staged, { force: true });
    fs.rmdirSync(dir);
  }
}

if (require.main === module) {
  const [mode, file, cli] = process.argv.slice(2);
  (async () => {
    if (mode === "read") return readSettings(file);
    if (mode === "format") {
      const api = await settingsApi(cli);
      const configPath = api.devspaceConfigPath({ DEVSPACE_CONFIG_DIR: path.resolve(file) });
      const name = path.relative(path.resolve(file), configPath);
      if (!["config.json", "config.jsonc"].includes(name)) throw new Error("Unrecognized runtime settings path.");
      return name;
    }
    if (mode === "prepare") return prepare(file, cli, JSON.parse(fs.readFileSync(0, "utf8")));
    throw new Error("Unknown DevSpace settings operation.");
  })().then(result => process.stdout.write(JSON.stringify(result))).catch(error => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
module.exports = { readSettings, prepare };
