import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { once } from "node:events";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";

async function buildToneApp(directory) {
  const contents = join(directory, "KOWRK QA Tone.app", "Contents");
  await Promise.all(["Resources", "MacOS"].map(name => mkdir(join(contents, name), { recursive: true })));
  const tone = Buffer.alloc(44 + 48000 * 2);
  tone.write("RIFF", 0);
  tone.writeUInt32LE(tone.length - 8, 4);
  tone.write("WAVEfmt ", 8);
  tone.writeUInt32LE(16, 16);
  tone.writeUInt16LE(1, 20);
  tone.writeUInt16LE(1, 22);
  tone.writeUInt32LE(48000, 24);
  tone.writeUInt32LE(96000, 28);
  tone.writeUInt16LE(2, 32);
  tone.writeUInt16LE(16, 34);
  tone.write("data", 36);
  tone.writeUInt32LE(tone.length - 44, 40);
  for (let i = 0; i < 48000; i++) {
    tone.writeInt16LE(Math.round(4096 * Math.sin(2 * Math.PI * 997 * i / 48000)), 44 + i * 2);
  }
  await writeFile(join(contents, "Resources", "tone.wav"), tone);
  await writeFile(join(contents, "Info.plist"), `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>QATone</string>
<key>CFBundleIdentifier</key><string>ru.generaldigits.kowrk.livetest.tone</string>
<key>CFBundleName</key><string>KOWRK QA Tone</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>`);
  const executable = join(contents, "MacOS", "QATone");
  execFileSync("swiftc", ["-parse-as-library", "tests/fixtures/ScreenAudioTone.swift", "-o", executable]);
  return executable;
}

