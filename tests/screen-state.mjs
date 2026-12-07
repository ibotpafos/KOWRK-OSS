import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

test("screen state ignores delayed and duplicate commands across transports", () => {
  const elements = new Map();
  const document = {
    getElementById(id) {
      if (!elements.has(id)) elements.set(id, { hidden: true });
      return elements.get(id);
    },
  };
  const app = readFileSync(new URL("../web/call.js", import.meta.url), "utf8");
  const show = runInNewContext(app + "\nshowRemoteScreen", {
    document,
    location: { pathname: "/" },
    window: { isSecureContext: true },
  });
  const screen = elements.get("remote-screen");

  const peer = {};
  show(peer, { sharing: true, revision: 1 });
  assert.equal(screen.hidden, false);
  show(peer, { sharing: false, revision: 3 });
  show(peer, { sharing: true, revision: 2 });
  show(peer, { sharing: true, revision: 3 });
  assert.equal(screen.hidden, true);

  const legacyPeer = {};
  show(legacyPeer, { sharing: true });
  assert.equal(screen.hidden, false);
  show(legacyPeer, { sharing: false });
  assert.equal(screen.hidden, true);
});

test("ICE candidates received before the description survive and apply in order", async () => {
  const elements = new Map();
  class PeerConnection {
    connectionState = "new";
    remoteDescription = null;
    candidates = [];
    close() {}
    async setRemoteDescription(description) { this.remoteDescription = description; }
    async addIceCandidate(candidate) {
      if (!this.remoteDescription) throw new DOMException("Missing remote description", "InvalidStateError");
      this.candidates.push(candidate);
    }
  }
  const app = readFileSync(new URL("../web/call.js", import.meta.url), "utf8");
  const { open, handleSignal } = runInNewContext(app + `\n({
    open(session, pair) { call = session; return openPeer(session, pair); },
    handleSignal,
  })`, {
    document: {
      getElementById(id) {
        if (!elements.has(id)) elements.set(id, {});
        return elements.get(id);
      },
    },
    location: { pathname: "/" },
    window: { isSecureContext: true },
    navigator: {},
    RTCPeerConnection: PeerConnection,
    setTimeout: () => 1,
    clearTimeout() {},
    clearInterval() {},
  });
  const session = {};
  const send = (pair, data) => handleSignal(session, { type: "signal", pair, data });
  const first = open(session, 1);
  const stale = { candidate: "candidate:stale" };
  await send(1, { candidate: stale });
  const peer = open(session, 2);
  const early = { candidate: "candidate:early" };
  const another = { candidate: "candidate:another" };
  const late = { candidate: "candidate:late" };
  await send(1, { candidate: stale });
  await send(2, { candidate: early });
  await send(2, { candidate: another });
  assert.deepEqual(peer.pc.candidates, []);
  await send(2, { description: { type: "answer", sdp: "test" } });
  await send(2, { candidate: late });
  assert.deepEqual(first.pc.candidates, []);
  assert.deepEqual(peer.pc.candidates, [early, another, late]);
});

