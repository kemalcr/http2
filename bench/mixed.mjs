// Exercise many TLS connections on loopback, with two held streams each.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { connect } from "node:http2";
import { request } from "node:https";
import { setTimeout as sleep } from "node:timers/promises";
import { sampleProcess } from "./process.mjs";

const origin = "https://127.0.0.1:" + Number(process.argv.at(-1));
const tls = { ca: readFileSync(process.env.TLS_CERT), servername: "localhost" };
const rounds = Number(process.env.ROUNDS || 3);
const settleSeconds = Number(process.env.SETTLE_SECONDS || 0);
assert.ok(Number.isSafeInteger(rounds) && rounds > 0);
assert.ok(Number.isSafeInteger(settleSeconds) && settleSeconds >= 0);
const clients = [];
const started = performance.now();
let round = 0;

function report(phase, values) {
  const elapsed = Math.round((performance.now() - started) / 1000);
  console.log(JSON.stringify({ phase, round, elapsed, ...values }));
}

async function collect(finalGC = false) {
  const control = request(origin + (finalGC ? "/collect?gc=1" : "/collect"), {
    ...tls, agent: false, ALPNProtocols: ["http/1.1"], method: "POST"
  });
  control.end();
  const [response] = await once(control, "response");
  assert.equal(response.statusCode, 200);
  assert.equal(response.httpVersion, "1.1");
  let data = "";
  for await (const chunk of response) data += chunk;
  return JSON.parse(data);
}

async function snapshot(phase, count, handlers) {
  const finalGC = phase === "collected";
  let stats;
  for (let retry = 0; retry < 30; retry++) {
    stats = await collect(finalGC);
    if (stats.connections === count && stats.sessions === count && stats.handshakes === 0 &&
        stats.handlers === handlers && stats.admitted === handlers) break;
    await sleep(100);
  }
  assert.equal(stats.connections, count);
  assert.equal(stats.forcedGC, finalGC || process.env.FORCE_GC !== "0");
  assert.equal(Object.hasOwn(stats, "firstBatchAlive"), process.env.TRACK_SESSIONS === "1",
    "Inconsistent session tracking");
  assert.equal(stats.sessions, count);
  assert.equal(stats.handshakes, 0);
  assert.equal(stats.handlers, handlers);
  assert.equal(stats.admitted, handlers);
  // Let the one-shot HTTP/1.1 control socket close before checking FDs.
  await sleep(100);
  const processStats = await sampleProcess(false);
  report(phase, { ...stats, ...processStats });
  assert.equal(processStats.sockets, count + 1);
  if (count === 0) {
    // Three streams per session, three file/sibling pairs and one release.
    assert.equal(stats.closedStreams, round * (3 * 1000 + 3 * 2 + 1));
  }
  return processStats.descriptors - processStats.semaphores;
}

async function text(stream) {
  const [headers] = await once(stream, "response");
  assert.equal(headers[":status"], 200);
  return body(stream);
}

async function start(stream, expected) {
  const [headers] = await once(stream, "response");
  assert.equal(headers[":status"], 200);
  let data = "";
  while (data.length < expected.length) {
    const chunk = stream.read();
    if (chunk) data += chunk;
    else {
      assert.ok(!stream.readableEnded, "Unexpected end of held stream");
      await once(stream, "readable");
    }
  }
  assert.equal(data, expected);
}

async function body(stream) {
  let data = "";
  for await (const part of stream) data += part;
  return data;
}

async function open(id) {
  const session = connect(origin, tls);
  await once(session, "connect");
  assert.equal(session.alpnProtocol, "h2");
  const events = session.request({ ":path": "/events/" + id });
  const upload = session.request({ ":path": "/upload", ":method": "POST" });
  // Leave half the uploads without DATA, and half with a short prefix.
  if (id % 2) upload.write("prefix-");
  await Promise.all([start(events, "data: start-" + id + "\n\n"), start(upload, "ready-")]);
  assert.equal(await text(session.request({ ":path": "/check/" + id })), "ok-" + id);
  clients.push({ id, session, upload, events });
}

const block = Buffer.alloc(65536);
for (let i = 0; i < block.length; i++) block[i] = i % 251;
const expected = createHash("sha256");
for (let i = 0; i < 128; i++) expected.update(block);
const digest = expected.digest("hex");

async function transfer(count) {
  const { session } = clients[0];
  const file = session.request({ ":path": "/file" });
  const [fields] = await once(file, "response");
  assert.equal(fields[":status"], 200);
  assert.equal(fields["content-length"], String(128 * block.length));
  // Don't consume the file until the same session responds on another stream.
  await once(file, "readable");
  assert.equal(await text(session.request({ ":path": "/check/sibling" })), "ok-sibling");
  await snapshot("paused", count, count * 2 + 1);
  const actual = createHash("sha256");
  for await (const chunk of file) actual.update(chunk);
  assert.equal(actual.digest("hex"), digest);
}

async function finish({ id, session, upload, events }, released) {
  // Start reading before /release can finish the SSE response. The upload
  // stays open until the control stream acknowledges the release.
  const [last, result] = await Promise.all([body(events), released.then(() => {
    const response = body(upload);
    upload.end(String(id));
    return response;
  })]);
  assert.equal(last, "data: end-" + id + "\n\n");
  assert.equal(result, (id % 2 ? "prefix-" : "") + id);
  const closed = once(session, "close");
  session.close();
  await closed;
}

async function run(baseline) {
  for (const count of [100, 500, 1000]) {
    while (clients.length < count) {
      const offset = clients.length;
      await Promise.all(Array.from({ length: 20 }, (_, i) => open(offset + i)));
    }
    await transfer(count);
  }
  const release = clients[0].session.request({ ":method": "POST", ":path": "/release" });
  const released = text(release).then(data => assert.equal(data, "released"));
  const finished = clients.map(client => finish(client, released));
  release.end();
  await Promise.all(finished);
  assert.equal(await snapshot("drained", 0, 0), baseline, "Open descriptors after drain");
}

const deadline = setTimeout(() => { console.error("Mixed workload timed out"); process.exit(1); }, 90000);
deadline.unref();
await collect();
const baseline = await snapshot("baseline", 0, 0);
for (let i = 0; i < rounds; i++) {
  round = i + 1;
  // Give client ports in TIME_WAIT time to recycle across long runs.
  if (i > 0) await sleep(6000);
  deadline.refresh();
  try {
    await run(baseline);
  } finally {
    for (const { session } of clients) session.destroy();
    clients.length = 0;
  }
}

// Sample the idle process without control requests or forced collections.
for (let remaining = settleSeconds; remaining > 0; remaining -= 10) {
  deadline.refresh();
  await sleep(Math.min(10, remaining) * 1000);
  const stats = await sampleProcess(false);
  report("idle", stats);
  assert.equal(stats.sockets, 1);
  assert.equal(stats.descriptors - stats.semaphores, baseline);
}
if (settleSeconds > 0) assert.equal(await snapshot("settled", 0, 0), baseline);
if (process.env.FINAL_GC === "1") assert.equal(await snapshot("collected", 0, 0), baseline);
