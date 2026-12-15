import assert from "node:assert/strict";

export default async function forms({ h2 }) {
  const json = await h2("/json", "POST", '{"name":"Kemal"}', undefined, {"content-type": "application/json"});
  assert.equal(json.data, "Kemal");
  const form = await h2("/form", "POST", "field=one+two", undefined, {"content-type": "application/x-www-form-urlencoded"});
  assert.equal(form.data, "one two");
  console.log("Parsed forms and JSON");
}
