import assert from "node:assert/strict";
import { hkdfSync, webcrypto } from "node:crypto";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const script = readFileSync(new URL("../web/handoff.js", import.meta.url), "utf8");
const code = "53281ffd-c249-4c2e-bf62-7e8cbfb7edb3";
const returnCode = "94c32ad2-eaae-49df-bfd1-a6658a1cf9cf";

function browser({ denied = false, failConnect = false, encrypted = false, supported = true, ticketMode = encrypted, transform = true, sharing = true } = {}) {
  const actions = [];
  const urls = [];
  const shared = [];
  const handlers = new Map();
  const listeners = new Map();
  const ui = Object.fromEntries(["status", "join", "mute", "leave", "return-tip", "protected", "key", "share", "audio"].map(id =>
    [id, { disabled: id === "join", hidden: id === "share" || id === "audio", focus() {} }]));
  const secret = "K1-" + Buffer.alloc(32, 166).toString("base64url");
  let room;
  let now = 1_800_000_000_000;
  let nextTimer = 0;
  const timers = new Map();
  const token = "e30." + Buffer.from(JSON.stringify({ exp: now / 1000 + 90 })).toString("base64url") + ".signature";
  class Clock extends Date { static now() { return now; } }
  const advance = milliseconds => {
    now += milliseconds;
    for (const [id, timer] of timers) {
      if (timer.at <= now) { timers.delete(id); timer.cb(); }
    }
  };
  const callID = "f8e6e359-9c89-4b50-bd84-6bea157aee78";
  class Worker {
    constructor(path) { assert.equal(path, "/call-handoff-worker.js"); }
    addEventListener(event, cb) { listeners.set(event, cb); }
    terminate() { actions.push("terminate worker"); }
  }
  const mic = { stop: () => actions.push("stop mic"), mediaStreamTrack: { enabled: true },
    sender: { transform: transform ? {} : null } };
  const sdk = {
    RoomEvent: { TrackPublished: 0, TrackSubscribed: 1, TrackUnsubscribed: 2, Reconnecting: 3,
      Reconnected: 4, Disconnected: 5, ParticipantMetadataChanged: 6, ParticipantConnected: 7, ParticipantDisconnected: 8, AudioPlaybackStatusChanged: 9 },
    Track: { Kind: { Audio: "audio" }, Source: { Microphone: "microphone" } },
    createLocalAudioTrack: async () => {
      actions.push("mic permission");
      if (denied) throw new Error("Permission denied");
      return mic;
    },
    isE2EESupported: () => supported,
    ExternalE2EEKeyProvider: class {
      async setKey(value) {
        assert.deepEqual(Buffer.from(value), Buffer.from(hkdfSync("sha256", Buffer.alloc(32, 166),
          callID.toUpperCase(), "KOWRK/LiveKit/frame-encryption/v1", 32)));
        actions.push("install matching media key");
      }
    },
    Room: class {
      constructor(options = {}) {
        assert.equal(Boolean(options.encryption), encrypted);
        room = this;
      }
      name = encrypted ? "kowrk-e2ee-fixture" : "kowrk-fixture";
      async setE2EEEnabled(value) {
        this.localParticipant.isE2EEEnabled = value;
        actions.push("enable E2EE");
      }
      remoteParticipants = new Map();
      localParticipant = { publishTrack: async (track, options) => {
        assert.equal(track, mic);
        assert.equal(mic.mediaStreamTrack.enabled, !encrypted);
        actions.push(`publish ${options.source}`);
        return { isEncrypted: encrypted };
      } };
      on(event, cb) { handlers.set(event, cb); }
      async startAudio() { actions.push("playback"); }
      async connect(url, mediaToken, options) {
        assert.equal(url, "wss://rtc.example.test");
        assert.equal(mediaToken, token);
        assert.equal(options.autoSubscribe, false);
        actions.push("connect");
        if (failConnect) throw new Error("ICE failed");
        this.remoteParticipants.set("peer", { identity: "peer", audioTrackPublications: new Map() });
        this.remoteParticipants.set("mac", { identity: "mac", audioTrackPublications: new Map([
          ["source", { setSubscribed: () => assert.fail("do not play the transferring Mac") }],
        ]) });
      }
      async disconnect() { actions.push("disconnect"); }
    },
  };
  runInNewContext(script, {
    window: { LivekitClient: sdk, isSecureContext: true, Worker, RTCRtpScriptTransform: class {} },
    Worker, crypto: webcrypto, TextEncoder, atob, btoa,
    Date: Clock, URL,
    setTimeout: (cb, delay) => { const id = ++nextTimer; timers.set(id, { cb, at: now + delay }); return id; },
    clearTimeout: id => timers.delete(id),
    document: { getElementById: id => ui[id], body: { append() {} } },
    history: { replaceState: (_state, _title, url) => urls.push(url) },
    location: { hash: `#${encrypted ? "e2ee/" : ""}${code}`, pathname: "/call-handoff", origin: "https://meet.example.test" },
    navigator: { mediaDevices: {}, ...(sharing && { share: async ({ url }) => shared.push(url) }) },
    fetch: async (url, { method, body }) => {
      assert.equal(url, "/v1/call-handoff");
      assert.equal(method, "POST");
      assert.deepEqual(JSON.parse(body), { code, encrypted });
      actions.push("redeem");
      return { ok: true, json: async () => ({ url: "wss://rtc.example.test", token, source_identity: "mac", return_code: returnCode, encrypted: ticketMode, call_id: callID }) };
    },
  });
  ui.key.value = secret;
  return { ui, actions, urls, shared, get room() { return room; }, advance, expire: () => advance(30_000),
    proof: (participantIdentity, trackId) => listeners.get("message")({
      data: { kind: "kowrk-decrypted-frame", data: { participantIdentity, trackId } },
    }),
    emit: (event, ...args) => handlers.get(sdk.RoomEvent[event])(...args) };
}

