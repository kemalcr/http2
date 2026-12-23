import assert from "node:assert/strict";

export default async function routing({ h1, h2, port, session }) {
  const empty = await h1("/body-state", "POST", "");
  assert.equal(empty.data, "0 eof");
  const partial = await h1("/body-state", "POST", "AB");
  assert.equal(partial.data, "2 65");
  assert.equal(partial.headers.connection, "close");
  assert.equal((await h1("/echo", "POST", "next")).data, "next");
  for (const [fields, expected] of [
    [{ "content-length": "0" }, empty.data],
    [{}, "unknown absent"],
  ]) {
    const request = session.request({ ":path": "/body-state", ":method": "POST", ...fields }, { endStream: true });
    let data = "";
    for await (const chunk of request) data += chunk;
    assert.equal(data, expected);
  }
  const body = await h2("/body-state", "POST", "A", undefined, { "content-length": "1" });
  assert.equal(body.data, "1 65");
  for (const [request, version] of [[h1, "HTTP/1.1"], [h2, "HTTP/2.0"]]) {
    assert.equal((await request("/")).data, version);
    const addresses = await request("/addresses");
    const [remote, local] = addresses.data.split(" ");
    assert.equal(local, `127.0.0.1:${port}`);
    assert.match(remote, /^127\.0\.0\.1:\d+$/);
    if (request === h2) assert.equal(remote, `127.0.0.1:${session.socket.localPort}`);
    const hello = await request("/hello/kemal?q=ok");
    assert.equal(hello.data, `kemal ok 127.0.0.1:${port}`);
    assert.deepEqual(hello.headers["set-cookie"], ["one=1", "two=2"]);
    assert.equal((await request("/echo", "POST", "hello")).data, "hello");
    assert.equal((await request("/missing")).status, 404);
    const wrong = await request("/", "POST");
    assert.equal(wrong.status, 405);
    assert.match(wrong.headers.allow, /GET/);
    const error = await request("/error");
    assert.equal(error.status, 500);
    assert.ok(!error.data.includes("discard me"));
    const head = await request("/", "HEAD");
    assert.equal(head.headers["content-length"], String(version.length));
    assert.equal(head.data, "");
    assert.equal((await request("/empty")).status, 204);
    assert.equal((await request("/cached")).status, 304);
    const redirect = await request("/redirect");
    assert.equal(redirect.status, 302);
    assert.equal(redirect.headers.location, "/");
    assert.equal((await request("/large")).data, "x".repeat(100_000));
    console.log(`${version} routes passed`);
  }
}
