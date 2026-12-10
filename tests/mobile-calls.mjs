import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const source = await readFile(new URL("../web/mobile.js", import.meta.url), "utf8");
const tick = () => new Promise(resolve => setImmediate(resolve));

async function setup({ signalFailure = () => {} } = {}) {
  const ui = new Map();
  const node = () => ({
    hidden: true, children: [], append(...children) { this.children.push(...children); }, setAttribute() {},
  });
  const commands = [];
  const returnCode = "94c32ad2-eaae-49df-bfd1-a6658a1cf9cf";
  let nextTimer = 0;
  const timers = new Map();
  const runPeerDeadline = () => {
    for (const [id, timer] of timers) {
      if (timer.delay === 30_000) { timers.delete(id); timer.callback(); }
    }
  };
  const mic = { stop() { commands.push("mic stopped"); } };
  const audio = { remove() {} };
  let socket, room;
  class FakeRoom extends EventEmitter {
    constructor() {
      super();
      room = this;
      this.canPlaybackAudio = true;
      this.name = "kowrk-test";
      this.remoteParticipants = new Map();
      this.localParticipant = { publishTrack: async track => {
        assert.equal(track, mic);
        commands.push("mic published");
      } };
    }
    async connect() { commands.push("connected"); }
    async startAudio() {}
    async disconnect() { commands.push("disconnected"); }
  }
  class FakeSocket {
    static OPEN = 1;
    constructor() { socket = this; this.readyState = FakeSocket.OPEN; }
  }
  async function runTimer(delay) {
    const [id, timer] = [...timers].find(([, timer]) => timer.delay === delay);
    timers.delete(id);
    await timer.callback();
    await tick();
  }
  async function reconnect() {
    socket.readyState = 3;
    socket.onclose();
    await runTimer(500);
    socket.onopen();
    await tick();
  }
  const response = data => ({ ok: true, status: 200, json: async () => data });
  const send = (status, id = "outgoing", caller = "alice", encrypted = false) => socket.onmessage({ data: JSON.stringify({
    type: "direct_call", call_id: id, conversation_id: "direct", caller_id: caller, caller_name: "Bob", status, encrypted,
  }) });
  const ticket = { url: "wss://rtc.example", token: "fixture", return_code: returnCode };
  runInNewContext(source, {
    document: {
      getElementById(id) { const el = node(); ui.set(id, el); return el; },
      createElement: node,
      body: node(),
    },
    navigator: { mediaDevices: {}, share: async () => {} },
    window: { LivekitClient: {
      Room: FakeRoom,
      RoomEvent: Object.fromEntries(["TrackPublished", "TrackSubscribed", "TrackUnsubscribed", "AudioPlaybackStatusChanged", "ParticipantConnected", "ParticipantDisconnected", "Reconnecting", "Reconnected", "Disconnected"].map(name => [name, name])),
      Track: { Kind: { Audio: "audio" }, Source: { Microphone: "mic" } },
      createLocalAudioTrack: async () => mic,
    } },
    WebSocket: FakeSocket, URL,
    setTimeout(callback, delay) { const id = ++nextTimer; timers.set(id, { callback, delay }); return id; },
    clearTimeout(id) { timers.delete(id); },
    location: { href: "https://meet.example/mobile" },
    history: { replaceState(_a, _b, path) { commands.push(path); } },
    crypto: { randomUUID: () => "outgoing" },
    fetch: async (path, { body } = {}) => {
      switch (path) {
        case "/v1/session/current": return response({ id: "alice", name: "Alice" });
        case "/v1/users": return response([{ id: "alice", name: "Alice" }, { id: "bob", name: "Bob" }]);
        case "/v1/conversations/direct": return response({ id: "direct" });
        case "/v1/conversations/direct/ring": {
          const { action } = JSON.parse(body);
          commands.push(action);
          const failure = signalFailure(action);
          if (failure === "offline") throw new TypeError("Network unavailable");
          if (failure) return { ok: false, status: failure, json: async () => ({}) };
          return response(["accept", "ticket"].includes(action) ? ticket : null);
        }
        default: throw new Error(path);
      }
    },
  });
  await tick();
  socket.onopen();
  return { ui, commands, send, reconnect, runPeerDeadline, runTimer, returnCode, audio, get room() { return room; } };
}

