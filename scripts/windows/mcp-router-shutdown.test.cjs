const assert = require("node:assert/strict");
const { spawn } = require("node:child_process");
const { once } = require("node:events");
const fs = require("node:fs");
const http = require("node:http");
const net = require("node:net");
const os = require("node:os");
const path = require("node:path");

async function run() {
  if (process.platform !== "win32") return console.log("SKIP Windows Router IPC");
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "router-stop-"));
  const configPath = path.join(dir, "devspace-watchdog.config.json");
  const backend = http.createServer((req, res) => {
    if (req.url !== "/stream") return res.end("backend");
    res.write("still ");
    backend.once("release", () => res.end("running"));
  });
  const reservation = net.createServer();
  const timeout = AbortSignal.timeout(15000);
  let child;
  try {
    for (const server of [backend, reservation]) {
      server.listen(0, "127.0.0.1");
      await once(server, "listening", {signal: timeout});
    }
    const port = reservation.address().port;
    await new Promise(resolve => reservation.close(resolve));
    const config = {stateDir:dir, machineSlug:"shutdown-test", routerPort:port, port:backend.address().port};
    fs.writeFileSync(configPath, JSON.stringify(config));
    const control = path.join(dir, "router-control");
    fs.mkdirSync(control);
    child = spawn(process.execPath, [path.join(__dirname, "mcp-router.cjs"), configPath, "--managed-shutdown"],
      {windowsHide:true, stdio:["ignore", "pipe", "inherit"]});
    const exited = once(child, "exit");
    assert.match(String((await once(child.stdout, "data", {signal:timeout}))[0]), /listening/);
    const get = url => fetch("http://127.0.0.1:" + port + url, {signal: timeout});
    const status = async () => (await (await get("/__router/status")).json()).connections;
    const id = (await status()).shutdownId;
    assert.match(id || "", /^[a-f0-9]{32}$/, "missing cooperative shutdown capability");
    const send = async (time, action) => {
      const request = path.join(control, "stop-" + id + "-" + time + "-" + "a".repeat(32));
      fs.mkdirSync(request);
      for (let i = 0; i < 100 && !fs.existsSync(request + action); i++) await new Promise(resolve => setTimeout(resolve, 20));
      assert.ok(fs.existsSync(request + action), "expected " + action);
    };
    assert.equal(await (await get("/__router/stop")).text(), "backend", "HTTP must not control shutdown");
    await send(Date.now() - 30000, ".refused");
    const stream = await get("/stream");
    assert.equal((await status()).activeRequests, 1);
    await send(Date.now(), ".refused");
    assert.equal((await status()).activeRequests, 1);
    backend.emit("release");
    assert.equal(await stream.text(), "still running");
    assert.equal(await (await get("/last")).text(), "backend");
    await send(Date.now(), ".accepted");
    const [code, signal] = await Promise.race([exited, once(timeout, "abort").then(() => {throw Error("exit timeout");})]);
    assert.deepEqual([code, signal], [0, null]);
    const usage = JSON.parse(fs.readFileSync(path.join(dir, "router-request-usage.json"), "utf8"));
    assert.equal(usage.buckets.reduce((n, item) => n + item.counts.localOrUnknown, 0), 3);
    reservation.listen(port, "127.0.0.1");
    await once(reservation, "listening", {signal:timeout});
    console.log("PASS Router ignored stale and busy requests, finished the stream, saved usage and released its port with exit 0.");
  } finally {
    if (child && child.exitCode === null && child.signalCode === null) {
      const close = once(child, "close");
      child.kill();
      await close;
    }
    reservation.close();
    backend.closeAllConnections();
    backend.close();
    fs.rmSync(dir, {recursive:true, force:true});
  }
}
run().catch(error => { console.error(error); process.exitCode = 1; });
