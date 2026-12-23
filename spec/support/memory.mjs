import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(new URL("../../bench/memory.mjs", import.meta.url));
const baseline = { phase: "baseline", round: 0, elapsed: 0, connections: 0, sessions: 0,
  handshakes: 0, handlers: 0, admitted: 0, closedStreams: 0, rssKiB: 80, allocatedKiB: 10,
  heapUsedKiB: 8, heapFreeKiB: 4, heapSizeKiB: 12, unmappedKiB: 0, sockets: 1, descriptors: 8, semaphores: 0 };
const rows = [baseline];
for (const round of [1, 2, 3]) {
  for (const count of [100, 500, 1000, 0]) {
    const handlers = count ? count * 2 + 1 : 0;
    rows.push({ ...baseline, phase: count ? "paused" : "drained", round, elapsed: rows.length,
      connections: count, sessions: count, handlers, admitted: handlers, sockets: count + 1,
      closedStreams: (round - 1) * 3007 + (count || 3007), rssKiB: 100 + rows.length,
      allocatedKiB: 10 + 100 * rows.length, descriptors: count + 10, semaphores: 2 });
  }
}

function report(input) {
  const result = spawnSync(process.execPath, [script], {
    input: input.map(row => JSON.stringify(row)).join("\n"), encoding: "utf8",
  });
  assert.ifError(result.error);
  return result;
}

const valid = report(rows);
assert.equal(valid.status, 0, valid.stderr);
const summary = valid.stdout.trim().split("\n").map(JSON.parse);
assert.equal(summary[0].firstMedian.rssKiB, 101);
assert.equal(summary[0].lastMedian.rssKiB, 109);
assert.equal(summary[3].meanAllocatedPerRoundKiB, 400);
const idle = { phase: "idle", round: 3, elapsed: 15, sockets: 1, descriptors: 10, semaphores: 2, rssKiB: 90 };
const settled = { ...rows.at(-1), phase: "settled", elapsed: 16, allocatedKiB: 1300 };
const quiet = report([...rows, idle, settled].map(row => ({ ...row, forcedGC: false })));
assert.equal(quiet.status, 0, quiet.stderr);
assert.equal(JSON.parse(quiet.stdout.split("\n")[3]).meanAllocatedPerRoundKiB, 400);

function reject(input) {
  const result = report(input);
  assert.equal(result.status, 1, "Accepted an inconsistent profile");
  assert.equal(result.stdout, "", "Printed a partial summary");
}
reject([baseline, rows[2], rows[1], ...rows.slice(3)]);
reject([...rows, idle, { ...settled, sessions: 1 }]);
reject([...rows, { ...idle, sockets: 2 }, settled]);
for (const [index, patch] of [
  [5, { rssKiB: null }], [6, { heapUsedKiB: -1 }], [7, { allocatedKiB: 1 }],
  [8, { elapsed: 0 }], [9, { admitted: 200 }], [10, { forcedGC: false }],
  [12, { descriptors: 11 }], [12, { closedStreams: 9019 }], [12, { connections: 1 }],
]) {
  reject(rows.map((row, i) => i === index ? { ...row, ...patch } : row));
}
