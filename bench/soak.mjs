// Keep sessions open while other clients repeatedly connect and disconnect.
// Measure only the server process. Never send traffic outside loopback.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { once } from "node:events";
import { readFileSync, readdirSync, readlinkSync } from "node:fs";
import { connect } from "node:http2";
import { setTimeout as sleep } from "node:timers/promises";

const origin = `https://127.0.0.1:${Number(process.argv.at(-1))}`;
const tls = { ca: readFileSync(process.env.TLS_CERT), servername: "localhost" };
const pid = process.env.SERVER_PID;
assert.match(pid, /^\d+$/);
const seconds = Number(process.env.DURATION || 300);
assert.ok(Number.isSafeInteger(seconds) && seconds >= 5);
let start, end;
const deadline = setTimeout(() => { console.error("Soak test timed out"); process.exit(1); }, seconds * 1000 + 20000);
const upload = Buffer.alloc(131073);
for (let i = 0; i < upload.length; i++) upload[i] = i & 255;
let requests = 0, uploads = 0, opened = 0;

function sample(phase) {
  let rssKiB, descriptors, sockets, semaphores = 0;
  if (process.platform === "linux") {
    const status = readFileSync(`/proc/${pid}/status`, "utf8");
    rssKiB = Number(status.match(/^VmRSS:\s+(\d+)/m)[1]);
    const directory = `/proc/${pid}/fd`;
    const files = readdirSync(directory);
    descriptors = files.length;
    sockets = files.filter(file => {
      try {
        return readlinkSync(`${directory}/${file}`).startsWith("socket:");
      } catch (error) {
        if (error.code === "ENOENT" && phase === "running") return false;
        throw error;
      }
    }).length;
  } else {
    rssKiB = Number(execFileSync("ps", ["-p", pid, "-o", "rss="], { encoding: "utf8" }));
    const out = execFileSync("lsof", ["-nP", "-a", "-p", pid, "-FftP"], { encoding: "utf8" });
    const files = out.split(/\n(?=f)/).filter(entry => /^f\d+/.test(entry));
    descriptors = files.length;
    sockets = files.filter(entry => /^PTCP$/m.test(entry)).length;
    // macOS also lists lazily allocated worker semaphores as descriptors.
    semaphores = files.filter(entry => /^tPSXSEM$/m.test(entry)).length;
  }
  assert.ok(descriptors > 0 && sockets > 0 && rssKiB > 0);
  const elapsed = Math.round((performance.now() - start) / 1000);
  console.log(JSON.stringify({ phase, elapsed, requests, uploads, opened, descriptors, sockets, semaphores, rssKiB }));
  return { sockets, descriptors: descriptors - semaphores };
}

async function exchange(session, id, copy) {
  const stream = session.request(copy ? { ":path": "/copy", ":method": "POST" } : { ":path": `/work/${id}` });
  stream.end(copy ? upload : undefined);
  const [headers] = await once(stream, "response");
  assert.equal(headers[":status"], 200);
  const parts = [];
  for await (const part of stream) parts.push(part);
  const expected = copy ? upload : Buffer.from(`result-${id}`);
  assert.ok(Buffer.concat(parts).equals(expected), `Body mismatch for ${id}`);
  if (copy) uploads++;
  requests++;
}

async function client(persistent) {
  const session = connect(origin, tls);
  const id = ++opened;
  try {
    await once(session, "connect");
    assert.equal(session.alpnProtocol, "h2");
    let batch = 0;
    do {
      await Promise.all(Array.from({ length: 8 }, (_, i) =>
        exchange(session, `${id}-${batch}-${i}`, i === 0 && batch % 10 === 0)));
      batch++;
      if (persistent) await sleep(10);
    } while (persistent && performance.now() < end);
    const closed = once(session, "close");
    session.close();
    await closed;
  } finally {
    session.destroy();
  }
}

async function rotate() {
  while (performance.now() < end) {
    await client(false);
    await sleep(100);
  }
}

try {
  // Exercise concurrent handshakes and the same request mix before sampling.
  await Promise.all([client(false), client(false), client(false)]);
  await sleep(500);
  requests = uploads = opened = 0;
  start = performance.now();
  end = start + seconds * 1000;
  const before = sample("baseline");
  const ticker = setInterval(() => sample("running"), 10000);
  try {
    await Promise.all([client(true), client(true), rotate()]);
  } finally {
    clearInterval(ticker);
  }
  await sleep(500);
  const after = sample("drained");
  assert.deepEqual(after, before, "Server descriptor count did not return to baseline");
  assert.ok(requests > 8 && uploads > 1 && opened > 3);
} finally {
  clearTimeout(deadline);
}
