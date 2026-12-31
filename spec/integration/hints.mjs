import assert from "node:assert/strict";
import { once } from "node:events";

export default async function hints({ session, h1, h2 }) {
  // 103 has its own headers and does not commit the final response.
  const hints = [];
  const hinted = session.request({ ":path": "/hints" });
  hinted.on("headers", fields => {
    assert.equal(fields[":status"], 103);
    for (const name of ["content-length", "connection", "x-local", "x-final"]) {
      assert.equal(fields[name], undefined);
    }
    hints.push(fields.link);
  });
  const [finalHeaders] = await once(hinted, "response");
  assert.deepEqual(hints, ["</one.css>; rel=preload", "</two.css>; rel=preload"]);
  assert.equal(finalHeaders[":status"], 201);
  assert.equal(finalHeaders["x-final"], "blue  sky");
  assert.equal(finalHeaders.link, undefined);
  let hintedBody = "";
  for await (const chunk of hinted) hintedBody += chunk;
  assert.equal(hintedBody, "ready");
  assert.equal((await h1("/hints")).data, "ready");

  const blocks = [];
  const many = session.request({ ":path": "/hint-fields" });
  many.on("headers", fields => blocks.push(fields));
  const [reply] = await once(many, "response");
  assert.equal(blocks.length, 5);
  for (const [index, count] of [7, 8, 9, 32, 2].entries()) {
    const fields = blocks[index];
    assert.equal(fields[":status"], 103);
    assert.equal(Object.keys(fields).length, count);
    for (let i = 0; i < count - 1; i++) assert.equal(fields["x-hint-" + i], count + "-" + i);
  }
  assert.equal(reply[":status"], 200);
  assert.deepEqual(reply["set-cookie"], Array.from({ length: 12 }, (_, i) => `id${i}=${i}`));
  let body = "";
  for await (const chunk of many) body += chunk;
  assert.equal(body, "done");

  for (const status of [100, 101, 103, 600, 999]) {
    const bad = session.request({ ":path": "/invalid-final/" + status });
    bad.on("headers", () => assert.fail("Unexpected interim response"));
    const [fields] = await once(bad, "response");
    assert.equal(fields[":status"], 500);
    assert.equal(fields["x-discard"], undefined);
    assert.equal(fields["content-length"], "0", String(status));
    for await (const chunk of bad) assert.fail("Unexpected body of " + chunk.length + " bytes");
    assert.equal(bad.rstCode, 0);
  }
  assert.equal((await h2("/")).data, "HTTP/2.0");
  console.log("Early Hints, field whitespace and final status handling passed");
}
