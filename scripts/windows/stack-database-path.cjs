"use strict";
// Resolve paths through the installed runtime's public configuration/storage
// contract. Importing these modules must not open or migrate the database.
const fs = require("node:fs");
const path = require("node:path");
const { loadDevspaceModule } = require("./stack-node-build.cjs");

async function resolveDatabase(cli, installDir, managedProfile = false) {
  cli = path.resolve(cli);
  installDir = path.resolve(installDir);
  const cwd = process.cwd();
  try {
    process.chdir(path.dirname(cli));
    const { devspaceConfigDir, devspaceConfigPath } = await loadDevspaceModule(cli, "user-config");
    // The new launchers pin the candidate profile. Keep the independent identity check for an older installed runtime.
    const env = managedProfile ? { ...process.env, DEVSPACE_CONFIG_DIR: installDir } : process.env;
    const configDir = path.resolve(devspaceConfigDir(env));
    if (fs.realpathSync.native(configDir).toLowerCase() !== fs.realpathSync.native(installDir).toLowerCase())
      throw new Error("Runtime configuration directory differs from the managed installation.");
    // v1.1 migrates config.json during loadConfig, before the activation backup exists.
    if (path.relative(configDir, devspaceConfigPath(env)) !== "config.json" || fs.existsSync(path.join(configDir, "config.jsonc")))
      throw new Error("This runtime uses a configuration format the Tray cannot update or restore.");
    const { loadConfig } = await loadDevspaceModule(cli, "config");
    const { databasePath } = await loadDevspaceModule(cli, "db/client");
    const stateDir = loadConfig(env).stateDir;
    if (typeof stateDir !== "string" || !path.isAbsolute(stateDir)) throw new Error("Runtime did not return an absolute state directory.");
    const db = path.resolve(databasePath(stateDir));
    if (path.dirname(db).toLowerCase() !== path.resolve(stateDir).toLowerCase() || path.basename(db) !== "devspace.sqlite")
      throw new Error("Unsupported database layout; activation requires a compatible rollback contract.");
    return db;
  } finally { process.chdir(cwd); }
}

if (require.main === module) {
  resolveDatabase(process.argv[2], process.argv[3], process.argv[4] === "--managed-profile").then(value => process.stdout.write(JSON.stringify({ databasePath: value })))
    .catch(() => { console.error("Cannot verify the managed DevSpace config.json and database paths; update blocked before activation."); process.exitCode = 1; });
}
module.exports = { resolveDatabase };
