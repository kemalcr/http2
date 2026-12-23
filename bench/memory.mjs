// Compare like-for-like samples from a completed mixed workload.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const rows = readFileSync(0, "utf8").trim().split("\n").map(line => JSON.parse(line));
// Logs from before FORCE_GC was introduced always forced collection.
const forcedGC = rows[0].forcedGC ?? true;
assert.equal(typeof forcedGC, "boolean");
const metrics = ["rssKiB", "heapUsedKiB", "heapSizeKiB", "heapFreeKiB", "unmappedKiB"];
const groups = new Map([100, 500, 1000, 0].map(count => [count, []]));
let cursor = 0, lastAllocated = 0;
const tracked = Object.hasOwn(rows[0], "firstBatchAlive");
let lastAlive = null;

// The fixture tracks the same 1,000 sessions. A cleared weak reference stays clear.
function checkFirstBatch(row) {
  assert.equal(Object.hasOwn(row, "firstBatchAlive"), tracked, "Inconsistent session tracking");
  if (!tracked) return;
  const alive = row.firstBatchAlive;
  if (lastAlive === null) {
    assert.equal(alive, row.sessions === 1000 ? 1000 : null, "Invalid first session sample");
  } else {
    assert.ok(Number.isSafeInteger(alive) && alive >= 0 && alive <= lastAlive,
      "Invalid live session count");
  }
  lastAlive = alive;
}

// Check the full timeline before printing any summaries. A sample outside
// the median windows still affects peak RSS and allocation measurements.
function take(phase, round, connections) {
  const row = rows[cursor];
  assert.equal(row?.phase, phase, `Expected ${phase} on line ${cursor + 1}`);
  assert.equal(row.round, round, "Out-of-order rounds");
  assert.ok(Number.isSafeInteger(row.elapsed) && row.elapsed >= (rows[cursor - 1]?.elapsed ?? 0),
    "Out-of-order measurements");
  cursor++;
  assert.ok(Number.isSafeInteger(row.rssKiB) && row.rssKiB > 0, "Invalid RSS");
  assert.equal(row.sockets, connections + 1, "Unexpected socket count");
  assert.ok(Number.isSafeInteger(row.semaphores) && row.semaphores >= 0);
  assert.ok(Number.isSafeInteger(row.descriptors) && row.descriptors >= row.sockets + row.semaphores);
  if (!connections) {
    assert.equal(row.descriptors - row.semaphores, rows[0].descriptors - rows[0].semaphores,
      "Open descriptors after drain");
  }
  if (phase === "idle") return;

  if (phase === "collected") {
    assert.equal(row.forcedGC, true, "Missing final collection");
  } else {
    assert.equal(row.forcedGC ?? true, forcedGC, "Inconsistent GC settings");
  }
  assert.equal(row.connections, connections);
  assert.equal(row.sessions, connections);
  checkFirstBatch(row);
  assert.equal(row.handshakes, 0);
  assert.equal(row.handlers, connections ? connections * 2 + 1 : 0);
  assert.equal(row.admitted, row.handlers);
  if (!connections) assert.equal(row.closedStreams, round * 3007, "Incomplete stream drain");
  for (const key of metrics) {
    assert.ok(Number.isSafeInteger(row[key]) && row[key] >= 0, "Invalid metric " + key);
  }
  assert.ok(Number.isSafeInteger(row.allocatedKiB) && row.allocatedKiB >= lastAllocated,
    "Invalid allocation counters");
  lastAllocated = row.allocatedKiB;
  return row;
}

take("baseline", 0, 0);
let rounds = 0;
while (rows[cursor]?.phase === "paused") {
  rounds++;
  for (const [connections, samples] of groups) {
    samples.push(take(connections ? "paused" : "drained", rounds, connections));
  }
}
assert.ok(rounds > 0, "Missing workload rounds");
const finalSamples = [];
if (rows[cursor]?.phase === "idle" || rows[cursor]?.phase === "settled") {
  while (rows[cursor]?.phase === "idle") take("idle", rounds, 0);
  finalSamples.push(take("settled", rounds, 0));
}
if (rows[cursor]?.phase === "collected") finalSamples.push(take("collected", rounds, 0));
assert.equal(cursor, rows.length, "Unexpected samples after settlement");

function median(samples, field) {
  const values = samples.map(row => row[field]).sort((a, b) => a - b);
  const mid = Math.floor(values.length / 2);
  return values.length % 2 ? values[mid] : (values[mid - 1] + values[mid]) / 2;
}

function summarize(samples) {
  return Object.fromEntries(metrics.map(field => [field, median(samples, field)]));
}

// Keep the two windows disjoint for short runs with at least two rounds.
const windowSize = Math.min(5, Math.max(1, Math.floor(rounds / 2)));
for (const [connections, samples] of groups) {
  const phase = connections ? "paused" : "drained";
  const summary = {
    phase, connections, rounds, windowSize, forcedGC,
    firstMedian: summarize(samples.slice(0, windowSize)),
    lastMedian: summarize(samples.slice(-windowSize)),
    maxSampledRssKiB: samples.reduce((max, row) => Math.max(max, row.rssKiB), 0),
  };
  if (phase === "drained") {
    // Exclude warmup and the optional snapshot after the quiet period.
    const allocated = samples.at(-1).allocatedKiB - rows[0].allocatedKiB;
    summary.meanAllocatedPerRoundKiB = Math.round(allocated / rounds);
    if (tracked) {
      summary.firstBatch = {
        firstDrainAlive: samples[0].firstBatchAlive,
        lastDrainAlive: samples.at(-1).firstBatchAlive,
        firstZeroDrain: samples.find(row => row.firstBatchAlive === 0)?.round ?? null,
      };
    }
  }
  console.log(JSON.stringify(summary));
}
for (const row of finalSamples) console.log(JSON.stringify(row));
