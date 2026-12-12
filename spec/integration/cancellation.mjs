import assert from "node:assert/strict";
import { once } from "node:events";

export default async function cancellation({ session, h2 }) {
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
}
