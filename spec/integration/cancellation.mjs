import assert from "node:assert/strict";
import { once } from "node:events";
import { connect } from "node:http2";
import { connect as connectTLS } from "node:tls";

export default async function cancellation({ session, h2, origin, port, tls }) {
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

  // Leave enough credit for the upload handler's greeting, but hold
  // the download in its first write. Disconnect both without RST_STREAM.
  const socket = connectTLS({ ...tls, host: "127.0.0.1", port, ALPNProtocols: ["h2"] });
  const other = connect(origin, { createConnection: () => socket, settings: { initialWindowSize: 16 } });
  try {
    await once(other, "remoteSettings");
    const reader = other.request({ ":method": "POST", ":path": "/cancel-upload" });
    const writer = other.request({ ":path": "/cancel" });
    writer.pause();
    const [[greeting], [headers]] = await Promise.all([once(reader, "data"), once(writer, "response")]);
    assert.equal(greeting.toString(), "ready");
    assert.equal(headers[":status"], 200);
    assert.equal((await h2("/")).data, "HTTP/2.0");
    reader.on("error", () => {});
    writer.on("error", () => {});
    const disconnected = once(other, "close");
    socket.destroy();
    await disconnected;
    const results = await Promise.all([h2("/cancelled"), h2("/cancelled")]);
    assert.deepEqual(results.map(reply => reply.data).sort(), ["reader-reset", "writer"]);
    assert.equal((await h2("/")).data, "HTTP/2.0");
  } finally {
    other.destroy();
    socket.destroy();
  }
}
