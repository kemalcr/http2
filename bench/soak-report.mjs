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
const counts = { get: 0, upload: 0, connect: 0 };
for (const [index, row] of rows.entries()) {
  assert.ok(Number.isFinite(row.rssKiB) && row.rssKiB > 0, "Invalid RSS sample");
  assert.ok(Number.isSafeInteger(row.elapsed) && row.elapsed >= (rows[index - 1]?.elapsed ?? 0),
    "Out-of-order soak samples");
  assert.ok(Number.isSafeInteger(row.opened) && row.opened >= (rows[index - 1]?.opened ?? 0),
    "Invalid connection counter");
  for (const kind of Object.keys(counts)) {
    const count = index === 0 ? 0 : row.interval[kind]?.count ?? 0;
    assert.ok(Number.isSafeInteger(count) && count >= 0, "Invalid " + kind + " count");
    counts[kind] += count;
  }
  assert.equal(counts.get + counts.upload, row.requests, "Inconsistent request intervals");
  assert.equal(counts.upload, row.uploads, "Inconsistent upload intervals");
  // A connection is counted as opened before its handshake is recorded.
  assert.ok(counts.connect <= row.opened, "Inconsistent connection intervals");
}
assert.equal(counts.connect, final.opened, "Incomplete connection intervals");
const rss = running.map(row => row.rssKiB);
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
