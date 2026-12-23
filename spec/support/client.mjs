// Exercise Kemal with independent HTTP/1.1 and HTTP/2 implementations.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { connect } from "node:http2";
import { request as https } from "node:https";
import { once } from "node:events";

const port = Number(process.argv[2]);
const tls = { ca: readFileSync(process.argv[3]), servername: "localhost" };
const origin = `https://127.0.0.1:${port}`;

function h1(path, method = "GET", body) {
  return new Promise((resolve, reject) => {
    const alpn = path === "/" ? { ALPNProtocols: ["http/1.1"], agent: false } : {};
    const req = https({ ...tls, ...alpn, host: "127.0.0.1", port, path, method }, res => {
      assert.equal(res.httpVersion, "1.1");
      if (alpn.ALPNProtocols) assert.equal(res.socket.alpnProtocol, "http/1.1");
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

// Each scenario gets a fresh connection. Keep sibling requests on it so
// stream-local failures also exercise connection reuse.
export async function withClient(t, run) {
  const session = connect(origin, tls);
  t.after(() => session.destroy());
  await once(session, "remoteSettings");
  assert.equal(session.alpnProtocol, "h2");

  function h2(path, method = "GET", body, onData, fields = {}) {
    return new Promise((resolve, reject) => {
      const stream = session.request({ ":method": method, ":path": path, ":authority": `127.0.0.1:${port}`, ...fields });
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

  const withFreshClient = callback => withClient(t, callback);
  await run({ session, h1, h2, origin, port, tls, withFreshClient, withoutZlib: process.argv[4] === "true" });
}
