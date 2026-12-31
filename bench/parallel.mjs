// One Node thread per TLS session so a single event loop need not drive
// the entire GET workload. Use bench/client.mjs for protocol comparisons.
import assert from "node:assert/strict";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { connect } from "node:http2";
import { get } from "node:https";
import { isMainThread, parentPort, Worker, workerData } from "node:worker_threads";

const sessions = Number(process.env.H2_SESSIONS || 4);
const concurrency = Number(process.env.CONCURRENCY || 64);
const count = Number(process.env.REQUESTS || 200000);
const trials = Number(process.env.TRIALS || 1);
assert.ok(Number.isInteger(sessions) && sessions >= 1 && sessions <= 16);
assert.ok(Number.isInteger(concurrency) && concurrency >= sessions && concurrency <= 100 * sessions);
assert.ok(Number.isSafeInteger(count) && count >= concurrency);
assert.ok(concurrency % sessions === 0 && count % sessions === 0, "Divide requests and concurrency evenly among sessions");
assert.ok(Number.isSafeInteger(trials) && trials > 0);
const perSession = count / sessions;
const port = Number(process.argv.at(-1));
const tls = { ca: readFileSync(process.env.TLS_CERT), servername: "localhost" };

async function snapshot() {
  const [res] = await once(get({ ...tls, host: "127.0.0.1", port, path: "/metrics" }), "response");
  assert.equal(res.statusCode, 200);
  let data = "";
  for await (const part of res) data += part;
  return JSON.parse(data);
}

async function runClient() {
  const session = connect("https://127.0.0.1:" + port, tls);
  const { index, samples } = workerData;
  const width = concurrency / sessions;
  const base = index * samples.length;
  async function lane(i, limit) {
    for (; i < limit; i += width) {
      const id = base + i;
      const start = performance.now();
      const stream = session.request({ ":path": "/work/" + id });
      const [headers] = await once(stream, "response");
      assert.equal(headers[":status"], 200);
      let body = "";
      for await (const chunk of stream) body += chunk;
      assert.equal(stream.rstCode, 0);
      assert.equal(body, "result-" + id);
      samples[i] = performance.now() - start;
    }
  }
  try {
    await once(session, "connect");
    assert.equal(session.alpnProtocol, "h2");
    for (let i = 0; i < trials; i++) {
      await Promise.all(Array.from({ length: width }, (_, j) => lane(j, Math.min(1024, samples.length))));
      parentPort.postMessage("ready");
      await once(parentPort, "message");
      await Promise.all(Array.from({ length: width }, (_, j) => lane(j, samples.length)));
      parentPort.postMessage("done");
      await once(parentPort, "message");
    }
  } finally {
    session.close();
  }
}

async function measure() {
  const latency = new Float64Array(new SharedArrayBuffer(count * Float64Array.BYTES_PER_ELEMENT));
  const workers = [];
  const deadline = setTimeout(() => { console.error("Benchmark timed out"); process.exit(1); }, 180000);
  try {
    for (let index = 0; index < sessions; index++) {
      const samples = latency.subarray(index * perSession, (index + 1) * perSession);
      workers.push(new Worker(new URL(import.meta.url), { argv: [String(port)], workerData: { index, samples } }));
    }
    const wait = phase => Promise.all(workers.map(async worker => {
      const [message] = await once(worker, "message");
      assert.equal(message, phase);
    }));
    for (let trial = 1; trial <= trials; trial++) {
      await wait("ready");
      const before = await snapshot();
      const done = wait("done");
      const start = performance.now();
      for (const worker of workers) worker.postMessage("start");
      await done;
      const elapsed = performance.now() - start;
      const after = await snapshot();
      // All lanes are parked. Each trial overwrites every sample.
      latency.sort();
      const q = p => Number(latency[Math.ceil(count * p) - 1].toFixed(3));
      console.log(JSON.stringify({ trial, count, sessions, concurrency,
        requestsPerSecond: Math.round(1000 * count / elapsed), p50ms: q(.5), p95ms: q(.95), p99ms: q(.99),
        cpuUsPerRequest: Number(((after.cpuSeconds - before.cpuSeconds) * 1e6 / count).toFixed(2)),
        allocatedBytesPerRequest: Math.round((after.allocatedBytes - before.allocatedBytes) / count) }));
      if (trial === trials) {
        await Promise.all(workers.map(async worker => {
          worker.postMessage("stop");
          const [code] = await once(worker, "exit");
          assert.equal(code, 0);
        }));
      } else {
        for (const worker of workers) worker.postMessage("next");
      }
    }
  } finally {
    clearTimeout(deadline);
    await Promise.all(workers.filter(worker => worker.threadId !== -1).map(worker => worker.terminate()));
  }
}

if (isMainThread) await measure();
else await runClient();
