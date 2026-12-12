import assert from "node:assert/strict";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { connect } from "node:http2";
import { Agent, get } from "node:https";

const port = Number(process.argv.at(-1));
const tls = { ca: readFileSync(process.env.TLS_CERT), servername: "localhost" };
const count = Number(process.env.REQUESTS || 2000);
const concurrency = Number(process.env.CONCURRENCY || 16);
assert.ok(Number.isInteger(count) && count > 0);
assert.ok(Number.isInteger(concurrency) && concurrency > 0 && concurrency <= 100);
const h1 = new Agent({ keepAlive: true, maxSockets: concurrency });
const h2 = connect(`https://127.0.0.1:${port}`, tls);
const connections = new Set();
const deadline = setTimeout(() => { console.error("Benchmark timed out"); process.exit(1); }, 180000);

async function request(protocol, id) {
  const path = `/work/${id}`;
  let res;
  if (protocol === "h2") {
    res = h2.request({ ":path": path });
    res.end();
    const [headers] = await once(res, "response");
    assert.equal(headers[":status"], 200);
  } else {
    const req = get({ ...tls, host: "127.0.0.1", port, path, agent: h1 });
    [res] = await once(req, "response");
    connections.add(res.socket);
    assert.equal(res.statusCode, 200);
  }
  let data = "";
  for await (const chunk of res) data += chunk;
  assert.equal(data, `result-${id}`);
}

async function measure(protocol) {
  await Promise.all(Array.from({length: concurrency}, (_, i) => request(protocol, i)));
  const latency = [];
  const start = performance.now();
  await Promise.all(Array.from({length: concurrency}, async (_, i) => {
    for (; i < count; i += concurrency) {
      const t = performance.now();
      await request(protocol, i);
      latency.push(performance.now() - t);
    }
  }));
  const elapsed = performance.now() - start;
  assert.equal(latency.length, count);
  latency.sort((a, b) => a - b);
  const q = p => latency[Math.ceil(count * p) - 1].toFixed(2);
  console.log({protocol, count, concurrency, sockets: protocol === "h2" ? 1 : connections.size,
    requestsPerSecond: Math.round(count * 1000 / elapsed), p50ms: q(.5), p95ms: q(.95), p99ms: q(.99)});
}

try {
  await once(h2, "connect");
  assert.equal(h2.alpnProtocol, "h2");
  await measure("http1");
  await measure("h2");
} finally {
  h1.destroy();
  h2.destroy();
  clearTimeout(deadline);
}
