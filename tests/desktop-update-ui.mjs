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
let streamDownload = false;
let cancelledDownloads = 0;
const installedBuild = "100901";
let deltaFrom = installedBuild;
let deltaAttempts = 0;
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
        <sparkle:deltas><enclosure url="http://127.0.0.1:${server.address().port}/archive.delta"
          sparkle:deltaFrom="${deltaFrom}" length="128" type="application/octet-stream"/></sparkle:deltas>
        </item></channel>
      </rss>`);
  } else {
    if (request.url === "/archive.delta") deltaAttempts++;
    if (request.url === "/archive.zip") {
      downloads++;
      if (streamDownload) {
        response.writeHead(200, { "Content-Type": "application/octet-stream", "Content-Length": 4096 });
        response.write(Buffer.alloc(1024));
        response.once("close", () => { if (!response.writableEnded) cancelledDownloads++; });
        return;
      }
    }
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
  // Only the disposable copy uses a synthetic, unsigned feed and incomplete downloads.
  const plist = join(bundle, "Contents/Info.plist");
  execFileSync("plutil", ["-replace", "CFBundleIdentifier", "-string", domain, plist]);
  execFileSync("plutil", ["-replace", "CFBundleVersion", "-string", installedBuild, plist]);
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
          if exists window "Коврик" then return entire contents of window "Коврик"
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
  const window = "Обновление Коврика";
  const hasButton = (label) => spawnSync(ax, [pid, window, label], { timeout: 5000 }).status === 0;
  const field = (id, attribute) => spawnSync(ax, [pid, window, id, attribute], { encoding: "utf8", timeout: 5000 });
  const press = (label) => execFileSync(ax, [pid, window, label, "press"], { timeout: 5000 });
  await waitFor("KOWRK did not show its own update window", () => hasButton("Загрузить"));
  const priorDeltas = deltaAttempts;
  const priorDownloads = downloads;
  streamDownload = true;
  press("Загрузить");
  await waitFor("Sparkle did not fall back from the matching delta to the full archive", () =>
    deltaAttempts > priorDeltas && downloads > priorDownloads);
  await waitFor("The update window did not show real download progress", () => {
    const result = field("update-transfer", "value");
    return result.status === 0 && /^1.* из /.test(result.stdout.trim());
  });
  press("Отменить");
  await waitFor("Cancelling the update did not close the download and window", () =>
    cancelledDownloads === 1 && field("update-title", "value").status !== 0);

  streamDownload = false;
  deltaFrom = "100900";
  const deltasBeforeMismatch = deltaAttempts;
  await waitFor("The update action did not become available after cancellation", () =>
    spawnSync(ax, [...button, "enabled"], { timeout: 5000 }).status === 0);
  execFileSync(ax, [...button, "press"], { timeout: 5000 });
  await waitFor("The update window did not reopen", () => hasButton("Загрузить"));
  press("Загрузить");
  await waitFor("The download error did not appear in the KOWRK window", () =>
    field("update-title", "title").stdout?.includes("Не удалось обновить Коврик") && hasButton("Закрыть"));
  assert.equal(deltaAttempts, deltasBeforeMismatch, "Sparkle must skip a delta from another build");
  press("Закрыть");
  await waitFor("Acknowledging the error did not close the update window", () =>
    field("update-title", "title").status !== 0);
  console.log("Update UI passed: KOWRK window, matching delta fallback, other-build delta skipped, download progress, cancellation and error");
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
