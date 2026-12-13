// Summarize a completed soak without averaging percentiles across intervals.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const rows = readFileSync(0, "utf8").trim().split("\n").map(line => JSON.parse(line));
const initial = rows[0], final = rows.at(-1);
assert.equal(initial.phase, "baseline");
assert.equal(final.phase, "drained", "Missing final sample");
assert.equal(initial.sockets, 1);
assert.equal(final.sockets, initial.sockets);
assert.equal(final.descriptors - final.semaphores, initial.descriptors - initial.semaphores);
assert.equal(final.total.get.count + final.total.upload.count, final.requests);
assert.equal(final.total.upload.count, final.uploads);
assert.equal(final.total.connect.count, final.opened);
assert.ok(final.requests > 0 && final.elapsed > 0);
const running = rows.slice(1, -1);
assert.ok(running.every(row => row.phase === "running"));
for (const kind of ["get", "upload", "connect"]) {
  const count = rows.slice(1).reduce((sum, row) => sum + (row.interval[kind]?.count ?? 0), 0);
  assert.equal(count, final.total[kind].count, "Incomplete " + kind + " intervals");
}
const rss = running.map(row => row.rssKiB);
assert.ok(rss.every(value => Number.isFinite(value) && value > 0));
const windowSize = Math.min(30, Math.floor(rss.length / 2));
function median(values) {
  if (!values.length) return null;
  values.sort((a, b) => a - b);
  const mid = Math.floor(values.length / 2);
  return (values[mid] + values[values.length - 1 - mid]) / 2;
}
console.log(JSON.stringify({
  elapsedSeconds: final.elapsed, requests: final.requests, uploads: final.uploads,
  connectionsOpened: final.opened, latency: final.total, runningSamples: rss.length,
  windowSize, firstMedianRssKiB: median(rss.slice(0, windowSize)),
  lastMedianRssKiB: median(rss.slice(rss.length - windowSize)),
  maxSampledRssKiB: rows.reduce((max, row) => Math.max(max, row.rssKiB), 0),
  drainedRssKiB: final.rssKiB, drainedSockets: final.sockets,
}, null, 2));