test("iPhone publishes its microphone only after connecting and starting audio", async () => {
  const { ui, actions } = browser();
  await ui.join.onclick();
  assert.deepEqual(actions, ["playback", "mic permission", "redeem", "connect", "playback", "publish microphone"]);
  assert.equal(ui.status.textContent, "Звонок на iPhone");
  ui.leave.onclick();
  assert.deepEqual(actions.slice(-2), ["stop mic", "disconnect"]);
});

test("permission or ICE failure never publishes the microphone", async () => {
  for (const failure of [{ denied: true }, { failConnect: true }]) {
    const { ui, actions } = browser(failure);
    await ui.join.onclick();
    assert.ok(!actions.includes("publish microphone"));
    assert.equal(actions.includes("redeem"), !failure.denied);
    assert.equal(actions.includes("stop mic"), !failure.denied);
    assert.equal(ui.join.disabled, false);
  }
});

test("Safari advertises a non-secret return page and leaves only for the returning Mac microphone", async () => {
  const { ui, actions, urls, emit } = browser();
  await ui.join.onclick();
  assert.deepEqual(urls, ["/call-handoff", `/call-handoff/return/${returnCode}`]);
  const mac = { identity: "mac", metadata: `kowrk-return:${returnCode}` };
  const mic = { kind: "audio", source: "microphone", setSubscribed: () => actions.push("subscribe Mac") };
  const track = { attach() { return { remove() {} }; } };
  emit("TrackPublished", mic, mac);
  assert.equal(actions.at(-1), "subscribe Mac");
  assert.ok(!actions.includes("stop mic"), "publication alone does not complete handoff");
  emit("TrackSubscribed", track, mic, { identity: "mac", metadata: "wrong handoff" });
  emit("TrackSubscribed", track, mic, { ...mac, identity: "different member" });
  emit("TrackSubscribed", track, { source: "screen_share_audio" }, mac);
  assert.ok(!actions.includes("stop mic"));
  emit("TrackSubscribed", track, mic, mac);
  assert.equal(ui.status.textContent, "Звонок перенесён на Mac.");
  assert.deepEqual(actions.slice(-2), ["stop mic", "disconnect"]);
  assert.equal(urls.at(-1), "/call-handoff");
});

test("protected Safari requires support, a valid local code and an encrypted ticket", async () => {
  const unsupported = browser({ encrypted: true, supported: false });
  assert.equal(unsupported.ui.join.disabled, true);
  assert.deepEqual(unsupported.actions, []);
  const invalid = browser({ encrypted: true });
  invalid.ui.key.value = "K1-invalid";
  await invalid.ui.join.onclick();
  assert.deepEqual(invalid.actions, []);
  const downgrade = browser({ encrypted: true, ticketMode: false });
  await downgrade.ui.join.onclick();
  assert.ok(!downgrade.actions.includes("connect"));
  assert.ok(!downgrade.actions.includes("publish microphone"));
  const noTransform = browser({ encrypted: true, transform: false });
  await noTransform.ui.join.onclick();
  assert.ok(noTransform.actions.includes("stop mic"));
  assert.deepEqual(noTransform.urls, ["/call-handoff"]);
});

