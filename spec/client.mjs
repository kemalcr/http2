// Exercise Kemal with independent HTTP/1.1 and HTTP/2 implementations.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { connect } from "node:http2";
import { request as https } from "node:https";
import { once } from "node:events";

const port = Number(process.argv[2]);
const tls = { ca: readFileSync(process.argv[3]), servername: "localhost" };
const deadline = setTimeout(() => {
  console.error("Timed out waiting for the server");
  process.exit(1);
}, 15000);

const session = connect(`https://127.0.0.1:${port}`, tls);
function h2(path, method = "GET", body, onData) {
  return new Promise((resolve, reject) => {
    const stream = session.request({ ":method": method, ":path": path, ":authority": `127.0.0.1:${port}` });
    let headers, data = "";
    stream.on("response", fields => { headers = fields; });
    stream.setEncoding("utf8");
    stream.on("data", part => {
      data += part;
      onData?.(data);
    });
    stream.on("error", reject);
    stream.on("end", () => resolve({ status: headers?.[":status"], headers, data }));
    stream.end(body);
  });
}

function h1(path, method = "GET", body) {
  return new Promise((resolve, reject) => {
    const req = https({ ...tls, host: "127.0.0.1", port, path, method }, res => {
      assert.equal(res.httpVersion, "1.1");
      let data = "";
      res.setEncoding("utf8");
      res.on("data", part => { data += part; });
      res.on("error", reject);
      res.on("end", () => resolve({ status: res.statusCode, headers: res.headers, data }));
    });
    req.on("error", reject);
    req.end(body);
  });
}

try {
  await once(session, "connect");
  assert.equal(session.alpnProtocol, "h2");
  for (const [request, version] of [[h1, "HTTP/1.1"], [h2, "HTTP/2.0"]]) {
    assert.equal((await request("/")).data, version);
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
    assert.equal((await request("/large")).data, "x".repeat(100_000));
    console.log(`${version} routes passed`);
  }

  const { headers } = await h2("/headers");
  assert.equal(headers["x-public"], "keep");
  assert.match(headers["set-cookie"][0], /^session=hello/);
  for (const field of ["connection", "keep-alive", "x-local", "transfer-encoding"]) {
    assert.equal(headers[field], undefined);
  }

  let firstEvent;
  const started = new Promise(resolve => { firstEvent = resolve; });
  const events = h2("/events", "GET", undefined, data => {
    if (data.includes("first")) firstEvent();
  });
  await started;
  const parallel = await Promise.all([h2("/"), h2("/echo", "POST", "parallel")]);
  assert.deepEqual(parallel.map(r => r.data), ["HTTP/2.0", "parallel"]);
  assert.equal((await h2("/resume")).data, "ok");
  const result = await events;
  assert.equal(result.headers.connection, undefined);
  assert.equal(result.data, "data: first\n\ndata: second\n\n");
  console.log("HTTP/2 streaming and multiplexing passed");
} finally {
  clearTimeout(deadline);
  session.destroy();
}
