import assert from "node:assert/strict";
import { spawn, execFileSync } from "node:child_process";
import { once } from "node:events";
import { createServer } from "node:http";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { DatabaseSync } from "node:sqlite";
import { createHash, createHmac, randomUUID } from "node:crypto";

const binary = process.env.KOWRK_TEST_BINARY ?? "./target/debug/kowrk";
const legacyBinary = process.env.KOWRK_LEGACY_TEST_BINARY;

test("team access, realtime chat, replay, attachment privacy, revocation and restart", async () => {
  const data = await mkdtemp(join(tmpdir(), "kowrk-test-"));
  const consumed = new Set();
  let webChallenge;
  const rooms = new Map();
  const phoneParticipants = new Set();
  const retirements = [];
  const mediaSecret = "livekit-test-key-for-local-integration-only";
  let holdCreate;
  let holdList;
  let holdDelete;
  const checkJwt = (token) => {
    const [header, payload, signature] = token.split(".");
    assert.equal(createHmac("sha256", mediaSecret).update(`${header}.${payload}`).digest("base64url"), signature);
    return JSON.parse(Buffer.from(payload, "base64url"));
  };
  const gd = createServer(async (req, res) => {
    const data = [];
    for await (const c of req) data.push(c);
    const body = JSON.parse(Buffer.concat(data));
    if (req.url.startsWith("/twirp/livekit.RoomService/")) {
      const claims = checkJwt(req.headers.authorization.replace(/^Bearer /, ""));
      let payload = {};
      switch (req.url.split("/").at(-1)) {
        case "ListRooms":
          assert.equal(claims.video.roomList, true);
          if (holdList) await holdList(body.names);
          payload = { rooms: body.names.flatMap((name) => rooms.has(name) ? [rooms.get(name)] : []) };
          break;
        case "CreateRoom":
          assert.equal(claims.video.roomCreate, true);
          if (holdCreate) await holdCreate();
          rooms.set(body.name, body);
          payload = body;
          break;
        case "GetParticipant":
          assert.equal(claims.video.roomAdmin, true);
          assert.equal(claims.video.room, body.room);
          if (!rooms.has(body.room) || !phoneParticipants.has(body.identity)) {
            res.writeHead(404, { "Content-Type": "application/json" }).end(JSON.stringify({code:"not_found"}));
            return;
          }
          payload = { identity: body.identity, state: "ACTIVE" };
          break;
        case "DeleteRoom":
          assert.equal(claims.video.roomCreate, true);
          if (holdDelete) await holdDelete(body.room);
          rooms.delete(body.room);
          retirements.push(body.room);
          break;
        default:
          res.writeHead(404).end();
          return;
      }
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify(payload));
      return;
    }
    const { code } = body;
    if (req.url !== "/api/integrations/kowrk/exchange" ||
        req.headers.authorization !== `Bearer ${"test-secret-".repeat(3)}` ||
        consumed.has(code)) {
      res.writeHead(401).end();
      return;
    }
    if (body.client === "web") {
      assert.equal(body.port, undefined);
      assert.equal(createHash("sha256").update(body.verifier).digest("base64url"), webChallenge);
    }
    assert.equal(body.remember, undefined, "Session duration is a KOWRK policy, not an identity broker parameter");
    consumed.add(code);
    const name = code[0];
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ sub: name, name: name === "D" ? null : name, email: `${name.toLowerCase()}@example.test` }));
  });
  gd.listen(0, "127.0.0.1");
  await once(gd, "listening");
  const env = {
    ...process.env, KOWRK_DATA_DIR: data, LISTEN_ADDR: "127.0.0.1:0",
    KOWRK_GD_URL: `http://127.0.0.1:${gd.address().port}`,
    KOWRK_IDENTITY_SECRET: "test-secret-".repeat(3),
    KOWRK_OWNER_EMAIL: "a@example.test",
    LIVEKIT_URL: "wss://rtc.example.test",
    LIVEKIT_API_URL: `http://127.0.0.1:${gd.address().port}`,
    LIVEKIT_API_KEY: "local-test",
    LIVEKIT_API_SECRET: mediaSecret,
  };
  const mobileOrigin = "https://meet.example.test";
  env.KOWRK_WEB_ORIGIN = mobileOrigin;
  let server, base, logs;
  const instances = new Set();
  let sockets = [];
  async function start(standby = false, executable = binary) {
    server = spawn(executable, [], { env: { ...env, KOWRK_STANDBY: standby ? "1" : "0" }, stdio: ["ignore", "ignore", "pipe"] });
    const child = server;
    instances.add(child);
    child.once("exit", () => instances.delete(child));
    base = await new Promise((resolve, reject) => {
      logs = "";
      server.once("error", reject);
      server.once("exit", (code) => reject(new Error(`server exited ${code} ${logs}`)));
      server.stderr.on("data", (chunk) => {
        logs += chunk;
        const addr = logs.match(/listening on (127\.0\.0\.1:\d+)\r?\n/);
        if (addr) resolve(`http://${addr[1]}`);
      });
    });
  }
  async function stop() {
    for (const ws of sockets) ws.close();
    sockets = [];
    await Promise.all([...instances].map(async child => {
      const done = once(child, "exit");
      child.kill();
      await done;
    }));
  }
  const cli = (action, email) => execFileSync(binary, ["members", action, email], { env, timeout: 5000 });
  const http = (path, token, init = {}) => fetch(base + path, {
    ...init,
    headers: { ...init.headers, ...(token ? { authorization: `Bearer ${token}` } : {}) },
  });
  const post = (path, token, obj, signal) => http(path, token, {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(obj), signal,
  });
  const exchange = (name, suffix = "x", remember) => post("/v1/session/exchange", null, {
    code: name + suffix.repeat(42), verifier: "p".repeat(43), port: 49993, remember,
  });
  async function connect(token, replayMatch, browserHeaders = {}) {
    let url = new URL("/v1/events", base);
    url.protocol = "ws:";
    const ws = new WebSocket(url, { headers: token ? { authorization: `Bearer ${token}` } : browserHeaders });
    const next = (matches = event => event.type !== "presence", timeoutMs = 3000) => new Promise((resolve, reject) => {
      const receive = e => {
        const event = JSON.parse(e.data);
        if (!matches(event)) return;
        clearTimeout(timeout);
        ws.removeEventListener("message", receive);
        resolve(event);
      };
      const timeout = setTimeout(() => {
        ws.removeEventListener("message", receive);
        reject(new Error("event timeout"));
      }, timeoutMs);
      ws.addEventListener("message", receive);
    });
    const replay = replayMatch ? next(replayMatch) : null;
    sockets.push(ws);
    await new Promise((resolve, reject) => {
      ws.addEventListener("open", resolve, { once: true });
      ws.addEventListener("error", reject, { once: true });
    });
    return { ws, next, replay };
  }
  try {
    for (const name of ["a", "b", "d"]) cli("invite", `${name}@example.test`);
    await start();
    assert.equal((await http("/v1/users")).status, 401);
    assert.equal((await http("/v1/members")).status, 401);
    assert.equal((await exchange("X")).status, 403);
    const alice = await (await exchange("A")).json();
    const bob = await (await exchange("B", "x", true)).json();
    const other = await (await exchange("D")).json();
    assert.ok(alice.token && bob.token && other.token);
    const report = {version:[0,1,14], build:15, macos:[27,0,1],
      events:[{kind:"audio_device_changed", time:Math.floor(Date.now() / 1000)}]};
    assert.equal((await post("/v1/diagnostics", null, report)).status, 401);
    assert.equal((await post("/v1/diagnostics", bob.token, {...report, token:"ignored?"})).status, 422);
    assert.equal((await post("/v1/diagnostics", bob.token, {...report, events:[{...report.events[0], text:"sample"}]})).status, 422);
    assert.equal((await post("/v1/diagnostics", bob.token, {...report, events:Array(65).fill(report.events[0])})).status, 400);
    const submitted = await post("/v1/diagnostics", bob.token, report);
    assert.equal(submitted.status, 201);
    const diagReceipt = await submitted.json();
    assert.ok(Number.isInteger(diagReceipt.id));
    assert.equal((await post("/v1/diagnostics", bob.token, report)).status, 429);
    assert.equal((await http("/v1/diagnostics", bob.token)).status, 403);
    const inboxResponse = await http("/v1/diagnostics", alice.token);
    assert.equal(inboxResponse.headers.get("cache-control"), "no-store");
    const inbox = await inboxResponse.json();
    assert.equal(inbox.length, 1);
    assert.deepEqual(Object.keys(inbox[0]).sort(), ["id", "received_at", "report"]);
    assert.deepEqual(inbox[0].report, report);
    assert.equal((await exchange("A")).status, 401);
    const ownerList = await (await http("/v1/members", alice.token)).json();
    assert.ok(ownerList.some((m) => m.email === "a@example.test"));
    assert.equal((await http("/v1/members", bob.token)).status, 403);
    const invite = (token, email, verb = "invite") => post("/v1/members", token, { verb, email });
    assert.equal((await invite(bob.token, "e@example.test")).status, 403);
    assert.equal((await invite(alice.token, "e@example.test")).status, 204);
    const fourth = await (await exchange("E")).json();
    assert.ok((await (await http("/v1/members", alice.token)).json()).some((m) => m.email === "e@example.test"));
    assert.equal((await invite(alice.token, "guest@example.test", "drop")).status, 400);
    const direct = await (await post("/v1/conversations/direct", alice.token, { user_id: bob.user.id })).json();
    assert.equal(direct.kind, "direct");
    assert.equal(direct.peer_id, bob.user.id);
    let b = await connect(bob.token);
    let a = await connect(alice.token);
    const directoryEntry = async (id) => (await (await http("/v1/users", alice.token)).json())
      .find(person => person.id === id);
    const presenceOfOther = event => event.type === "presence" && event.user_id === other.user.id;
    const wentOnline = a.next(presenceOfOther);
    const firstDevice = await connect(other.token);
    assert.equal((await wentOnline).online, true);
    const secondDevice = await connect(other.token);
    const close = ws => new Promise(resolve => {
      ws.addEventListener("close", resolve, { once: true });
      ws.close();
    });
    await close(firstDevice.ws);
    assert.equal((await directoryEntry(other.user.id)).online, true);
    const wentOffline = a.next(presenceOfOther);
    await close(secondDevice.ws);
    const offline = await wentOffline;
    assert.equal(offline.online, false);
    assert.ok(offline.last_seen > 0);
    assert.equal((await directoryEntry(other.user.id)).last_seen, offline.last_seen);
    const cmd = { type: "send", conversation_id: direct.id, client_id: randomUUID(), kind: "text", text: "Привет" };
    const first = b.next();
    a.ws.send(JSON.stringify(cmd));
    const delivered = await first;
    assert.equal(delivered.type, "message");
    assert.equal(delivered.message.text, "Привет");
    const repeat = a.next();
    a.ws.send(JSON.stringify(cmd));
    assert.equal((await repeat).message.seq, delivered.message.seq);

    const form = new FormData();
    form.set("kind", "file");
    form.set("file", new Blob(["abc"]), "работа.txt");
    const uploaded = await (await http(`/v1/conversations/${direct.id}/attachments`, alice.token, { method: "POST", body: form })).json();
    assert.equal(uploaded.name, "работа.txt");
    const linked = b.next();
    a.ws.send(JSON.stringify({ ...cmd, client_id: randomUUID(), kind: "file", text: undefined, attachment_id: uploaded.id }));
    const file = (await linked).message;
    assert.equal(file.attachment.id, uploaded.id);
    assert.equal(await (await http(`/v1/attachments/${uploaded.id}`, bob.token)).text(), "abc");
    assert.equal((await http(`/v1/attachments/${uploaded.id}`, other.token)).status, 404);
    assert.equal((await http(`/v1/conversations/${direct.id}/messages`, other.token)).status, 404);
    const mark = (token, seq, id = direct.id) => post(`/v1/conversations/${id}/read`, token, { seq });
    const cursor = async (token) => (await (await http("/v1/conversations", token)).json())
      .find(chat => chat.id === direct.id).peer_read;
    const unread = async (token) => (await (await http("/v1/conversations", token)).json())
      .find(chat => chat.id === direct.id).unread;
    assert.equal(await cursor(alice.token), 0);
    assert.equal(await unread(bob.token), 2);
    assert.equal(await unread(alice.token), 0);
    const recent = (await (await http("/v1/conversations", bob.token)).json())[0];
    assert.equal(recent.id, direct.id);
    assert.ok(recent.updated_at > 0);
    const search = (token, q) => http(`/v1/search?q=${encodeURIComponent(q)}`, token).then((r) => r.json());
    const hits = await search(bob.token, "ПРИВЕТ");
    assert.equal(hits.length, 1);
    assert.equal(hits[0].conversation_id, direct.id);
    assert.equal(hits[0].seq, delivered.message.seq);
    assert.equal((await search(other.token, "привет")).length, 0);
    assert.equal((await search(bob.token, "п")).length, 0);
    {
      const fixture = new DatabaseSync(join(data, "team.sqlite3"));
      try {
        const insert = fixture.prepare(
          "INSERT INTO messages VALUES ('team', ?, ?, ?, 'text', 'Привет', NULL, ?)",
        );
        for (let seq = 1001; seq <= 1051; seq++) {
          insert.run(seq, `search-team-fixture-${seq}`, alice.user.id, delivered.message.created_at + 1);
        }
        const newest = await search(bob.token, "привет");
        assert.deepEqual(newest.map(message => message.seq), Array.from({ length: 50 }, (_, i) => 1051 - i));
        assert.ok(newest.every(message => message.conversation_id === "team"));
        fixture.exec("UPDATE messages SET created_at=0 WHERE conversation='team' AND seq IN (1050,1051)");
        const mixed = await search(bob.token, "привет");
        assert.equal(mixed.length, 50);
        assert.equal(mixed[0].seq, 1049);
        assert.equal(mixed.at(-1).conversation_id, direct.id);
        const scoped = await (await http("/v1/search?q=привет&scope=direct", bob.token)).json();
        assert.deepEqual(scoped.map(message => message.conversation_id), [direct.id]);
        const previous = fixture.prepare("SELECT last_seq FROM conversations WHERE id='team'").get();
        try {
          fixture.prepare(`WITH RECURSIVE page(i) AS (
              SELECT 2000 UNION ALL SELECT i+1 FROM page WHERE i<7000
            ) INSERT INTO messages SELECT 'team', i, 'search-team-fixture-' || i, ?,
              'text', 'Длинная история', NULL, ? + i FROM page`).run(alice.user.id, delivered.message.created_at);
          fixture.exec("UPDATE conversations SET last_seq=7000 WHERE id='team'");
          const common = await search(bob.token, "ДЛИННАЯ");
          assert.deepEqual(common.map(m => m.seq), Array.from({ length: 50 }, (_, i) => 7000 - i));
          assert.deepEqual(await search(bob.token, "привет"), mixed);
        } finally {
          fixture.prepare("UPDATE conversations SET last_seq=? WHERE id='team'").run(previous.last_seq);
        }
      } finally {
        fixture.exec("DELETE FROM messages WHERE conversation='team' AND client_id LIKE 'search-team-fixture-%'");
        fixture.close();
      }
    }
    assert.equal((await http("/v1/search?q=привет")).status, 401);
    assert.equal((await http("/healthz")).status, 200);
    assert.equal((await mark(other.token, file.seq)).status, 404);
    assert.equal((await mark(alice.token, file.seq)).status, 400);
    assert.equal((await mark(bob.token, file.seq + 1)).status, 400);
    assert.equal((await mark(bob.token, file.seq, "team")).status, 400);
    const receipt = a.next();
    assert.equal((await mark(bob.token, file.seq)).status, 200);
    assert.deepEqual(await receipt, {
      type: "read", conversation_id: direct.id, reader_id: bob.user.id, seq: file.seq,
    });
    assert.equal((await mark(bob.token, delivered.message.seq)).status, 200);
    assert.equal(await cursor(alice.token), file.seq);
    assert.equal(await cursor(bob.token), 0);
    assert.equal(await unread(bob.token), 0);
    const waveform = { duration_ms: 950, samples: [12, 64, 230, 105, 24] };
    const uploadVoice = (metadata) => {
      const audio = new FormData();
      audio.set("kind", "voice");
      audio.set("file", new Blob([Buffer.from("00000018667479704d344120", "hex")]), "note.m4a");
      return http("/v1/conversations/team/attachments", alice.token, {
        method: "POST", body: audio,
        headers: metadata ? { "X-KOWRK-Voice-Waveform": JSON.stringify(metadata) } : {},
      });
    };
    assert.equal((await uploadVoice({ ...waveform, samples: Array(65).fill(1) })).status, 400);
    assert.equal((await (await uploadVoice()).json()).waveform, undefined);
    const voice = await (await uploadVoice(waveform)).json();
    assert.deepEqual(voice.waveform, waveform);
    const voiceEvent = b.next();
    a.ws.send(JSON.stringify({ type: "send", client_id: randomUUID(), conversation_id: "team", kind: "voice", attachment_id: voice.id }));
    assert.deepEqual((await voiceEvent).message.attachment.waveform, waveform);
    const call = (id, token, start) => post(`/v1/conversations/${id}/call`, token, {start});
    const signal = (id, token, action, call_id) =>
      post(`/v1/conversations/${id}/ring`, token, {action, call_id});
    const state = (socket, callID, status, timeoutMs) => socket.next(event =>
      event.type === "direct_call" && event.call_id === callID && event.status === status, timeoutMs);
    const home = await (await http("/")).text();
    assert.match(home, /<title>Коврик<\/title>/);
    assert.match(home, /<h1>Коврик<\/h1>/);
    assert.match(await (await http("/mobile")).text(), /Звонки «Коврик»/);
    const login = await http("/mobile/login", null, { redirect: "manual" });
    assert.equal(login.status, 303);
    const gdLogin = new URL(login.headers.get("location"));
    assert.equal(gdLogin.pathname, "/api/integrations/kowrk/authorize");
    assert.equal(gdLogin.searchParams.get("client"), "web");
    webChallenge = gdLogin.searchParams.get("code_challenge");
    const stateCookie = login.headers.get("set-cookie");
    assert.match(stateCookie, /; Secure; HttpOnly; SameSite=Lax/);
    const complete = (state, cookie = stateCookie.split(";")[0]) => http(
      `/mobile/auth?code=A${"w".repeat(42)}&state=${state}`, null,
      { redirect: "manual", headers: { cookie } },
    );
    assert.equal((await complete("wrong")).status, 400);
    const signedIn = await complete(gdLogin.searchParams.get("state"));
    assert.equal(signedIn.status, 303);
    assert.equal(signedIn.headers.get("location"), "/mobile");
    const sessionCookie = signedIn.headers.getSetCookie().find(value => value.startsWith("__Host-kowrk-session="));
    assert.match(sessionCookie, /; Secure; HttpOnly; SameSite=Lax/);
    const browserHeaders = { cookie: sessionCookie.split(";")[0], origin: mobileOrigin };
    const mobileRequest = (path, body, headers = browserHeaders) => http(path, null, {
      headers: body ? {...headers, "content-type": "application/json"} : headers,
      ...(body && {method: "POST", body: JSON.stringify(body)}),
    });
    assert.deepEqual(await (await mobileRequest("/v1/session/current")).json(), alice.user);
    assert.equal((await mobileRequest("/v1/conversations")).status, 403, "Safari sessions are call-only");
    assert.equal((await mobileRequest(`/v1/conversations/${direct.id}/call`, { start: true })).status, 403,
      "Safari sessions cannot request unrestricted native media tickets");
    const rejectedLogin = await complete(gdLogin.searchParams.get("state"));
    assert.equal(rejectedLogin.status, 401, "GD codes are single-use");
    assert.equal((await mobileRequest("/v1/conversations/direct", { user_id: bob.user.id }, {
      ...browserHeaders, origin: "https://untrusted.example.test",
    })).status, 403);
    assert.equal((await mobileRequest("/v1/events", null, {
      ...browserHeaders, origin: "https://untrusted.example.test",
    })).status, 403);
    assert.equal((await mobileRequest("/v1/conversations/direct", { user_id: bob.user.id }, {
      cookie: browserHeaders.cookie,
    })).status, 403, "cookie writes require an exact Origin, even when absent");
    assert.equal((await mobileRequest("/v1/session/current", null, {
      ...browserHeaders, authorization: "Bearer invalid",
    })).status, 401, "an invalid bearer cannot fall back to a valid browser cookie");
    const mobileWeb = await connect(null, undefined, browserHeaders);
    const browserRing = (id, action) => mobileRequest(`/v1/conversations/${direct.id}/ring`, { call_id: id, action });
    const webOutgoing = randomUUID();
    const toMac = state(b, webOutgoing, "ringing");
    assert.equal((await browserRing(webOutgoing, "ring")).status, 200);
    assert.equal((await toMac).caller_id, alice.user.id);
    assert.equal((await signal(direct.id, bob.token, "accept", webOutgoing)).status, 200);
    const browserJoin = await (await browserRing(webOutgoing, "ticket")).json();
    const browserGrant = checkJwt(browserJoin.token);
    assert.match(browserGrant.sub, /^iphone-/);
    assert.deepEqual(browserGrant.video.canPublishSources, ["microphone"]);
    phoneParticipants.add(browserGrant.sub);
    assert.equal((await post("/v1/call-handoff/return", bob.token, { code: browserJoin.return_code })).status, 404);
    const toDesktop = await (await post("/v1/call-handoff/return", alice.token, { code: browserJoin.return_code })).json();
    assert.equal(toDesktop.call_id, webOutgoing);
    assert.equal(checkJwt(toDesktop.token).video.room, browserGrant.video.room);
    phoneParticipants.delete(browserGrant.sub);
    assert.equal((await browserRing(webOutgoing, "end")).status, 200);

    const webIncoming = randomUUID();
    const toBrowser = state(mobileWeb, webIncoming, "ringing");
    assert.equal((await signal(direct.id, bob.token, "ring", webIncoming)).status, 200);
    await toBrowser;
    const answer = await browserRing(webIncoming, "accept");
    assert.equal(answer.status, 200);
    assert.deepEqual(checkJwt((await answer.json()).token).video.canPublishSources, ["microphone"]);
    assert.equal((await browserRing(webIncoming, "end")).status, 200);
    const webProtectedID = randomUUID();
    const protectedIncoming = state(mobileWeb, webProtectedID, "ringing");
    assert.equal((await signal(direct.id, bob.token, "ring_encrypted", webProtectedID)).status, 200);
    assert.equal((await protectedIncoming).encrypted, true);
    assert.equal((await browserRing(webProtectedID, "accept")).status, 409, "Safari cannot downgrade an encrypted incoming call");
    assert.equal((await browserRing(webProtectedID, "ticket")).status, 409);
    const protectedPhone = await (await browserRing(webProtectedID, "accept_encrypted")).json();
    assert.equal(protectedPhone.encrypted, true);
    assert.equal(protectedPhone.call_id, webProtectedID);
    const protectedGrant = checkJwt(protectedPhone.token);
    assert.match(protectedGrant.sub, /^iphone-/);
    assert.match(protectedGrant.video.room, /^kowrk-e2ee-/);
    assert.deepEqual(protectedGrant.video.canPublishSources, ["microphone"]);
    phoneParticipants.add(protectedGrant.sub);
    assert.equal((await post("/v1/call-handoff/return", alice.token, {
      code: protectedPhone.return_code,
    })).status, 409, "protected return still requires explicit encrypted handoff");
    const protectedMac = await (await post("/v1/call-handoff/return", alice.token, {
      code: protectedPhone.return_code, encrypted_handoff: true,
    })).json();
    assert.equal(protectedMac.encrypted, true);
    assert.equal(protectedMac.call_id, webProtectedID);
    assert.equal(protectedMac.handoff_identity, protectedGrant.sub);
    assert.equal(checkJwt(protectedMac.token).video.room, protectedGrant.video.room);
    phoneParticipants.delete(protectedGrant.sub);
    assert.equal((await browserRing(webProtectedID, "end")).status, 200);
    const signedOut = await http("/v1/session", null, { headers: browserHeaders, method: "DELETE" });
    assert.equal(signedOut.status, 204);
    assert.match(signedOut.headers.get("set-cookie"), /Max-Age=0/);
    assert.equal((await mobileRequest("/v1/session/current")).status, 401);
    mobileWeb.ws.close();

    const secureId = randomUUID();
    const secureRing = state(b, secureId, "ringing");
    const secureRequest = await signal(direct.id, alice.token, "ring_encrypted", secureId);
    if (!secureRequest.ok) {
      await secureRing.catch(() => {});
    }
    assert.equal(secureRequest.status, 200, "the protected ring must be an explicitly supported action");
    assert.equal((await secureRing).encrypted, true);
    const reconnect = await connect(bob.token, event => event.type === "direct_call" && event.call_id === secureId);
    assert.equal((await reconnect.replay).encrypted, true);
    reconnect.ws.close();
    assert.equal((await signal(direct.id, bob.token, "accept", secureId)).status, 409);
    assert.equal((await signal(direct.id, other.token, "accept_encrypted", secureId)).status, 404);
    assert.equal((await signal(direct.id, bob.token, "ticket", secureId)).status, 409);
    const secureAnswer = await (await signal(direct.id, bob.token, "accept_encrypted", secureId)).json();
    assert.equal(secureAnswer.encrypted, true);
    const secureRoom = checkJwt(secureAnswer.token).video.room;
    assert.match(secureRoom, /^kowrk-e2ee-[a-f0-9]+$/);
    assert.equal(checkJwt(secureAnswer.token).video.canPublishData, false);
    assert.equal(rooms.get(secureRoom).maxParticipants, 3, "handoff needs one overlapping encrypted seat");
    assert.equal((await signal(direct.id, alice.token, "ticket", secureId)).status, 409);
    const secureCaller = await (await signal(direct.id, alice.token, "ticket_encrypted", secureId)).json();
    assert.equal(secureCaller.encrypted, true);
    assert.equal(checkJwt(secureCaller.token).video.room, secureRoom);
    assert.equal((await call(direct.id, alice.token, false)).status, 409);
    assert.equal((await call(direct.id, alice.token, true)).status, 409);
    assert.equal((await post(`/v1/conversations/${direct.id}/handoff`, alice.token, {room: secureRoom})).status, 409);
    assert.equal((await post(`/v1/conversations/${direct.id}/handoff`, other.token, {room: secureRoom, encrypted: true})).status, 404);
    const secureLinkResponse = await post(`/v1/conversations/${direct.id}/handoff`, alice.token, {room: secureRoom, encrypted: true});
    assert.equal(secureLinkResponse.status, 200);
    const secureLink = await secureLinkResponse.json();
    const secureRedeem = encrypted => post("/v1/call-handoff", null, {code: secureLink.code, encrypted});
    assert.equal((await secureRedeem(false)).status, 409, "an old Safari page cannot spend a protected ticket");
    const securePhone = await (await secureRedeem(true)).json();
    assert.equal(securePhone.encrypted, true);
    assert.equal(securePhone.call_id, secureId);
    assert.equal(securePhone.source_identity, alice.user.id);
    assert.equal(checkJwt(securePhone.token).sub, secureLink.identity);
    assert.deepEqual(checkJwt(securePhone.token).video.canPublishSources, ["microphone"]);
    assert.equal((await secureRedeem(true)).status, 404);
    const secureReturn = (token, encrypted_handoff) =>
      post("/v1/call-handoff/return", token, {code: securePhone.return_code, encrypted_handoff});
    assert.equal((await secureReturn(bob.token, true)).status, 404);
    assert.equal((await secureReturn(alice.token, true)).status, 404);
    phoneParticipants.add(secureLink.identity);
    assert.equal((await secureReturn(alice.token, false)).status, 409, "old Mac must not join a protected return");
    phoneParticipants.add(alice.user.id);
    assert.equal((await secureReturn(alice.token, true)).status, 409, "return must not evict the original Mac");
    phoneParticipants.delete(alice.user.id);
    const secureMac = await (await secureReturn(alice.token, true)).json();
    assert.equal(secureMac.encrypted, true);
    assert.equal(secureMac.call_id, secureId);
    assert.equal(secureMac.handoff_identity, secureLink.identity);
    assert.equal(checkJwt(secureMac.token).video.room, secureRoom);
    assert.equal(checkJwt(secureMac.token).metadata, `kowrk-return:${securePhone.return_code}`);
    phoneParticipants.delete(secureLink.identity);
    assert.equal((await signal(direct.id, alice.token, "end", secureId)).status, 200);
    const rejectedID = randomUUID();
    assert.equal((await signal("team", alice.token, "ring", rejectedID)).status, 404);
    assert.equal((await signal(direct.id, other.token, "ring", rejectedID)).status, 404);
    const incoming = state(b, rejectedID, "ringing");
    const beforeRing = rooms.size;
    assert.equal(await (await signal(direct.id, alice.token, "ring", rejectedID)).json(), null);
    assert.equal((await incoming).caller_id, alice.user.id);
    assert.equal(rooms.size, beforeRing, "Ringing must not create a media room");
    assert.equal((await signal(direct.id, alice.token, "accept", rejectedID)).status, 404);
    assert.equal((await signal(direct.id, bob.token, "ring", randomUUID())).status, 409);
    const rejected = state(a, rejectedID, "declined");
    assert.equal((await signal(direct.id, bob.token, "decline", rejectedID)).status, 200);
    await rejected;
    assert.equal((await signal(direct.id, bob.token, "accept", rejectedID)).status, 404);

    const canceledID = randomUUID();
    assert.equal((await signal(direct.id, alice.token, "ring", canceledID)).status, 200);
    const canceled = state(b, canceledID, "ended");
    assert.equal((await signal(direct.id, alice.token, "end", canceledID)).status, 200);
    await canceled;
    assert.equal((await signal(direct.id, bob.token, "accept", canceledID)).status, 404);

    const acceptedID = randomUUID();
    assert.equal((await signal(direct.id, alice.token, "ring", acceptedID)).status, 200);
    assert.equal(await (await signal(direct.id, alice.token, "ticket", acceptedID)).json(), null);
    assert.equal((await signal(direct.id, bob.token, "accept", canceledID)).status, 404);
    const accepted = state(a, acceptedID, "accepted");
    const independent = await (await post("/v1/conversations/direct", other.token, { user_id: fourth.user.id })).json();
    const started = Promise.withResolvers();
    const release = Promise.withResolvers();
    holdCreate = () => {
      started.resolve();
      return release.promise;
    };
    const accepting = post(`/v1/conversations/${direct.id}/ring`, bob.token,
      { action: "accept", call_id: acceptedID }, AbortSignal.timeout(3000));
    const independentID = randomUUID();
    try {
      await Promise.race([started.promise, accepting.then(() => { throw new Error("LiveKit CreateRoom wasn't reached"); })]);
      const response = await post(`/v1/conversations/${independent.id}/ring`, other.token,
        { action: "ring", call_id: independentID }, AbortSignal.timeout(1500));
      assert.equal(response.status, 200);
    } finally {
      holdCreate = undefined;
      release.resolve();
      await accepting;
      await accepted;
    }
    const recipientTicket = await (await accepting).json();
    assert.equal((await signal(independent.id, other.token, "end", independentID)).status, 200);
    const callerTicket = await (await signal(direct.id, alice.token, "ticket", acceptedID)).json();
    assert.equal(checkJwt(callerTicket.token).video.room, checkJwt(recipientTicket.token).video.room);
    assert.equal(checkJwt(recipientTicket.token).sub, bob.user.id);
    const oldAPI = server;
    const oldExited = once(oldAPI, "exit");
    const legacy = new WebSocket(base.replace(/^http/, "ws") + "/ws/" + randomUUID().replaceAll("-", ""));
    sockets.push(legacy);
    await once(legacy, "open");
    const chatsClosed = Promise.all([once(a.ws,"close"), once(b.ws,"close")]);
    await start(true);
    server.kill("SIGUSR2");
    oldAPI.kill("SIGUSR1");
    await chatsClosed;
    assert.equal(legacy.readyState, WebSocket.OPEN, "standalone call socket must not follow workspace drain");
    const recovered = await signal(direct.id, alice.token, "ticket", acceptedID);
    assert.equal(recovered.status, 200, "an accepted call survives an API replacement");
    assert.equal(checkJwt((await recovered.json()).token).video.room, checkJwt(recipientTicket.token).video.room);
    const legacyClosed = once(legacy,"close");
    legacy.close();
    await legacyClosed;
    oldAPI.kill("SIGTERM");
    assert.deepEqual(await oldExited,[0,null]);
    a = await connect(alice.token);
    b = await connect(bob.token);
    const ended = state(a, acceptedID, "ended");
    assert.equal((await signal(direct.id, bob.token, "end", acceptedID)).status, 200);
    await ended;
    assert.equal((await signal(direct.id, alice.token, "ticket", acceptedID)).status, 404);

    const interruptedID = randomUUID();
    assert.equal((await signal(direct.id, alice.token, "ring", interruptedID)).status, 200);
    const interrupted = await (await signal(direct.id, bob.token, "accept", interruptedID)).json();
    const interruptedRoom = checkJwt(interrupted.token).video.room;
    const endedForBoth = Promise.all([state(a, interruptedID, "ended", 48_000), state(b, interruptedID, "ended", 48_000)]);
    const lostAt = performance.now();
    rooms.get(interruptedRoom).numParticipants = 1;
    assert.equal((await signal(direct.id, alice.token, "ring", randomUUID())).status, 409,
      "A participant must have time to rejoin before ending the current call");
    await endedForBoth;
    assert.ok(performance.now() - lostAt >= 30_000, "The server must allow the missing peer to reconnect");
    assert.equal(rooms.has(interruptedRoom), false, "A room left with one participant must be closed");
    assert.equal((await signal(direct.id, bob.token, "ticket", interruptedID)).status, 404);

    const staleID = randomUUID();
    assert.equal((await signal(direct.id, alice.token, "ring", staleID)).status, 200);
    const staleTicket = await (await signal(direct.id, bob.token, "accept", staleID)).json();
    assert.equal((await signal(direct.id, alice.token, "ring", randomUUID())).status, 409);
    const slowID = randomUUID();
    assert.equal((await signal(independent.id, other.token, "ring", slowID)).status, 200);
    const slowTicket = await (await signal(independent.id, fourth.token, "accept", slowID)).json();
    const slowRoom = checkJwt(slowTicket.token).video.room;
    rooms.delete(checkJwt(staleTicket.token).video.room);
    await new Promise(resolve => setTimeout(resolve, 5200));
    const redialID = randomUUID();
    const releaseList = Promise.withResolvers();
    holdList = names => names.includes(slowRoom) ? releaseList.promise : undefined;
    try {
      assert.equal((await post(`/v1/conversations/${direct.id}/ring`, alice.token,
        { action: "ring", call_id: redialID }, AbortSignal.timeout(1500))).status, 200);
    } finally {
      holdList = undefined;
      releaseList.resolve();
    }
    const retiredFixture = "retired-fixture-" + randomUUID();
    const retirementStarted = Promise.withResolvers();
    const releaseRetirement = Promise.withResolvers();
    const nextActiveCheck = Promise.withResolvers();
    const awaitCheck = (promise, description) => {
      const signal = AbortSignal.timeout(6500);
      return Promise.race([
        promise,
        once(signal, "abort").then(() => { throw new Error(description); }),
      ]);
    };
    holdDelete = room => {
      if (room !== retiredFixture) return;
      retirementStarted.resolve();
      return releaseRetirement.promise;
    };
    const fixtureDb = new DatabaseSync(join(data, "team.sqlite3"));
    try {
      fixtureDb.prepare("INSERT INTO retired_rooms VALUES (?, 'team')").run(retiredFixture);
    } finally {
      fixtureDb.close();
    }
    try {
      await stop();
      await start();
      a = await connect(alice.token);
      b = await connect(bob.token);
      await awaitCheck(retirementStarted.promise, "retired room deletion did not start");
      holdList = names => {
        if (names.includes(slowRoom)) nextActiveCheck.resolve();
      };
      await awaitCheck(nextActiveCheck.promise, "slow retired room deletion blocked active-room refresh");
    } finally {
      holdList = undefined;
      holdDelete = undefined;
      releaseRetirement.resolve();
    }
    assert.equal((await signal(independent.id, other.token, "end", slowID)).status, 200);
    assert.equal((await signal(direct.id, alice.token, "end", redialID)).status, 200);

    const joinPage = await http(`/join/${direct.id}`);
    assert.equal(joinPage.status, 200);
    assert.ok((await joinPage.text()).includes(`href="kowrk://join/${direct.id}"`));
    assert.equal((await http("/join/%22invalid")).status, 404);
    assert.equal((await call(direct.id, bob.token, false)).status, 404);
    assert.equal((await call(direct.id, other.token, true)).status, 404);
    const ring = b.next();
    const {token: ticket} = await (await call(direct.id, alice.token, true)).json();
    assert.deepEqual(await ring, {type: "call", conversation_id: direct.id, active: true, incoming: true});
    const grant = checkJwt(ticket);
    assert.match(grant.video.room, /^kowrk-[a-f0-9]{32}$/);
    assert.equal(grant.sub, alice.user.id);
    assert.equal(grant.video.canPublishSources, undefined);
    assert.ok(grant.exp - grant.nbf <= 120);
    const handoff = (token, room = grant.video.room) =>
      post(`/v1/conversations/${direct.id}/handoff`, token, { room });
    const redeem = (code) => post("/v1/call-handoff", null, { code });
    assert.equal((await handoff(null)).status, 401);
    assert.equal((await handoff(other.token)).status, 404);
    assert.equal((await handoff(alice.token, "old-room")).status, 404);
    const secondAlice = await (await exchange("A", "s")).json();
    const fromSignedOut = await (await handoff(secondAlice.token)).json();
    assert.equal((await http("/v1/session", secondAlice.token, { method: "DELETE" })).status, 204);
    assert.equal((await redeem(fromSignedOut.code)).status, 401);
    const initial = await (await handoff(alice.token)).json();
    const pending = await handoff(alice.token);
    assert.equal(pending.status, 200);
    assert.equal(pending.headers.get("cache-control"), "no-store");
    const { code, identity } = await pending.json();
    await stop();
    await start();
    a = await connect(alice.token);
    b = await connect(bob.token);
    assert.equal((await redeem(initial.code)).status, 404, "a new QR revokes the old QR");
    const attempts = await Promise.all([redeem(code), redeem(code)]);
    assert.deepEqual(attempts.map(r => r.status).sort(), [200, 404], "QR is single-use");
    const redeemed = attempts.find(r => r.ok);
    assert.equal(redeemed.headers.get("cache-control"), "no-store");
    const phone = await redeemed.json();
    assert.equal(phone.source_identity, alice.user.id);
    const mobile = checkJwt(phone.token);
    assert.equal(mobile.sub, identity);
    assert.notEqual(mobile.sub, grant.sub);
    assert.equal(mobile.video.room, grant.video.room);
    assert.deepEqual(mobile.video.canPublishSources, ["microphone"]);
    assert.equal(mobile.video.canPublishData, false);
    const returnToMac = (token, code = phone.return_code) => post("/v1/call-handoff/return", token, { code });
    assert.equal((await returnToMac(null)).status, 401);
    assert.match(phone.return_code, /^[0-9a-f-]{36}$/);
    assert.equal((await returnToMac(bob.token)).status, 404, "a different member cannot return the call");
    assert.equal((await returnToMac(alice.token, randomUUID())).status, 404);
    assert.equal((await returnToMac(alice.token)).status, 404, "the originating iPhone must be connected");
    phoneParticipants.add(identity);
    await stop();
    await start();
    a = await connect(alice.token);
    b = await connect(bob.token);
    const macAlice = await (await exchange("A", "m")).json();
    assert.ok(macAlice.token && macAlice.token !== alice.token);
    const returned = await returnToMac(macAlice.token);
    assert.equal(returned.status, 200);
    assert.equal(returned.headers.get("cache-control"), "no-store");
    const macTicket = await returned.json();
    assert.equal(macTicket.conversation_id, direct.id);
    const mac = checkJwt(macTicket.token);
    assert.equal(mac.sub, grant.sub);
    assert.equal(mac.video.room, grant.video.room);
    assert.equal(mac.metadata, `kowrk-return:${phone.return_code}`);
    assert.equal(mac.video.canUpdateOwnMetadata, false);
    const returnPage = await http(`/call-handoff/return/${phone.return_code}`);
    assert.match(await returnPage.text(), new RegExp(`href="kowrk://handoff/${phone.return_code}"`));
    phoneParticipants.delete(identity);
    assert.equal((await returnToMac(macAlice.token)).status, 404, "a departed browser cannot be resumed");
    phoneParticipants.add(identity);

    assert.equal(rooms.get(grant.video.room).maxParticipants, 3);
    assert.match(await (await http("/call-handoff")).text(), /Продолжить звонок/);
    assert.equal((await call(direct.id, null, false)).status, 401);
    assert.equal((await call(direct.id, other.token, false)).status, 404);
    const joinTicket = await call(direct.id, bob.token, false);
    assert.equal(joinTicket.status, 200);
    assert.equal(checkJwt((await joinTicket.json()).token).video.room, grant.video.room);
    const oldQR = await (await handoff(alice.token)).json();
    rooms.delete(grant.video.room);
    const restartRing = b.next();
    const directRestart = await (await call(direct.id, alice.token, true)).json();
    const directRoom = checkJwt(directRestart.token).video.room;
    assert.notEqual(directRoom, grant.video.room);
    assert.equal((await redeem(oldQR.code)).status, 404, "old QR cannot join the replacement room");
    assert.equal((await returnToMac(alice.token)).status, 404, "old return link cannot join the replacement room");
    assert.equal((await restartRing).incoming, true);
    const teamTicket = await (await call("team", alice.token, true)).json();
    const teamRoom = checkJwt(teamTicket.token).video.room;
    assert.equal(rooms.get(teamRoom).maxParticipants, 6);
    const history = () => http(`/v1/conversations/${direct.id}/messages?after=0`, bob.token).then((r) => r.json());
    assert.equal((await history()).length, 2);
    await stop();
    await start();
    assert.equal((await (await http("/v1/diagnostics", alice.token)).json())[0].id, diagReceipt.id);
    assert.equal((await history()).length, 2);
    assert.equal(await cursor(alice.token), file.seq);
    assert.equal((await directoryEntry(other.user.id)).online, false);
    assert.equal((await directoryEntry(other.user.id)).last_seen, offline.last_seen);
    const teamHistory = await (await http("/v1/conversations/team/messages", bob.token)).json();
    assert.deepEqual(teamHistory.find(message => message.kind === "voice").attachment.waveform, waveform);
    const browserRoom = randomUUID().replaceAll("-", "");
    assert.equal((await http(`/r/${browserRoom}`)).status, 200);
    const ws = new WebSocket(base.replace("http:", "ws:") + "/ws/" + browserRoom);
    sockets.push(ws);
    await once(ws, "open");
    ws.close();
    // Let stderr catch up to the completed requests.
    await new Promise(resolve => setTimeout(resolve, 30));
    assert.match(logs, /GET \/r\/\{room\} 200/);
    assert.match(logs, /GET \/ws\/\{room\} 101/);
    assert.equal(logs.includes(browserRoom), false);
    a = await connect(alice.token);
    b = await connect(bob.token);
    const checklistURL = `/v1/conversations/${direct.id}/checklists`;
    const draft = { client_id: randomUUID(), title: "  К релизу  ", items: ["  Записать интро  ", "Проверить звук"] };
    assert.equal((await post(checklistURL, null, draft)).status, 401);
    assert.equal((await post(checklistURL, other.token, draft)).status, 404);
    assert.equal((await post(checklistURL, alice.token, {...draft, items: [" "]})).status, 400);
    assert.equal((await post(checklistURL, alice.token, {...draft, items: Array(21).fill("Дело")})).status, 400);
    assert.equal((await post(checklistURL, alice.token, {...draft, items: ["я".repeat(121)]})).status, 400);
    const posted = b.next(event => event.type === "message" && event.message?.client_id === draft.client_id);
    const created = await post(checklistURL, alice.token, draft);
    assert.equal(created.status, 200);
    const message = await created.json();
    assert.deepEqual((await posted).message, message);
    assert.equal(message.kind, "text", "legacy clients still see a text message");
    assert.equal(message.text, "К релизу\n☐ Записать интро\n☐ Проверить звук");
    assert.deepEqual(message.checklist, {
      title: "К релизу", revision: 0,
      items: [{ text: "Записать интро", done: false }, { text: "Проверить звук", done: false }],
    });
    assert.equal((await (await post(checklistURL, alice.token, draft)).json()).seq, message.seq);
    assert.equal((await history()).filter(m => m.client_id === draft.client_id).length, 1);
    const stateURL = `${checklistURL}/${message.seq}`;
    assert.equal((await http(stateURL, other.token)).status, 404);
    assert.equal((await post(stateURL, other.token, {item: 0, done: true})).status, 404);
    assert.equal((await post(stateURL, bob.token, {item: 2, done: true})).status, 400);
    assert.equal((await post(`${checklistURL}/${delivered.message.seq}`, bob.token, {item: 0, done: true})).status, 404);
    const checked = a.next(event => event.type === "checklist" && event.message?.seq === message.seq);
    const completed = await (await post(stateURL, bob.token, {item: 0, done: true})).json();
    assert.deepEqual((await checked).message, completed);
    assert.equal(completed.checklist.revision, 1);
    assert.ok(completed.checklist.items[0].done);
    assert.match(completed.text, /☑ Записать интро/);
    const repeated = await (await post(stateURL, bob.token, {item: 0, done: true})).json();
    assert.equal(repeated.checklist.revision, 1, "setting the same state is idempotent");
    await Promise.all([
      post(stateURL, alice.token, {item: 0, done: false}).then(r => assert.equal(r.status, 200)),
      post(stateURL, bob.token, {item: 1, done: true}).then(r => assert.equal(r.status, 200)),
    ]);
    await stop();
    await start();
    const afterRestart = await (await http(stateURL, alice.token)).json();
    assert.equal(afterRestart.checklist.revision, 3);
    assert.deepEqual(afterRestart.checklist.items.map(item => item.done), [false, true]);
    assert.deepEqual((await history()).find(m => m.seq === message.seq), afterRestart);
    if (legacyBinary) {
      await stop();
      await start(false, legacyBinary);
      const fallback = (await history()).find(m => m.seq === message.seq);
      assert.equal(fallback.kind, "text");
      assert.equal(fallback.text, "К релизу\n☐ Записать интро\n☑ Проверить звук");
      assert.equal(fallback.checklist, undefined);
      assert.equal((await http(stateURL, alice.token)).status, 404);
      console.log("Legacy server: checklist remains a readable message");
      await stop();
      await start();
      assert.deepEqual(await (await http(stateURL, alice.token)).json(), afterRestart);
    }
    assert.equal((await http(`${stateURL}/not-found`, alice.token)).status, 404);
    const revokedPeer = await connect(bob.token);
    const leaked = [];
    revokedPeer.ws.addEventListener("message", event => {
      if (JSON.parse(event.data).type === "message") leaked.push(JSON.parse(event.data));
    });
    const peerClosed = new Promise(resolve => revokedPeer.ws.addEventListener("close", resolve, { once: true }));
    await new Promise((resolve, reject) => {
      const revoke = spawn(binary, ["members", "revoke", "b@example.test"], { env });
      revoke.once("error", reject);
      revoke.once("exit", (exit) => exit === 0 ? resolve() : reject(new Error("revoke failed")));
    });
    const senderAfterRevoke = await connect(alice.token);
    senderAfterRevoke.ws.send(JSON.stringify({type: "send", kind: "text", client_id: randomUUID(),
      conversation_id: direct.id, text: "private message after access revocation"}));
    await Promise.race([peerClosed, new Promise((_, reject) => {
      const timeout = setTimeout(() => reject(new Error("revoked socket waited for heartbeat")), 1500);
      timeout.unref();
    })]);
    assert.deepEqual(leaked, [], "revoked sockets must close before receiving any later private message");
    assert.ok(retirements.includes(teamRoom) && retirements.includes(directRoom));
    assert.ok(!rooms.has(teamRoom) && !rooms.has(directRoom));
    const newTicket = await (await call("team", alice.token, true)).json();
    assert.notEqual(checkJwt(newTicket.token).video.room, teamRoom);
    assert.equal((await http("/v1/conversations", bob.token)).status, 401);
    assert.equal((await exchange("B", "y")).status, 403);
  } finally {
    await stop();
    gd.close();
    await rm(data, { recursive: true, force: true });
  }
});