test("protected return waits for authenticated frames from the exact returning Mac microphone", async () => {
  const b = browser({ encrypted: true });
  await b.ui.join.onclick();
  assert.deepEqual(b.actions.slice(2), ["redeem", "install matching media key", "enable E2EE", "connect", "playback", "publish microphone"]);
  assert.equal(b.ui.key.value, "");
  assert.deepEqual(b.urls, ["/call-handoff"]);
  const mac = b.room.remoteParticipants.get("mac");
  b.room.remoteParticipants.delete("mac");
  b.emit("ParticipantDisconnected", mac);
  assert.equal(b.urls.at(-1), `/call-handoff/return/${returnCode}`);
  // Safeguard against cross-participant, plaintext, and subscription-only signals.
  mac.metadata = `kowrk-return:${returnCode}`;
  const track = { mediaStreamID: "expected-track", attach() {} };
  const pub = { kind: "audio", source: "microphone", isEncrypted: false, track,
    setSubscribed: () => b.actions.push("subscribe Mac") };
  mac.audioTrackPublications.set("mic", pub);
  b.room.remoteParticipants.set("mac", mac);
  b.emit("TrackPublished", pub, mac);
  assert.ok(!b.actions.includes("subscribe Mac"));
  b.proof("mac", track.mediaStreamID);
  pub.isEncrypted = true;
  b.emit("TrackPublished", pub, mac);
  b.emit("TrackSubscribed", track, pub, mac);
  b.proof("mac", "other-track");
  b.proof("other-person", track.mediaStreamID);
  assert.ok(!b.actions.includes("stop mic"));
  b.proof("mac", track.mediaStreamID);
  assert.equal(b.ui.status.textContent, "Защищённый звонок перенесён на Mac.");
  assert.deepEqual(b.actions.slice(-3), ["stop mic", "disconnect", "terminate worker"]);
  b.advance(30_000);
  assert.equal(b.ui.status.textContent, "Защищённый звонок перенесён на Mac.");
});

test("a protected candidate times out without advertising a return or downgrading", async () => {
  const b = browser({ encrypted: true });
  await b.ui.join.onclick();
  b.expire();
  assert.deepEqual(b.urls, ["/call-handoff"]);
  assert.match(b.ui.status.textContent, /Mac не подтвердил перенос/);
  assert.equal(b.ui.join.disabled, false);
});


test("Safari ends a lone completed call after a grace period, in either encryption mode", async () => {
  for (const encrypted of [false, true]) {
    const b = browser({ encrypted });
    await b.ui.join.onclick();
    const mac = b.room.remoteParticipants.get("mac");
    b.room.remoteParticipants.delete("mac");
    b.emit("ParticipantDisconnected", mac);
    const peer = b.room.remoteParticipants.get("peer");
    b.room.remoteParticipants.delete("peer");
    b.emit("ParticipantDisconnected", peer);
    b.advance(29_999);
    assert.ok(!b.actions.includes("stop mic"));
    b.advance(1);
    assert.match(b.ui.status.textContent, /Собеседник отключился/);
    assert.ok(b.actions.includes("stop mic"));
    assert.equal(b.ui.join.disabled, true);
    assert.equal(b.urls.at(-1), "/call-handoff");
  }
});

test("peer return and ordinary reconnect cancel the lone-call deadline", async () => {
  const b = browser();
  await b.ui.join.onclick();
  const peer = b.room.remoteParticipants.get("peer");
  b.room.remoteParticipants.delete("peer");
  b.emit("ParticipantDisconnected", peer);
  b.advance(15_000);
  b.room.remoteParticipants.set(peer.identity, peer);
  b.emit("ParticipantConnected", peer);
  b.advance(16_000);
  assert.ok(!b.actions.includes("stop mic"));
  b.room.remoteParticipants.delete("peer");
  b.emit("ParticipantDisconnected", peer);
  b.emit("Reconnecting");
  b.advance(31_000);
  assert.ok(!b.actions.includes("stop mic"));
  b.emit("Reconnected");
  b.advance(30_000);
  assert.ok(b.actions.includes("stop mic"));
});

test("short ticket retries work, but an expired cached ticket requires a fresh QR", async () => {
  const b = browser({ failConnect: true });
  await b.ui.join.onclick();
  assert.equal(b.ui.join.disabled, false);
  b.advance(5_000);
  await b.ui.join.onclick();
  assert.equal(b.actions.filter(a => a === "redeem").length, 1);
  assert.equal(b.actions.filter(a => a === "connect").length, 2);
  b.advance(85_000);
  await b.ui.join.onclick();
  assert.equal(b.actions.filter(a => a === "connect").length, 2);
  assert.equal(b.actions.filter(a => a === "mic permission").length, 2);
  assert.equal(b.ui.join.disabled, true);
  assert.match(b.ui.status.textContent, /новый.*QR|QR.*новый/);
});


test("AirDrop only shares the return URL after encrypted takeover, with no key or connection ticket", async () => {
  const phone = browser({ encrypted: true });
  await phone.ui.join.onclick();
  assert.equal(phone.ui.share.hidden, true);
  const mac = phone.room.remoteParticipants.get("mac");
  phone.room.remoteParticipants.delete("mac");
  phone.emit("ParticipantDisconnected", mac);
  assert.equal(phone.ui.share.hidden, false);
  phone.ui.share.onclick();
  assert.deepEqual(phone.shared, [`https://meet.example.test/call-handoff/return/${returnCode}`]);
  assert.ok(!phone.actions.includes("stop mic"), "opening the share sheet does not end the call");
  phone.ui.leave.onclick();
  assert.equal(phone.ui.share.hidden, true);
  phone.ui.share.onclick();
  assert.equal(phone.shared.length, 1, "stale share handler cannot send a closed transfer");
  const unsupported = browser({ sharing: false });
  await unsupported.ui.join.onclick();
  assert.equal(unsupported.ui.share.hidden, true);
  assert.match(unsupported.urls.at(-1), /call-handoff\/return/);
});
