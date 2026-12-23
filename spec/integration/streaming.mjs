import assert from "node:assert/strict";
import { once } from "node:events";
import { createGunzip, createInflate } from "node:zlib";

export default async function streaming({ session, h2, withoutZlib }) {
  const first = ": ready\n\ndata: first\ndata: π\n\n";
  const { initialWindowSize } = session.localSettings;
  for (const coding of ["identity", "gzip", "deflate"]) {
    // Even the gzip header is larger than this window. The application
    // waits for a complete decoded event before it sends the next one.
    session.settings({ initialWindowSize: coding === "identity" ? initialWindowSize : 7 });
    const fields = { "accept-encoding": coding };
    const stream = session.request({ ":path": "/events", ...fields });
    const [headers] = await once(stream, "response");
    const compressed = process.env.SPEC_GZIP && !withoutZlib && coding !== "identity";
    assert.equal(headers["content-encoding"], compressed ? coding : undefined);
    assert.equal(headers["content-length"], undefined);
    assert.equal(headers.connection, undefined);
    assert.match(headers["content-type"], /^text\/event-stream/);
    const body = compressed ? stream.pipe(coding === "gzip" ? createGunzip() : createInflate()) : stream;
    if (compressed) stream.on("error", error => body.destroy(error));
    let data = "", resumed = false;
    for await (const chunk of body.setEncoding("utf8")) {
      data += chunk;
      if (!resumed && data.includes(first)) {
        assert.equal(data, first);
        const parallel = await Promise.all([h2("/"), h2("/echo", "POST", "parallel"),
          h2("/events", "HEAD", undefined, undefined, fields)]);
        assert.deepEqual(parallel.map(r => r.data), ["HTTP/2.0", "parallel", ""]);
        assert.equal(parallel[2].status, 200);
        assert.equal((await h2("/resume")).data, "ok");
        resumed = true;
      }
    }
    assert.equal(resumed, true);
    assert.equal(data, first + "data: second\n\n");
    assert.equal(stream.rstCode, 0);
  }
  session.settings({ initialWindowSize });
  console.log("Live HTTP/2 events, compression and multiplexing passed");
}
