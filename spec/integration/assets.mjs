import assert from "node:assert/strict";
import { once } from "node:events";
import { gunzipSync, inflateSync } from "node:zlib";

export default async function assets({ session, h2, withoutZlib }) {
  for (const mode of ["close", "flush", "stream"]) {
    const tail = mode === "stream" ? Array.from({ length: 20000 }, (_, i) => i).join(",") : "";
    for (const coding of ["identity", "gzip", "deflate"]) {
      const path = "/encoded-length/" + mode;
      const fields = { "accept-encoding": coding };
      const stream = session.request({ ":path": path, ...fields });
      const [headers] = await once(stream, "response");
      assert.equal(headers[":status"], 200, mode + " " + coding);
      const chunks = [];
      for await (const chunk of stream) chunks.push(chunk);
      const bytes = Buffer.concat(chunks);
      const compressed = process.env.SPEC_GZIP && !withoutZlib && coding !== "identity";
      const decode = coding === "gzip" ? gunzipSync : inflateSync;
      assert.equal((compressed ? decode(bytes) : bytes).toString(), "π".repeat(100) + tail);
      assert.equal(headers["content-length"], mode !== "close" && compressed ? undefined : String(bytes.length));
      const head = await h2(path, "HEAD", undefined, undefined, fields);
      assert.equal(head.status, 200);
      assert.equal(head.headers["content-length"], String(bytes.length));
      assert.equal(head.headers["content-encoding"], compressed ? coding : undefined);
      assert.equal(head.data, "");
    }
  }
  const asset = "0123456789abcdef".repeat(8192);
  const range = await h2("/asset", "GET", undefined, undefined, { range: "bytes=101-70104" });
  assert.equal(range.status, 206);
  assert.equal(range.headers["accept-ranges"], "bytes");
  assert.equal(range.headers["content-range"], "bytes 101-70104/131072");
  assert.equal(range.data, asset.slice(101, 70105));
  for (const coding of ["gzip", "deflate"]) {
    // send_file can answer HEAD from the file size without reading the file.
    const accept = { "accept-encoding": coding };
    const small = await h2("/asset?small=1", "GET", undefined, undefined, accept);
    const head = await h2("/asset?small=1", "HEAD", undefined, undefined, accept);
    assert.equal(small.headers["content-encoding"], undefined);
    assert.equal(small.data, "a".repeat(100));
    assert.equal(head.headers["content-encoding"], undefined);
    assert.equal(head.headers["content-length"], String(Buffer.byteLength(small.data)));
    const part = await h2("/asset", "GET", undefined, undefined, {
      range: "bytes=1-4", "accept-encoding": coding,
    });
    assert.equal(part.status, 206);
    assert.equal(part.headers["content-range"], "bytes 1-4/131072");
    assert.equal(part.headers["content-encoding"], undefined);
    assert.equal(part.headers["content-length"], "4");
    assert.equal(part.data, "1234");
  }
  const errorPage = await h2("/error");
  for (const [method, fields] of [
    ["GET", {}], ["GET", { range: "bytes=1-4" }], ["GET", { range: "bytes=150000-" }], ["HEAD", {}],
  ]) {
    const failed = await h2("/failed-download", method, undefined, undefined, fields);
    assert.equal(failed.status, 500);
    for (const field of ["content-disposition", "content-range", "accept-ranges", "content-location"]) {
      assert.equal(failed.headers[field], undefined, field);
    }
    assert.equal(failed.data, method === "HEAD" ? "" : errorPage.data);
    assert.equal(failed.headers["content-length"], String(Buffer.byteLength(errorPage.data)));
  }
  const unsatisfied = await h2("/asset", "GET", undefined, undefined, { range: "bytes=150000-" });
  assert.equal(unsatisfied.status, 416);
  assert.equal(unsatisfied.headers["accept-ranges"], "bytes");
  assert.equal(unsatisfied.headers["content-range"], "bytes */131072");
  assert.equal(unsatisfied.data, "");
  const metadata = await h2("/asset", "HEAD");
  assert.equal(metadata.data, "");
  assert.equal(metadata.headers["content-length"], String(asset.length));
  const download = session.request({ ":path": "/asset", "accept-encoding": "gzip" });
  const [fields] = await once(download, "response");
  assert.equal(fields[":status"], 200);
  const chunks = [];
  for await (const part of download) chunks.push(part);
  const bytes = Buffer.concat(chunks);
  if (withoutZlib) {
    assert.equal(fields["content-encoding"], undefined);
    assert.equal(bytes.toString(), asset);
  } else {
    assert.equal(fields["content-encoding"], "gzip");
    assert.equal(gunzipSync(bytes).toString(), asset);
  }
  if (process.env.SPEC_GZIP && !withoutZlib) {
    for (const [accept, coding, decode] of [
      ["gzip", "gzip", gunzipSync], ["deflate", "deflate", inflateSync], ["identity", undefined, b => b],
    ]) {
      for (const [query, vary] of [["", "Origin, Accept-Encoding"], ["?flush=1&vary=*", "*"]]) {
        const path = "/late-fields" + query;
        const stream = session.request({ ":path": path, "accept-encoding": accept });
        const [fields] = await once(stream, "response");
        const chunks = [];
        for await (const chunk of stream) chunks.push(chunk);
        const body = Buffer.concat(chunks);
        assert.equal(decode(body).toString(), "buffered");
        const head = await h2(path, "HEAD", undefined, undefined, { "accept-encoding": accept });
        for (const headers of [fields, head.headers]) {
          assert.equal(headers["content-encoding"], coding);
          assert.equal(headers.vary, vary);
          assert.equal(headers.etag, coding ? `W/"final-${coding}"` : 'W/"final"');
        }
        assert.equal(head.headers["content-length"], String(body.length));
      }
    }
    const text = "Hello World!".repeat(500);
    for (const [accept, coding] of [
      ["gzip;q=0, identity;q=1", undefined],
      ["gzip;q=0, deflate;q=1", "deflate"],
      ["deflate;q=0.5, gzip", "gzip"],
    ]) {
      const stream = session.request({ ":path": "/dynamic", "accept-encoding": accept });
      const [headers] = await once(stream, "response");
      assert.equal(headers["content-encoding"], coding);
      assert.equal(headers.vary, "Origin, Accept-Encoding");
      const parts = [];
      for await (const part of stream) parts.push(part);
      const body = Buffer.concat(parts);
      if (coding === "gzip") {
        assert.equal(headers.etag, '"page-v1-gzip"');
        // MTIME must be independent of the request's wall clock.
        assert.equal(body.readUInt32LE(4), 0);
      }
      if (coding === "deflate") assert.equal(headers.etag, '"page-v1-deflate"');
      const decode = coding === "gzip" ? gunzipSync : inflateSync;
      assert.equal((coding ? decode(body) : body).toString(), text);
      const head = await h2("/dynamic", "HEAD", undefined, undefined, { "accept-encoding": accept });
      assert.equal(head.headers["content-encoding"], coding);
      assert.equal(head.headers["content-length"], String(body.length));
    }
    const accept = { "accept-encoding": "gzip" };
    const get = await h2("/dynamic?flush=1", "GET", undefined, undefined, accept);
    const head = await h2("/dynamic?flush=1", "HEAD", undefined, undefined, accept);
    assert.equal(get.data, text);
    assert.equal(get.headers.vary, "Origin, Accept-Encoding");
    assert.equal(get.headers["content-encoding"], undefined);
    assert.equal(head.headers["content-encoding"], undefined);
    assert.equal(head.headers["content-length"], String(Buffer.byteLength(get.data)));
  }
  console.log("Kemal file ranges, HEAD and content encoding passed");
}
