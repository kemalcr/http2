import assert from "node:assert/strict";
import { once } from "node:events";
import { connect, constants } from "node:http2";
import { Agent, request as https } from "node:https";
import { Duplex, Writable } from "node:stream";
import { connect as connectTLS } from "node:tls";

// Split one request frame across TLS writes. The whole frame takes
// longer than the stream timeout, but bytes keep arriving throughout.
async function slowFrame({ port, origin, tls }, headers) {
  const width = headers ? 64 : 2048;
  const socket = connectTLS({ ...tls, host: "127.0.0.1", port, ALPNProtocols: ["h2"] });
  let timer;
  const output = new Writable({
    write(chunk, encoding, done) {
      function send() {
        socket.write(chunk.subarray(0, width));
        chunk = chunk.subarray(width);
        if (chunk.length) timer = setTimeout(send, 500);
        else done();
      }
      send();
    },
  });
  const wire = Duplex.from({ readable: socket, writable: output });
  const client = connect(origin, { createConnection: () => wire });
  try {
    // Progress on the slow upload must not keep a stalled sibling alive.
    const stalled = client.request({ ":method": "POST", ":path": "/echo" });
    stalled.resume();
    const payload = Buffer.alloc(headers ? 1 : 16384, 42);
    const fields = { ":method": "POST", ":path": "/echo" };
    if (headers) fields["x-note"] = "x".repeat(600);
    const stream = client.request(fields);
    stream.end(payload);
    const chunks = [];
    for await (const chunk of stream) chunks.push(chunk);
    assert.equal(stream.rstCode, 0, headers ? "HEADERS" : "DATA");
    assert.deepEqual(Buffer.concat(chunks), payload);
    assert.equal(stalled.rstCode, constants.NGHTTP2_CANCEL);
  } finally {
    clearTimeout(timer);
    client.destroy();
    socket.destroy();
  }
}

// Hold a download on the main session. Reuse that same session as soon
// as the stream expires, independent of the slower fragmented transfers.
async function pausedDownload({ session, h2 }) {
  const { initialWindowSize } = session.localSettings;
  session.settings({ initialWindowSize: 0 });
  const blocked = session.request({ ":path": "/cancel" });
  const reset = once(blocked, "close");
  await once(blocked, "response");
  await reset;
  assert.equal(blocked.rstCode, constants.NGHTTP2_CANCEL);
  session.settings({ initialWindowSize });
  assert.equal((await h2("/cancelled")).data, "writer");
}

export default async function timeouts(client) {
  const { origin, tls } = client;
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
  try {
    const [[reason, lastId]] = await Promise.all([
      once(idle, "goaway"), fallbackExpired, pausedDownload(client),
      slowFrame(client, false), slowFrame(client, true),
    ]);
    assert.equal(reason, 0);
    assert.equal(lastId, 0);
  } finally {
    idleAgent.destroy();
    idle.destroy();
  }
  console.log("Idle sessions, stalled streams and fragmented uploads passed");
}
