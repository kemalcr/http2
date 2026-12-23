import assert from "node:assert/strict";
import { once } from "node:events";

export default async function windows({ session, h2 }) {
  const original = session.localSettings.initialWindowSize;
  function resize(initialWindowSize) {
    return new Promise((resolve, reject) => {
      session.settings({ initialWindowSize }, error => error ? reject(error) : resolve());
    });
  }

  // The final flush leaves no DATA bytes for close. Even an empty EOF
  // must reach the client when the stream has no more send credit.
  for (const size of [0, 5, 16384]) {
    await resize(size);
    const stream = session.request({ ":path": "/window?size=" + size });
    const [fields] = await once(stream, "response");
    assert.equal(fields[":status"], 200);
    let body = "";
    for await (const chunk of stream) body += chunk;
    assert.equal(body, "x".repeat(size));
    assert.equal(stream.rstCode, 0);
  }

  // Shrinking an active stream's window can leave fewer credits than
  // bytes already sent. Closing it requires no more DATA.
  await resize(original);
  const shrinking = session.request({ ":path": "/window?size=7&hold=1" });
  let prefix = "";
  for await (const part of shrinking) {
    prefix += part;
    if (prefix.length === 7) {
      await resize(0);
      assert.equal((await h2("/window/release")).status, 204);
    }
  }
  assert.equal(prefix, "xxxxxxx");
  assert.equal(shrinking.rstCode, 0);

  // A zero receive window still permits uploads and header-only replies.
  const upload = session.request({ ":method": "POST", ":path": "/echo" });
  const bytes = Buffer.alloc(131073, 0x81);
  upload.end(bytes);
  const [headers] = await once(upload, "response");
  assert.equal(headers[":status"], 200);
  const sibling = await h2("/", "HEAD");
  assert.equal(sibling.status, 200);
  assert.equal(sibling.data, "");
  assert.equal(upload.closed, false);
  assert.equal(upload.readableLength, 0);
  await resize(original);
  const chunks = [];
  for await (const chunk of upload) chunks.push(chunk);
  assert.deepEqual(Buffer.concat(chunks), bytes);
  assert.equal(upload.rstCode, 0);
  assert.equal((await h2("/")).data, "HTTP/2.0");
}
