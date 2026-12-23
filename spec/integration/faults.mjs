import assert from "node:assert/strict";
import { once } from "node:events";
import { connect } from "node:tls";

function frame(type, flags, id, payload = Buffer.alloc(0)) {
  const header = Buffer.alloc(9);
  header.writeUIntBE(payload.length, 0, 3);
  header[3] = type;
  header[4] = flags;
  header.writeUInt32BE(id, 5);
  return Buffer.concat([header, payload]);
}

// GET / over https with a literal authority.
const request = Buffer.concat([Buffer.from([0x82, 0x87, 0x84, 0x41, 9]), Buffer.from("localhost")]);
// The adapter rejects this scheme itself. libnghttp2 1.68 would end the whole
// connection for a field that it considers malformed.
const rejected = Buffer.concat([Buffer.from([0x82, 0x46, 3]), Buffer.from("ftp"),
  Buffer.from([0x84, 0x41, 9]), Buffer.from("localhost")]);
const overflow = Buffer.from([0x7f, 0xff, 0xff, 0xff]);
const selfDependency = id => {
  const payload = Buffer.alloc(5);
  payload.writeUInt32BE(id);
  return payload;
};

// Make the server reset every stream without sending RST_STREAM. Return the
// number of resets it sent before ending the connection.
async function provoke({ port, tls }, fault, limit, head = request) {
  const socket = connect({ ...tls, host: "127.0.0.1", port, ALPNProtocols: ["h2"] });
  let resets = 0;
  let goaway;
  let pending = Buffer.alloc(0);
  let wake = () => {};
  let closed = false;
  socket.on("error", () => {});
  socket.on("close", () => { closed = true; wake(); });
  socket.on("data", chunk => {
    pending = Buffer.concat([pending, chunk]);
    while (pending.length >= 9) {
      const size = 9 + pending.readUIntBE(0, 3);
      if (pending.length < size) break;
      if (pending[3] === 3) resets++;
      if (pending[3] === 7) goaway = pending.readUInt32BE(13);
      pending = pending.subarray(size);
    }
    wake();
  });
  try {
    await once(socket, "secureConnect");
    socket.write(Buffer.concat([Buffer.from("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"), frame(4, 0, 0)]));
    let id = 1;
    while (!closed && goaway === undefined && resets < limit) {
      const target = resets + 8;
      const batch = [];
      for (let i = 0; i < 8; i++, id += 2) batch.push(frame(1, 5, id, head), fault(id));
      socket.write(Buffer.concat(batch));
      while (!closed && goaway === undefined && resets < target) {
        await new Promise(resolve => { wake = resolve; });
      }
    }
    if (goaway !== undefined && !closed) await once(socket, "close");
    return { resets, goaway };
  } finally {
    socket.destroy();
  }
}

export default async function faults(client) {
  for (const fault of [id => frame(8, 0, id, overflow), id => frame(2, 0, id, selfDependency(id))]) {
    const occasional = await provoke(client, fault, 200);
    assert.deepEqual(occasional, { resets: 200, goaway: undefined });
    const { resets, goaway } = await provoke(client, fault, 5000);
    assert.equal(goaway, 11); // ENHANCE_YOUR_CALM
    assert.ok(resets >= 1000 && resets < 2000, "Reset " + resets + " streams");
  }
  // Requests rejected before dispatch must not end a shared connection.
  assert.deepEqual(await provoke(client, () => Buffer.alloc(0), 2400, rejected), { resets: 2400, goaway: undefined });
  // The probes use separate sockets and can outlast the test server's idle timeout.
  await client.withFreshClient(async ({ h2 }) => {
    assert.equal((await h2("/")).data, "HTTP/2.0");
  });
  console.log("Provoked stream resets are limited per connection");
}
