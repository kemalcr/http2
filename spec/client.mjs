import assert from "node:assert/strict";
import { readdirSync } from "node:fs";
import { test } from "node:test";
import { withClient } from "./support/client.mjs";

const directory = new URL("./integration/", import.meta.url);
const names = readdirSync(directory)
  .filter(file => file.endsWith(".mjs"))
  .map(file => file.slice(0, -4))
  .sort();

// Only shutdown stops the shared listener. Always run it last.
const scenarios = names.filter(name => name !== "shutdown");
scenarios.push("shutdown");
const selected = process.env.H2_SCENARIO;
if (selected !== undefined) {
  assert.ok(names.includes(selected), "Unknown H2_SCENARIO: " + selected);
}
for (const name of selected === undefined ? scenarios : [selected]) {
  test(name, { timeout: 15000 }, async t => {
    const { default: run } = await import(new URL(name + ".mjs", directory));
    await withClient(t, run);
  });
}
