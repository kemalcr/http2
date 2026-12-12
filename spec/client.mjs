// Exercise Kemal with independent HTTP/1.1 and HTTP/2 implementations.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { connect, constants } from "node:http2";
import { Agent, request as https } from "node:https";
import { gunzipSync } from "node:zlib";
import { once } from "node:events";

const port = Number(process.argv[2]);
const tls = { ca: readFileSync(process.argv[3]), servername: "localhost" };
const deadline = setTimeout(() => {
  console.error("Timed out waiting for the server");
  process.exit(1);
}, 45000);

const origin = `https://127.0.0.1:${port}`;
const session = connect(origin, tls);
function h2(path, method = "GET", body, onData, fields = {}) {
  return new Promise((resolve, reject) => {
    const stream = session.request({ ":method": method, ":path": path, ":authority": `127.0.0.1:${port}`, ...fields });
    let headers, data = "";
    stream.on("response", fields => { headers = fields; });
    stream.setEncoding("utf8");
    stream.on("data", part => {
      data += part;
      onData?.(data);
    });
    stream.on("error", reject);
    stream.on("end", () => resolve({ status: headers?.[":status"], headers, data }));
    stream.end(body);
  });
}

function h1(path, method = "GET", body) {
  return new Promise((resolve, reject) => {
    const alpn = path === "/" ? { ALPNProtocols: ["http/1.1"], agent: false } : {};
    const req = https({ ...tls, ...alpn, host: "127.0.0.1", port, path, method }, res => {
      assert.equal(res.httpVersion, "1.1");
      if (alpn.ALPNProtocols) assert.equal(res.socket.alpnProtocol, "http/1.1");
      let data = "";
      res.setEncoding("utf8");
      res.on("data", part => { data += part; });
      res.on("error", reject);
      res.on("end", () => resolve({ status: res.statusCode, headers: res.headers, data }));
    });
    req.on("error", reject);
    req.end(body);
  });
}

