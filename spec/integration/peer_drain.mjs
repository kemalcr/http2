import assert from "node:assert/strict";
import { once } from "node:events";
import { connect } from "node:tls";

export default async function peerDrain({ session, port, tls, h1 }) {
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

  // With no open streams Node can stop reading after sending GOAWAY.
  // Read the server's reply and EOF directly on the TLS socket.
  const idle = connect({ ...tls, host: "127.0.0.1", port, ALPNProtocols: ["h2"] });
  try {
    await once(idle, "secureConnect");
    assert.equal(idle.alpnProtocol, "h2");
    const settings = Buffer.alloc(9);
    settings[3] = 4; // Empty SETTINGS frame
    const goaway = Buffer.alloc(17);
    goaway[2] = 8; // Eight bytes for last stream ID and error code, both zero.
    goaway[3] = 7;
    idle.write(Buffer.concat([Buffer.from("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"), settings, goaway]));

    const chunks = [];
    for await (const chunk of idle) chunks.push(chunk);
    // The listener sends its own SETTINGS first. With no streams its
    // final frame must match the client's zero-ID, NO_ERROR GOAWAY.
    assert.deepEqual(Buffer.concat(chunks).subarray(-goaway.length), goaway);
  } finally {
    idle.destroy();
  }
}
