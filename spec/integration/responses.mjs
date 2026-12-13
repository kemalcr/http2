import assert from "node:assert/strict";
import { once } from "node:events";

export default async function responses({ session, h2 }) {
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

  for (const mode of ["fixed", "streamed"]) {
    const reply = await h2("/late-length/" + mode);
    assert.equal(reply.headers["content-length"], mode === "fixed" ? "6" : undefined);
    assert.equal(reply.data, "abcdef");
  }
  assert.equal((await h2("/")).data, "HTTP/2.0");
}
