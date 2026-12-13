// Keep sessions open while other clients repeatedly connect and disconnect.
// Measure only the server process. Never send traffic outside loopback.
import assert from "node:assert/strict";
import { sampleProcess } from "./process.mjs";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { connect } from "node:http2";
import { createHistogram } from "node:perf_hooks";
import { setTimeout as sleep } from "node:timers/promises";

const origin = `https://127.0.0.1:${Number(process.argv.at(-1))}`;
const tls = { ca: readFileSync(process.env.TLS_CERT), servername: "localhost" };
const seconds = Number(process.env.DURATION || 300);
const sessions = Number(process.env.H2_SESSIONS || 2);
const rssLimit = Number(process.env.SOAK_RSS_LIMIT_MIB ?? 0);
assert.ok(Number.isSafeInteger(rssLimit) && rssLimit >= 0);
assert.ok(Number.isSafeInteger(seconds) && seconds >= 5);
assert.ok(Number.isSafeInteger(sessions) && sessions > 0);
let start, end;
const deadline = setTimeout(() => { console.error("Soak test timed out"); process.exit(1); }, seconds * 1000 + 20000);
const upload = Buffer.alloc(131073);
for (let i = 0; i < upload.length; i++) upload[i] = i & 255;
let requests = 0, uploads = 0, opened = 0;

function histograms() {
  return { get: createHistogram(), upload: createHistogram(), connect: createHistogram() };
}

const total = histograms();
const interval = histograms();

function record(kind, began) {
  if (start === undefined) return; // Warmup
  const micros = Math.max(1, Math.round((performance.now() - began) * 1000));
  total[kind].record(micros);
  interval[kind].record(micros);
}

function latency(histograms) {
  const result = {};
  for (const [kind, h] of Object.entries(histograms)) {
    if (h.count) {
      result[kind] = { count: h.count, p50ms: h.percentile(50) / 1000,
        p95ms: h.percentile(95) / 1000, p99ms: h.percentile(99) / 1000 };
    }
    h.reset();
  }
  return result;
}

async function sample(phase) {
  const { descriptors, sockets, semaphores, rssKiB } = await sampleProcess(phase === "running");
  const elapsed = phase === "baseline" ? 0 : Math.round((performance.now() - start) / 1000);
  const row = { phase, elapsed, requests, uploads, opened, descriptors, sockets, semaphores, rssKiB };
  if (phase !== "baseline") row.interval = latency(interval);
  if (phase === "drained") row.total = latency(total);
  console.log(JSON.stringify(row));
  if (rssLimit > 0) assert.ok(rssKiB <= rssLimit * 1024, "Server exceeded the sampled RSS limit");
  return { sockets, descriptors: descriptors - semaphores };
}

async function monitor() {
  for (let offset = 10000; offset < seconds * 1000; offset += 10000) {
    await sleep(Math.max(0, start + offset - performance.now()));
    await sample("running");
  }
}

async function exchange(session, id, copy) {
  const began = performance.now();
  const stream = session.request(copy ? { ":path": "/copy", ":method": "POST" } : { ":path": `/work/${id}` });
  stream.end(copy ? upload : undefined);
  const [headers] = await once(stream, "response");
  assert.equal(headers[":status"], 200);
  const parts = [];
  for await (const part of stream) parts.push(part);
  record(copy ? "upload" : "get", began);
  const expected = copy ? upload : Buffer.from(`result-${id}`);
  assert.ok(Buffer.concat(parts).equals(expected), `Body mismatch for ${id}`);
  if (copy) uploads++;
  requests++;
}

async function client(persistent) {
  const began = performance.now();
  const session = connect(origin, tls);
  const id = ++opened;
  try {
    await once(session, "connect");
    record("connect", began);
    assert.equal(session.alpnProtocol, "h2");
    let batch = 0;
    do {
      await Promise.all(Array.from({ length: 8 }, (_, i) =>
        exchange(session, `${id}-${batch}-${i}`, i === 0 && batch % 10 === 0)));
      batch++;
      if (persistent) await sleep(10);
    } while (persistent && performance.now() < end);
    const closed = once(session, "close");
    session.close();
    await closed;
  } finally {
    session.destroy();
  }
}

async function rotate() {
  while (performance.now() < end) {
    await client(false);
    await sleep(100);
  }
}

try {
  // Exercise concurrent handshakes and the same request mix before sampling.
  await Promise.all([client(false), client(false), client(false)]);
  await sleep(500);
  requests = uploads = opened = 0;
  const before = await sample("baseline");
  start = performance.now();
  end = start + seconds * 1000;
  await Promise.all([monitor(), rotate(), ...Array.from({ length: sessions }, () => client(true))]);
  await sleep(500);
  assert.equal(total.get.count, requests - uploads);
  assert.equal(total.upload.count, uploads);
  assert.equal(total.connect.count, opened);
  const after = await sample("drained");
  assert.deepEqual(after, before, "Server descriptor count did not return to baseline");
  assert.ok(requests > 8 && uploads > 1 && opened > sessions + 1);
} finally {
  clearTimeout(deadline);
}
