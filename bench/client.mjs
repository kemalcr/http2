import assert from "node:assert/strict";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { connect } from "node:http2";
import { Agent, request as https } from "node:https";

const port = Number(process.argv.at(-1));
const tls = { ca: readFileSync(process.env.TLS_CERT), servername: "localhost" };
const count = Number(process.env.REQUESTS || 2000);
const concurrency = Number(process.env.CONCURRENCY || 16);
const sessions = Number(process.env.H2_SESSIONS || 1);
const trials = Number(process.env.TRIALS || 1);
const h2Only = process.env.H2_ONLY === "1";
const resources = process.env.RESOURCES === "1";
const echoBytes = Number(process.env.ECHO_BYTES || 0);
const uploadBytes = Number(process.env.UPLOAD_BYTES || 0);
const responseBytes = Number(process.env.RESPONSE_BYTES || 0);
assert.ok(Number.isSafeInteger(responseBytes) && responseBytes >= 0);
assert.ok(Number.isSafeInteger(uploadBytes) && uploadBytes >= 0);
assert.ok([uploadBytes, echoBytes, responseBytes].filter(Boolean).length <= 1,
  "Choose one of UPLOAD_BYTES, ECHO_BYTES or RESPONSE_BYTES");
const download = responseBytes ? Buffer.alloc(responseBytes) : undefined;
if (download) {
  for (let i = 0; i < download.length; i++) download[i] = i % 251;
}
assert.ok(Number.isSafeInteger(echoBytes) && echoBytes >= 0);
assert.ok(Number.isSafeInteger(count) && count >= concurrency);
assert.ok(Number.isInteger(trials) && trials > 0);
assert.ok(Number.isInteger(sessions) && sessions > 0 && sessions <= concurrency);
assert.ok(Number.isInteger(concurrency) && concurrency > 0 && concurrency <= 100 * sessions);
const h1 = new Agent({ keepAlive: true, maxSockets: concurrency });
const h2 = Array.from({ length: sessions }, () => connect(`https://127.0.0.1:${port}`, tls));
const connections = new Set();
const deadline = setTimeout(() => { console.error("Benchmark timed out"); process.exit(1); }, 180000);

async function request(protocol, id, worker) {
  const path = uploadBytes ? "/upload" : echoBytes ? "/copy" : download ? "/download" : `/work/${id}`;
  const method = uploadBytes || echoBytes ? "POST" : "GET";
  const size = uploadBytes || echoBytes;
  const body = size ? Buffer.alloc(size, id & 255) : undefined;
  let res;
  if (protocol === "h2") {
    res = h2[worker % sessions].request({ ":path": path, ":method": method });
    res.end(body);
    const [headers] = await once(res, "response");
    assert.equal(headers[":status"], 200);
  } else {
    const req = https({ ...tls, host: "127.0.0.1", port, path, method, agent: h1 });
    req.end(body);
    [res] = await once(req, "response");
    connections.add(res.socket);
    assert.equal(res.statusCode, 200);
  }
  const expected = echoBytes ? body : download;
  if (expected) {
    let received = 0;
    for await (const chunk of res) {
      assert.ok(chunk.equals(expected.subarray(received, received + chunk.length)));
      received += chunk.length;
    }
    assert.equal(received, expected.length);
    return;
  }
  let data = "";
  for await (const chunk of res) data += chunk;
  assert.equal(data, uploadBytes ? String(uploadBytes) : `result-${id}`);
}

async function snapshot() {
  const req = https({ ...tls, host: "127.0.0.1", port, path: "/metrics" });
  req.end();
  const [res] = await once(req, "response");
  assert.equal(res.statusCode, 200);
  let data = "";
  for await (const chunk of res) data += chunk;
  return JSON.parse(data);
}

async function measure(protocol, trial) {
  connections.clear();
  await Promise.all(Array.from({length: concurrency}, (_, i) => request(protocol, i, i)));
  const before = resources && await snapshot();
  const latency = [];
  const start = performance.now();
  await Promise.all(Array.from({length: concurrency}, async (_, worker) => {
    for (let i = worker; i < count; i += concurrency) {
      const t = performance.now();
      await request(protocol, i, worker);
      latency.push(performance.now() - t);
    }
  }));
  const elapsed = performance.now() - start;
  const metrics = {};
  if (before) {
    const after = await snapshot();
    metrics.cpuUsPerRequest = Number(((after.cpuSeconds - before.cpuSeconds) * 1e6 / count).toFixed(2));
    metrics.allocatedBytesPerRequest = Math.round((after.allocatedBytes - before.allocatedBytes) / count);
  }
  assert.equal(latency.length, count);
  latency.sort((a, b) => a - b);
  const q = p => Number(latency[Math.ceil(count * p) - 1].toFixed(2));
  console.log(JSON.stringify({protocol, trial, count, concurrency, echoBytes, uploadBytes, responseBytes, sockets: protocol === "h2" ? sessions : connections.size,
    requestsPerSecond: Math.round(count * 1000 / elapsed), p50ms: q(.5), p95ms: q(.95), p99ms: q(.99), ...metrics}));
}

try {
  await Promise.all(h2.map(session => once(session, "connect")));
  for (const session of h2) assert.equal(session.alpnProtocol, "h2");
  for (let trial = 1; trial <= trials; trial++) {
    if (!h2Only) await measure("http1", trial);
    await measure("h2", trial);
  }
} finally {
  h1.destroy();
  for (const session of h2) session.destroy();
  clearTimeout(deadline);
}
