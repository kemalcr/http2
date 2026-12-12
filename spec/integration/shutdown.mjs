import assert from "node:assert/strict";
import { once } from "node:events";
import { connect } from "node:http2";
import { Agent, request as https } from "node:https";

export default async function shutdown({ session, h2, origin, tls }) {
  // Keep one HTTP/1.1 connection idle and another inside a route while
  // the HTTP/2 request below stops the listener.
  const agent = new Agent({ keepAlive: true, maxSockets: 1 });
  const standby = https(origin + "/", { ...tls, agent });
  standby.end();
  const [ready] = await once(standby, "response");
  const socket = ready.socket;
  const idleClosed = once(socket, "close");
  ready.resume();
  await once(ready, "end");
  assert.ok(!socket.destroyed);
  const active = https(origin + "/fallback-drain", { ...tls, agent: false });
  active.end();
  const [fallback] = await once(active, "response");
  fallback.setEncoding("utf8");
  let fallbackBody = "";
  fallback.on("data", chunk => { fallbackBody += chunk; });
  const fallbackDone = once(fallback, "end");

  const slow = connect(origin, { ...tls, settings: { initialWindowSize: 0 } });
  const hanging = slow.request({ ":path": "/blocked-at-shutdown" });
  await once(hanging, "response");
  const disconnected = new Promise(resolve => {
    hanging.on("error", () => {});
    slow.on("error", () => {});
    slow.once("close", resolve);
  });
  const start = performance.now();
  const goaway = once(session, "goaway");
  const drain = h2("/drain");
  const [code, lastId] = await goaway;
  assert.equal(code, 0);
  assert.ok(lastId > 0);
  assert.equal((await drain).data, "data: starting\n\ndata: finished\n\n");
  await fallbackDone;
  assert.equal(fallbackBody, "data: ready\n\ndata: finished\n\n");
  await disconnected;
  assert.ok(socket.destroyed, "Idle HTTP/1.1 keep-alive survived shutdown");
  await idleClosed;
  agent.destroy();
  const elapsed = performance.now() - start;
  assert.ok(elapsed >= 450 && elapsed < 1800, `Unexpected shutdown time: ${elapsed}ms`);
  console.log("GOAWAY, response drain and forced shutdown deadline passed");
}
