import assert from "node:assert/strict";

export default async function streaming({ h2 }) {
  let firstEvent;
  const started = new Promise(resolve => { firstEvent = resolve; });
  const events = h2("/events", "GET", undefined, data => {
    if (data.includes("first")) firstEvent();
  });
  await started;
  const parallel = await Promise.all([h2("/"), h2("/echo", "POST", "parallel")]);
  assert.deepEqual(parallel.map(r => r.data), ["HTTP/2.0", "parallel"]);
  assert.equal((await h2("/resume")).data, "ok");
  const result = await events;
  assert.equal(result.headers.connection, undefined);
  assert.equal(result.data, "data: first\n\ndata: second\n\n");
  console.log("HTTP/2 streaming and multiplexing passed");
}