try {
  await once(session, "connect");
  assert.equal(session.alpnProtocol, "h2");
  for (const [request, version] of [[h1, "HTTP/1.1"], [h2, "HTTP/2.0"]]) {
    assert.equal((await request("/")).data, version);
    const hello = await request("/hello/kemal?q=ok");
    assert.equal(hello.data, `kemal ok 127.0.0.1:${port}`);
    assert.deepEqual(hello.headers["set-cookie"], ["one=1", "two=2"]);
    assert.equal((await request("/echo", "POST", "hello")).data, "hello");
    assert.equal((await request("/missing")).status, 404);
    const wrong = await request("/", "POST");
    assert.equal(wrong.status, 405);
    assert.match(wrong.headers.allow, /GET/);
    const error = await request("/error");
    assert.equal(error.status, 500);
    assert.ok(!error.data.includes("discard me"));
    const head = await request("/", "HEAD");
    assert.equal(head.headers["content-length"], String(version.length));
    assert.equal(head.data, "");
    assert.equal((await request("/empty")).status, 204);
    assert.equal((await request("/cached")).status, 304);
    const redirect = await request("/redirect");
    assert.equal(redirect.status, 302);
    assert.equal(redirect.headers.location, "/");
    assert.equal((await request("/large")).data, "x".repeat(100_000));
    console.log(`${version} routes passed`);
  }

  // The response is complete on the wire while application cleanup still
  // owns a handler slot. Other connections must remain independent.
  const slots = session.remoteSettings.maxConcurrentStreams;
  assert.equal(slots, 16);
  assert.equal(session.remoteSettings.maxHeaderListSize, 1024);
  try {
    for (let i = 0; i < slots; i++) {
      assert.equal((await h2("/cleanup")).data, "data: done\n\n");
    }
    const busy = session.request({ ":path": "/" });
    busy.resume();
    const [failure] = await once(busy, "error");
    assert.equal(failure.code, "ERR_HTTP2_STREAM_ERROR");
    assert.equal(busy.rstCode, constants.NGHTTP2_REFUSED_STREAM);
    assert.equal((await h1("/cleanup/one", "POST")).data, "released");
    assert.equal((await h2("/")).data, "HTTP/2.0");

    // One slot on this connection is free. Count a handler still cleaning
    // up on a disconnected session and a live HTTP/1.1 upload against the
    // server-wide limit of 17, with 15 handlers still on this session.
    const other = connect(origin, tls);
    try {
      const done = other.request({ ":path": "/cleanup" });
      const [response] = await once(done, "response");
      assert.equal(response[":status"], 200);
      done.resume();
      await once(done, "end");
      const closed = once(other, "close");
      other.close();
      await closed;
    } finally {
      other.destroy();
    }
    const held = https(origin + "/hold", { ...tls, agent: false, method: "POST" });
    try {
      held.write("held");
      const [reply] = await once(held, "response");
      assert.equal(reply.statusCode, 200);
      const extra = session.request({ ":method": "POST", ":path": "/echo", expect: "100-continue" });
      extra.on("headers", () => assert.fail("Received 100 before admission"));
      await assert.rejects(once(extra, "response"), { code: "ERR_HTTP2_STREAM_ERROR" });
      assert.equal(extra.rstCode, constants.NGHTTP2_REFUSED_STREAM);
      const full = await h1("/");
      assert.equal(full.status, 503);
      assert.equal(full.headers.connection, "close");
      assert.equal(full.data, "");
      held.end();
      let body = "";
      for await (const chunk of reply) body += chunk;
      assert.equal(body, "readyheld");
    } finally {
      held.destroy();
    }
    assert.equal((await h2("/")).data, "HTTP/2.0");
    console.log("HTTP/1.1 and HTTP/2 share handler capacity across disconnects");
  } finally {
    assert.equal((await h1("/cleanup/all", "POST")).data, "released");
  }
  console.log("Handler slots survive response completion and return on handler exit");

  // Use a small server-side header budget to exercise both callbacks with
  // ordinary metadata. Trailers count against the same request budget.
  for (const trailers of [false, true]) {
    const metadata = { "x-note": "a".repeat(900) };
    const stream = trailers
      ? session.request({ ":method": "POST", ":path": "/echo" }, { waitForTrailers: true })
      : session.request({ ":path": "/", ...metadata });
    const closed = once(stream, "close");
    if (trailers) {
      stream.once("wantTrailers", () => stream.sendTrailers(metadata));
      stream.end("hello");
    }
    stream.resume();
    await closed;
    assert.equal(stream.rstCode, constants.NGHTTP2_CANCEL);
    assert.equal((await h2("/")).data, "HTTP/2.0");
  }
  console.log("Header and trailer limits preserve the session");

  const authority = { ":authority": "EXAMPLE.org:443", host: "example.org" };
  const normalized = await h2("/hello/target?q=ok", "GET", undefined, undefined, authority);
  assert.equal(normalized.data, "target ok EXAMPLE.org:443");
  const mismatch = session.request({ ":path": "/", ":authority": "example.org", host: "other.example.org" });
  mismatch.resume();
  const [hostError] = await once(mismatch, "error");
  assert.equal(hostError.code, "ERR_HTTP2_STREAM_ERROR");
  assert.equal(mismatch.rstCode, constants.NGHTTP2_PROTOCOL_ERROR);
  assert.equal((await h2("/")).data, "HTTP/2.0");
  console.log("Authority comparison preserves the session");

  // 103 has its own headers and does not commit the final response.
  const hints = [];
  const hinted = session.request({ ":path": "/hints" });
  hinted.on("headers", fields => {
    assert.equal(fields[":status"], 103);
    for (const name of ["content-length", "connection", "x-local", "x-final"]) {
      assert.equal(fields[name], undefined);
    }
    hints.push(fields.link);
  });
  const [finalHeaders] = await once(hinted, "response");
  assert.deepEqual(hints, ["</one.css>; rel=preload", "</two.css>; rel=preload"]);
  assert.equal(finalHeaders[":status"], 201);
  assert.equal(finalHeaders["x-final"], "blue  sky");
  assert.equal(finalHeaders.link, undefined);
  let hintedBody = "";
  for await (const chunk of hinted) hintedBody += chunk;
  assert.equal(hintedBody, "ready");
  assert.equal((await h1("/hints")).data, "ready");

  for (const status of [100, 101, 103]) {
    const bad = session.request({ ":path": "/invalid-final/" + status });
    bad.on("headers", () => assert.fail("Unexpected interim response"));
    const [fields] = await once(bad, "response");
    assert.equal(fields[":status"], 500);
    assert.equal(fields["x-discard"], undefined);
    assert.equal(fields["content-length"], "0");
    for await (const chunk of bad) assert.fail("Unexpected body of " + chunk.length + " bytes");
    assert.equal(bad.rstCode, 0);
  }
  assert.equal((await h2("/")).data, "HTTP/2.0");
  console.log("Early Hints, field whitespace and final status handling passed");

  const noContent = await h2("/no-content");
  assert.equal(noContent.status, 204);
  assert.equal(noContent.headers["content-length"], undefined);
  assert.equal(noContent.data, "");
  const resetContent = await h2("/reset-content");
  assert.equal(resetContent.status, 205);
  assert.equal(resetContent.data, "");
  assert.equal(resetContent.headers["content-length"], undefined);
  const cached = await h2("/cached-length");
  assert.equal(cached.status, 304);
  assert.equal(cached.headers["content-length"], "42");
  assert.equal(cached.data, "");
  console.log("Bodyless responses preserve only applicable length metadata");

  const pending = session.request({ ":path": "/flush-headers" });
  const [firstHeaders] = await once(pending, "response");
  assert.equal(firstHeaders[":status"], 200);
  assert.match(firstHeaders["set-cookie"][0], /^stage=started/);
  let body = "";
  pending.on("data", part => { body += part; });
  const delivered = once(pending, "end");
  assert.equal((await h2("/ack-headers")).data, "ok");
  await delivered;
  assert.equal(body, "acknowledged");
  console.log("Explicit flush delivers headers and cookies before body");

  const asset = "0123456789abcdef".repeat(8192);
  const range = await h2("/asset", "GET", undefined, undefined, { range: "bytes=101-70104" });
  assert.equal(range.status, 206);
  assert.equal(range.headers["content-range"], "bytes 101-70104/131072");
  assert.equal(range.data, asset.slice(101, 70105));
  const unsatisfied = await h2("/asset", "GET", undefined, undefined, { range: "bytes=150000-" });
  assert.equal(unsatisfied.status, 416);
  assert.equal(unsatisfied.headers["content-range"], "bytes */131072");
  assert.equal(unsatisfied.data, "");
  const metadata = await h2("/asset", "HEAD");
  assert.equal(metadata.data, "");
  assert.equal(metadata.headers["content-length"], String(asset.length));
  const download = session.request({ ":path": "/asset", "accept-encoding": "gzip" });
  const [fields] = await once(download, "response");
  assert.equal(fields[":status"], 200);
  const chunks = [];
  for await (const part of download) chunks.push(part);
  const bytes = Buffer.concat(chunks);
  if (process.argv[4] === "true") {
    assert.equal(fields["content-encoding"], undefined);
    assert.equal(bytes.toString(), asset);
  } else {
    assert.equal(fields["content-encoding"], "gzip");
    assert.equal(gunzipSync(bytes).toString(), asset);
  }
  console.log("Kemal file ranges, HEAD and content encoding passed");

  const json = await h2("/json", "POST", '{"name":"Kemal"}', undefined, {"content-type": "application/json"});
  assert.equal(json.data, "Kemal");
  const form = await h2("/form", "POST", "field=one+two", undefined, {"content-type": "application/x-www-form-urlencoded"});
  assert.equal(form.data, "one two");
  assert.equal((await h2("/fixed")).data, "abcdef");
  const partial = session.request({":path": "/partial"});
  partial.resume();
  const [failure] = await once(partial, "error");
  assert.equal(failure.code, "ERR_HTTP2_STREAM_ERROR");
  assert.equal(partial.rstCode, 2);
  assert.equal((await h2("/")).data, "HTTP/2.0");
  console.log("Parsed forms and JSON, streamed a fixed body and isolated a failed response");

  // Interleave two files larger than the initial stream window. A filter
  // parses both and short-circuits one before it reaches the route.
  await Promise.all(["accept", "decline"].map(async (action, i) => {
    const boundary = "kemal-upload-" + action;
    const file = Buffer.alloc(131073 + i);
    for (let n = 0; n < file.length; n++) file[n] = (n + i) & 255;
    const body = Buffer.concat([
      Buffer.from(`--${boundary}\r\nContent-Disposition: form-data; name="action"\r\n\r\n${action}\r\n` +
        `--${boundary}\r\nContent-Disposition: form-data; name="file"; filename="${action}.bin"\r\n` +
        "Content-Type: application/octet-stream\r\n\r\n"),
      file, Buffer.from(`\r\n--${boundary}--\r\n`)
    ]);
    const result = await h2("/multipart", "POST", body, undefined, {
      "content-type": "multipart/form-data; boundary=" + boundary
    });
    if (action === "decline") {
      assert.equal(result.status, 422);
      assert.equal(result.data, "declined");
    } else {
      assert.equal(result.status, 200);
      const hash = createHash("sha256").update(file).digest("hex");
      assert.equal(result.data, `${action}.bin ${file.length} ${hash}`);
    }
  }));
  console.log("Concurrent multipart uploads and early filter response passed");

  const { headers } = await h2("/headers");
  assert.equal(headers["x-public"], "keep");
  assert.match(headers["set-cookie"][0], /^session=hello/);
  for (const field of ["connection", "keep-alive", "x-local", "transfer-encoding"]) {
    assert.equal(headers[field], undefined);
  }

  // Do not send the first DATA until the server gives permission.
  const waiting = session.request({ ":method": "POST", ":path": "/echo", expect: "100-continue" });
  const [interim] = await once(waiting, "headers");
  assert.equal(interim[":status"], 100);
  waiting.end("continued");
  const [final] = await once(waiting, "response");
  assert.equal(final[":status"], 200);
  let echoed = "";
  for await (const part of waiting) echoed += part;
  assert.equal(echoed, "continued");
  const unsupported = await h2("/echo", "POST", "", undefined, { expect: "custom-expectation" });
  assert.equal(unsupported.status, 417);
  console.log("100 Continue and final response handling passed");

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

  // Multiple bidirectional transfers share one connection and exceed both
  // the stream and connection windows. Each has a distinct binary payload.
  await Promise.all(Array.from({ length: 8 }, async (_, i) => {
    const payload = Buffer.alloc(131073 + i);
    for (let n = 0; n < payload.length; n++) payload[n] = (n + i) & 255;
    const copy = session.request({ ":method": "POST", ":path": "/copy", "content-length": payload.length });
    copy.end(payload);
    const [response] = await once(copy, "response");
    assert.equal(response[":status"], 200);
    const received = [];
    for await (const chunk of copy) received.push(chunk);
    assert.deepEqual(Buffer.concat(received), payload);
  }));
  console.log("Early response and concurrent binary transfers passed");

  const stalled = session.request({ ":path": "/cancel" });
  stalled.pause();
  await once(stalled, "response");
  assert.equal((await h2("/")).data, "HTTP/2.0");
  stalled.close(8); // CANCEL
  assert.equal((await h2("/cancelled")).data, "writer");
  assert.equal((await h2("/")).data, "HTTP/2.0");
  console.log("Cancellation released a writer and preserved its sibling streams");

  const uploadStream = session.request({ ":path": "/cancel-upload", ":method": "POST" });
  await once(uploadStream, "response");
  uploadStream.close(8);
  assert.match((await h2("/cancelled")).data, /^reader-(eof|reset)$/);
  console.log("Cancellation released the upload reader");

  // Idle HTTP/1.1 and HTTP/2 connections and a paused download time out
  // independently while the main HTTP/2 session remains usable.
  const idleAgent = new Agent({ keepAlive: true, maxSockets: 1 });
  const idleRequest = https(origin + "/", { ...tls, agent: idleAgent });
  idleRequest.end();
  const [idleReply] = await once(idleRequest, "response");
  assert.equal(idleReply.httpVersion, "1.1");
  assert.equal(idleReply.headers.connection, "keep-alive");
  const fallbackExpired = once(idleReply.socket, "close");
  idleReply.resume();
  await once(idleReply, "end");
  const idle = connect(origin, tls);
  const deadlineClient = connect(origin, { ...tls, settings: { initialWindowSize: 0 } });
  const idleGoaway = once(idle, "goaway");
  const blocked = deadlineClient.request({ ":path": "/cancel" });
  const reset = once(blocked, "close");
  try {
    await once(blocked, "response");
    const keepAlive = setInterval(() => session.ping(() => {}), 200);
    try {
      const [[reason, lastId]] = await Promise.all([idleGoaway, reset, fallbackExpired]);
      assert.equal(reason, 0);
      assert.equal(lastId, 0);
      assert.equal(blocked.rstCode, 8);
      assert.equal((await h2("/cancelled")).data, "writer");
    } finally {
      clearInterval(keepAlive);
    }
  } finally {
    idleAgent.destroy();
    idle.destroy();
    deadlineClient.destroy();
  }
  console.log("Idle session and blocked response timeouts passed");

  let firstEvent;
  const started = new Promise(resolve => { firstEvent = resolve; });
  const events = h2("/events", "GET", undefined, data => {
    if (data.includes("first")) firstEvent();
  });
  await started;
  const parallel = await Promise.all([h2("/"), h2("/echo", "POST", "parallel")]);
  assert.deepEqual(parallel.map(r => r.data), ["HTTP/2.0", "parallel"]);
  assert.equal((await h2("/resume")).data, "ok");
  const result = await events;
  assert.equal(result.headers.connection, undefined);
  assert.equal(result.data, "data: first\n\ndata: second\n\n");
  console.log("HTTP/2 streaming and multiplexing passed");

  // Keep one HTTP/1.1 connection idle and another inside a route while
  // the HTTP/2 request below stops the listener.
  const agent = new Agent({ keepAlive: true, maxSockets: 1 });
  const standby = https(origin + "/", { ...tls, agent });
  standby.end();
  const [ready] = await once(standby, "response");
  const socket = ready.socket;
  const idleClosed = once(socket, "close");
  ready.resume();
  await once(ready, "end");
  assert.ok(!socket.destroyed);
  const active = https(origin + "/fallback-drain", { ...tls, agent: false });
  active.end();
  const [fallback] = await once(active, "response");
  fallback.setEncoding("utf8");
  let fallbackBody = "";
  fallback.on("data", chunk => { fallbackBody += chunk; });
  const fallbackDone = once(fallback, "end");

  const slow = connect(origin, { ...tls, settings: { initialWindowSize: 0 } });
  const hanging = slow.request({ ":path": "/blocked-at-shutdown" });
  await once(hanging, "response");
  const disconnected = new Promise(resolve => {
    hanging.on("error", () => {});
    slow.on("error", () => {});
    slow.once("close", resolve);
  });
  const start = performance.now();
  const goaway = once(session, "goaway");
  const drain = h2("/drain");
  const [code, lastId] = await goaway;
  assert.equal(code, 0);
  assert.ok(lastId > 0);
  assert.equal((await drain).data, "data: starting\n\ndata: finished\n\n");
  await fallbackDone;
  assert.equal(fallbackBody, "data: ready\n\ndata: finished\n\n");
  await disconnected;
  assert.ok(socket.destroyed, "Idle HTTP/1.1 keep-alive survived shutdown");
  await idleClosed;
  agent.destroy();
  const elapsed = performance.now() - start;
  assert.ok(elapsed >= 450 && elapsed < 1800, `Unexpected shutdown time: ${elapsed}ms`);
  console.log("GOAWAY, response drain and forced shutdown deadline passed");
} finally {
  clearTimeout(deadline);
  session.destroy();
}
