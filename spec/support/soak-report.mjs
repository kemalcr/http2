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

function report(...samples) {
  const input = [baseline, ...samples, drained].map(row => JSON.stringify(row)).join("\n");
  return spawnSync(process.execPath, [script], { input, encoding: "utf8" });
}

const valid = report(first, second);
assert.equal(valid.status, 0, valid.stderr);
assert.equal(JSON.parse(valid.stdout).firstMedianRssKiB, 120);
assert.equal(report(second, first).status, 1);
assert.equal(report(first, { ...second, elapsed: 9 }).status, 1);
assert.equal(report({ ...first, requests: 0 }, second).status, 1);
