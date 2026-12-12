import assert from "node:assert/strict";
import { once } from "node:events";

export default async function forms({ session, h2 }) {
  const json = await h2("/json", "POST", '{"name":"Kemal"}', undefined, {"content-type": "application/json"});
  assert.equal(json.data, "Kemal");
  const form = await h2("/form", "POST", "field=one+two", undefined, {"content-type": "application/x-www-form-urlencoded"});
  assert.equal(form.data, "one two");
  assert.equal((await h2("/fixed")).data, "abcdef");
  const partial = session.request({":path": "/partial"});
  partial.resume();
  const [failure] = await once(partial, "error");
  assert.equal(failure.code, "ERR_HTTP2_STREAM_ERROR");
  assert.equal(partial.rstCode, 2);
  assert.equal((await h2("/")).data, "HTTP/2.0");
  console.log("Parsed forms and JSON, streamed a fixed body and isolated a failed response");
}
