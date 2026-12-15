import assert from "node:assert/strict";
import { once } from "node:events";
import { gunzipSync } from "node:zlib";

export default async function assets({ session, h2, withoutZlib }) {
  const asset = "0123456789abcdef".repeat(8192);
  const range = await h2("/asset", "GET", undefined, undefined, { range: "bytes=101-70104" });
  assert.equal(range.status, 206);
  assert.equal(range.headers["content-range"], "bytes 101-70104/131072");
  assert.equal(range.data, asset.slice(101, 70105));
  const errorPage = await h2("/error");
  for (const fields of [{}, { range: "bytes=1-4" }, { range: "bytes=150000-" }]) {
    const failed = await h2("/failed-download", "GET", undefined, undefined, fields);
    assert.equal(failed.status, 500);
    assert.equal(failed.headers["content-disposition"], undefined);
    assert.equal(failed.headers["content-range"], undefined);
    assert.equal(failed.data, errorPage.data);
  }
  const unsatisfied = await h2("/asset", "GET", undefined, undefined, { range: "bytes=150000-" });
  assert.equal(unsatisfied.status, 416);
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
  console.log("Kemal file ranges, HEAD and content encoding passed");
}
