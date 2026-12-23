import assert from "node:assert/strict";
import { once } from "node:events";
import { gunzipSync, inflateSync } from "node:zlib";

export default async function wrappers({ session, h2, withoutZlib }) {
  for (const mode of ["forward", "implicit", "explicit", "discard", "flush", "reset"]) {
    const path = "/wrapped/" + mode;
    for (const coding of ["identity", "gzip", "deflate"]) {
      const fields = { "accept-encoding": coding };
      const stream = session.request({ ":path": path, ...fields });
      const [headers] = await once(stream, "response");
      const chunks = [];
      for await (const chunk of stream) chunks.push(chunk);
      const body = Buffer.concat(chunks);
      const encoded = mode !== "reset" && process.env.SPEC_GZIP && !withoutZlib && coding !== "identity";
      const decode = coding === "gzip" ? gunzipSync : inflateSync;
      const expected = mode === "flush" ? "final-tail" : "final";
      assert.equal((encoded ? decode(body) : body).toString(), expected, mode);
      const head = await h2(path, "HEAD", undefined, undefined, fields);
      const observed = { forward: "draftfinal", discard: "draftfinal", reset: "draft" };
      for (const reply of [headers, head.headers]) {
        assert.equal(reply[":status"], 200);
        assert.equal(reply["x-observed"], observed[mode] ?? "final");
        assert.equal(reply["content-encoding"], encoded ? coding : undefined);
        assert.equal(reply.etag, encoded ? `"v2-${coding}"` : '"v2"');
      }
      assert.equal(headers["content-length"], mode === "flush" ? undefined : String(body.length));
      assert.equal(head.headers["content-length"], String(body.length));
      assert.equal(head.data, "");
    }
  }
}
