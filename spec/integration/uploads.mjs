import assert from "node:assert/strict";
import { once } from "node:events";

async function checkCopy(session, size, seed) {
  const payload = Buffer.alloc(size);
  for (let n = 0; n < size; n++) payload[n] = (n + seed) & 255;
  const copy = session.request({ ":method": "POST", ":path": "/copy", "content-length": size });
  copy.end(payload);
  const [response] = await once(copy, "response");
  assert.equal(response[":status"], 200);
  const received = [];
  for await (const chunk of copy) received.push(chunk);
  assert.deepEqual(Buffer.concat(received), payload);
}

export default async function uploads({ session, h2 }) {
  // Neither short concurrent bodies nor a single ongoing upload should
  // expand the shared window.
  await Promise.all([checkCopy(session, 16384, 2), checkCopy(session, 16384, 3)]);
  assert.ok(session.state.remoteWindowSize <= 65535);
  assert.equal((await h2("/size", "POST", "x".repeat(262145))).data, "262145");
  assert.ok(session.state.remoteWindowSize <= 65535);

  // Multiple bidirectional transfers share one connection and keep
  // the smaller window while responses are already flowing.
  await Promise.all(Array.from({ length: 8 }, (_, i) => checkCopy(session, 131073 + i, i)));
  assert.ok(session.state.remoteWindowSize <= 65535);

  // A final decision made from the request headers needs no upload.
  for (const [fields, expect, status] of [
    [{ ":method": "CONNECT", ":authority": "example.org:443" }, "100-continue", 501],
    [{ ":method": "POST", ":path": "/" + "x".repeat(512) }, "100-continue", 414],
    [{ ":method": "POST", ":path": "/echo" }, "custom-expectation", 417],
    [{ ":method": "POST", ":path": "/echo" }, "100-continue, custom-expectation", 417],
  ]) {
    const stream = session.request({ ...fields, expect });
    const interim = [];
    stream.on("headers", fields => interim.push(fields[":status"]));
    const [refused] = await once(stream, "response");
    assert.equal(refused[":status"], status);
    assert.deepEqual(interim, [], String(status));
    stream.resume();
  }

  const complete = session.request({ ":method": "GET", ":path": "/", expect: "100-continue" }, { endStream: true });
  complete.on("headers", () => assert.fail("Unexpected 100 after END_STREAM"));
  const [ok] = await once(complete, "response");
  assert.equal(ok[":status"], 200);
  complete.resume();

  // Do not send the first DATA until the server gives permission.
  for (const expect of ["100-continue", "100-Continue, 100-continue", "100-continue,"]) {
    // The limit includes the query. Exactly 512 bytes is still admissible.
    const path = expect === "100-continue" ? "/echo?q=".padEnd(512, "x") : "/echo";
    const waiting = session.request({ ":method": "POST", ":path": path, expect });
    const hints = [];
    waiting.on("headers", fields => {
      hints.push(fields[":status"]);
      if (hints.length === 1) waiting.end("continued");
    });
    const [final] = await once(waiting, "response");
    assert.equal(final[":status"], 200);
    assert.deepEqual(hints, [100]);
    let echoed = "";
    for await (const part of waiting) echoed += part;
    assert.equal(echoed, "continued");
  }
  const empty = session.request({ ":method": "POST", ":path": "/echo", expect: "," });
  empty.on("headers", () => assert.fail("Unexpected interim response for an empty list"));
  empty.end("body");
  const [reply] = await once(empty, "response");
  assert.equal(reply[":status"], 200);
  empty.resume();
  console.log("100 Continue and final response handling passed");

  // The second request runs after the first response has ended on the wire.
  assert.equal((await h2("/upload-eof", "POST", "done")).data, "done");
  assert.equal((await h2("/upload-eof")).data, "eof");

  // Cross both socket read sizes and return to a small request on the same
  // connection. TLS records and DATA frames can split at different offsets.
  for (const size of [255, 256, 257, 4095, 4096, 4097, 16383, 16384, 16385, 37]) {
    await checkCopy(session, size, size);
  }

  const upload = "0123456789abcdef".repeat(32768);
  assert.equal((await h2("/echo", "POST", upload)).data, upload);
  assert.equal((await h2("/size", "POST", upload.repeat(2))).data, "1048576");
  assert.equal((await h2("/size", "POST", upload.repeat(2) + "x")).status, 413);
  assert.equal((await h2("/")).data, "HTTP/2.0");
  console.log("Upload flow control and Kemal body limit passed");

  // Hold the request side open until the response is complete.
  const early = session.request({ ":method": "POST", ":path": "/early" });
  early.write("partial");
  const [declined] = await once(early, "response");
  assert.equal(declined[":status"], 413);
  let message = "";
  for await (const chunk of early) message += chunk;
  assert.equal(message, "upload declined");
  assert.equal(early.rstCode, 0);

  // The handler can abandon the upload without closing its response.
  const prefix = await h2("/read-one", "POST", "A" + "x".repeat(131073));
  assert.equal(prefix.data, "65 true");
  assert.equal((await h2("/")).data, "HTTP/2.0");

  // A header-only response can finish before the handler reads the upload.
  const suffix = "x".repeat(131073);
  for (const status of [200, 204, 205]) {
    const continued = session.request({ ":method": "POST", ":path": "/upload-after-flush?read=1&status=" + status });
    continued.write("first");
    const [headers] = await once(continued, "response");
    assert.equal(headers[":status"], status);
    assert.equal(headers["content-length"], status === 200 ? "0" : undefined);
    continued.end(suffix);
    for await (const chunk of continued) assert.fail("Unexpected body of " + chunk.length + " bytes");
    assert.equal((await h2("/upload-after-flush")).data, "first" + suffix, "upload after " + status);
  }

  // When the handler returns without reading, release the open request side.
  const ignored = session.request({ ":method": "POST", ":path": "/upload-after-flush?status=204" });
  const closed = once(ignored, "close");
  ignored.write("partial");
  ignored.resume();
  await closed;
  assert.equal(ignored.rstCode, 0);

  // Several simultaneous uploads cross the stream window before their
  // handlers begin responding.
  await Promise.all(Array.from({ length: 4 }, async () => {
    assert.equal((await h2("/size", "POST", "x".repeat(262145))).data, "262145");
  }));
  // Only the shared window grows. Available credit varies with the
  // last WINDOW_UPDATE, so check the range after all transfers finish.
  assert.equal(session.remoteSettings.initialWindowSize, 65535);
  assert.ok(session.state.remoteWindowSize > 65535);
  assert.ok(session.state.remoteWindowSize <= 256 * 1024);
  await checkCopy(session, 1048577, 4);
  assert.equal((await h2("/")).data, "HTTP/2.0");
  console.log("Early response and concurrent binary transfers passed");
}
