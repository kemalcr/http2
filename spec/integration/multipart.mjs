import assert from "node:assert/strict";
import { createHash } from "node:crypto";

export default async function multipart({ h2 }) {
  // Interleave two files larger than the initial stream window. A filter
  // parses both and short-circuits one before it reaches the route.
  await Promise.all(["accept", "decline"].map(async (action, i) => {
    const boundary = "kemal-upload-" + action;
    const file = Buffer.alloc(131073 + i);
    for (let n = 0; n < file.length; n++) file[n] = (n + i) & 255;
    const body = Buffer.concat([
      Buffer.from(`--${boundary}\r\nContent-Disposition: form-data; name="action"\r\n\r\n${action}\r\n` +
        `--${boundary}\r\nContent-Disposition: form-data; name="file"; filename="${action}.bin"\r\n` +
        "Content-Type: application/octet-stream\r\n\r\n"),
      file, Buffer.from(`\r\n--${boundary}--\r\n`)
    ]);
    const result = await h2("/multipart", "POST", body, undefined, {
      "content-type": "multipart/form-data; boundary=" + boundary
    });
    if (action === "decline") {
      assert.equal(result.status, 422);
      assert.equal(result.data, "declined");
    } else {
      assert.equal(result.status, 200);
      const hash = createHash("sha256").update(file).digest("hex");
      assert.equal(result.data, `${action}.bin ${file.length} ${hash}`);
    }
  }));
  console.log("Concurrent multipart uploads and early filter response passed");
}
