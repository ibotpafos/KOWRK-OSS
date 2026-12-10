import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { chmod, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:net";
import { join } from "node:path";
import { test } from "node:test";
import { promisify } from "node:util";

const images = [process.env.ROLLING_BLUE_IMAGE, process.env.ROLLING_GREEN_IMAGE];
const exec = promisify(execFile);

test("initial rollout can be retried until the edge is ready", async () => {
  const runtime = await mkdtemp("/tmp/kowrk-rolling-retry-");
  try {
    const config = join(runtime, "fixture.env");
    const state = join(runtime, "state");
    const docker = join(runtime, "docker");
    await writeFile(config, "");
    await writeFile(docker, `#!/bin/sh
case " $* " in
  *" up "*) exit "$FIXTURE_UP_STATUS" ;;
  *" http://127.0.0.1:8080/healthz "*)
    test "$FIXTURE_EDGE_READY" = 1 || exit 1
    printf 'X-KOWRK-API-Slot: blue\\nok\\n' ;;
esac
`, { mode: 0o700 });
    await writeFile(join(runtime, "sleep"), "#!/bin/sh\nexit 0\n", { mode: 0o700 });
    const rollout = (status, ready = true) => exec("bash", ["deploy/rolling/rollout.sh", "init", "fixture:1"], {
      env: { ...process.env, PATH: `${runtime}:${process.env.PATH}`, KOWRK_ROLLING_DIR: state,
        KOWRK_ENV_FILE: config, FIXTURE_UP_STATUS: String(status), FIXTURE_EDGE_READY: ready ? "1" : "0" },
      timeout: 5000,
    });
    await assert.rejects(rollout(12), { code: 12 });
    await assert.rejects(readFile(join(state, "control", "active")), { code: "ENOENT" });
    await assert.rejects(rollout(0, false), { code: 1 });
    await assert.rejects(readFile(join(state, "control", "active")), { code: "ENOENT" });
    assert.match((await rollout(0)).stdout, /Initial API: blue/);
    assert.equal(await readFile(join(state, "control", "active"), "utf8"), "blue\n");
    await assert.rejects(rollout(0));
  } finally {
    await rm(runtime, { recursive: true, force: true });
  }
});

test("edge changes API slots while an existing browser call keeps signaling", {
  skip: images.some(value => !value),
  timeout: 240_000,
}, async () => {
  const runtime = await mkdtemp("/tmp/kowrk-rolling-");
  const project = "kowrkrolling" + randomUUID().replaceAll("-", "").slice(0, 10);
  const volume = project + "db";
  const network = project + "net";
  const config = join(runtime, "fixture.env");
  const secrets = join(runtime, "secrets");
  await mkdir(secrets, {mode: 0o755});
  await chmod(secrets, 0o755);
  await writeFile(join(secrets,"kowrk-livekit-api"), "rolling-test-livekit-fixture-secret-123456", {mode: 0o644});
  await writeFile(join(secrets,"kowrk-identity"), "rolling-test-identity-fixture-secret-123456", {mode: 0o644});
  const portProbe = createServer().listen(0, "127.0.0.1");
  await once(portProbe, "listening");
  const port = portProbe.address().port;
  await new Promise(resolve => portProbe.close(resolve));
  const state = join(runtime, "state");
  const env = {...process.env, KOWRK_ROLLING_DIR:state, KOWRK_ENV_FILE:config, KOWRK_ROLLING_PROJECT:project};
  const run = (file, args) => exec(file, args, {env, timeout: 150_000});
  await writeFile(config, [
    `KOWRK_EDGE_NETWORK=${network}`, `KOWRK_DATA_VOLUME=${volume}`, `KOWRK_SECRETS_DIR=${secrets}`,
    `KOWRK_EDGE_PORT=${port}`, `KOWRK_LEGACY_IMAGE=${images[0]}`,
    "LIVEKIT_URL=wss://rtc.example.test", "LIVEKIT_API_KEY=rolling-test",
  ].join("\n") + "\n");
  const sockets = [];
  try {
    const subnet = `10.248.${parseInt(project.slice(-4,-2),16)}.${parseInt(project.slice(-1),16)*16}/28`;
    await run("docker", ["network","create","--subnet",subnet,network]);
    await run("docker", ["volume","create",volume]);
    const rollout = (mode,image) => run("bash",["deploy/rolling/rollout.sh",mode,image]);
    const initial = await rollout("init",images[0]);
    assert.match(initial.stdout,/Initial API: blue/);
    const base = `http://127.0.0.1:${port}`;
    async function active() {
      const health = await fetch(base+"/healthz");
      assert.equal(await health.text(),"ok");
      return health.headers.get("x-kowrk-api-slot");
    }
    assert.equal(await active(),"blue");

    const room = randomUUID().replaceAll("-","");
    async function checkBrowserAssets(slot) {
      for (const [path, content] of [[`/r/${room}`, /call\.js/], ["/call.js", /RTCPeerConnection/]]) {
        const response = await fetch(base + path);
        assert.equal(response.status, 200);
        assert.equal(response.headers.get("x-kowrk-api-slot"), slot);
        assert.match(await response.text(), content);
      }
    }
    await checkBrowserAssets("blue");
    function peer() {
      const ws = new WebSocket(`ws://127.0.0.1:${port}/ws/${room}`);
      sockets.push(ws);
      const inbox = [];
      ws.addEventListener("message", e => inbox.push(JSON.parse(e.data)));
      return { ws, inbox };
    }
    async function message(p, type) {
      const deadline = Date.now()+5000;
      while (Date.now()<deadline) {
        const item=p.inbox.find(e=>e.type===type);
        if (item) return item;
        await new Promise(r=>setTimeout(r,20));
      }
      assert.fail(`Missing ${type}; received ${JSON.stringify(p.inbox)}`);
    }
    const a=peer();
    await message(a,"waiting");
    const b=peer();
    const paired=await message(a,"paired");
    assert.equal((await message(b,"paired")).pair,paired.pair);
    const switched = await rollout("update",images[1]);
    assert.match(switched.stdout,/API: blue -> green/);
    assert.equal(await active(),"green");
    await checkBrowserAssets("green");
    assert.equal(a.ws.readyState,WebSocket.OPEN);
    assert.equal(b.ws.readyState,WebSocket.OPEN);
    a.ws.send(JSON.stringify({pair:paired.pair,data:{fixture:"still connected"}}));
    assert.deepEqual((await message(b,"signal")).data,{fixture:"still connected"});

    await assert.rejects(rollout("update",`kowrk-nonexistent-fixture:${project}`));
    assert.equal(await active(),"green","failed candidate leaves the live route intact");
    console.log("Rolling edge moved blue -> green; existing browser socket and signaling survived");
  } catch (error) {
    const diagnostics = await run("docker",["compose","-p",project,"-f","deploy/rolling/compose.yaml",
      "--env-file",config,"--env-file",join(state,"images.env"),"logs","--tail","15"]).catch(() => null);
    if (diagnostics?.stdout) console.error(diagnostics.stdout);
    throw error;
  } finally {
    for (const ws of sockets) ws.close();
    await run("docker",["compose","-p",project,"-f","deploy/rolling/compose.yaml",
      "--env-file",config,"--env-file",join(state,"images.env"),"down"]).catch(() => {});
    await run("docker",["volume","rm",volume]).catch(() => {});
    await run("docker",["network","rm",network]).catch(() => {});
    await rm(runtime,{recursive:true,force:true});
  }
});