test("an established call restarts ICE once and sends the new SDP before candidates", async () => {
  const timers = new Map();
  const intervals = new Map();
  let audioNow = 10_000;
  const sent = [];
  let nextTimer = 0;
  class PeerConnection {
    constructor(config) { this.config = config; }
    connectionState = "new";
    signalingState = "stable";
    offerCount = 0;
    receivedBytes = 0;
    channels = new Map();
    addTransceiver() { return { sender: {} }; }
    createDataChannel(label, options) {
      const channel = { label, options, readyState: "open", send() {}, close() {} };
      this.channels.set(label, channel);
      return channel;
    }
    async createOffer(options) {
      if (options?.iceRestart) this.offerCount++;
      return { type: "offer", sdp: "test" };
    }
    async setLocalDescription(description) {
      this.onicecandidate({ candidate: { candidate: "candidate:test" } });
      this.localDescription = description;
    }
    async getStats() {
      return new Map([
        ["transport", { type: "transport", selectedCandidatePairId: "pair" }],
        ["pair", { id: "pair", bytesReceived: this.receivedBytes }],
      ]);
    }
    close() { this.connectionState = "closed"; }
  }
  const app = readFileSync(new URL("../web/call.js", import.meta.url), "utf8");
  const open = runInNewContext(app + `\n(async (session, offer) => {
    call = session;
    await handleSignal(session, { type: "paired", pair: 1, offer });
    return session.peer;
  })`, {
    document: { getElementById: () => ({}) },
    location: { pathname: "/" },
    window: { isSecureContext: true },
    navigator: {},
    RTCPeerConnection: PeerConnection,
    RTCRtpReceiver: {},
    MediaStream: class {},
    performance: { timeOrigin: 1000, now: () => audioNow - 1000 },
    WebSocket: { OPEN: 1 },
    setTimeout(callback, delay) {
      timers.set(++nextTimer, { callback, delay });
      return nextTimer;
    },
    clearTimeout(id) { timers.delete(id); },
    setInterval(callback) {
      intervals.set(++nextTimer, callback);
      return nextTimer;
    },
    clearInterval(id) { intervals.delete(id); },
  });
  const session = {
    mic: { stop() {} },
    socket: { readyState: 1, send: (message) => sent.push(JSON.parse(message).data), close() {} },
  };
  const runShortestTimer = async () => {
    const [id, { callback }] = [...timers].sort((a, b) => a[1].delay - b[1].delay)[0];
    timers.delete(id);
    await callback();
    await session.pendingSignal;
  };
  const offerer = await open(session, true);
  assert.equal(offerer.pc.config.bundlePolicy, "max-bundle");
  const setState = ({ pc }, state) => {
    pc.connectionState = state;
    pc.onconnectionstatechange();
  };
  setState(offerer, "connected");
  sent.length = 0;

  setState(offerer, "disconnected");
  setState(offerer, "connected");
  assert.equal(timers.size, 0);
  assert.equal(offerer.pc.offerCount, 0);
  setState(offerer, "disconnected");
  await runShortestTimer();
  assert.equal(offerer.pc.offerCount, 1);
  assert.deepEqual(sent.map((data) => Object.keys(data)[0]), ["description", "candidate"]);
  setState(offerer, "failed");
  assert.equal(session.peer, offerer);
  assert.equal(timers.size, 1);
  setState(offerer, "connected");
  assert.equal(timers.size, 0);

  const answerer = await open(session, false);
  assert.equal(answerer.pc.config.bundlePolicy, "max-bundle");
  const replies = [];
  const health = { label: "health", readyState: "open", send: (message) => replies.push(message) };
  answerer.pc.ondatachannel({ channel: health });
  health.onmessage({ data: "ping" });
  assert.deepEqual(replies, ["pong"]);
  setState(answerer, "connected");
  setState(answerer, "failed");
  assert.equal(session.peer, answerer);
  assert.equal(answerer.pc.offerCount, 0);
  await runShortestTimer();
  assert.equal(session.peer, undefined);
  assert.equal(timers.size, 0);

  const monitored = await open(session, true);
  setState(monitored, "connected");
  const probe = monitored.pc.channels.get("health");
  assert.ok(probe, "an established call negotiates a health channel");
  assert.equal(probe.options.ordered, false);
  assert.equal(probe.options.maxRetransmits, 0);
  probe.send = (message) => assert.equal(message, "ping");
  probe.onopen();
  const poll = [...intervals.values()][0];
  for (let i = 0; i < 6; i++) await poll();
  assert.equal(timers.size, 0, "an older peer without replies uses the browser fallback");
  probe.onmessage({ data: "pong" });
  for (let i = 0; i < 4; i++) await poll();
  assert.equal(timers.size, 0, "a short interruption does not start ICE");
  probe.onmessage({ data: "pong" });
  for (let i = 0; i < 5; i++) await poll();
  assert.equal(timers.size, 0, "give the last probe a chance to arrive");
  monitored.pc.receivedBytes += 100;
  await poll();
  assert.equal(timers.size, 0, "media flowing despite missing probes does not start ICE");
  await poll();
  await runShortestTimer();
  assert.equal(monitored.pc.connectionState, "connected");
  assert.equal(monitored.pc.offerCount, 1, "recover before the browser reports disconnection");
  for (let i = 0; i < 6; i++) await poll();
  assert.equal(timers.size, 1, "keep a single recovery attempt");
  probe.onmessage({ data: "pong" });
  assert.equal(timers.size, 0, "a working probe clears recovery when ICE stayed connected");
  let timestamp = audioNow;
  const receiver = { getSynchronizationSources: () => [{ timestamp }] };
  monitored.pc.ontrack({ track: { kind: "audio" }, receiver });
  let pings = 0;
  probe.send = () => { pings++; };
  for (let i = 0; i < 6; i++) {
    audioNow += 500;
    timestamp = audioNow - 40;
    await poll();
  }
  assert.equal(pings, 0, "advancing audio is enough to confirm the transport is working");
  audioNow += 500;
  timestamp++;
  await poll();
  assert.equal(pings, 1, "an older frame does not mask an audio stall");
  for (let i = 0; i < 5; i++) await poll();
  assert.equal(pings, 6, "a stalled audio source re-enables probes");
  setState(monitored, "disconnected");
  assert.equal(timers.size, 2, "browser disconnection keeps the queued fast attempt");
  await open(session, false);
  assert.equal(intervals.size, 0, "stop probing when replacing a peer");
  assert.equal(timers.size, 1, "only the new peer's initial timeout remains");
});
