import assert from "node:assert/strict";
import { execFileSync, spawn, spawnSync } from "node:child_process";
import { createHash, createHmac, randomBytes, randomUUID } from "node:crypto";
import { once } from "node:events";
import { realpathSync } from "node:fs";
import { mkdir, mkdtemp, readFile, rm, stat, truncate, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { createConnection, createServer as createTCPServer } from "node:net";
import { homedir, tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { verifyScreenMedia } from "./desktop-screen-audio.mjs";

const bundle = realpathSync(process.argv[2] ?? "dist/KOWRK Swift.app");
const peerBundle = process.env.KOWRK_UI_HANDOFF_PEER_BUNDLE
  ? realpathSync(process.env.KOWRK_UI_HANDOFF_PEER_BUNDLE) : undefined;
const screenShareOnly = process.env.KOWRK_UI_SCREEN_SHARE_ONLY === "1";
const screenAudioOnly = process.env.KOWRK_UI_SCREEN_AUDIO_ONLY === "1";
const videoFocusOnly = process.env.KOWRK_UI_VIDEO_FOCUS_ONLY === "1";
if (screenShareOnly) assert.ok(peerBundle, "Screen sharing needs a second local client");
function pids(app = bundle) {
  const executable = join(app, "Contents/MacOS/KOWRKDesktop");
  return execFileSync("ps", ["-axo", "pid=,comm="], { encoding: "utf8" }).split("\n")
    .map(line => line.trim().match(/^(\d+)\s+(.+)$/))
    .filter(match => match?.[2] === executable)
    .map(match => Number(match[1]));
}

async function waitFor(description, check, attempts = 40) {
  for (let attempt = 0; attempt < attempts; attempt++) {
    if (await check()) return;
    await delay(250);
  }
  assert.fail(description);
}

assert.deepEqual(pids(), [], "Close this test bundle or pass a separate .app path");
const data = await mkdtemp(join(tmpdir(), "kowrk-ui-"));
const sessionFiles = new Set();
const codes = new Map();
const authOnly = process.env.KOWRK_UI_AUTH_ONLY === "1";
const outboxOnly = process.env.KOWRK_UI_OUTBOX_ONLY === "1";
const attachmentsOnly = process.env.KOWRK_UI_ATTACHMENTS_ONLY === "1";
let browserStarts = 0;
const account = { sub: "ui-qa", name: "KOWRK UI QA", email: "qa@example.test" };
const peerAccount = { sub: "ui-peer", name: "KOWRK UI Peer", email: "peer@example.test" };
const challengeOf = verifier => createHash("sha256").update(verifier).digest("base64url");
const identityHandler = user => async (request, response) => {
  const url = new URL(request.url, "http://127.0.0.1");
  if (url.pathname === "/api/integrations/kowrk/authorize") {
    browserStarts++;
    const port = Number(url.searchParams.get("port"));
    if (!Number.isInteger(port) || port < 1024 || port > 65535) {
      response.writeHead(400).end();
      return;
    }
    const code = randomBytes(32).toString("base64url");
    codes.set(code, { challenge: url.searchParams.get("code_challenge"), user });
    const callback = new URL(`http://127.0.0.1:${port}/callback`);
    callback.searchParams.set("state", url.searchParams.get("state"));
    callback.searchParams.set("code", code);
    response.writeHead(302, { location: callback.href }).end();
    return;
  }
  if (url.pathname === "/api/integrations/kowrk/exchange") {
    const { code, verifier } = await new Response(request).json();
    const issued = codes.get(code);
    if (issued?.challenge === challengeOf(verifier) && codes.delete(code)) {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify(issued.user));
      return;
    }
  }
  response.writeHead(404).end();
};
const gd = createServer(identityHandler(account));
gd.listen(0, "127.0.0.1");
await once(gd, "listening");
const gdURL = `http://127.0.0.1:${gd.address().port}`;
const binary = resolve(process.env.KOWRK_TEST_BINARY ?? "target/debug/kowrk");
const callsOnly = process.env.KOWRK_UI_CALLS_ONLY === "1";
const livekit = process.env.KOWRK_UI_LIVEKIT_URL;
const callQualityFixture = process.env.KOWRK_UI_CALL_QUALITY === "1";
const offlineHangup = process.env.KOWRK_UI_OFFLINE_HANGUP === "1";
if (callQualityFixture) assert.ok(callsOnly && livekit, "Call quality requires the local LiveKit call test");
if (offlineHangup) assert.ok(callsOnly && livekit, "Offline hangup requires the local LiveKit call test");
if (screenAudioOnly || videoFocusOnly) assert.ok(livekit, "A local LiveKit instance is required for the screen media test");
const peerGD = peerBundle ? createServer(identityHandler(peerAccount)) : null;
if (peerGD) {
  assert.ok(livekit, "Two-client handoff requires a local LiveKit");
  assert.notEqual(resolve(peerBundle), bundle);
  assert.deepEqual(pids(resolve(peerBundle)), [], "Close the peer test bundle");
  peerGD.listen(0, "127.0.0.1");
  await once(peerGD, "listening");
}
const env = {
  ...process.env, LISTEN_ADDR: "127.0.0.1:0", KOWRK_DATA_DIR: data,
  KOWRK_GD_URL: gdURL, KOWRK_OWNER_EMAIL: "qa@example.test",
  KOWRK_IDENTITY_SECRET: "local-ui-fixture-secret-never-used-in-production",
  LIVEKIT_URL: livekit ?? "ws://127.0.0.1:1", LIVEKIT_API_URL: livekit?.replace(/^ws/, "http") ?? gdURL,
  LIVEKIT_API_KEY: livekit ? "localkey" : "ui-test",
  LIVEKIT_API_SECRET: livekit ? "local-development-secret-32-bytes-minimum" : "local-ui-fixture-media-key-never-used-in-production",
};
let server, pid, peerPID, api, peerSocket, logs = "";
let desktopAPI, network;
let callQuality;
let outboxFixture, outboxPath, stagedVoice;
function post(path, token, body) {
  return fetch(`http://${api}${path}`, {
    method: "POST",
    headers: { ...(token ? {authorization: `Bearer ${token}`} : {}),
      ...(body instanceof FormData ? {} : {"content-type": "application/json"}) },
    body: body instanceof FormData ? body : JSON.stringify(body),
  });
}
async function seedSession(user) {
  const code = randomBytes(32).toString("base64url");
  const verifier = randomBytes(32).toString("base64url");
  codes.set(code, { challenge: challengeOf(verifier), user });
  const response = await post("/v1/session/exchange", null, {code, verifier, port: 49993});
  assert.equal(response.status, 200);
  return response.json();
}
function ui(script, target) {
  return execFileSync("osascript", ["-", String(target)], {
    input: script, encoding: "utf8", timeout: 5000,
  }).trim();
}
function appUI(body, target = pid) {
  return ui(`on run argv
tell application "System Events" to tell (first application process whose unix id is (item 1 of argv as integer))
${body}
end tell
end run`, target);
}
const ax = join(data, "desktop-ui-ax");
function press(label, window = "workspace", target = pid) {
  execFileSync(ax, [String(target), window, label, "press"], { timeout: 5000 });
}
function pressHangup() {
  const result = spawnSync(ax, [String(pid), "workspace", "Выйти из звонка", "press"],
    { encoding: "utf8", timeout: 5000 });
  // SwiftUI can remove the button before AXPress returns. The test verifies the resulting chat.
  assert.ok(result.status === 0 || result.stderr?.trim() === "AXPress failed: -25204", result.stderr);
}
function hasButton(window, label, target = pid) {
  return spawnSync(ax, [String(target), window, label], { timeout: 5000 }).status === 0;
}
function profileAttribute(target = pid, attribute = "value") {
  const result = spawnSync(ax, [String(target), "workspace", "sidebar-profile", attribute],
    { encoding: "utf8", timeout: 5000 });
  return result.stdout?.trim();
}
function buttonSize(label, target = pid) {
  return execFileSync(ax, [String(target), "workspace", label, "size"],
    { encoding: "utf8", timeout: 5000 }).trim().split(/\s+/).map(Number);
}
const snapshot = (target = pid) => appUI(`try
if exists window "Коврик" then return entire contents of window "Коврик"
on error number -1728
return ""
end try`, target);
const escape = () => appUI('set frontmost to true\nkey code 53');
const settingsVisible = (target = pid) => hasButton("workspace", "Назад · Esc", target);
async function openSettings(target = pid) {
  press("Настройки · ⌘,", "workspace", target);
  await waitFor("Settings did not open inside the workspace", () => settingsVisible(target));
  assert.equal(Number(appUI("count windows", target)), 1, "Settings must stay in the main window");
  assert.equal(buttonSize("Основные", target)[1], 44, "Settings navigation must have a 44-point target");
}
function sessionPath(origin) {
  const file = join(homedir(), "Library/Application Support/ru.generaldigits.kowrk.swift/Sessions",
    createHash("sha256").update(origin).digest("hex"));
  sessionFiles.add(file);
  return file;
}
async function saveFixtureSession(origin, token) {
  const file = sessionPath(origin) + ".json";
  await mkdir(dirname(file), { recursive: true, mode: 0o700 });
  await writeFile(file, JSON.stringify(token), { flag: "wx", mode: 0o600 });
}
async function launch(app = bundle, identity = gdURL, suffix = "") {
  const origin = new URL("http://" + (desktopAPI ?? api) + suffix).href;
  sessionPath(origin);
  const args = ["-n", "--env", "KOWRK_API_URL=" + origin, "--env", "KOWRK_GD_URL=" + identity, app];
  for (let retry = 0; ; retry++) {
    const result = spawnSync("open", args, {encoding: "utf8"});
    if (result.status === 0) break;
    // Launch Services can still be releasing the old app registration after exit.
    if (retry === 4 || !result.stderr?.includes("-600")) {
      throw new Error(result.stderr || String(result.error));
    }
    await delay(300);
  }
  await waitFor("Desktop process did not start", () => pids(app)[0]);
  return pids(app)[0];
}

async function desktopNetwork() {
  const sockets = new Set();
  let offline = false;
  let droppedHangups = 0;
  const proxy = createTCPServer(socket => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
    if (offline) {
      socket.on("error", () => socket.destroy());
      socket.once("data", data => {
        if (/^POST \/v1\/conversations\/[^/]+\/ring HTTP\//.test(data.toString())) droppedHangups++;
        socket.destroy();
      });
      return;
    }
    const upstream = createConnection({ host: "127.0.0.1", port: Number(api.split(":")[1]) });
    socket.on("error", () => upstream.destroy());
    upstream.on("error", () => socket.destroy());
    socket.on("close", () => upstream.destroy());
    upstream.on("close", () => socket.destroy());
    socket.pipe(upstream).pipe(socket);
  });
  proxy.listen(0, "127.0.0.1");
  await once(proxy, "listening");
  desktopAPI = `127.0.0.1:${proxy.address().port}`;
  return {
    disconnect() { offline = true; for (const socket of sockets) socket.destroy(); },
    get droppedHangups() { return droppedHangups; },
    reconnect() { offline = false; },
    close() { for (const socket of sockets) socket.destroy(); proxy.close(); },
  };
}

async function desktopCallQuality() {
  const upstreamURL = new URL(livekit);
  assert.equal(upstreamURL.protocol, "ws:");
  assert.equal(upstreamURL.hostname, "127.0.0.1");
  const connections = new Set();
  let rejectedAttempts = 0;
  let signalingRestoredAt;
  let rejoinedDuringResume = false;
  let fullReconnect;
  const unavailable = "HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
  const proxy = createTCPServer(socket => {
    const upstream = createConnection(Number(upstreamURL.port), "127.0.0.1");
    socket.once("close", () => { connections.delete(socket); upstream.destroy(); });
    upstream.once("close", () => socket.destroy());
    socket.on("error", () => socket.destroy());
    upstream.on("error", () => upstream.destroy());
    socket.once("data", request => {
      const headers = request.toString();
      const path = headers.match(/^GET (\/rtc(?:\/v1)?\?\S+)/)?.[1];
      if (path) {
        const isResume = new URL(path, upstreamURL).searchParams.get("reconnect") === "1";
        if (fullReconnect && isResume) {
          fullReconnect.quickAttempts++;
          if (fullReconnect.quickAttempts === 1) {
            const key = headers.match(/^Sec-WebSocket-Key: ([^\r\n]+)/im)[1];
            const accept = createHash("sha1").update(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64");
            socket.write("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n" +
              `Sec-WebSocket-Accept: ${accept}\r\n\r\n`);
            fullReconnect.stalledAt = performance.now();
          } else {
            fullReconnect.waitedForJoin ??= performance.now() - fullReconnect.stalledAt;
            socket.end(unavailable);
          }
          return;
        }
        if (fullReconnect) fullReconnect.started ??= performance.now();
        if (rejectedAttempts > 0) {
          socket.end(unavailable);
          if (--rejectedAttempts === 0) signalingRestoredAt = performance.now();
          return;
        }
        if (signalingRestoredAt && !isResume) rejoinedDuringResume = true;
        connections.add(socket);
      }
      upstream.write(request);
      socket.pipe(upstream);
    });
    upstream.pipe(socket);
  });
  proxy.listen(0, "127.0.0.1");
  await once(proxy, "listening");
  env.LIVEKIT_URL = `ws://127.0.0.1:${proxy.address().port}`;
  const networkLabel = () => spawnSync(ax, [String(pid), "workspace", "call-network", "title"],
    {encoding: "utf8", timeout: 5000}).stdout?.trim();
  return {
    async check(room, identity) {
      const {participants} = await liveKitAdmin("ListParticipants", room, {room});
      const sid = Buffer.from(participants.find(item => item.identity === identity).sid);
      // LiveKit's protobuf: SignalResponse.connection_quality -> updates -> {participant_sid, quality}.
      for (const [quality, label] of [[3, "Связь нестабильна"], [1, "Сеть хорошая"]]) {
        const signal = Buffer.concat([Buffer.from([0x62, sid.length + 6, 0x0a, sid.length + 4, 0x0a, sid.length]),
          sid, Buffer.from([0x10, quality])]);
        assert.ok(connections.size, "No local LiveKit signaling socket");
        for (const socket of connections) socket.write(Buffer.concat([Buffer.from([0x82, signal.length]), signal]));
        const observed = new Set();
        try {
          await waitFor(`Call did not show «${label}» while connected`, () => {
            const current = networkLabel();
            observed.add(current);
            return current === label;
          }, 12);
        } catch (error) {
          assert.fail(`${error.message}. Observed: ${Array.from(observed).join(", ")}`);
        }
        assert.ok(snapshot().includes("В звонке: 1"), "Quality update ended the call");
      }
    },
    async checkReconnect(participantCount = 1) {
      rejectedAttempts = 4;
      rejoinedDuringResume = false;
      assert.ok(connections.size, "No signaling connection to interrupt");
      for (const socket of connections) socket.destroy();
      await waitFor("LiveKit did not start reconnecting", () => networkLabel() === "Переподключение…");
      await waitFor("The signaling fixture did not reject four retries", () => signalingRestoredAt, 160);
      await waitFor("LiveKit did not reconnect to the active call", () => {
        const label = networkLabel();
        return label && label !== "Переподключение…" && label !== "Связь потеряна";
      }, 60);
      const seconds = (performance.now() - signalingRestoredAt) / 1000;
      signalingRestoredAt = undefined;
      assert.ok(snapshot().includes(`В звонке: ${participantCount}`), "Reconnect failed to keep the active call");
      assert.equal(rejoinedDuringResume, false, "Expected the existing session to resume without a full join");
      assert.ok(seconds < 4.7, `It took ${seconds.toFixed(2)} s to resume after signaling was available`);
      console.log(`LiveKit resumed after ${seconds.toFixed(2)} s with signaling restored`);
    },
    async checkFullReconnect(participantCount = 1, whileReconnecting) {
      fullReconnect = { quickAttempts: 0 };
      assert.ok(connections.size, "No signaling connection to interrupt");
      for (const socket of connections) socket.destroy();
      if (whileReconnecting) {
        await waitFor("Full reconnect fixture did not stall the join", () => fullReconnect.stalledAt);
        await whileReconnecting();
      }
      await waitFor("Full reconnect did not start after a stalled join", () =>
        fullReconnect.started || fullReconnect.quickAttempts > 9, 240);
      assert.ok(fullReconnect.waitedForJoin >= 6500, "The fixture must exercise the join-response timeout");
      assert.ok(fullReconnect.started, `Full reconnect still had not started after ${fullReconnect.quickAttempts} quick attempts`);
      const elapsed = fullReconnect.started - fullReconnect.stalledAt;
      assert.ok(elapsed < 30_000, `Full reconnect started after the 30 s grace period (${elapsed.toFixed()} ms)`);
      await waitFor("Full reconnect did not restore the call", () => {
        const label = networkLabel();
        return label && label !== "Переподключение…" && label !== "Связь потеряна";
      }, 60);
      await waitFor("Full reconnect did not restore participants", () => snapshot().includes(`В звонке: ${participantCount}`));
      console.log(`LiveKit fully rejoined after ${fullReconnect.quickAttempts} quick attempts, full join started at ${elapsed.toFixed()} ms`);
      fullReconnect = undefined;
    },
    close() { for (const socket of connections) socket.destroy(); proxy.close(); },
  };
}

async function liveKitAdmin(method, room, body) {
  const now = Math.floor(Date.now() / 1000);
  const encode = obj => Buffer.from(JSON.stringify(obj)).toString("base64url");
  const data = encode({alg: "HS256", typ: "JWT"}) + "." +
    encode({iss: env.LIVEKIT_API_KEY, nbf: now, exp: now + 30, video: {roomAdmin: true, room}});
  const jwt = data + "." + createHmac("sha256", env.LIVEKIT_API_SECRET).update(data).digest("base64url");
  const response = await fetch(env.LIVEKIT_API_URL + "/twirp/livekit.RoomService/" + method, {
    method: "POST", headers: {authorization: "Bearer " + jwt, "content-type": "application/json"},
    body: JSON.stringify(body),
  });
  if (method === "RemoveParticipant" && response.status === 404) return;
  assert.ok(response.ok, method + ": " + response.status);
  return response.json();
}

async function relaunch() {
  process.kill(pid);
  await waitFor("Desktop process did not exit", () => pids().length === 0);
  pid = await launch();
}

async function restoreAfterRelaunch() {
  const exchanges = () => (logs.match(/POST \/v1\/session\/exchange 200/g) ?? []).length;
  const priorExchanges = exchanges();
  const priorBrowserStarts = browserStarts;
  await relaunch();
  await waitFor("Relaunch did not restore the signed-in workspace", () => profileAttribute() === "На связи");
  assert.ok(!snapshot().includes("Связку ключей"));
  assert.equal(browserStarts, priorBrowserStarts, "Relaunch must not open auth by itself");
  assert.equal(exchanges(), priorExchanges, "Relaunch must not exchange credentials by itself");
}

async function launchPeer(token) {
  const app = resolve(peerBundle);
  const identity = "http://127.0.0.1:" + peerGD.address().port;
  if (token) await saveFixtureSession(`http://${api}/handoff-peer/`, token);
  peerPID = await launch(app, identity, "/handoff-peer/");
  if (!token) {
    await waitFor("Peer sign-in did not open", () => snapshot(peerPID).includes("Рабочая площадка команды"));
    appUI('click button 1 of group 1 of window "Коврик"', peerPID);
  }
  await waitFor("Second account did not sign in", () => profileAttribute(peerPID) === "На связи");
  assert.equal(profileAttribute(peerPID, "title"), peerAccount.name);
}

async function checkScreenShareOptions() {
  const pressOnPeer = label => press(label, "workspace", peerPID);
  const peerHasButton = label => hasButton("workspace", label, peerPID);
  const enabled = label =>
    spawnSync(ax, [String(peerPID), "workspace", label, "enabled"], { timeout: 5000 }).status === 0;
  const sizeOf = label => buttonSize(label, peerPID);
  const topOf = id => Number(execFileSync(ax, [String(peerPID), "workspace", id, "top-inset"],
    { encoding: "utf8", timeout: 5000 }).trim());
  await waitFor("Screen share control did not become available", () => enabled("Показать экран"));
  const statusRow = topOf("call-participants");
  assert.ok(Math.abs(statusRow - topOf("call-duration")) <= 2, "Participant count and timer must share a row");
  assert.ok(Math.abs(statusRow - topOf("call-network")) <= 2, "Participant count and network must share a row");
  for (const label of ["К чатам", "Открыть чат"]) {
    assert.equal(sizeOf(label)[1], 44, `Call navigation button must have a 44-point target: ${label}`);
  }
  pressOnPeer("Открыть чат");
  await waitFor("In-call chat did not open", () => enabled("Свернуть чат"));
  pressOnPeer("Свернуть чат");
  await waitFor("In-call chat did not close", () => enabled("Открыть чат"));
  pressOnPeer("К чатам");
  await waitFor("Could not return to chats during a call", () => enabled("Вернуться к звонку"));
  pressOnPeer("Вернуться к звонку");
  await waitFor("Could not reopen the call from chat", () => enabled("Показать экран"));
  const dockButtons = [
    peerHasButton("Выключить микрофон") ? "Выключить микрофон" : "Включить микрофон",
    "Включить камеру", "Показать экран", "call-recording-toggle",
    "Настройки звука", "Перенести на iPhone", "Выйти из звонка",
  ];
  for (const label of dockButtons) {
    assert.deepEqual(sizeOf(label), [44, 44], `Call dock button must have a 44-point square target: ${label}`);
  }
  pressOnPeer("Настройки звука");
  await waitFor("Dock audio settings did not open", () => enabled("Закрыть настройки звука"));
  pressOnPeer("Закрыть настройки звука");
  if (peerHasButton("Выключить микрофон")) {
    pressOnPeer("Выключить микрофон");
    await waitFor("Microphone did not mute", () => enabled("Включить микрофон"));
  }
  pressOnPeer("Показать экран");
  await waitFor("Screen sharing options did not open", () =>
    enabled("Показать без звука") && peerHasButton("Показать со звуком"));
  assert.ok(!enabled("Показать со звуком"), "Screen audio must be unavailable with the microphone muted");
  pressOnPeer("Отмена");
  pressOnPeer("Включить микрофон");
  await waitFor("Microphone did not unmute", () => enabled("Выключить микрофон"));
  pressOnPeer("Показать экран");
  await waitFor("Screen audio was unavailable with the microphone on", () => enabled("Показать со звуком"));
  pressOnPeer("Отмена");
  console.log("Screen sharing offers audio only while the microphone is on");
}

async function twoClientDiagnostics(peerToken) {
  const peek = "workspace-peek";
  const roomReady = target => snapshot(target).includes("В звонке: 2");
  await launchPeer(peerToken);
  await waitFor("Second client did not select the direct conversation", () =>
    hasButton("workspace", "Позвонить", peerPID));
  if (process.env.KOWRK_UI_RECIPIENT === "hidden") {
    appUI("set visible to false");
    await waitFor("Recipient did not hide", () => appUI("get visible") === "false");
  } else {
    appUI('click (first button of window "Коврик" whose subrole is "AXCloseButton")');
    await waitFor("Recipient chat window did not close", () => snapshot() === "");
  }
  appUI("set frontmost to true", peerPID);
  press("Профиль собеседника", "workspace", peerPID);
  await waitFor("Caller did not open the contact profile", () => hasButton("workspace", "Назад к чатам", peerPID));
  try {
    press("Позвонить", "workspace", peerPID);
  } catch (error) {
    // AX can return kAXErrorCannotComplete while the app enters the ringing state.
    if (!error.stderr?.toString().includes("AXPress failed: -25204")) throw error;
  }
  await waitFor("Caller did not enter ringing state", () => snapshot(peerPID).includes("Вызов…"));
  await waitFor("Server did not accept ring", () => logs.includes("POST /v1/conversations/{id}/ring 200"));
  await waitFor("Recipient did not show incoming call window", () => hasButton(peek, "Ответить"));
  assert.ok(hasButton(peek, "С видео") && hasButton(peek, "Отклонить"));
  press("Ответить", peek);
  await waitFor("Both native call clients did not connect", () => roomReady(pid) && roomReady(peerPID), 80);
  if (screenShareOnly) {
    await checkScreenShareOptions();
  }
  press("Выйти из звонка", "workspace", peerPID);
  await waitFor("Call did not end on either client", () =>
    hasButton("workspace", "Позвонить") && hasButton("workspace", "Позвонить", peerPID));
  console.log("Incoming call: recipient window and all actions visible; two native clients connected and ended");
  if (screenShareOnly) return;

  await openSettings(peerPID);
  const peerSettings = "workspace";
  const peerSnapshot = () => snapshot(peerPID);
  press("Диагностика", peerSettings, peerPID);
  await waitFor("Member diagnostics did not open", () => hasButton(peerSettings, "Отчёт об ошибке…", peerPID));
  assert.ok(!hasButton(peerSettings, "Загрузить отчёты", peerPID));
  press("Отчёт об ошибке…", peerSettings, peerPID);
  await waitFor("Member report preview did not open", () => hasButton(peerSettings, "Отправить владельцу", peerPID));
  press("Отправить владельцу", peerSettings, peerPID);
  await waitFor("Member did not receive report receipt", () => peerSnapshot().includes("отправлен"));
  await openSettings();
  const ownerSettings = "workspace";
  const ownerSnapshot = () => snapshot();
  press("Диагностика");
  await waitFor("Owner diagnostics did not open", () => hasButton(ownerSettings, "Загрузить отчёты"));
  press("Загрузить отчёты", ownerSettings, pid);
  await waitFor("Owner did not see the member report", () => ownerSnapshot().includes("Загружено отчётов: 1"));
  console.log("Diagnostics: member sent report; owner saw one report in KOWRK Settings");
}

async function handoff(chat, peer) {
  const app = resolve(peerBundle);
  const connected = target => snapshot(target).includes("В звонке: 2");
  const ringPath = "/v1/conversations/" + chat.id + "/ring";
  const call_id = randomUUID();
  const action = kind => post(ringPath, peer.token, {action: kind, call_id});
  const join = () => execFileSync("open", ["-a", app, "kowrk://join/" + chat.id]);
  const peerLaunch = () => launch(app, "http://127.0.0.1:" + peerGD.address().port, "/handoff-peer/");
  await launchPeer();
  assert.equal((await action("ring")).status, 200);
  await waitFor("First client did not receive the call", () => hasButton("workspace-peek", "Ответить"));
  press("Ответить", "workspace-peek");
  const room = await getRoom();
  join();
  await waitFor("Two native clients did not connect", () => connected(pid) && connected(peerPID), 80);
  console.log("Two KOWRK macOS clients connected to the same LiveKit room");

  if (process.env.KOWRK_UI_WAIT_AIRPODS === "1") {
    const airpods = () => JSON.parse(execFileSync("system_profiler", ["-json", "SPAudioDataType"],
      {encoding: "utf8", timeout: 6000})).SPAudioDataType.flatMap(group => group._items ?? [])
      .filter(device => /AirPods/i.test(device._name));
    if (airpods().length) {
      console.log("AIRPODS_RECONNECT_READY: disconnect AirPods and then reconnect");
      await waitFor("AirPods were not disconnected from Core Audio", () => airpods().length === 0, 240);
    }
    console.log("AIRPODS_READY: connect AirPods to this Mac now");
    await waitFor("AirPods were not detected as the macOS output", () =>
      airpods().some(device => device.coreaudio_default_audio_output_device === "spaudio_yes"), 240);
    await waitFor("Call did not survive AirPods connection", () => connected(pid) && connected(peerPID));
    await delay(6500);
    assert.ok(connected(pid) && connected(peerPID), "Call ended after connecting AirPods");
    assert.equal(await getRoom(), room);
    console.log("PASS AirPods: reappeared as the Core Audio output, both clients stayed in the same call");
  }

  const oldPeer = peerPID;
  process.kill(oldPeer, "SIGKILL");
  await waitFor("Second client did not exit", () => !pids(app).includes(oldPeer));
  await liveKitAdmin("RemoveParticipant", room, {room, identity: peer.user.id});
  await waitFor("First client did not observe media departure", () => snapshot().includes("В звонке: 1"));
  const departed = Date.now();
  await delay(6500);
  assert.ok(snapshot().includes("В звонке: 1"), "Temporary media departure ended the call");
  peerPID = await peerLaunch();
  await waitFor("Second account did not restore", () => profileAttribute(peerPID) === "На связи");
  join();
  await waitFor("Second client did not rejoin", () => connected(pid) && connected(peerPID), 80);
  await delay(Math.max(0, 31_000 - (Date.now() - departed)));
  assert.ok(connected(pid) && connected(peerPID), "The canceled departure timer ended the call");
  assert.equal(await getRoom(), room);
  assert.equal((await action("end")).status, 200);
  await waitFor("Explicit hangup did not end the call", () => hasButton("workspace", "Позвонить"));
  console.log("PASS two-client handoff: temporary departure, return after 5s, explicit hangup");

  async function getRoom() {
    let room;
    await waitFor("Call ticket unavailable", async () => {
      const response = await action("ticket");
      if (!response.ok) return false;
      const ticket = await response.json();
      if (!ticket) return false;
      room = JSON.parse(Buffer.from(ticket.token.split(".")[1], "base64url")).video.room;
      return true;
    });
    return room;
  }
}

try {
  execFileSync("swiftc", ["tests/desktop-ui-ax.swift", "-o", ax]);
  if (callQualityFixture || videoFocusOnly) callQuality = await desktopCallQuality();
  for (const user of [account, peerAccount]) execFileSync(binary, ["members", "invite", user.email], { env });
  server = spawn(binary, [], { env, stdio: ["ignore", "ignore", "pipe"] });
  server.stderr.on("data", chunk => { logs += chunk; });
  await waitFor("Local API did not start", () => {
    api = logs.match(/listening on (127\.0\.0\.1:\d+)/)?.[1];
    return api;
  });
  if (offlineHangup) network = await desktopNetwork();
  const owner = await seedSession(account);
  const peer = await seedSession(peerAccount);
  const direct = await post("/v1/conversations/direct", owner.token, {user_id: peer.user.id});
  assert.equal(direct.status, 200);
  const chat = await direct.json();
  const form = new FormData();
  form.append("kind", "file");
  form.append("file", new Blob(["KOWRK attachment preview test"], {type: "text/plain"}), "preview-fixture.txt");
  const upload = await post(`/v1/conversations/${chat.id}/attachments`, peer.token, form);
  assert.ok(upload.ok);
  const file = await upload.json();
  peerSocket = new WebSocket(`ws://${api}/v1/events`, {headers: {authorization: `Bearer ${peer.token}`}});
  await once(peerSocket, "open");
  await new Promise((resolve, reject) => {
    const timeout = setTimeout(() => reject(new Error("Peer file message was not stored")), 3000);
    function receive(event) {
      if (JSON.parse(event.data).message?.attachment?.id !== file.id) return;
      clearTimeout(timeout);
      peerSocket.removeEventListener("message", receive);
      resolve();
    }
    peerSocket.addEventListener("message", receive);
    peerSocket.send(JSON.stringify({type: "send", kind: "file", client_id: randomUUID(),
      conversation_id: chat.id, attachment_id: file.id}));
  });
  const outboxSuffix = outboxOnly ? `/outbox-${randomUUID()}/` : "";
  const origin = new URL(`http://${desktopAPI ?? api}${outboxSuffix}`).href;
  const scope = `${origin}#${owner.user.id}`;
  outboxPath = join(homedir(), "Library/Application Support/ru.generaldigits.kowrk.swift/Outbox",
    createHash("sha256").update(scope).digest("hex"));
  const seededSession = outboxOnly || attachmentsOnly || screenShareOnly || screenAudioOnly || videoFocusOnly || offlineHangup || callQualityFixture;
  if (seededSession) {
    // Keep chat tests independent of the system-wide custom-scheme sign-in callback.
    await saveFixtureSession(origin, owner.token);
  }
  async function checkAttachmentBatch() {
    const history = async () => {
      const response = await fetch(`http://${api}/v1/conversations/${chat.id}/messages`, {
        headers: { authorization: `Bearer ${peer.token}` },
      });
      assert.ok(response.ok);
      return response.json();
    };
    const chooseFiles = async (directory, names) => {
      await mkdir(directory);
      await Promise.all(names.map(name => writeFile(join(directory, name), name)));
      if (names[0].includes("too-big")) await truncate(join(directory, names[0]), 51 * 1024 * 1024);
      appUI("set frontmost to true");
      await waitFor("Attachment button did not become available", () =>
        spawnSync(ax, [String(pid), "workspace", "Прикрепить файл", "enabled"], {timeout: 5000}).status === 0);
      press("Прикрепить файл");
      const pickerOpen = () => appUI('exists sheet 1 of window "Коврик"') === "true";
      await waitFor("File picker did not open", pickerOpen);
      const goToFolderOpen = () => appUI('exists sheet 1 of sheet 1 of window "Коврик"') === "true";
      await waitFor("Go to Folder did not open", async () => {
        if (goToFolderOpen()) return true;
        appUI('set frontmost to true\nkey code 5 using {command down, shift down}');
        await delay(250);
        return goToFolderOpen();
      }, 6);
      appUI("key code 0 using command down");
      execFileSync(ax, ["paste-text", directory]);
      await waitFor("Go to Folder did not receive the fixture path", () => appUI(
        'value of text field 1 of sheet 1 of sheet 1 of window "Коврик"') === directory);
      await waitFor("Go to Folder did not suggest the fixture directory", () => appUI(
        'entire contents of scroll area 1 of sheet 1 of sheet 1 of window "Коврик"').includes(directory.split("/").at(-1)));
      appUI("key code 36");
      await waitFor("Picker did not show the fixture folder", () =>
        pickerOpen() && appUI('entire contents of sheet 1 of window "Коврик"').includes(names[0]));
      appUI('key code 0 using command down\nkey code 36');
      await waitFor("File picker did not accept the selection", () => !pickerOpen());
      await waitFor("The composer did not retain both selected files", () => names.every(name => snapshot().includes(name)));
    };
    const delivered = ["01-first.txt", "02-second.txt"];
    await chooseFiles(join(data, "documents"), delivered);
    press("Отправить · ↩. Новая строка · ⇧↩");
    await waitFor("One Send did not deliver both files", async () =>
      (await history()).filter(item => delivered.includes(item.attachment?.name)).length === delivered.length);
    const [tooBig, retry] = ["01-too-big.txt", "02-retry.txt"];
    await chooseFiles(join(data, "retry"), [tooBig, retry]);
    press("Отправить · ↩. Новая строка · ⇧↩");
    await waitFor("A rejected file did not leave the rest in the composer", () => {
      const current = snapshot();
      return current.includes(tooBig) && current.includes(retry) && current.includes("50");
    });
    assert.ok(!(await history()).some(item => item.attachment?.name === retry));
    press(`Убрать вложение: ${tooBig}`);
    press("Отправить · ↩. Новая строка · ⇧↩");
    await waitFor("The remaining file did not send after removing the rejected one", async () =>
      (await history()).some(item => item.attachment?.name === retry));
    console.log("Attachment batch passed: one send, partial failure, removal, and retry");
  }
  if (outboxOnly) {
    const item = ["-s", "ru.generaldigits.kowrk.workspace.outbox", "-a", scope];
    execFileSync("/usr/bin/security", ["add-generic-password", ...item, "-w", "unreadable-queue", "-T", "/usr/bin/security"]);
    outboxFixture = item;
  }
  pid = await launch(bundle, gdURL, outboxSuffix);
  if (!seededSession) {
    await waitFor("Sign-in screen did not open", () => snapshot().includes("Рабочая площадка команды"));
    if (authOnly) {
      assert.equal(browserStarts, 0, "Auth must stay closed until the user signs in");
      await waitFor("Sign-in window did not become active", () =>
        appUI("set frontmost to true\nreturn frontmost") === "true");
      await waitFor("Sign-in control did not appear", () => hasButton("workspace", "Войти через gdmuz.com"));
      press("Войти через gdmuz.com");
    } else {
      appUI('click button 1 of group 1 of window "Коврик"');
    }
  }
  await waitFor("Fixture account did not sign in", () => profileAttribute() === "На связи", 150);
  await waitFor("Direct chat did not show the attachment", () => snapshot().includes("preview-fixture.txt"));
  assert.ok(!snapshot().includes("Общий чат"));
  for (const label of ["Новый чат", "Настройки · ⌘,", "Позвонить", "Прикрепить файл"]) {
    assert.ok(buttonSize(label)[1] >= 44, `Workspace controls must have at least a 44-point target: ${label}`);
  }
  const controlTop = label => Number(execFileSync(ax, [String(pid), "workspace", label, "top-inset"], { encoding: "utf8" }));
  assert.ok(controlTop("Новый чат") + 44 < controlTop("Настройки · ⌘,"),
    "New chat must be above the account row with Settings");

  if (attachmentsOnly) {
    await checkAttachmentBatch();
  } else if (outboxOnly) {
    const displayedProfile = () => spawnSync(ax, [String(pid), "workspace", "workspace-profile-name", "title"],
      { encoding: "utf8", timeout: 5000 }).stdout?.trim();
    press("sidebar-profile");
    await waitFor("Account profile did not open in the workspace", () =>
      hasButton("workspace", "Назад к чатам") && displayedProfile() === account.name && snapshot().includes("gdmuz.com"));
    press("Назад к чатам");
    await waitFor("Account profile did not return to chats", () => hasButton("workspace", "Профиль собеседника"));
    press("Профиль собеседника");
    await waitFor("Contact profile did not open in the workspace", () =>
      hasButton("workspace", "Назад к чатам") && hasButton("workspace", "Видеозвонок") && displayedProfile() === peerAccount.name);
    press("Отключить уведомления");
    await waitFor("Contact profile did not reflect the notification setting", () => hasButton("workspace", "Включить уведомления"));
    press("Включить уведомления");
    escape();
    await waitFor("Escape did not return to the conversation", () => hasButton("workspace", "Прикрепить файл"));
    const newChatVisible = () => appUI('exists sheet 1 of window "Коврик"') === "true";
    press("Новый чат");
    await waitFor("New chat did not open from the sidebar", newChatVisible);
    escape();
    await waitFor("Escape did not close the new chat sheet", () => !newChatVisible());
    execFileSync(ax, [String(pid), "workspace", "sidebar-search-field", "set-value", "no matching chat fixture"],
      { timeout: 5000 });
    await waitFor("Sidebar search did not filter the chat list", () => snapshot().includes("Ничего не найдено"));
    press("Очистить поиск");
    await waitFor("Clearing sidebar search did not restore the chat list", () =>
      !hasButton("workspace", "Очистить поиск") && !snapshot().includes("Ничего не найдено"));
    escape();
    const text = "Keychain recovery message";
    const composer = (action, ...args) =>
      execFileSync(ax, [String(pid), "workspace", "chat-composer-field", action, ...args], { encoding: "utf8", timeout: 5000 }).trim();
    const composerControlFrame = label =>
      execFileSync(ax, [String(pid), "workspace", label, "frame"], { encoding: "utf8", timeout: 5000 }).trim().split(/\s+/).map(Number);
    const checkComposerLayout = trailing => {
      const [left, checklist, input, emoji, right] = [
        "Прикрепить файл", "Список задач", "chat-composer-field", "Эмодзи", trailing,
      ].map(composerControlFrame);
      assert.ok(left[2] >= 44 && left[3] >= 44 && right[2] >= 44 && right[3] >= 44,
        "Each outside button must have at least a 44-point target");
      assert.ok(checklist[0] - (left[0] + left[2]) >= 8 && right[0] - (emoji[0] + emoji[2]) >= 8,
        "The attachment and microphone/send controls need their own spacing from the field");
      const centerY = ([, y, , height]) => y + height / 2;
      assert.ok(Math.abs(centerY(input) - centerY(left)) <= 2 && Math.abs(centerY(left) - centerY(right)) <= 2,
        "The single-line input and outside controls must share a vertical center");
    };
    await waitFor("Test chat did not receive keyboard focus", () =>
      appUI("set frontmost to true\nreturn frontmost") === "true");
    appUI('set size of window "Коврик" to {760, 520}');
    checkComposerLayout("Записать голосовое сообщение");
    composer("set-value", text);
    await waitFor("The microphone did not switch to Send", () => hasButton("workspace", "Отправить"));
    checkComposerLayout("Отправить");
    composer("set-value", "");
    appUI('set size of window "Коврик" to {1120, 720}');
    for (let index = 0; index < 24; index++) {
      peerSocket.send(JSON.stringify({ type: "send", kind: "text", client_id: randomUUID(),
        conversation_id: chat.id, text: `History fixture ${index}\nSecond line` }));
    }
    const newest = "History fixture 23\nSecond line";
    await waitFor("The fixture messages did not reach the server", async () => {
      const response = await fetch(`http://${api}/v1/conversations/${chat.id}/messages`, {
        headers: { authorization: `Bearer ${peer.token}` },
      });
      return response.ok && (await response.json()).some(item => item.text === newest);
    });
    await waitFor("The filled history did not appear", () =>
      snapshot().includes("History fixture 23") || hasButton("workspace", "chat-jump-to-latest"));
    if (hasButton("workspace", "chat-jump-to-latest")) press("chat-jump-to-latest");
    await waitFor("The filled history did not reach the bottom", () => snapshot().includes("History fixture 23"));
    const scrollHistory = (...positions) => execFileSync(ax, [
      String(pid), "workspace", "chat-history-scroll", "scroll-value", ...positions.map(String),
    ], { encoding: "utf8", timeout: 5000 });
    const scrollOffset = () => Number.parseFloat(scrollHistory());
    await delay(400);
    scrollHistory(1);
    await waitFor("Chat scroll bar did not settle at the bottom", () => scrollOffset() >= 0.99);
    scrollHistory(0.8, 0.6, 0.4, 0.2, 0);
    await waitFor("Fast scrolling did not reach earlier messages", () =>
      scrollOffset() < 0.25);
    await waitFor("Jump to latest did not appear after scrolling up", () =>
      hasButton("workspace", "chat-jump-to-latest"));
    press("chat-jump-to-latest");
    await waitFor("Jump to latest did not restore the end of the history", () =>
      !hasButton("workspace", "chat-jump-to-latest") && scrollOffset() >= 0.99);
    press("chat-search-toggle");
    await waitFor("Chat search did not open", () => hasButton("workspace", "Закрыть поиск"));
    escape();
    await waitFor("Escape did not close chat search", () =>
      !hasButton("workspace", "Закрыть поиск") && hasButton("workspace", "chat-search-toggle"));
    press("chat-search-toggle");
    const setSearch = query =>
      execFileSync(ax, [String(pid), "workspace", "chat-search-field", "set-value", query], { timeout: 5000 });
    await waitFor("Search button did not expose a focusable field", () => {
      try { setSearch("no matching fixture"); return true; } catch { return false; }
    });
    await waitFor("Search did not show an empty result", () => snapshot().includes("Ничего не найдено"));
    setSearch("History fixture 23");
    await waitFor("Search did not find the matching message", () =>
      !snapshot().includes("Ничего не найдено") && !snapshot().includes("History fixture 0"));
    press("Закрыть поиск");
    await waitFor("Close button did not restore history", () => !hasButton("workspace", "Закрыть поиск"));
    composer("set-value", text);
    press("Эмодзи");
    await waitFor("Emoji picker did not accept the selection", () =>
      spawnSync(ax, [String(pid), "workspace", "👍", "press"], { timeout: 5000 }).status === 0);
    await waitFor("Emoji did not appear in the draft", () => {
      const value = composer("value");
      return value.includes("👍") && value.replace("👍", "") === text;
    });
    const headerInset = Number(execFileSync(ax, [String(pid), "workspace", "Позвонить", "top-inset"], { encoding: "utf8" }));
    const headerCenter = headerInset + buttonSize("Позвонить")[1] / 2;
    assert.ok(headerCenter >= 30 && headerCenter < 48,
      `Chat toolbar must stay near the top edge (call button center ${headerCenter})`);
    const windowButton = role => appUI(`exists (first button of window "Коврик" whose subrole is "${role}")`) === "true";
    assert.ok(windowButton("AXCloseButton"), "Missing the native close button");
    assert.ok(windowButton("AXMinimizeButton"), "Missing the native minimize button");
    assert.ok(windowButton("AXZoomButton") || windowButton("AXFullScreenButton"), "Missing the native zoom button");
    const message = composer("value");
    await waitFor("Composer did not expose its Send action", () =>
      hasButton("workspace", "Отправить · ↩. Новая строка · ⇧↩"), 15);
    press("Отправить · ↩. Новая строка · ⇧↩");
    const history = async () => {
      const response = await fetch(`http://${api}/v1/conversations/${chat.id}/messages`, {
        headers: { authorization: `Bearer ${peer.token}` },
      });
      assert.ok(response.ok);
      return response.json();
    };
    await waitFor("Peer did not receive the message from a client with an unreadable outbox", async () => {
      assert.ok(!snapshot().includes("Разблокируйте Связку ключей"), "Old Keychain error stayed visible");
      return (await history()).some(item => item.text === message);
    });
    await waitFor("Chat did not show the sent message and clear the draft", () => {
      const view = snapshot();
      return view.includes(message) && composer("value") === "" && !view.includes("Очередь сообщений недоступна");
    });
    assert.equal((await history()).filter(item => item.text === message).length, 1);
    assert.equal(execFileSync("/usr/bin/security", ["find-generic-password", ...outboxFixture, "-w"], { encoding: "utf8" }).trim(),
      "unreadable-queue", "The old Keychain record must survive recovery");
    await waitFor("Acknowledged message did not leave the local queue", async () =>
      (await readFile(outboxPath + ".json", "utf8")) === "[]");
    assert.equal((await stat(outboxPath + ".json")).mode & 0o777, 0o600);
    const reply = "Live reply from test peer";
    await waitFor("Workspace did not become active for the read receipt check", () =>
      appUI("set frontmost to true\nreturn frontmost") === "true");
    peerSocket.send(JSON.stringify({ type: "send", kind: "text", client_id: randomUUID(),
      conversation_id: chat.id, text: reply }));
    await waitFor("Incoming live reply did not appear in the open chat", () => snapshot().includes(reply));
    // The accessibility tree can include off-screen messages. Bring the reply into the viewport.
    scrollHistory(1);
    await waitFor("Visible reply was not marked as read", async () => {
      const seq = (await history()).find(item => item.text === reply)?.seq;
      const response = await fetch(`http://${api}/v1/conversations`, {
        headers: { authorization: `Bearer ${peer.token}` },
      });
      assert.ok(response.ok);
      return (await response.json()).find(item => item.id === chat.id)?.peer_read >= seq;
    });
    press("Прикрепить файл");
    const fileSheetOpen = () => appUI('exists sheet 1 of window "Коврик"') === "true";
    await waitFor("Separate attachment button did not open the file picker", fileSheetOpen);
    escape();
    await waitFor("File picker did not close", () => !fileSheetOpen());
    const voiceID = randomUUID();
    const expiredAttachment = randomUUID().replaceAll("-", "");
    const waveform = { duration_ms: 500, samples: [12, 72, 32] };
    process.kill(pid);
    await waitFor("Desktop process did not stop for voice recovery", () => pids().length === 0);
    stagedVoice = `${outboxPath}.${voiceID}.m4a`;
    // The test substitutes media bytes for a recording from an actual microphone.
    const voiceBytes = Buffer.from("00000010667479704d34412000000000", "hex");
    await writeFile(stagedVoice, voiceBytes, { flag: "wx", mode: 0o600 });
    await writeFile(outboxPath + ".json", JSON.stringify([{
      conversation_id: chat.id, client_id: voiceID, kind: "voice", attachment_id: expiredAttachment,
      attachment: { id: expiredAttachment, name: "fixture.m4a", kind: "voice", size: voiceBytes.length, waveform },
    }]), { mode: 0o600 });
    pid = await launch(bundle, gdURL, outboxSuffix);
    await waitFor("Expired voice note did not offer retry", () =>
      snapshot().includes("Вложение удалено") && hasButton("workspace", "Повторить"));
    press("Повторить");
    await waitFor("The server did not receive the reuploaded voice note", async () =>
      (await history()).some(item => item.client_id === voiceID && item.attachment?.id !== expiredAttachment));
    const deliveredVoice = (await history()).filter(item => item.client_id === voiceID);
    assert.equal(deliveredVoice.length, 1);
    assert.deepEqual(deliveredVoice[0].attachment.waveform, waveform);
    await waitFor("Voice copy was not removed after confirmation", async () =>
      stat(stagedVoice).then(() => false, error => { if (error.code === "ENOENT") return true; throw error; }));
    const savedDraft = "Draft before opening settings";
    composer("set-value", savedDraft);
    press("Профиль собеседника");
    await waitFor("Profile did not replace the conversation", () =>
      hasButton("workspace", "Назад к чатам") && !hasButton("workspace", "Прикрепить файл"));
    escape();
    await waitFor("Closing the profile did not preserve the draft", () =>
      hasButton("workspace", "Прикрепить файл") && composer("value") === savedDraft);
    await openSettings();
    await waitFor("Message sound preference did not appear", () =>
      snapshot().includes("Звуки сообщений"));
    press("Звонки");
    await waitFor("Call audio settings did not open", () => snapshot().includes("Микрофон"));
    press("Основные");
    await waitFor("General settings did not reopen", () => snapshot().includes("Звуки сообщений"));
    assert.ok(!hasButton("workspace", "Позвонить"), "Chat controls should be hidden on the settings screen");
    press("Назад · Esc");
    await waitFor("Back did not restore the chat and its draft", () =>
      hasButton("workspace", "Позвонить") && composer("value") === savedDraft);
    appUI("set frontmost to true\nkey code 43 using {command down}");
    await waitFor("Command-comma did not open settings", () => settingsVisible());
    appUI('set size of window "Коврик" to {760, 520}');
    press("Участники");
    await waitFor("Members settings did not load at the minimum window size", () =>
      hasButton("workspace", "Пригласить"));
    press("Диагностика");
    await waitFor("Diagnostics settings did not open", () => hasButton("workspace", "Отчёт об ошибке…"));
    press("Отчёт об ошибке…");
    await waitFor("Diagnostic preview did not open", () => hasButton("workspace", "Отправить владельцу"));
    press("Отмена");
    await waitFor("Diagnostic preview did not close", () => !hasButton("workspace", "Отправить владельцу"));
    escape();
    await waitFor("Escape did not restore the chat", () => hasButton("workspace", "Позвонить"));
    await openSettings();
    press("Аккаунт");
    await waitFor("Account settings did not open", () => hasButton("workspace", "Выйти из аккаунта"));
    press("Выйти из аккаунта");
    await waitFor("Sign-out did not return to the sign-in screen", () => hasButton("workspace", "Войти через gdmuz.com"));
    console.log(`Chat UI: scrolling, search, send, read receipts, voice recovery, attachments and settings passed; header inset ${headerInset} pt`);
  } else if (authOnly) {
    assert.equal(browserStarts, 1, "The first sign-in must open only one authorization session");
    const storedSession = [...sessionFiles][0] + ".json";
    assert.equal((await stat(storedSession)).mode & 0o777, 0o600);
    const originalToken = JSON.parse(await readFile(storedSession, "utf8"));
    await restoreAfterRelaunch();
    appUI("set frontmost to true");
    assert.ok(!hasButton("workspace", "Аккаунт"), "The sidebar should not have a separate account menu");
    await openSettings();
    press("Аккаунт");
    await waitFor("Account settings did not open", () => hasButton("workspace", "Выйти из аккаунта"));
    press("Выйти из аккаунта");
    await waitFor("Explicit sign-out did not return to the sign-in screen", () => hasButton("workspace", "Войти через gdmuz.com"));
    await assert.rejects(readFile(storedSession), { code: "ENOENT" });
    await waitFor("Explicit sign-out did not revoke the server session", async () =>
      (await fetch(`http://${api}/v1/session/current`, { headers: { authorization: `Bearer ${originalToken}` } })).status === 401);
    await relaunch();
    await waitFor("Relaunch after sign-out restored a session", () => hasButton("workspace", "Войти через gdmuz.com"));
    assert.equal(browserStarts, 1);
    await waitFor("Signed-out workspace did not become active", () =>
      appUI("set frontmost to true\nreturn frontmost") === "true");
    press("Войти через gdmuz.com");
    await waitFor("Fixture account did not sign in again", () => profileAttribute() === "На связи");
    const token = JSON.parse(await readFile(storedSession, "utf8"));
    const revoke = await fetch(`http://${api}/v1/session`, { method: "DELETE", headers: { authorization: `Bearer ${token}` } });
    assert.equal(revoke.status, 204);
    await relaunch();
    await waitFor("Revoked session did not return to sign-in", () => hasButton("workspace", "Войти через gdmuz.com"));
    await assert.rejects(readFile(storedSession), { code: "ENOENT" });
    assert.equal(browserStarts, 2);
    console.log("Auth UI: restored on relaunch, stayed signed out after explicit exit, and removed a revoked session");
  } else if (screenAudioOnly || videoFocusOnly) {
    await verifyScreenMedia({ data, chat, peer, post, press, hasButton, snapshot, waitFor, videoFocusOnly,
      peerURL: livekit, callQuality,
      windowID: () => execFileSync(ax, [String(pid), "workspace", "window-id"], { encoding: "utf8", timeout: 5000 }).trim(),
      hasElement: id => spawnSync(ax, [String(pid), "workspace", id, "title"], { timeout: 5000 }).status === 0,
      enabled: label => spawnSync(ax, [String(pid), "workspace", label, "enabled"], { timeout: 5000 }).status === 0 });
  } else if (offlineHangup) {
    const ringPath = `/v1/conversations/${chat.id}/ring`;
    let callID, peerSawEnd = false;
    peerSocket.addEventListener("message", ({data}) => {
      const event = JSON.parse(data);
      if (event.conversation_id !== chat.id) return;
      if (event.status === "ringing") callID = event.call_id;
      if (event.call_id === callID && event.status === "ended") peerSawEnd = true;
    });
    press("Позвонить");
    await waitFor("Peer did not receive the Mac call", () => callID);
    assert.equal((await post(ringPath, peer.token, {action: "accept", call_id: callID})).status, 200);
    await waitFor("LiveKit call did not connect", () => snapshot().includes("В звонке: 1"));
    network.disconnect();
    await waitFor("Mac did not lose its workspace connection", () => hasButton("workspace", "Выйти из звонка")
      && profileAttribute() === "Подключение…");
    const started = performance.now();
    pressHangup();
    await waitFor("Hangup did not return to chats", () => hasButton("workspace", "Позвонить"));
    console.log(`Chat visible after local hangup in ${Math.round(performance.now() - started)} ms (including accessibility checks)`);
    press("Поиск в чате");
    await waitFor("Chat did not respond after hangup", () => hasButton("workspace", "Закрыть поиск"));
    press("Закрыть поиск");
    await waitFor("Network fixture did not drop the initial hangup request", () => network.droppedHangups > 0);
    assert.equal(peerSawEnd, false, "The server received a hangup from the disconnected Mac");
    const countEndRequests = () => (logs.match(/POST \/v1\/conversations\/\{id\}\/ring 200/g) ?? []).length;
    const before = countEndRequests();
    network.reconnect();
    await waitFor("Mac did not send its hangup after reconnecting", () => countEndRequests() > before);
    await waitFor("The other caller did not receive hangup after Mac reconnected", () => peerSawEnd);
    console.log("Offline hangup passed: chat responded offline and the peer received the hangup after reconnect");
  } else if (peerBundle) {
    if (screenShareOnly || process.env.KOWRK_UI_DIAGNOSTICS === "1") {
      await twoClientDiagnostics(screenShareOnly ? peer.token : undefined);
    } else {
      await handoff(chat, peer);
    }
  } else {
  if (!callsOnly) {
    const sheetOpen = () => appUI('exists sheet 1 of window "Коврик"') === "true";
    press("Открыть внутри Коврика");
    await waitFor("Attachment preview did not open in KOWRK", sheetOpen);
    await waitFor("Preview did not download the attached file", () => logs.includes("GET /v1/attachments/{id} 200"));
    escape();
    await waitFor("Attachment preview did not close", () => !sheetOpen());
    for (const button of ["Новый чат · ⌘N", "Прикрепить файл"]) {
      for (let attempt = 0; attempt < 2; attempt++) {
        press(button);
        await waitFor(`${button}: sheet did not open`, sheetOpen);
        escape();
        await waitFor(`${button}: Escape did not dismiss sheet`, () => !sheetOpen());
      }
    }

    const searchOpen = () => hasButton("workspace", "Закрыть поиск");
    press("Поиск в чате · ⌘F");
    await waitFor("Search did not open", searchOpen);
    escape();
    await waitFor("Escape did not dismiss search", () => !searchOpen());

  }

  await openSettings();
  press("Звонки");
  await waitFor("Call settings did not open", () => snapshot().includes("Микрофон"));
  const settings = snapshot();
  assert.ok(settings.includes("Микрофон") && settings.includes("Динамики"), settings);
  if (process.env.KOWRK_UI_DIAGNOSTICS === "1") {
    const window = "workspace";
    press("Диагностика", window);
    await waitFor("Diagnostics settings did not open", () => hasButton(window, "Отчёт об ошибке…"));
    const settingsSnapshot = () => snapshot();
    const reports = async () => (await fetch("http://" + api + "/v1/diagnostics",
      {headers: {authorization: "Bearer " + owner.token}})).json();
    const openReport = async () => {
      press("Отчёт об ошибке…", window);
      await waitFor("Diagnostic preview did not open", () => hasButton(window, "Отправить владельцу"));
    };
    await openReport();
    press("Отмена", window);
    await waitFor("Cancel did not close diagnostic preview", () => !hasButton(window, "Отправить владельцу"));
    assert.deepEqual(await reports(), [], "Preview and cancel must not upload anything");
    await openReport();
    press("Отправить владельцу", window);
    await waitFor("Client did not submit diagnostic report", () => logs.includes("POST /v1/diagnostics 201"));
    const [item] = await reports();
    assert.ok(item.report.events.some(event => event.kind === "app_started"));
    assert.deepEqual(Object.keys(item.report).sort(), ["build", "events", "macos", "version"]);
    await waitFor("Client did not show report receipt", () => settingsSnapshot().includes("отправлен"));
    const listFetches = (logs.match(/GET \/v1\/diagnostics 200/g) ?? []).length;
    press("Загрузить отчёты", window);
    await waitFor("Owner inbox did not fetch reports", () => (logs.match(/GET \/v1\/diagnostics 200/g) ?? []).length > listFetches);
    await waitFor("Owner inbox did not show the report", () =>
      settingsSnapshot().includes("Загружено отчётов: 1"));
    console.log("Diagnostics UI: preview and cancel do not upload; send and owner inbox passed");
  } else {
  press("Назад · Esc");
  await waitFor("Settings did not close", () => !settingsVisible());

  const peek = "workspace-peek";
  const incomingVisible = () => hasButton(peek, "Отклонить");
  execFileSync("osascript", ["-e", 'tell application "Finder" to activate']);
  const ringID = randomUUID();
  const ringPath = `/v1/conversations/${chat.id}/ring`;
  assert.equal((await post(ringPath, peer.token, {action: "ring", call_id: ringID})).status, 200);
  await waitFor("Incoming call did not appear", incomingVisible);
  assert.ok(hasButton(peek, "Ответить") && hasButton(peek, "С видео"));
  const declined = new Promise((resolve, reject) => {
    const timeout = setTimeout(() => reject(new Error("Caller did not receive decline")), 3000);
    function receive(event) {
      const wire = JSON.parse(event.data);
      if (wire.call_id !== ringID || wire.status !== "declined") return;
      clearTimeout(timeout);
      peerSocket.removeEventListener("message", receive);
      resolve();
    }
    peerSocket.addEventListener("message", receive);
  });
  press("Отклонить", peek);
  await declined;
  await waitFor("Incoming call stayed visible after decline", () => !incomingVisible());

  appUI('set frontmost to true');
  press("Позвонить");
  await waitFor("Outgoing call screen did not appear", () => snapshot().includes("Вызов…"));
  press("К чатам");
  await waitFor("Chats did not return while the call was ringing", () =>
    hasButton("workspace", "Вернуться к звонку"));
  press("Вернуться к звонку");
  await waitFor("Call screen did not return", () => hasButton("workspace", "Отменить звонок"));
  escape();
  await waitFor("Outgoing call did not cancel", () => !snapshot().includes("Вызов…"));
  if (livekit) {
    for (const answer of ["Ответить", "С видео"]) {
      const acceptedID = randomUUID();
      await waitFor("Previous call was still active when starting the next fixture call", async () => {
        const {status} = await post(ringPath, peer.token, {action: "ring", call_id: acceptedID});
        if (status === 409) return false;
        assert.equal(status, 200);
        return true;
      });
      await waitFor("Incoming call to accept did not appear", incomingVisible);
      press(answer, peek);
      await waitFor("LiveKit call did not connect", () => snapshot().includes("В звонке: 1"));
      if (callQuality && answer === "Ответить") {
        const response = await post(ringPath, peer.token, {action: "ticket", call_id: acceptedID});
        assert.equal(response.status, 200);
        const {token} = await response.json();
        const {video} = JSON.parse(Buffer.from(token.split(".")[1], "base64url"));
        await callQuality.check(video.room, owner.user.id);
        console.log("LiveKit quality passed: unstable status and recovery in the active call");
        await callQuality.checkReconnect();
        await callQuality.checkFullReconnect();
      }
      press("К чатам");
      await waitFor("Connected call did not return to chats", () => hasButton("workspace", "Вернуться к звонку"));
      press("Вернуться к звонку");
      await waitFor("Connected call did not return to the stage", () => snapshot().includes("В звонке: 1"));
      if (answer === "Ответить") {
        pressHangup();
      } else {
        assert.equal((await post(ringPath, peer.token, {action: "end", call_id: acceptedID})).status, 200);
      }
      await waitFor("Hangup did not return to chats", () =>
        hasButton("workspace", "Позвонить") && !hasButton("workspace", "Вернуться к звонку"));
      press("Поиск в чате");
      await waitFor("Chat did not respond after hangup", () => hasButton("workspace", "Закрыть поиск"));
      press("Закрыть поиск");
    }
    console.log("LiveKit UI passed: audio and video answer actions, browse chats while connected, local and remote hangup, search after hangup");
  }
    const socketConnections = (logs.match(/GET \/v1\/events 101/g) ?? []).length;
    appUI('click (first button of window "Коврик" whose subrole is "AXCloseButton")');
    await waitFor("Workspace did not close", () => snapshot() === "");
    appUI(`tell menu bar item "Рабочая площадка" of menu bar 1
      click
      click menu item "Открыть Коврик" of menu 1
    end tell`);
    await waitFor("Workspace did not reopen with the signed-in account", () => profileAttribute() === "На связи");
    assert.deepEqual(pids(), [pid], "Reopen must reuse the original process");
    assert.equal((logs.match(/GET \/v1\/events 101/g) ?? []).length, socketConnections, "Closing the window must preserve the WebSocket");

    if (!callsOnly) await restoreAfterRelaunch();
    console.log(callsOnly ? "Desktop UI passed: call controls and window reopen"
      : "Desktop UI passed: attachment preview, call controls, window reopen and explicit re-login");
  }
  }
} finally {
  network?.close();
  callQuality?.close();
  peerSocket?.close();
  if (pid && pids().includes(pid)) {
    process.kill(pid);
    if (outboxPath) await waitFor("Desktop process did not stop", () => !pids().includes(pid));
  }
  if (peerPID && pids(resolve(peerBundle)).includes(peerPID)) process.kill(peerPID);
  if (server && server.exitCode === null && server.signalCode === null) {
    const exited = once(server, "exit");
    server.kill();
    await exited;
  }
  gd.closeAllConnections();
  gd.close();
  peerGD?.closeAllConnections();
  peerGD?.close();
  if (outboxFixture) execFileSync("/usr/bin/security", ["delete-generic-password", ...outboxFixture]);
  for (const file of sessionFiles) {
    for (const extension of [".json", ".lock", ".tmp"]) await rm(file + extension, { force: true });
  }
  if (outboxPath) {
    await rm(outboxPath + ".json", { force: true });
    await rm(outboxPath + ".lock", { force: true });
    await rm(outboxPath + ".tmp", { force: true });
  }
  if (stagedVoice) await rm(stagedVoice, { force: true });
  await rm(data, { recursive: true });
}
