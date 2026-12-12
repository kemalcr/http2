import assert from "node:assert/strict";
import { once } from "node:events";
import { connect } from "node:http2";
import { Agent, request as https } from "node:https";

export default async function timeouts({ session, h2, origin, tls }) {
  // Idle HTTP/1.1 and HTTP/2 connections and a paused download time out
  // independently while the main HTTP/2 session remains usable.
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
  const deadlineClient = connect(origin, { ...tls, settings: { initialWindowSize: 0 } });
  const idleGoaway = once(idle, "goaway");
  const blocked = deadlineClient.request({ ":path": "/cancel" });
  const reset = once(blocked, "close");
  try {
    await once(blocked, "response");
    const keepAlive = setInterval(() => session.ping(() => {}), 200);
    try {
      const [[reason, lastId]] = await Promise.all([idleGoaway, reset, fallbackExpired]);
      assert.equal(reason, 0);
      assert.equal(lastId, 0);
      assert.equal(blocked.rstCode, 8);
      assert.equal((await h2("/cancelled")).data, "writer");
    } finally {
      clearInterval(keepAlive);
    }
  } finally {
    idleAgent.destroy();
    idle.destroy();
    deadlineClient.destroy();
  }
  console.log("Idle session and blocked response timeouts passed");
}
