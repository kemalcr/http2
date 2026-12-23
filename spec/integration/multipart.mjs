import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { once } from "node:events";
import { constants } from "node:http2";

export default async function multipart({ h2, session }) {
  function upload(action, i) {
    const boundary = "kemal-upload-" + action;
    const file = Buffer.alloc(131073 + i);
    for (let n = 0; n < file.length; n++) file[n] = (n + i) & 255;
    const body = Buffer.concat([
      Buffer.from(`--${boundary}\r\nContent-Disposition: form-data; name="action"\r\n\r\n${action}\r\n` +
        `--${boundary}\r\nContent-Disposition: form-data; name="file"; filename="${action}.bin"\r\n` +
        "Content-Type: application/octet-stream\r\n\r\n"),
      file, Buffer.from(`\r\n--${boundary}--\r\n`)
    ]);
    const fields = { "content-type": "multipart/form-data; boundary=" + boundary };
    const hash = createHash("sha256").update(file).digest("hex");
    return { body, fields, hash, size: file.length };
  }

  // Interleave files larger than the stream window, including two filter exits.
  await Promise.all(["accept", "decline", "error"].map(async (action, i) => {
    const { body, fields, hash, size } = upload(action, i);
    const result = await h2("/multipart", "POST", body, undefined, fields);
    if (action === "decline") {
      assert.equal(result.status, 422);
      assert.equal(result.data, "declined");
    } else if (action === "error") {
      assert.equal(result.status, 500);
    } else {
      assert.equal(result.status, 200);
      assert.equal(result.data, `${action}.bin ${size} ${hash}`);
    }
  }));

  const finished = upload("finish", 3);
  const early = await h2("/multipart", "POST", finished.body, undefined, finished.fields);
  assert.equal(early.data, "ready");
  assert.equal((await h2("/multipart/verify?release=1")).data, finished.hash);

  // Withhold download credit after the POST has been parsed. The handler
  // reads the temporary file only after the blocked write is cancelled.
  const cancelled = upload("cancel", 4);
  const { initialWindowSize } = session.localSettings;
  session.settings({ initialWindowSize: 16 });
  const stream = session.request({ ":path": "/multipart", ":method": "POST", ...cancelled.fields });
  stream.pause();
  stream.end(cancelled.body);
  const [headers] = await once(stream, "response");
  assert.equal(headers[":status"], 200);
  const closed = once(stream, "close");
  stream.close(constants.NGHTTP2_CANCEL);
  await closed;
  session.settings({ initialWindowSize });
  assert.equal((await h2("/multipart/verify")).data, cancelled.hash);
  console.log("Multipart file lifetime across filter exits, completion and cancellation passed");
}