export async function verifyScreenMedia({ data, chat, peer, post, press, hasButton, hasElement, enabled, snapshot, waitFor, videoFocusOnly, peerURL, callQuality, windowID }) {
  const liveKitScript = (await readFile("web/mobile.html", "utf8"))
    .match(/<script defer src="([^"]*livekit-client[^"]*)"\s+integrity="sha384-([^"]+)"/);
  assert.ok(liveKitScript, "The browser LiveKit dependency must be pinned with an integrity hash");
  const sdkResponse = await fetch(liveKitScript[1]);
  assert.ok(sdkResponse.ok, "Could not load the pinned LiveKit SDK");
  const sdk = Buffer.from(await sdkResponse.arrayBuffer());
  assert.equal(createHash("sha384").update(sdk).digest("base64"), liveKitScript[2]);
  const probeScript = await readFile(videoFocusOnly ? "tests/fixtures/call-video-publisher.js" : "tests/fixtures/screen-audio-receiver.js");
  const tonePath = videoFocusOnly ? undefined : await buildToneApp(data);
  const callID = randomUUID();
  const signal = action => post(`/v1/conversations/${chat.id}/ring`, peer.token, { action, call_id: callID });
  assert.equal((await signal("ring")).status, 200);
  const incomingWindow = () => hasButton("workspace-peek", "Ответить") ? "workspace-peek" : "workspace";
  await waitFor("Incoming screen audio test call did not appear", () => hasButton(incomingWindow(), "Ответить"));
  press("Ответить", incomingWindow());
  let ticket;
  await waitFor("The second participant did not get a LiveKit ticket", async () => {
    const response = await signal("ticket");
    if (response.ok) ticket = await response.json();
    return ticket?.token;
  });
  // Interrupt only the Mac's signaling. The publisher stays in the room.
  if (videoFocusOnly) ticket.url = peerURL;

  const samples = [];
  let browser, player, remoteConnected = false, screenVideo = false;
  let cameraAction, cameraReplaced = false;
  const probe = createServer(async (req, res) => {
    switch (req.url) {
      case "/": res.setHeader("Content-Type", "text/html");
        return res.end('<!doctype html><title>KOWRK test receiver</title><script defer src="/sdk"></script><script defer src="/probe"></script>');
      case "/sdk": res.setHeader("Content-Type", "text/javascript"); return res.end(sdk);
      case "/probe": res.setHeader("Content-Type", "text/javascript"); return res.end(probeScript);
      case "/ticket": res.setHeader("Content-Type", "application/json"); return res.end(JSON.stringify(ticket));
      case "/camera-action": return res.end(cameraAction);
      case "/sample": {
        const event = await new Response(req).json();
        if (typeof event.db === "number") samples.push({ time: Date.now(), db: event.db });
        if (typeof event.connected === "boolean") remoteConnected = event.connected;
        if (event.cameraReplaced) cameraReplaced = true;
        if (event.screenVideo) {
          screenVideo = true;
          console.log(`Receiver rendered screen video at ${event.screenVideo}`);
        }
        if (event.error) console.error("Screen audio receiver:", event.error);
        return res.writeHead(204).end();
      }
      default: return res.writeHead(404).end();
    }
  });
  const measure = async ({ silenceExpected = false } = {}) => {
    const start = Date.now();
    await delay(3500);
    const values = samples.filter(sample => sample.time >= start).map(sample => sample.db).sort((a, b) => a - b);
    assert.ok(silenceExpected || values.length >= 5, "Receiver did not decode enough shared audio");
    return values[Math.floor(values.length / 2)] ?? -Infinity;
  };
  try {
    probe.listen(0, "127.0.0.1");
    await once(probe, "listening");
    browser = spawn("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", [
      "--headless=new", "--no-first-run", "--autoplay-policy=no-user-gesture-required",
      `--user-data-dir=${join(data, "chrome-receiver")}`, `http://127.0.0.1:${probe.address().port}/`,
    ], { stdio: "ignore" });
    await waitFor("The real call receiver did not join", () => remoteConnected, 100);
    await waitFor("The Mac did not join the room", () => enabled("Показать экран"), 100);
    if (videoFocusOnly) {
      const camera = "Закрепить: Камера участника KOWRK UI Peer";
      const screen = "Закрепить: Экран участника KOWRK UI Peer";
      const auto = "Автоматический вид";
      const screenIsFeatured = () => hasElement("call-featured-screen");
      const cameraIsFeatured = () => hasElement("call-featured-camera");
      const capture = join(data, "video-stage.png");
      async function verifyFill(source, channel) {
        await waitFor(`${source} did not fill the top and bottom of the stage`, () => {
          execFileSync("screencapture", ["-x", "-o", "-l", windowID(), capture], { timeout: 5000 });
          const pixels = execFileSync("ffmpeg", ["-v", "error", "-i", capture,
            "-vf", "crop=8:ih:iw/2:0,scale=1:100", "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1"], { timeout: 5000 });
          // Sample above and below the letterboxed frame, clear of call controls.
          return [16, 50, 84].every(row => {
            const rgb = [...pixels.subarray(row * 3, row * 3 + 3)];
            return rgb[channel] > 65 && rgb.every((value, index) => index === channel || rgb[channel] > value + 35);
          });
        }, 12);
        console.log(`${source} fills the stage without horizontal black bars`);
      }
      await waitFor("Automatic view did not put screen sharing in the center", () =>
        screenIsFeatured() && hasButton("workspace", camera), 100);
      await verifyFill("Screen sharing", 2);
      press(camera);
      await waitFor("Camera did not take the main stage and leave the screen in the previews", () =>
        cameraIsFeatured() && hasButton("workspace", screen));
      await verifyFill("Camera", 1);
      press("К чатам");
      await waitFor("The call did not minimize to chats", () => hasButton("workspace", "Вернуться к звонку"));
      press("Вернуться к звонку");
      await waitFor("Returning from chats lost the pinned camera", cameraIsFeatured);
      await callQuality.checkReconnect(2);
      await waitFor("Quick reconnect lost the pinned camera", cameraIsFeatured);
      await callQuality.checkFullReconnect(2, async () => {
        cameraAction = "replace";
        await waitFor("The publisher did not replace its camera during the outage", () => cameraReplaced, 20);
      });
      await waitFor("Full reconnect lost the pinned camera", cameraIsFeatured);
      await verifyFill("Restored camera", 1);
      press(screen);
      await waitFor("Screen preview did not restore the presentation to the stage", () => screenIsFeatured());
      press(auto);
      await waitFor("Automatic mode did not restore screen priority", () =>
        screenIsFeatured() && !hasButton("workspace", auto));
      press(camera);
      await waitFor("Camera was not pinned before it stopped", cameraIsFeatured);
      cameraAction = "stop";
      await waitFor("Losing the pinned camera did not restore automatic screen priority", () =>
        screenIsFeatured() && !hasButton("workspace", auto) && !hasButton("workspace", camera));
      console.log("Call video focus passed: camera, screen preview, automatic mode, and camera removal");
      return;
    }
    if (enabled("Включить микрофон")) press("Включить микрофон");
    await waitFor("The test microphone is unavailable", () => enabled("Выключить микрофон"), 100);
    player = spawn(tonePath, [], { stdio: "ignore" });
    const baseline = await measure({ silenceExpected: true });
    press("Показать экран");
    await waitFor("Screen audio option did not open", () => enabled("Показать со звуком"));
    console.log("SCREEN_AUDIO_PICKER_READY: select only the KOWRK QA Tone 997 Hz window");
    try { press("Показать со звуком"); } catch (error) {
      if (!error.stderr?.toString().includes("AXPress failed: -25204")) throw error;
    }
    await waitFor("The app did not respond after starting screen sharing", () =>
      enabled("Остановить показ") && snapshot().includes("Вы показываете экран со звуком"), 720);
    const during = await measure();
    const stoppingAt = Date.now();
    press("Остановить показ");
    await waitFor("Call controls did not return after stopping screen sharing", () =>
      enabled("Показать экран") && enabled("Выключить микрофон") && enabled("Включить камеру"), 80);
    const stopSeconds = (Date.now() - stoppingAt) / 1000;
    console.log(`Screen sharing controls recovered in ${stopSeconds.toFixed(1)} s`);
    press("Показать экран");
    await waitFor("Screen sharing options did not reopen after stop", () => enabled("Показать со звуком"));
    press("Отмена");
    const after = await measure({ silenceExpected: true });
    console.log(`Receiver tone at 997 Hz: before ${baseline.toFixed(1)} dBFS, during ${during.toFixed(1)} dBFS, after ${after.toFixed(1)} dBFS`);
    assert.ok(screenVideo, "The receiver did not render a screen video frame");
    assert.ok(during > -65 && during >= Math.max(baseline, after) + 12,
      "The receiver did not hear the test tone only while the screen was shared");
    assert.ok(remoteConnected, "The receiver disconnected during the test");
    assert.ok(stopSeconds < 1, "Call controls took at least one second to return");
  } finally {
    player?.kill();
    browser?.kill();
    probe.closeAllConnections();
    probe.close();
    await signal("end").catch(() => {});
  }
}
