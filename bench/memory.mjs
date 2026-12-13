// Compare like-for-like samples from a completed mixed workload.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const rows = readFileSync(0, "utf8").trim().split("\n").map(line => JSON.parse(line));
assert.equal(rows[0].phase, "baseline");
assert.ok(["drained", "settled"].includes(rows.at(-1).phase), "Incomplete profile");
const rounds = rows.at(-1).round;
assert.ok(Number.isSafeInteger(rounds) && rounds > 0);
// Logs from before FORCE_GC was introduced always forced collection.
const forcedGC = rows[0].forcedGC ?? true;
assert.equal(typeof forcedGC, "boolean");
assert.ok(rows.every(row => row.phase === "idle" || (row.forcedGC ?? true) === forcedGC),
  "Inconsistent GC settings");

function median(samples, field) {
  const values = samples.map(row => row[field]).sort((a, b) => a - b);
  assert.ok(values.every(Number.isFinite), "Missing metric " + field);
  const mid = Math.floor(values.length / 2);
  return values.length % 2 ? values[mid] : (values[mid - 1] + values[mid]) / 2;
}

function summarize(samples) {
  const metrics = ["rssKiB", "heapUsedKiB", "heapSizeKiB", "heapFreeKiB", "unmappedKiB"];
  return Object.fromEntries(metrics.map(field => [field, median(samples, field)]));
}

// Keep the two windows disjoint for short runs with at least two rounds.
const windowSize = Math.min(5, Math.max(1, Math.floor(rounds / 2)));
for (const connections of [100, 500, 1000, 0]) {
  const phase = connections ? "paused" : "drained";
  const samples = rows.filter(row => row.phase === phase && row.connections === connections);
  assert.equal(samples.length, rounds, "Unexpected sample count at " + connections);
  assert.ok(samples.every((row, i) => row.round === i + 1), "Out-of-order rounds");
  const summary = {
    phase, connections, rounds, windowSize, forcedGC,
    firstMedian: summarize(samples.slice(0, windowSize)),
    lastMedian: summarize(samples.slice(-windowSize)),
    maxSampledRssKiB: samples.reduce((max, row) => Math.max(max, row.rssKiB), 0),
  };
  if (phase === "drained") {
    // Exclude warmup and the optional snapshot after the quiet period.
    const allocated = samples.at(-1).allocatedKiB - rows[0].allocatedKiB;
    assert.ok(Number.isSafeInteger(allocated) && allocated >= 0, "Invalid allocation counters");
    summary.meanAllocatedPerRoundKiB = Math.round(allocated / rounds);
  }
  console.log(JSON.stringify(summary));
}
if (rows.at(-1).phase === "settled") console.log(JSON.stringify(rows.at(-1)));
