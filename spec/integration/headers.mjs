import assert from "node:assert/strict";
import { once } from "node:events";
import { constants } from "node:http2";

export default async function headers({ session, h2 }) {
  const { headers } = await h2("/headers");
  assert.equal(headers["x-public"], "keep");
  assert.equal(headers.date, "Wed, 21 Oct 2015 07:28:00 GMT");
  const direct = await h2("/direct-status");
  assert.equal(direct.status, 201);
  const rejected = await h2("/echo", "POST", "", undefined, { expect: "unknown" });
  assert.equal(rejected.status, 417);
  for (const response of [direct, rejected]) {
    assert.equal(new Date(response.headers.date).toUTCString(), response.headers.date);
  }
  assert.match(headers["set-cookie"][0], /^session=hello/);
  for (const field of ["connection", "keep-alive", "x-local", "transfer-encoding"]) {
    assert.equal(headers[field], undefined);
  }

  // Each field costs its name and value in bytes plus 32 bytes. Use an
  // explicit authority so the boundary doesn't depend on the local port.
  const base = { ":scheme": "https", ":authority": "example.org" };
  const budget = fields => Object.entries(fields).reduce(
    (left, [name, value]) => left - name.length - value.length - 32,
    session.remoteSettings.maxHeaderListSize,
  );
  for (const trailers of [false, true]) {
    const initial = trailers
      ? { ...base, ":method": "POST", ":path": "/echo" }
      : { ...base, ":method": "GET", ":path": "/" };
    const remaining = budget({ ...initial, "x-note": "" });
    function request(size) {
      const metadata = { "x-note": "a".repeat(size) };
      if (!trailers) return session.request({ ...initial, ...metadata });
      const upload = session.request(initial, { waitForTrailers: true });
      upload.once("wantTrailers", () => upload.sendTrailers(metadata));
      upload.end("hello");
      return upload;
    }

    const exact = request(remaining);
    const [response] = await once(exact, "response");
    assert.equal(response[":status"], 200);
    let data = "";
    for await (const part of exact) data += part;
    assert.equal(data, trailers ? "hello" : "HTTP/2.0");

    const stream = request(remaining + 1);
    stream.on("response", () => assert.fail("Over-budget request received a response"));
    const closed = once(stream, "close");
    stream.resume();
    try {
      await closed;
      assert.equal(stream.rstCode, constants.NGHTTP2_CANCEL);
    } catch (error) {
      // Some libnghttp2 builds enforce the advertised limit before our
      // header callback. Only the initial block exceeds it on its own.
      if (trailers || error.code !== "ERR_HTTP2_STREAM_ERROR") throw error;
      assert.equal(stream.rstCode, constants.NGHTTP2_PROTOCOL_ERROR);
    }
    assert.equal((await h2("/")).data, "HTTP/2.0");
  }
  console.log("Header and trailer limits preserve the session");

  const authority = { ":authority": "EXAMPLE.org:443", host: "example.org" };
  const normalized = await h2("/hello/target?q=ok", "GET", undefined, undefined, authority);
  assert.equal(normalized.data, "target ok EXAMPLE.org:443");
  // An unparseable port must not take down the session either.
  for (const target of ["example.org", "other.example.org:99999999999"]) {
    const mismatch = session.request({ ":path": "/", ":authority": target, host: "other.example.org" });
    mismatch.resume();
    await assert.rejects(once(mismatch, "response"), { code: "ERR_HTTP2_STREAM_ERROR" });
    assert.equal(mismatch.rstCode, constants.NGHTTP2_PROTOCOL_ERROR);
    assert.equal((await h2("/")).data, "HTTP/2.0");
  }
  // With another scheme libnghttp2 accepts a path without a leading slash.
  const foreign = session.request({ ":path": "hello/target", ":scheme": "ftp" });
  foreign.resume();
  await assert.rejects(once(foreign, "response"), { code: "ERR_HTTP2_STREAM_ERROR" });
  assert.equal(foreign.rstCode, constants.NGHTTP2_PROTOCOL_ERROR);
  assert.equal((await h2("/")).data, "HTTP/2.0");
  console.log("Target validation preserves the session");
}
