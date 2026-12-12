import assert from "node:assert/strict";
import { once } from "node:events";
import { constants } from "node:http2";

export default async function headers({ session, h2 }) {
  const { headers } = await h2("/headers");
  assert.equal(headers["x-public"], "keep");
  assert.match(headers["set-cookie"][0], /^session=hello/);
  for (const field of ["connection", "keep-alive", "x-local", "transfer-encoding"]) {
    assert.equal(headers[field], undefined);
  }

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
  await assert.rejects(once(mismatch, "response"), { code: "ERR_HTTP2_STREAM_ERROR" });
  assert.equal(mismatch.rstCode, constants.NGHTTP2_PROTOCOL_ERROR);
  assert.equal((await h2("/")).data, "HTTP/2.0");
  console.log("Authority comparison preserves the session");
}
