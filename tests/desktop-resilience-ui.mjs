import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { once } from "node:events";
import { realpathSync } from "node:fs";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { homedir, tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";

const bundle = realpathSync(process.argv[2] ?? "dist/KOWRK Swift.app");
const executable = join(bundle, "Contents/MacOS/KOWRKDesktop");
const fixture = await mkdtemp(join(tmpdir(), "kowrk-resilience-ui-"));
const ax = join(fixture, "ax");
const token = randomBytes(32).toString("base64url");
const user = { id: "local-resilience-fixture", name: "Fixture Owner" };
const chat = randomUUID();
const queued = {
  conversation_id: chat, client_id: randomUUID(), kind: "text", text: "Restored fixture message",
};
const searchResult = {
  seq: 55, conversation_id: chat, client_id: randomUUID(), sender: user,
  kind: "text", text: "Selected search fixture", created_at: 1,
};
const photo = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=", "base64");
const attachment = { id: randomUUID(), kind: "file", name: "fixture.png", size: photo.length };
let finishOldPage, finishOlderPage, searchPageSent = false, eventsOnline = false, eventSocket;
let memberRequests = 0, logoutRequests = 0, pid;
let sessionAvailable = false;
const server = createServer((request, response) => {
  function json(status, data) {
    response.writeHead(status, { "Content-Type": "application/json" });
    response.end(JSON.stringify(data));
  }
  switch (request.url) {
    case "/v1/session/current": return sessionAvailable ? json(200, user) : json(503, {});
    case "/v1/users": return json(200, []);
    case "/v1/conversations": return json(200, [
      { id: chat, kind: "direct", title: "Очень длинное имя собеседника для проверки узкой боковой панели", call_active: false },
    ]);
    case `/v1/conversations/${chat}/messages`:
      finishOldPage = () => json(200, [{ ...searchResult, seq: 50, text: "Stale page fixture" }]);
      return;
    case "/v1/search?q=search+fixture":
    case "/v1/search?q=search+fixture&scope=direct": return json(200, [searchResult]);
    case `/v1/conversations/${chat}/messages?before=56`:
      finishOldPage();
      return setTimeout(() => {
        searchPageSent = true;
        json(200, [...Array.from({ length: 49 }, (_, i) =>
          ({ ...searchResult, seq: i + 6, client_id: randomUUID(), text: `History fixture ${i + 6}` })),
        searchResult]);
      }, 350);
    case `/v1/conversations/${chat}/messages?after=55`:
      return json(200, [{ ...searchResult, seq: 56, client_id: randomUUID(), text: "First catch-up fixture" }]);
    case `/v1/conversations/${chat}/messages?before=6`:
      finishOlderPage = () => json(200, [
        { ...searchResult, seq: 5, client_id: randomUUID(), text: "Older page fixture" },
      ]);
      return;
    case `/v1/conversations/${chat}/messages?after=56`:
      return json(200, [
        { ...searchResult, seq: 57, client_id: randomUUID(), text: "Missed during paging fixture" },
        { ...searchResult, seq: 58, client_id: randomUUID(), kind: "file", text: null, attachment },
      ]);
    case `/v1/attachments/${attachment.id}`:
      response.writeHead(200, { "Content-Type": "image/png", "Content-Length": photo.length });
      return response.end(photo);
    case "/v1/members": return ++memberRequests === 1
      ? json(503, { message: "Members fixture unavailable" }) : json(200, []);
    case "/v1/session":
      if (++logoutRequests === 1) return setTimeout(() => json(503, { message: "Logout fixture unavailable" }), 1500);
      return response.writeHead(204).end();
    default: return json(503, { message: "Fixture events offline" });
  }
});
server.on("upgrade", (request, socket) => {
  if (!eventsOnline || request.url !== "/v1/events") return socket.destroy();
  const accept = createHash("sha1")
    .update(request.headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64");
  socket.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
    `Sec-WebSocket-Accept: ${accept}\r\n\r\n`);
  eventSocket = socket;
  socket.resume();
});
server.listen(0, "127.0.0.1");
await once(server, "listening");
const origin = `http://127.0.0.1:${server.address().port}/${randomUUID()}/`;
const appData = join(homedir(), "Library/Application Support/ru.generaldigits.kowrk.swift");
const storage = (folder, scope) => join(appData, folder, createHash("sha256").update(scope).digest("hex"));
const session = storage("Sessions", origin);
const outbox = storage("Outbox", origin + "#" + user.id);
const appPID = () => execFileSync("ps", ["-axo", "pid=,comm="], { encoding: "utf8" }).split("\n")
  .map(line => line.trim().match(/^(\d+)\s+(.+)$/)).find(line => line?.[2] === executable)?.[1];
const button = name => spawnSync(ax, [pid, "workspace", name], { timeout: 5000 }).status === 0;
const connectionStatus = () => spawnSync(ax, [pid, "workspace", "sidebar-profile", "value"],
  { encoding: "utf8", timeout: 5000 }).stdout?.trim();
const press = name => execFileSync(ax, [pid, "workspace", name, "press"], { timeout: 5000 });
const appUI = body => execFileSync("osascript", ["-", pid], {
  input: `on run argv
    try
      tell application "System Events" to tell (first application process whose unix id is (item 1 of argv as integer))
        ${body}
      end tell
    on error number -1728
      return ""
    end try
    end run`,
  encoding: "utf8", timeout: 5000,
});
const snapshot = () => appUI('if exists window "Коврик" then return entire contents of window "Коврик"');
async function waitFor(message, check) {
  for (let attempt = 0; attempt < 48; attempt++) {
    if (await check()) return;
    await delay(250);
  }
  assert.fail(message);
}

try {
  assert.equal(appPID(), undefined, "Close this test bundle or pass a separate .app");
  for (const [file, value] of [[session, token], [outbox, [queued]]]) {
    await mkdir(dirname(file), { recursive: true, mode: 0o700 });
    await writeFile(file + ".json", JSON.stringify(value), { flag: "wx", mode: 0o600 });
  }
  execFileSync("swiftc", ["tests/desktop-ui-ax.swift", "-o", ax]);
  execFileSync("open", ["-n", "--env", "KOWRK_API_URL=" + origin, bundle]);
  await waitFor("Fixture app did not launch", () => (pid = appPID()));
  await waitFor("Startup outage did not show a connection message", () =>
    snapshot().includes("Подключение занимает больше времени, чем обычно"));
  sessionAvailable = true;
  await waitFor("Restored message is hidden while offline", () => snapshot().includes(queued.text));
  await waitFor("The original history request did not start", () => finishOldPage);
  execFileSync(ax, [pid, "workspace", "sidebar-search-field", "set-value", "search fixture"], { timeout: 5000 });
  const resultButton = "chat-search-result-" + searchResult.client_id;
  await waitFor("Search did not return the fixture result", () => button(resultButton));
  press(resultButton);
  await waitFor("The requested page did not show the selected result", () =>
    searchPageSent && !button(resultButton) && snapshot().includes(searchResult.text));
  assert.ok(!snapshot().includes("Stale page fixture"), "An obsolete history response replaced the search page");
  eventsOnline = true;
  await waitFor("Initial reconnect did not load new messages", () => snapshot().includes("First catch-up fixture"));
  await waitFor("The older history request did not start", () => {
    if (finishOlderPage) return true;
    execFileSync(ax, [pid, "workspace", "scroll-top"], { timeout: 5000 });
    return false;
  });
  eventsOnline = false;
  eventSocket.destroy();
  await waitFor("Client did not observe disconnect", () => connectionStatus() === "Подключение…");
  eventsOnline = true;
  await waitFor("Client did not reconnect during the older request", () => connectionStatus() === "На связи");
  finishOlderPage();
  await waitFor("Reconnect catch-up was lost while loading an older page", () =>
    snapshot().includes("Missed during paging fixture"));
  appUI('set size of window "Коврик" to {760, 520}');
  const sidebarFrame = part => {
    const result = spawnSync(ax, [pid, "workspace", `sidebar-chat-${part}-${chat}`, "frame"],
      { encoding: "utf8", timeout: 5000 });
    return result.status === 0 ? result.stdout.trim().split(/\s+/).map(Number) : null;
  };
  await waitFor("Long chat name hid the timestamp or preview in the narrow sidebar", () => {
    const name = sidebarFrame("title");
    const time = sidebarFrame("time");
    const preview = sidebarFrame("preview");
    return name && time && preview && name[0] + name[2] <= time[0] && preview[1] > name[1];
  });
  const headerTitle = spawnSync(ax, [pid, "workspace", "chat-header-title", "frame"],
    { encoding: "utf8", timeout: 5000 });
  assert.equal(headerTitle.status, 0, "Chat name is missing from the header");
  assert.ok(Number(headerTitle.stdout.trim().split(/\s+/)[2]) >= 100,
    "The chat header left usable space empty while truncating the name");
  const image = "Открыть изображение fixture.png";
  const latest = "chat-jump-to-latest";
  await waitFor("Latest messages are unreachable after loading older history", () => button(image) || button(latest));
  if (button(latest)) press(latest);
  await waitFor("Image thumbnail did not appear in chat", () => button(image));
  press(image);
  const previewOpen = () => appUI('return exists sheet 1 of window "Коврик"').trim() === "true";
  await waitFor("Image did not open from the thumbnail", previewOpen);
  appUI("set frontmost to true\nkey code 53");
  await waitFor("Image preview did not close", () => !previewOpen());
  press("Настройки · ⌘,");
  await waitFor("Settings are unavailable", () => button("Участники"));
  const settingsTitle = () => spawnSync(ax, [pid, "workspace", "settings-section-title", "title"],
    { encoding: "utf8", timeout: 5000 }).stdout?.trim();
  await waitFor("General settings title is missing", () => settingsTitle() === "Основные");
  press("Участники");
  await waitFor("Settings title did not follow the selected section", () => settingsTitle() === "Участники");
  await waitFor("Members error did not offer retry", () => button("Повторить"));
  press("Повторить");
  await waitFor("Members did not recover", () => button("Пригласить"));
  assert.equal(memberRequests, 2);
  press("Аккаунт");
  await waitFor("Account is unavailable", () => button("Выйти из аккаунта"));
  press("Выйти из аккаунта");
  await waitFor("Server did not receive sign-out request", () => logoutRequests === 1);
  assert.ok(button("Назад · Esc"));
  assert.equal(spawnSync(ax, [pid, "workspace", "Назад · Esc", "enabled"], { timeout: 5000 }).status, 1);
  await waitFor("Failed server sign-out was not reported", () =>
    logoutRequests === 1 && snapshot().includes("Logout fixture unavailable"));
  assert.equal(await readFile(session + ".json", "utf8"), JSON.stringify(token));
  assert.ok(button("Выйти из аккаунта"));
  press("Выйти из аккаунта");
  await waitFor("Confirmed sign-out did not show sign-in", () =>
    logoutRequests === 2 && button("Войти через gdmuz.com"));
  await assert.rejects(readFile(session + ".json"), { code: "ENOENT" });
  assert.equal(JSON.parse(await readFile(outbox + ".json", "utf8"))[0].client_id, queued.client_id);
  console.log("Restored queue, search, reconnect during history pagination, image preview, members retry and sign-out passed");
} finally {
  if (pid && appPID() === pid) {
    process.kill(Number(pid));
    await waitFor("Fixture app did not stop", () => appPID() !== pid);
  }
  server.closeAllConnections();
  eventSocket?.destroy();
  server.close();
  for (const file of [session, outbox]) {
    for (const ext of [".json", ".lock", ".tmp"]) await rm(file + ext, { force: true });
  }
  await rm(fixture, { recursive: true });
}
