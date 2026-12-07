import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { once } from "node:events";
import { mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:http";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";

const data = await mkdtemp(join(tmpdir(), "kowrk-update-ui-"));
const bundle = join(data, "KOWRK Update Test.app");
const executable = join(bundle, "Contents/MacOS/KOWRKDesktop");
const domain = "ru.generaldigits.kowrk.update-ui-" + randomUUID();
const ax = join(data, "desktop-ui-ax");
let pid, sessionFile, appcasts = 0, downloads = 0;
const server = createServer((request, response) => {
  if (request.url === "/appcast.xml") {
    appcasts++;
    response.setHeader("Content-Type", "application/xml");
    response.setHeader("Cache-Control", "no-store");
    response.end(`<?xml version="1.0"?>
      <rss version="2.0" xmlns:sparkle="http://sparkle.andymatuschak.org/rss/2.0/modules/sparkle/">
        <channel><title>KOWRK update fixture</title><item><title>10.9.8</title>
        <sparkle:version>100908</sparkle:version><sparkle:shortVersionString>10.9.8</sparkle:shortVersionString>
        <enclosure url="http://127.0.0.1:${server.address().port}/archive.zip" length="4096" type="application/octet-stream"/>
        </item></channel>
      </rss>`);
  } else {
    if (request.url === "/archive.zip") downloads++;
    response.writeHead(503).end();
  }
});

async function waitFor(message, check) {
  for (let attempt = 0; attempt < 48; attempt++) {
    if (check()) return;
    await delay(250);
  }
  assert.fail(message);
}

try {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const host = "http://127.0.0.1:" + server.address().port;
  const api = host + "/" + domain + "/";
  sessionFile = join(homedir(), "Library/Application Support/ru.generaldigits.kowrk.swift/Sessions",
    createHash("sha256").update(api).digest("hex"));
  execFileSync("swiftc", ["tests/desktop-ui-ax.swift", "-o", ax]);
  execFileSync("ditto", [process.argv[2] ?? "dist/KOWRK Swift.app", bundle]);
  // Only the disposable copy uses a synthetic, unsigned feed. The archive is never served.
  const plist = join(bundle, "Contents/Info.plist");
  execFileSync("plutil", ["-replace", "CFBundleIdentifier", "-string", domain, plist]);
  execFileSync("plutil", ["-replace", "SUFeedURL", "-string", host + "/appcast.xml", plist]);
  execFileSync("plutil", ["-replace", "SURequireSignedFeed", "-bool", "NO", plist]);
  execFileSync("codesign", ["--force", "--sign", "-", bundle]);
  execFileSync("open", ["-n", "--env", "KOWRK_API_URL=" + api, bundle]);
  await waitFor("Update test app did not launch", () => {
    const processes = execFileSync("ps", ["-axo", "pid=,comm="], { encoding: "utf8" });
    pid = processes.split("\n").map(line => line.trim().match(/^(\d+)\s+(.+)$/))
      .find(line => line?.[2] === executable)?.[1];
    return pid;
  });
  await waitFor("Sparkle did not find the fixture update at launch", () => downloads > 0);
  await waitFor("The workspace did not show the available version", () =>
    execFileSync("osascript", ["-", pid], {
      input: `on run argv
        tell application "System Events" to tell (first application process whose unix id is (item 1 of argv as integer))
          if exists window "KOWRK" then return entire contents of window "KOWRK"
        end tell
      end run`,
      encoding: "utf8", timeout: 5000,
    }).includes("Доступно обновление 10.9.8"));
  const button = [pid, "workspace", "Обновить…"];
  await waitFor("The workspace did not show the update button", () =>
    spawnSync(ax, button, { timeout: 5000 }).status === 0);
  const priorChecks = appcasts;
  execFileSync(ax, [...button, "press"], { timeout: 5000 });
  await waitFor("The update button did not trigger a Sparkle check", () => appcasts > priorChecks);
  console.log("Update UI: showed the available version and opened Sparkle from the main window");
} finally {
  if (pid) {
    try { process.kill(Number(pid)); } catch (error) { if (error.code !== "ESRCH") throw error; }
  }
  server.closeAllConnections();
  server.close();
  spawnSync("defaults", ["delete", domain]);
  await rm(join(homedir(), "Library/Caches", domain), { recursive: true, force: true });
  if (sessionFile) {
    for (const extension of [".json", ".lock", ".tmp"]) await rm(sessionFile + extension, { force: true });
  }
  await rm(data, { recursive: true, force: true });
}
