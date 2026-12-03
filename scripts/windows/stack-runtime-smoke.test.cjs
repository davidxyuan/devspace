"use strict";
const assert = require("node:assert/strict");
const crypto = require("node:crypto");
const net = require("node:net");
const { once } = require("node:events");
const { test } = require("node:test");
const path = require("node:path");

test("candidate startup retries an occupied port in the dynamic port range", async t => {
  const busy = net.createServer();
  busy.listen(0, "127.0.0.1");
  await once(busy, "listening");
  t.after(() => new Promise(resolve => busy.close(resolve)));
  const randomInt = crypto.randomInt;
  let calls = 0;
  t.mock.method(crypto, "randomInt", (min, max) => {
    assert.deepEqual([min, max], [49152, 65536]);
    return ++calls === 1 ? busy.address().port : randomInt(min, max);
  });
  const { smoke } = require("./stack-runtime-smoke.cjs");
  assert.ok((await smoke(path.resolve(__dirname, "../.."))).success);
  assert.ok(calls >= 2);
});
