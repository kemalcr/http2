import assert from "node:assert/strict";
import { once } from "node:events";
import { constants } from "node:http2";

export default async function middlewareErrors({ session, h1, h2 }) {
  const fallback = await h1("/storage-error");
  assert.equal(fallback.status, 500);
  const error = await h2("/storage-error");
  assert.equal(error.status, 500);
  assert.equal(error.headers["x-draft"], undefined);
  assert.equal(error.data, fallback.data);
  assert.doesNotMatch(error.data, /unfinished|storage/);
  const head = await h2("/storage-error", "HEAD");
  assert.equal(head.status, 500);
  assert.equal(head.headers["content-length"], String(Buffer.byteLength(error.data)));
  assert.equal(head.data, "");

  const hinted = session.request({ ":path": "/storage-error/hint" });
  const hints = [];
  hinted.on("headers", fields => hints.push(fields[":status"]));
  const [final] = await once(hinted, "response");
  assert.deepEqual(hints, [103]);
  assert.equal(final[":status"], 500);
  assert.equal(final.link, undefined);
  let body = "";
  for await (const chunk of hinted) body += chunk;
  assert.equal(body, error.data);

  for (const path of ["/storage-error/late", "/client-error"]) {
    const stream = session.request({ ":path": path });
    const statuses = [];
    stream.on("response", headers => statuses.push(headers[":status"]));
    stream.resume();
    const [failure] = await once(stream, "error");
    assert.equal(failure.code, "ERR_HTTP2_STREAM_ERROR");
    assert.equal(stream.rstCode, constants.NGHTTP2_INTERNAL_ERROR);
    assert.deepEqual(statuses, path === "/client-error" ? [] : [200]);
    assert.equal((await h2("/")).data, "HTTP/2.0");
  }
}
