import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { once } from "node:events";
import { constants } from "node:http2";
import { gunzipSync, inflateSync } from "node:zlib";

// Cross the eight-response flush boundary while every DATA writer is
// waiting for credit. All headers and an unrelated HEAD must still arrive.
async function shortResponses({ session, h2, port }) {
  const original = session.localSettings.initialWindowSize;
  const authority = "127.0.0.1:" + port;
  session.settings({ initialWindowSize: 0 });
  const replies = await Promise.all(Array.from({ length: 12 }, async (_, i) => {
    const name = "item-" + i;
    const path = "/hello/" + name + "?q=ok";
    const stream = session.request({ ":path": path, ":authority": authority, "accept-encoding": "identity" });
    const [headers] = await once(stream, "response");
    const expected = name + " ok " + authority;
    assert.equal(headers[":status"], 200);
    assert.equal(headers["content-length"], String(expected.length));
    assert.equal(stream.readableLength, 0);
    return { stream, expected };
  }));
  assert.equal((await h2("/", "HEAD")).status, 200);
  const cancelled = replies.splice(4, 1)[0].stream;
  const closed = once(cancelled, "close");
  cancelled.close(constants.NGHTTP2_CANCEL);
  await closed;
  session.settings({ initialWindowSize: original });
  await Promise.all(replies.map(async ({ stream, expected }) => {
    let body = "";
    for await (const chunk of stream) body += chunk;
    assert.equal(body, expected);
    assert.equal(stream.rstCode, 0);
  }));
}

