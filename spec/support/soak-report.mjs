import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(new URL("../../bench/soak-report.mjs", import.meta.url));
const baseline = { phase: "baseline", elapsed: 0, requests: 0, uploads: 0, opened: 0,
  sockets: 1, descriptors: 8, semaphores: 0, rssKiB: 100 };
const first = { phase: "running", elapsed: 10, requests: 1, uploads: 0, opened: 2,
  interval: { get: { count: 1 }, connect: { count: 1 } }, rssKiB: 120 };
const second = { ...first, elapsed: 20, requests: 2, uploads: 1,
  interval: { upload: { count: 1 }, connect: { count: 1 } }, rssKiB: 140 };
const drained = { ...baseline, phase: "drained", elapsed: 21, requests: 2, uploads: 1, opened: 2,
  interval: {}, total: { get: { count: 1 }, upload: { count: 1 }, connect: { count: 2 } } };

function run(rows) {
  const input = rows.map(row => JSON.stringify(row)).join("\n");
  return spawnSync(process.execPath, [script], { input, encoding: "utf8" });
}

function report(...samples) {
  return run([baseline, ...samples, drained]);
}

const valid = report(first, second);
assert.equal(valid.status, 0, valid.stderr);
assert.equal(JSON.parse(valid.stdout).firstMedianRssKiB, 120);
assert.equal(report(second, first).status, 1);
assert.equal(report(first, { ...second, elapsed: 9 }).status, 1);
assert.equal(report({ ...first, requests: 0 }, second).status, 1);

const latency = { count: 1, p50ms: 0.02, p95ms: 1.2, p99ms: 2 };
const get = { ...first, interval: { ...first.interval, get: latency } };
const total = { ...drained, total: { ...drained.total, get: latency } };
const timed = run([baseline, get, second, total]);
assert.equal(timed.status, 0, timed.stderr);
assert.deepEqual(JSON.parse(timed.stdout).latency.get, latency);
for (const field of [{ p50ms: -1 }, { p95ms: null }, { p95ms: 3 }, { p99ms: "2" }, { p99ms: undefined }]) {
  const invalid = { ...latency, ...field };
  assert.equal(report({ ...first, interval: { ...first.interval, get: invalid } }, second).status, 1);
  assert.equal(run([baseline, first, second, { ...total, total: { ...total.total, get: invalid } }]).status, 1);
}
assert.equal(run([{ ...baseline, opened: 1 }, first, second, drained]).status, 1);
assert.equal(run([{ ...baseline, elapsed: 1 }, first, second, drained]).status, 1);
assert.equal(report({ ...first, interval: { ...first.interval, upload: {} } }, second).status, 1);
assert.equal(run([baseline, first, second, { ...drained, descriptors: 7, semaphores: -1 }]).status, 1);
assert.equal(run([baseline, first, second, { ...drained, opened: 3 }]).status, 1);
assert.equal(run([baseline, first, second, { ...drained, total: { ...drained.total, get: { count: 2 } } }]).status, 1);
const short = run([baseline, { ...drained, interval: drained.total }]);
assert.equal(short.status, 0, short.stderr);
assert.equal(JSON.parse(short.stdout).firstMedianRssKiB, null);
