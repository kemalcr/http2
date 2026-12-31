// Keep the same TLS sessions open between two bursts of traffic.
import assert from "node:assert/strict";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { connect } from "node:http2";
import { request } from "node:https";
import { setTimeout as sleep } from "node:timers/promises";
import { sampleProcess } from "./process.mjs";

const origin = "https://127.0.0.1:" + Number(process.argv.at(-1));
const tls = { ca: readFileSync(process.env.TLS_CERT), servername: "localhost" };
const count = Number(process.env.H2_SESSIONS || 1000);
const seconds = Number(process.env.QUIET_SECONDS || 40);
const rounds = Number(process.env.RECOVERY_ROUNDS || 0);
assert.ok(Number.isInteger(rounds) && rounds >= 0 && rounds <= 1000);
assert.ok(Number.isInteger(count) && count > 0 && count <= 1000);
assert.ok(Number.isInteger(seconds) && seconds > 0 && seconds <= 50);
assert.equal(process.env.FORCE_GC, "0", "Set FORCE_GC=0 for the quiet intervals");
const clients = [];
const payload = "x".repeat(32768);
const start = performance.now();
let closed = 0;

async function sample(phase, force = false) {
  const control = request(origin + (force ? "/collect?gc=1" : "/collect"), {
    ...tls, agent: false, ALPNProtocols: ["http/1.1"], method: "POST",
  });
  control.end();
  const [response] = await once(control, "response");
  assert.equal(response.statusCode, 200);
  let data = "";
  for await (const chunk of response) data += chunk;
  const stats = JSON.parse(data);
  assert.equal(stats.forcedGC, force);
  assert.equal(stats.connections, clients.length);
  assert.equal(stats.sessions, clients.length);
  assert.equal(stats.handlers, 0);
  assert.equal(stats.admitted, 0);
  assert.equal(stats.handshakes, 0);
  assert.equal(stats.closedStreams, closed);
  const elapsed = Math.round(performance.now() - start);
  await sleep(100);
  const usage = await sampleProcess(false);
  assert.equal(usage.sockets, clients.length + 1);
  console.log(JSON.stringify({ phase, elapsed, ...stats, ...usage }));
  return usage.descriptors - usage.semaphores;
}

async function burst(upload = false) {
  for (let i = 0; i < count; i += 32) {
    await Promise.all(clients.slice(i, i + 32).map(async (session, j) => {
      const req = session.request(upload ? { ":method": "POST", ":path": "/upload" }
        : { ":path": "/check/" + (i + j) });
      if (upload) req.end(payload);
      const [headers] = await once(req, "response");
      assert.equal(headers[":status"], 200);
      let data = "";
      for await (const chunk of req) data += chunk;
      assert.equal(data, upload ? "ready-" + payload : "ok-" + (i + j));
      closed++;
    }));
  }
}

const deadline = setTimeout(() => {
  console.error("Quiet benchmark timed out");
  process.exit(1);
}, 80000 + (rounds || 2) * seconds * 1000);
try {
  const baseline = await sample("baseline", rounds === 0);
  for (let i = 0; i < count; i += 32) {
    await Promise.all(Array.from({ length: Math.min(32, count - i) }, async () => {
      const session = connect(origin, tls);
      clients.push(session);
      await once(session, "connect");
      assert.equal(session.alpnProtocol, "h2");
    }));
  }
  if (rounds) {
    // Let automatic GC run throughout recovery, then measure live storage
    // and verify that the same connections can grow their buffers again.
    for (let i = 0; i <= rounds; i++) {
      await burst(i === 0);
      await sample("burst-" + i);
      if (i < rounds) await sleep(seconds * 1000);
    }
    await sample("resumed", true);
    await burst(true);
    await sample("regrown", true);
  } else {
    for (const phase of ["get", "upload"]) {
      await burst(phase === "upload");
      await sample(phase, true);
      await sleep(seconds * 1000);
      await sample(phase + "-quiet");
    }
    await burst();
    await sample("resumed", true);
  }
  await Promise.all(clients.map(session => {
    const done = once(session, "close");
    session.close();
    return done;
  }));
  clients.length = 0;
  await sleep(250);
  assert.equal(await sample("drained", true), baseline);
} finally {
  for (const session of clients) session.destroy();
  clearTimeout(deadline);
}