export default async function responses({ session, h1, h2, port, withoutZlib }) {
  await shortResponses({ session, h2, port });

  // Refill each lane immediately after its response ends. The owner can
  // already have new input queued when the previous writers wake up.
  await Promise.all(Array.from({ length: 12 }, async (_, lane) => {
    for (let i = 0; i < 32; i++) {
      const name = "refill-" + lane + "-" + i;
      const reply = await h2("/hello/" + name + "?q=ok");
      assert.equal(reply.status, 200);
      assert.equal(reply.data, name + " ok 127.0.0.1:" + port);
    }
  }));
  for (const size of [1024, 1025, 1026, 4095, 4096, 4097, 4098, 32768, 32769]) {
    const reply = await h2("/grow-response/" + size, "GET", undefined, undefined,
      { "accept-encoding": "identity" });
    assert.equal(reply.status, 200);
    assert.equal(reply.data, "a".repeat(1023) + "b" + "c".repeat(size - 1024));
    assert.equal(reply.headers["x-buffered"], size <= 32768 ? "yes" : undefined);
    assert.equal(reply.headers["content-length"], size <= 32768 ? String(size) : undefined);
  }

  for (const [mode, tail] of [
    ["sync", "!"], ["line", "x".repeat(3000) + "\n" + "y".repeat(2000)],
    ["direct", "z".repeat(4096)], ["custom", "b".repeat(4090)],
  ]) {
    const reply = await h2("/output-mode/" + mode);
    assert.equal(reply.data, "prefix" + tail, mode);
    assert.equal(reply.headers["content-length"], mode === "custom" ? "4096" : undefined);
  }

  for (const mode of ["large", "flush"]) {
    const path = "/replace-large/" + mode;
    const fields = { "accept-encoding": "gzip" };
    const get = await h2(path, "GET", undefined, undefined, fields);
    assert.equal(get.data, "π".repeat(mode === "large" ? 16384 : 1) + "tail");
    const head = await h2(path, "HEAD", undefined, undefined, fields);
    assert.equal(head.headers["content-length"], String(Buffer.byteLength(get.data)), mode);
    assert.equal(head.data, "");
    for (const reply of [get, head]) {
      assert.equal(reply.status, 200);
      assert.equal(reply.headers["x-draft"], undefined);
      assert.equal(reply.headers["content-encoding"], undefined);
    }
  }

  // A flushed response with no body can finish while a sibling waits for credit.
  const initialWindowSize = session.localSettings.initialWindowSize;
  session.settings({ initialWindowSize: 0 });
  const blocked = session.request({ ":path": "/fixed" });
  await once(blocked, "response");
  // Hold a response large enough to use the shared 32 KiB buffer.
  // The headers must arrive even though the first DATA cannot be copied.
  const buffered = session.request({ ":path": "/grow-response/16384", "accept-encoding": "identity" });
  const [metadata] = await once(buffered, "response");
  assert.equal(metadata["x-buffered"], "yes");
  assert.equal(metadata["content-length"], "16384");
  assert.equal(buffered.readableLength, 0);
  const empty = session.request({ ":path": "/flush-empty" });
  const [fields] = await once(empty, "response");
  assert.equal(fields[":status"], 200);
  for await (const chunk of empty) assert.fail("Unexpected body of " + chunk.length + " bytes");
  assert.equal(empty.rstCode, 0);
  session.settings({ initialWindowSize });
  let resumed = "";
  for await (const chunk of blocked) resumed += chunk;
  assert.equal(resumed, "abcdef");
  let bodyAfterCredit = "";
  for await (const chunk of buffered) bodyAfterCredit += chunk;
  assert.equal(bodyAfterCredit, "a".repeat(1023) + "b" + "c".repeat(15360));
  assert.equal(buffered.rstCode, 0);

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
  if (process.env.SPEC_GZIP && !withoutZlib) {
    assert.equal(cached.headers.vary, "Accept-Encoding");
  }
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

  for (const mode of ["fixed", "streamed"]) {
    const reply = await h2("/late-length/" + mode);
    assert.equal(reply.headers["content-length"], mode === "fixed" ? "6" : undefined);
    assert.equal(reply.data, "abcdef");
  }

  assert.equal((await h2("/fixed")).data, "abcdef");
  for (const mode of ["direct", "buffered", "conflict"]) {
    const reply = await h2("/declared/" + mode);
    assert.equal(reply.status, 500, mode);
    assert.equal(reply.headers["content-length"], "0");
    assert.equal(reply.data, "");
  }
  const repeated = await h2("/declared/repeated");
  assert.equal(repeated.headers["content-length"], "3");
  assert.equal(repeated.data, "abc");

  const partial = session.request({ ":path": "/partial" });
  partial.resume();
  const [failure] = await once(partial, "error");
  assert.equal(failure.code, "ERR_HTTP2_STREAM_ERROR");
  assert.equal(partial.rstCode, 2);
  // A route can close its own output. Kemal may handle the resulting
  // exception after the stdlib has already marked the buffer closed.
  for (const path of ["/partial-close/empty", "/partial-close/short", "/partial-close/long", "/short-file"]) {
    const broken = session.request({ ":path": path });
    const [headers] = await once(broken, "response");
    assert.equal(headers[":status"], 200);
    assert.equal(headers["content-length"], path === "/short-file" ? "32768" : "6");
    let failure;
    broken.on("error", error => { failure = error; });
    broken.resume();
    await new Promise(resolve => broken.once("close", resolve));
    assert.equal(broken.rstCode, constants.NGHTTP2_INTERNAL_ERROR, path);
    assert.equal(failure?.code, "ERR_HTTP2_STREAM_ERROR");
    assert.equal((await h2("/partial-close/exact")).data, "abcdef");
  }
  assert.equal((await h2("/")).data, "HTTP/2.0");
  console.log("Streamed a fixed body and isolated a failed response");

  // Explicit replacement happens inside the compressor, before it unwinds.
  for (const coding of ["identity", "gzip", "deflate"]) {
    const accept = { "accept-encoding": coding };
    const stream = session.request({ ":path": "/replace-body", ...accept });
    const [headers] = await once(stream, "response");
    const parts = [];
    for await (const part of stream) parts.push(part);
    const body = Buffer.concat(parts);
    const encoded = process.env.SPEC_GZIP && !withoutZlib && coding !== "identity";
    assert.equal(headers["x-draft-encoding"], encoded ? coding : "identity");
    assert.equal(headers["content-encoding"], encoded ? coding : undefined);
    const decode = coding === "gzip" ? gunzipSync : inflateSync;
    assert.equal((encoded ? decode(body) : body).toString(), "final");
    assert.equal(headers.etag, undefined);
    assert.equal(headers["last-modified"], undefined);
    const head = await h2("/replace-body", "HEAD", undefined, undefined, accept);
    assert.equal(head.headers.etag, undefined);
    assert.equal(head.headers["x-draft-encoding"], headers["x-draft-encoding"]);
    assert.equal(head.headers["last-modified"], undefined);
    assert.equal(head.headers["content-encoding"], headers["content-encoding"]);
    assert.equal(head.headers["content-length"], String(body.length));
  }

  const digest = "sha-256=:" + createHash("sha256").update("final").digest("base64") + ":";
  for (const [type, coding] of [["content", "gzip"], ["repr", "deflate"]]) {
    const name = type + "-digest";
    const discarded = type === "content" ? "repr-digest" : "content-digest";
    const path = "/replace-body?digest=" + type;
    const accept = { "accept-encoding": coding };
    const reply = await h2(path, "GET", undefined, undefined, accept);
    assert.equal(reply.data, "final");
    const head = await h2(path, "HEAD", undefined, undefined, accept);
    for (const { headers } of [reply, head]) {
      assert.equal(headers["x-draft-encoding"], "identity");
      assert.equal(headers[discarded], undefined);
      assert.equal(headers[name], digest);
      assert.equal(headers["content-encoding"], undefined);
    }
    assert.equal(head.headers["content-length"], String(Buffer.byteLength(reply.data)));
  }

  // An exception before the first flush replaces the pending gzip body.
  const errorPage = await h2("/error");
  assert.equal(errorPage.status, 500);
  assert.ok(errorPage.data.length > 0);
  if (process.env.SPEC_GZIP) {
    for (const request of [h1, h2]) {
      const reply = await request("/buffered-error");
      assert.equal(reply.status, 500);
      assert.equal(reply.headers["content-encoding"], undefined);
      assert.equal(reply.data, errorPage.data);
    }
    for (const coding of ["gzip", "deflate"]) {
      const reply = await h2("/error", "GET", undefined, undefined, { "accept-encoding": coding });
      assert.equal(reply.status, 500);
      assert.equal(reply.headers["content-encoding"], undefined);
      assert.equal(reply.data, errorPage.data);
    }
  }
  const replaced = await h2("/buffered-error");
  assert.equal(replaced.status, 500);
  assert.equal(replaced.headers["x-request-id"], "kept");
  assert.equal(replaced.headers["content-md5"], undefined);
  assert.equal(replaced.headers.digest, undefined);
  assert.equal(replaced.headers.etag, undefined);
  assert.equal(replaced.headers["last-modified"], undefined);
  assert.equal(replaced.headers["content-encoding"], undefined);
  assert.equal(replaced.data, errorPage.data);
  const head = await h2("/buffered-error", "HEAD");
  assert.equal(head.status, 500);
  assert.equal(head.headers.etag, undefined);
  assert.equal(head.headers["last-modified"], undefined);
  assert.equal(head.data, "");
  assert.equal(head.headers["content-encoding"], undefined);
  assert.equal(head.headers["content-length"], String(Buffer.byteLength(errorPage.data)));
  assert.equal((await h2("/")).data, "HTTP/2.0");
  console.log("Buffered error replacement and connection reuse passed");
}
