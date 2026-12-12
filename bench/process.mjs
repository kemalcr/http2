import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { readFileSync, readdirSync, readlinkSync } from "node:fs";

const pid = process.env.SERVER_PID;
assert.match(pid, /^\d+$/);

export function sampleProcess(running) {
  let rssKiB, descriptors, sockets, semaphores = 0;
  if (process.platform === "linux") {
    const status = readFileSync(`/proc/${pid}/status`, "utf8");
    rssKiB = Number(status.match(/^VmRSS:\s+(\d+)/m)[1]);
    const directory = `/proc/${pid}/fd`;
    const files = readdirSync(directory);
    descriptors = files.length;
    sockets = files.filter(file => {
      try {
        return readlinkSync(`${directory}/${file}`).startsWith("socket:");
      } catch (error) {
        if (error.code === "ENOENT" && running) return false;
        throw error;
      }
    }).length;
  } else {
    rssKiB = Number(execFileSync("ps", ["-p", pid, "-o", "rss="], { encoding: "utf8" }));
    const out = execFileSync("lsof", ["-nP", "-a", "-p", pid, "-FftP"], { encoding: "utf8" });
    const files = out.split(/\n(?=f)/).filter(entry => /^f\d+/.test(entry));
    descriptors = files.length;
    sockets = files.filter(entry => /^PTCP$/m.test(entry)).length;
    // macOS also lists lazily allocated worker semaphores as descriptors.
    semaphores = files.filter(entry => /^tPSXSEM$/m.test(entry)).length;
  }
  assert.ok(descriptors > 0 && sockets > 0 && rssKiB > 0);
  return { descriptors, sockets, semaphores, rssKiB };
}
