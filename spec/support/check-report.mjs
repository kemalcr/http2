// h2spec v2.6.0 can skip flow-control cases for a short response and
// still exit successfully. Require distinct cases from all three suites.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const report = readFileSync(process.argv[2], "utf8");
assert.match(report, /<\/testsuites>\s*$/, "Incomplete h2spec report");
assert.doesNotMatch(report, /<(?:skipped|failure|error)\b/, "Unsuccessful h2spec case");
const suites = new Map();
for (const [tag] of report.matchAll(/<testcase\s+[^>]+>/g)) {
  const name = tag.match(/\bclassname="([^"]+)"/)?.[1];
  const path = tag.match(/\bpackage="([^"]+)"/)?.[1];
  assert.ok(name && path, "Incomplete h2spec case");
  const group = path.split("/")[0];
  if (!suites.has(group)) suites.set(group, new Set());
  suites.get(group).add(`${path}/${name}`);
}
for (const [group, expected] of Object.entries({ generic: 44, http2: 95, hpack: 8 })) {
  const count = suites.get(group)?.size || 0;
  assert.ok(count >= expected, `Expected at least ${expected} ${group} cases, found ${count}`);
}
