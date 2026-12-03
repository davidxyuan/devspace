"use strict";
// Resolve paths through the installed runtime's public configuration/storage
// contract. Importing these modules must not open or migrate the database.
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { loadDevspaceModule } = require("./stack-node-build.cjs");

async function resolveDatabase(cli, installDir, managedProfile = false, requireRoots = false) {
  cli = path.resolve(cli);
  installDir = path.resolve(installDir);
  const cwd = process.cwd();
  let preview;
  try {
    process.chdir(path.dirname(cli));
    const settings = await loadDevspaceModule(cli, "user-config");
    // The new launchers pin the candidate profile. Keep the independent identity check for an older installed runtime.
    let env = managedProfile ? { ...process.env, DEVSPACE_CONFIG_DIR: installDir } : process.env;
    const configDir = path.resolve(settings.devspaceConfigDir(env));
    if (fs.realpathSync.native(configDir).toLowerCase() !== fs.realpathSync.native(installDir).toLowerCase())
      throw new Error("Runtime configuration directory differs from the managed installation.");
    const jsonc = fs.existsSync(path.join(configDir, "config.jsonc"));
    const name = jsonc ? "config.jsonc" : "config.json";
    if (path.relative(configDir, settings.devspaceConfigPath(env)) !== name)
      throw new Error("Changing DevSpace settings format requires a separate migration.");
    if (jsonc) {
      // A v1.1 read may migrate a legacy file. Give the probe only the active JSONC and no user credentials.
      preview = fs.mkdtempSync(path.join(os.tmpdir(), "devspace-storage-"));
      env = { ...env, DEVSPACE_CONFIG_DIR: preview };
      const staged = path.join(preview, name);
      if (settings.devspaceConfigPath(env) !== staged) throw new Error("Runtime cannot use an isolated profile.");
      fs.copyFileSync(path.join(configDir, name), staged);
    }
    if (requireRoots) {
      const stored = settings.loadDevspaceFiles(env).config;
      const raw = jsonc ? stored.workspaces?.allowedRoots : stored.allowedRoots;
      const roots = typeof raw === "string" && !jsonc ? raw.split(",") : raw;
      if (!Array.isArray(roots) || !roots.every(root => typeof root === "string") || !roots.some(root => root.trim()))
        throw new Error("Configure DevSpace allowed workspaces before installing.");
    }
    const runtime = await loadDevspaceModule(cli, "config");
    const { databasePath } = await loadDevspaceModule(cli, "db/client");
    const stateDir = (jsonc ? runtime.loadAgentConfig(env) : runtime.loadConfig(env)).stateDir;
    if (typeof stateDir !== "string" || !path.isAbsolute(stateDir)) throw new Error("Runtime did not return an absolute state directory.");
    if (preview && (stateDir.toLowerCase() === preview.toLowerCase() || stateDir.toLowerCase().startsWith(preview.toLowerCase() + path.sep)))
      throw new Error("The database location depends on the temporary profile.");
    const db = path.resolve(databasePath(stateDir));
    if (path.dirname(db).toLowerCase() !== path.resolve(stateDir).toLowerCase() || path.basename(db) !== "devspace.sqlite")
      throw new Error("Unsupported database layout; activation requires a compatible rollback contract.");
    return db;
  } finally {
    process.chdir(cwd);
    if (preview) fs.rmSync(preview, { recursive: true, force: true });
  }
}

if (require.main === module) {
  resolveDatabase(process.argv[2], process.argv[3], process.argv[4] === "--managed-profile", process.argv[5] === "install")
    .then(value => process.stdout.write(JSON.stringify({ databasePath: value })))
    .catch(() => { console.error("Cannot verify DevSpace settings format, configured workspaces or database location before activation."); process.exitCode = 1; });
}
module.exports = { resolveDatabase };
