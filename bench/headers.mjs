// Count encrypted bytes crossing a local TCP relay after TLS and HTTP
// warmup. Keep the route, response and application headers identical.
import assert from "node:assert/strict";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { connect } from "node:http2";
import { Agent, get } from "node:https";
import { createConnection, createServer } from "node:net";

const target = Number(process.argv.at(-1));
const host = "127.0.0.1";
const tls = { ca: readFileSync(process.env.TLS_CERT), servername: "localhost" };
const deadline = setTimeout(() => { console.error("Header comparison timed out"); process.exit(1); }, 30000);
const headers = {
  accept: "application/json, text/plain, */*",
  "accept-language": "en-US,en;q=0.9,ko;q=0.8",
  "user-agent": "kemal-local-comparison/1",
  "x-application-context": "inventory,orders,notifications,preferences,search,profile",
};
const path = "/work/12345";
const requests = 250;

async function measure(protocol) {
  let sent = 0, received = 0, sockets = 0;
  const relay = createServer(client => {
    sockets++;
    const server = createConnection({ host, port: target });
    client.setNoDelay(true);
    server.setNoDelay(true);
    client.on("data", data => { sent += data.length; });
    server.on("data", data => { received += data.length; });
    client.pipe(server).pipe(client);
  });
  relay.listen(0, host);
  await once(relay, "listening");
  const port = relay.address().port;
  const agent = new Agent({ keepAlive: true, maxSockets: 1 });
  const session = protocol === "h2" ? connect(`https://${host}:${port}`, tls) : null;
  async function request() {
    let res;
    if (session) {
      res = session.request({ ":path": path, ...headers });
      res.end();
      const [fields] = await once(res, "response");
      assert.equal(fields[":status"], 200);
    } else {
      const req = get({ ...tls, host, port, path, headers, agent, ALPNProtocols: ["http/1.1"] });
      [res] = await once(req, "response");
      assert.equal(res.httpVersion, "1.1");
      assert.equal(res.statusCode, 200);
    }
    let body = "";
    for await (const part of res) body += part;
    assert.equal(body, "result-12345");
  }
  try {
    if (session) {
      await once(session, "connect");
      assert.equal(session.alpnProtocol, "h2");
    }
    for (let i = 0; i < 5; i++) await request();
    sent = received = 0;
    for (let i = 0; i < requests; i++) await request();
    assert.equal(sockets, 1);
    assert.ok(sent > 0 && received > 0);
    const bytes = { protocol, requests, sent, received, bytesPerExchange: (sent + received) / requests };
    console.log(JSON.stringify(bytes));
    return bytes;
  } finally {
    session?.close();
    agent.destroy();
    relay.close();
    await once(relay, "close");
  }
}

try {
  const http1 = await measure("http1");
  const h2 = await measure("h2");
  console.log(`Change in encrypted bytes per exchange: ${((h2.bytesPerExchange / http1.bytesPerExchange - 1) * 100).toFixed(1)}%`);
} finally {
  clearTimeout(deadline);
}
