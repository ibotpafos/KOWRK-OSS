import assert from "node:assert/strict";
import { createHmac, randomUUID } from "node:crypto";
import { test } from "node:test";

const base = process.env.TEST_URL ?? "http://localhost:8080";
const expectTurn = process.env.TEST_EXPECT_TURN === "1";

function checkPairing(first, second) {
  assert.equal(first.type, "paired");
  assert.equal(first.offer, true);
  assert.equal(second.type, "paired");
  assert.equal(second.offer, false);
  assert.equal(second.pair, first.pair);
  if (!expectTurn) {
    assert.equal(first.turn, undefined);
    assert.equal(second.turn, undefined);
    return;
  }
  assert.ok(first.turn && second.turn, "both peers receive TURN credentials");
  assert.notEqual(first.turn.username, second.turn.username);
  assert.deepEqual(first.turn.urls, second.turn.urls);
  for (const turn of [first.turn, second.turn]) {
    assert.ok(turn.urls.length > 0 && turn.urls.every((url) => /^turns?:/.test(url)));
    assert.match(turn.username, /^\d+:\w+$/);
    assert.ok(Number(turn.username.split(":")[0]) > Date.now() / 1000);
    assert.match(turn.credential, /^[\w+/]{27}=$/);
    if (process.env.TEST_TURN_SECRET) {
      const signature = createHmac("sha1", process.env.TEST_TURN_SECRET).update(turn.username).digest("base64");
      assert.equal(turn.credential, signature);
    }
  }
}

test("a link serves the app and a room keeps exactly two peers", { timeout: 8000 }, async (t) => {
  const room = randomUUID().replaceAll("-", "");
  const page = await fetch(`${base}/r/${room}`);
  assert.equal(page.status, 200);
  assert.match(await page.text(), /id="join"/);

  function connect(id = room) {
    const url = new URL(`/ws/${id}`, base.replace(/^http/, "ws"));
    const ws = new WebSocket(url);
    const messages = [];
    let resolveNext;
    ws.addEventListener("message", ({ data }) => {
      const value = JSON.parse(data);
      if (resolveNext) {
        const resolve = resolveNext;
        resolveNext = undefined;
        resolve(value);
      } else {
        messages.push(value);
      }
    });
    t.after(() => ws.close());
    return {
      ws,
      next: () => new Promise((resolve) => {
        if (messages.length) resolve(messages.shift());
        else resolveNext = resolve;
      }),
    };
  }

  const first = connect();
  assert.deepEqual(await first.next(), { type: "waiting" });
  const second = connect();
  const pairing = await first.next();
  checkPairing(pairing, await second.next());

  const outsider = connect();
  assert.deepEqual(await outsider.next(), { type: "full" });

  const data = { description: { type: "offer", sdp: "example" } };
  first.ws.send(JSON.stringify({ pair: pairing.pair, data }));
  assert.deepEqual(await second.next(), { type: "signal", pair: pairing.pair, data });

  second.ws.close();
  assert.deepEqual(await first.next(), { type: "left" });
  const replacement = connect();
  const newPair = await first.next();
  assert.notEqual(newPair.pair, pairing.pair);
  const replacementPair = await replacement.next();
  checkPairing(newPair, replacementPair);
  if (expectTurn) assert.notEqual(newPair.turn.username, pairing.turn.username);

  first.ws.send(JSON.stringify({ pair: pairing.pair, data: "stale" }));
  first.ws.send(JSON.stringify({ pair: newPair.pair, data }));
  assert.deepEqual(await replacement.next(), { type: "signal", pair: newPair.pair, data });
});