test("Safari calls Mac, waits for answer, and leaves only when the marked Mac mic is subscribed", async () => {
  const fixture = await setup();
  const { ui, commands, send, runPeerDeadline, returnCode, audio } = fixture;
  ui.get("people").children[0].children[1].onclick();
  await tick();
  assert.deepEqual(commands, ["ring"], "no track published while the other device is ringing");
  send("accepted");
  await tick();
  assert.deepEqual(commands, ["ring", "ticket", "connected", "mic published", `/call-handoff/return/${returnCode}`]);
  assert.equal(ui.get("share").hidden, false);
  let room = fixture.room;
  let subscriptions = 0;
  const publication = kind => ({ kind, setSubscribed: () => subscriptions++ });
  room.emit("TrackPublished", publication("video"));
  room.emit("TrackPublished", publication("audio"));
  assert.equal(subscriptions, 1, "browser subscribes to audio only");
  const track = { attach: () => audio };
  const returning = { identity: "alice", metadata: `kowrk-return:${returnCode}` };
  room.emit("TrackSubscribed", track, { kind: "audio", source: "mic" }, { identity: "bob" });
  room.emit("TrackSubscribed", track, { kind: "audio", source: "not-mic" }, returning);
  room.emit("TrackSubscribed", track, { kind: "audio", source: "mic" }, { ...returning, metadata: "" });
  assert.equal(ui.get("call").hidden, false);
  room.emit("TrackSubscribed", track, { kind: "audio", source: "mic" }, returning);
  assert.deepEqual(commands.slice(-3), ["mic stopped", "disconnected", "/mobile"]);
  assert.equal(ui.get("status").textContent, "Звонок перенесён на Mac.");
  assert.ok(!commands.includes("end"), "the handoff must not hang up the ongoing call");

  send("ringing", "incoming", "bob");
  assert.equal(ui.get("accept").hidden, false);
  ui.get("accept").onclick();
  await tick();
  assert.ok(commands.includes("accept"));
  assert.equal(ui.get("end").textContent, "Завершить");
  ui.get("end").onclick();
  await tick();
  assert.equal(commands.at(-1), "end");

  send("ringing", "encrypted-incoming", "bob", true);
  assert.equal(ui.get("accept").hidden, true);
  assert.equal(ui.get("call").hidden, true);
  assert.match(ui.get("status").textContent, /Защищённый вызов/);

  send("ringing", "lone-incoming", "bob");
  ui.get("accept").onclick();
  await tick();
  room = fixture.room;
  assert.equal(ui.get("call").hidden, false);
  room.emit("Reconnecting");
  runPeerDeadline();
  assert.equal(ui.get("call").hidden, false, "a temporary transport outage is not a hangup");
  room.emit("Reconnected");
  const peer = { identity: "bob" };
  room.remoteParticipants.set(peer.identity, peer);
  room.emit("ParticipantConnected", peer);
  runPeerDeadline();
  assert.equal(ui.get("call").hidden, false, "a returned peer cancels the lone-call timer");
  room.remoteParticipants.delete(peer.identity);
  room.emit("ParticipantDisconnected", peer);
  runPeerDeadline();
  assert.equal(ui.get("call").hidden, true);
  assert.match(ui.get("status").textContent, /Собеседник отключился/);
});

test("Safari retries a lost hangup after reconnect and clears it after a server 404", async () => {
  const failures = ["offline", 404];
  const { ui, commands, send, reconnect } = await setup({
    signalFailure: action => action === "end" ? failures.shift() : undefined,
  });
  send("ringing", "incoming", "bob");
  ui.get("accept").onclick();
  await tick();
  ui.get("end").onclick();
  await tick();
  assert.equal(ui.get("call").hidden, true, "local hangup is immediate");
  assert.ok(commands.includes("mic stopped"));
  await reconnect();
  assert.equal(commands.filter(action => action === "end").length, 2);
  assert.equal(ui.get("status").textContent, "Звонок завершён.");
  await reconnect();
  assert.equal(commands.filter(action => action === "end").length, 2);
});

test("Safari keeps an accepted outgoing call while its ticket request fails and retries on reconnect", async () => {
  const failures = ["offline"];
  const { ui, commands, send, reconnect } = await setup({
    signalFailure: action => action === "ticket" ? failures.shift() : undefined,
  });
  ui.get("people").children[0].children[1].onclick();
  await tick();
  send("accepted");
  await tick();
  assert.equal(ui.get("call").hidden, false);
  assert.ok(!commands.includes("mic stopped"));
  assert.ok(!commands.includes("mic published"));
  await reconnect();
  assert.equal(commands.filter(action => action === "ticket").length, 2);
  assert.equal(commands.filter(action => action === "mic published").length, 1);
  assert.equal(ui.get("end").textContent, "Завершить");
  await reconnect();
  assert.equal(commands.filter(action => action === "ticket").length, 2);
});

test("Safari retries a temporary ticket error even when the event socket stays connected", async () => {
  const failures = [503, 404];
  const { ui, commands, send, runTimer, reconnect } = await setup({
    signalFailure: action => action === "ticket" ? failures.shift() : undefined,
  });
  ui.get("people").children[0].children[1].onclick();
  await tick();
  send("accepted");
  await tick();
  assert.equal(ui.get("call").hidden, false, "HTTP 503 keeps the accepted call available for retry");
  await runTimer(2000);
  assert.equal(commands.filter(action => action === "ticket").length, 2);
  assert.equal(ui.get("call").hidden, true, "HTTP 404 means the call has ended");
  await reconnect();
  assert.equal(commands.filter(action => action === "ticket").length, 2);
});
