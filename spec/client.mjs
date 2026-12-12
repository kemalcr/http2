import assert from "node:assert/strict";
import { test } from "node:test";
import { withClient } from "./integration/client.mjs";
import routing from "./integration/routing.mjs";
import admission from "./integration/admission.mjs";
import headers from "./integration/headers.mjs";
import hints from "./integration/hints.mjs";
import responses from "./integration/responses.mjs";
import assets from "./integration/assets.mjs";
import forms from "./integration/forms.mjs";
import multipart from "./integration/multipart.mjs";
import uploads from "./integration/uploads.mjs";
import cancellation from "./integration/cancellation.mjs";
import timeouts from "./integration/timeouts.mjs";
import streaming from "./integration/streaming.mjs";
import shutdown from "./integration/shutdown.mjs";

// The listener is shared. Only the final scenario stops it.
const scenarios = {
  routing,
  admission,
  headers,
  hints,
  responses,
  assets,
  forms,
  multipart,
  uploads,
  cancellation,
  timeouts,
  streaming,
  shutdown,
};
const selected = process.env.H2_SCENARIO;
if (selected !== undefined) {
  assert.ok(Object.hasOwn(scenarios, selected), "Unknown H2_SCENARIO: " + selected);
}
for (const [name, run] of Object.entries(scenarios)) {
  if (selected === undefined || selected === name) {
    test(name, { timeout: 15000 }, t => withClient(t, run));
  }
}
