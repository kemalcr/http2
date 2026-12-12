import assert from "node:assert/strict";
import { once } from "node:events";
import { connect, constants } from "node:http2";
import { request as https } from "node:https";

export default async function admission({ session, h1, h2, origin, tls }) {
  // The response is complete on the wire while application cleanup still
  // owns a handler slot. Other connections must remain independent.
  const slots = session.remoteSettings.maxConcurrentStreams;
  assert.equal(slots, 16);
  assert.equal(session.remoteSettings.maxHeaderListSize, 1024);
  try {
    for (let i = 0; i < slots; i++) {
      assert.equal((await h2("/cleanup")).data, "data: done\n\n");
    }
    const busy = session.request({ ":path": "/" });
    busy.resume();
    await assert.rejects(once(busy, "response"), { code: "ERR_HTTP2_STREAM_ERROR" });
    assert.equal(busy.rstCode, constants.NGHTTP2_REFUSED_STREAM);
    assert.equal((await h1("/cleanup/one", "POST")).data, "released");
    assert.equal((await h2("/")).data, "HTTP/2.0");

    // One slot on this connection is free. Count a handler still cleaning
    // up on a disconnected session and a live HTTP/1.1 upload against the
    // server-wide limit of 17, with 15 handlers still on this session.
    const other = connect(origin, tls);
    try {
      const done = other.request({ ":path": "/cleanup" });
      const [response] = await once(done, "response");
      assert.equal(response[":status"], 200);
      done.resume();
      await once(done, "end");
      const closed = once(other, "close");
      other.close();
      await closed;
    } finally {
      other.destroy();
    }
    const held = https(origin + "/hold", { ...tls, agent: false, method: "POST" });
    try {
      held.write("held");
      const [reply] = await once(held, "response");
      assert.equal(reply.statusCode, 200);
      const extra = session.request({ ":method": "POST", ":path": "/echo", expect: "100-continue" });
      extra.on("headers", () => assert.fail("Received 100 before admission"));
      await assert.rejects(once(extra, "response"), { code: "ERR_HTTP2_STREAM_ERROR" });
      assert.equal(extra.rstCode, constants.NGHTTP2_REFUSED_STREAM);
      const full = await h1("/");
      assert.equal(full.status, 503);
      assert.equal(full.headers.connection, "close");
      assert.equal(full.data, "");
      held.end();
      let body = "";
      for await (const chunk of reply) body += chunk;
      assert.equal(body, "readyheld");
    } finally {
      held.destroy();
    }
    assert.equal((await h2("/")).data, "HTTP/2.0");
    console.log("HTTP/1.1 and HTTP/2 share handler capacity across disconnects");
  } finally {
    assert.equal((await h1("/cleanup/all", "POST")).data, "released");
  }
  console.log("Handler slots survive response completion and return on handler exit");
}
