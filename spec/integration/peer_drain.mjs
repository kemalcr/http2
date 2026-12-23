import assert from "node:assert/strict";
import { once } from "node:events";
import { connect } from "node:http2";

export default async function peerDrain({ session, origin, tls, h1 }) {
  // Keep two accepted uploads open until the client starts draining.
  const uploads = [0, 1].map(index => {
    const stream = session.request({ ":method": "POST", ":path": "/peer-drain" });
    const started = once(stream, "response");
    stream.write(String(index));
    return { stream, started };
  });
  for (const { started } of uploads) {
    const [headers] = await started;
    assert.equal(headers[":status"], 200);
  }
  // The final processed ID includes a direct response without a handler.
  const direct = session.request({ ":path": "/", expect: "unknown" });
  const [fields] = await once(direct, "response");
  assert.equal(fields[":status"], 417);
  for await (const chunk of direct) assert.fail("Unexpected body of " + chunk.length + " bytes");

  const draining = once(session, "goaway");
  const closed = once(session, "close");
  session.goaway();
  const [code, lastId] = await draining;
  assert.equal(code, 0);
  assert.equal(lastId, direct.id);
  await Promise.all(uploads.map(async ({ stream }, index) => {
    const suffix = "x".repeat(65536 + index);
    stream.end(suffix);
    let body = "";
    for await (const chunk of stream) body += chunk;
    assert.equal(body, index + suffix);
    assert.equal(stream.rstCode, 0);
  }));
  await closed;
  assert.equal((await h1("/")).data, "HTTP/1.1");

  const idle = connect(origin, tls);
  try {
    await once(idle, "remoteSettings");
    // With no active streams Node may close without reporting the
    // reciprocal GOAWAY. Any reported last stream ID must be zero.
    idle.once("goaway", (reason, id) => {
      assert.equal(reason, 0);
      assert.equal(id, 0);
    });
    const done = once(idle, "close");
    idle.goaway();
    await done;
  } finally {
    idle.destroy();
  }
}
