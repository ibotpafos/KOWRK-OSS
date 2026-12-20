"use strict";

const ui = Object.fromEntries(
  ["status", "login", "call", "call-status", "accept", "decline", "end", "mute", "audio",
    "share", "handoff-tip", "people", "directory", "logout"].map(id => [id, document.getElementById(id)]),
);
const sdk = window.LivekitClient;
const uuid = /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i;
let user, socket, active, reconnect, signalRetry;
let retryDelay = 500;
const buttons = [];
const pendingEnds = new Set();

async function api(path, method = "GET", body) {
  const response = await fetch(path, {
    method,
    ...(body && { headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }),
  });
  if (!response.ok) {
    const problem = await response.json().catch(() => ({}));
    throw Object.assign(new Error(problem.message || "Не удалось связаться с Ковриком."), { status: response.status });
  }
  return response.status === 204 ? null : response.json();
}

function signal(call, action) {
  const id = encodeURIComponent(call.conversation);
  return api(`/v1/conversations/${id}/ring`, "POST", { action, call_id: call.id });
}

function temporarySignalFailure(error) {
  return error.name === "TypeError" || error.status === 408 || error.status >= 500;
}

function retryCallSignals() {
  clearTimeout(signalRetry);
  signalRetry = undefined;
  for (const call of pendingEnds) void sendEnd(call);
  if (active?.stage === "outgoing" && !active.placing) void checkAccepted(active);
}

function scheduleSignalRetry() {
  if (signalRetry === undefined && socket?.readyState === WebSocket.OPEN) {
    signalRetry = setTimeout(retryCallSignals, 2000);
  }
}

function drawCall() {
  const stage = active?.stage;
  ui.call.hidden = !active;
  ui.accept.hidden = ui.decline.hidden = stage !== "incoming";
  ui.end.hidden = !active || stage === "incoming";
  ui.end.textContent = stage === "connected" ? "Завершить" : "Отменить";
  ui.mute.hidden = ui["handoff-tip"].hidden = stage !== "connected";
  ui.share.hidden = stage !== "connected" || !navigator.share;
  ui.audio.hidden = stage !== "connected" || active.room.canPlaybackAudio;
  ui.logout.disabled = !!active;
  for (const button of buttons) button.disabled = !!active || socket?.readyState !== WebSocket.OPEN;
}

function finish(call, message) {
  if (active !== call) return;
  active = null;
  clearTimeout(call.peerDeadline);
  call.mic?.stop();
  void call.room?.disconnect().catch(() => {});
  for (const el of call.audio ?? []) el.remove();
  if (call.returnCode) history.replaceState(null, "", "/mobile");
  ui.status.textContent = message;
  drawCall();
}

async function end(call, action = "end") {
  finish(call, action === "decline" ? "Вызов отклонён." : "Звонок завершён.");
  if (!call.conversation) return;
  // An outgoing call canceled while Ring is in flight is ended when Ring replies.
  if (call.placing) return;
  if (action === "end") { await sendEnd(call); return; }
  try { await signal(call, action); }
  catch (error) {
    if (!active && error.status !== 404) ui.status.textContent = error.message;
  }
}

async function sendEnd(call) {
  if (call.ending) return;
  pendingEnds.add(call);
  call.ending = true;
  let message = "Звонок завершён.";
  try { await signal(call, "end"); }
  catch (error) {
    if (temporarySignalFailure(error)) {
      if (!active) ui.status.textContent = "Подтвердим завершение звонка после восстановления связи.";
      scheduleSignalRetry();
      return;
    }
    if (error.status !== 404) message = error.message;
  } finally { call.ending = false; }
  pendingEnds.delete(call);
  if (!active && pendingEnds.size === 0) ui.status.textContent = message;
}

function prepareMedia(call) {
  if (!sdk || !navigator.mediaDevices) throw new Error("Для звонков откройте Коврик в Safari по HTTPS.");
  const { Room, RoomEvent, Track, createLocalAudioTrack } = sdk;
  const room = call.room = new Room();
  call.audio = new Set();
  const subscribeAudio = publication => {
    if (publication.kind === Track.Kind.Audio) publication.setSubscribed(true);
  };
  room.on(RoomEvent.TrackPublished, subscribeAudio);
  room.on(RoomEvent.TrackSubscribed, (track, publication, participant) => {
    if (active !== call || publication.kind !== Track.Kind.Audio) return;
    if (participant.identity === user.id) {
      if (call.returnCode && publication.source === Track.Source.Microphone
          && participant.metadata === `kowrk-return:${call.returnCode}`) {
        finish(call, "Звонок перенесён на Mac.");
      }
      return;
    }
    const element = track.attach();
    call.audio.add(element);
    document.body.append(element);
  });
  room.on(RoomEvent.TrackUnsubscribed, track => {
    for (const el of track.detach()) { call.audio.delete(el); el.remove(); }
  });
  room.on(RoomEvent.AudioPlaybackStatusChanged, () => { if (active === call) drawCall(); });
  room.on(RoomEvent.ParticipantConnected, () => waitForPeer(call));
  room.on(RoomEvent.ParticipantDisconnected, () => waitForPeer(call));
  room.on(RoomEvent.Reconnecting, () => {
    if (active !== call) return;
    call.reconnecting = true;
    waitForPeer(call);
    ui["call-status"].textContent = "Восстанавливаем соединение…";
  });
  room.on(RoomEvent.Reconnected, () => {
    if (active !== call) return;
    call.reconnecting = false;
    waitForPeer(call);
    ui["call-status"].textContent = call.name;
  });
  room.on(RoomEvent.Disconnected, () => {
    if (call.stage === "connected") finish(call, "Звонок отключён.");
  });
  // Start audio and request permission directly from the user gesture.
  void room.startAudio().catch(() => {});
  return createLocalAudioTrack().then(mic => {
    if (active === call) call.mic = mic;
    else mic.stop();
  });
}

function waitForPeer(call) {
  if (active !== call || call.stage !== "connected" || call.reconnecting || call.room.remoteParticipants.size) {
    clearTimeout(call.peerDeadline);
    call.peerDeadline = undefined;
  } else if (call.peerDeadline === undefined) {
    call.peerDeadline = setTimeout(() => {
      if (active === call && !call.reconnecting && !call.room.remoteParticipants.size) {
        finish(call, "Собеседник отключился. Звонок завершён.");
      }
    }, 30_000);
  }
}

async function join(call, ticket) {
  if (active !== call) return;
  if (ticket?.encrypted === true || !uuid.test(ticket?.return_code ?? "")) {
    throw new Error("Этот звонок нельзя продолжить из списка участников в Safari.");
  }
  call.stage = "joining";
  ui["call-status"].textContent = "Подключаемся…";
  drawCall();
  // Set the return marker before any track events can fire.
  call.returnCode = ticket.return_code;
  await call.room.connect(ticket.url, ticket.token, { autoSubscribe: false });
  if (active !== call) { await call.room.disconnect(); return; }
  if (call.room.name.startsWith("kowrk-e2ee-")) throw new Error("Для защищённого звонка начните перенос на Mac.");
  for (const participant of call.room.remoteParticipants.values()) {
    for (const publication of participant.audioTrackPublications.values()) publication.setSubscribed(true);
  }
  await call.room.localParticipant.publishTrack(call.mic, { source: sdk.Track.Source.Microphone });
  if (active !== call) return;
  call.stage = "connected";
  history.replaceState(null, "", `/call-handoff/return/${call.returnCode}`);
  ui["call-status"].textContent = call.name;
  ui.mute.textContent = "Выключить микрофон";
  drawCall();
  waitForPeer(call);
}

function failed(call, error, shouldEnd = false) {
  if (active !== call) return;
  if (shouldEnd) void end(call);
  else finish(call, "");
  ui.status.textContent = error.name === "NotAllowedError" ? "Разрешите доступ к микрофону в Safari." : error.message;
}

async function place(person) {
  if (active || socket?.readyState !== WebSocket.OPEN) return;
  const call = active = { id: crypto.randomUUID(), name: person.name, stage: "preparing" };
  ui["call-status"].textContent = "Подготовка микрофона…";
  drawCall();
  try {
    await prepareMedia(call);
    if (active !== call) return;
    const conversation = await api("/v1/conversations/direct", "POST", { user_id: person.id });
    if (active !== call) return;
    call.conversation = conversation.id;
    call.stage = "outgoing";
    call.placing = true;
    ui["call-status"].textContent = `Вызываем: ${call.name}…`;
    drawCall();
    await signal(call, "ring");
    call.placing = false;
    if (active !== call) await sendEnd(call);
  } catch (error) { failed(call, error); }
}

async function answer(call) {
  call.stage = "answering";
  ui["call-status"].textContent = "Подготовка микрофона…";
  drawCall();
  let accepted = false;
  try {
    await prepareMedia(call);
    if (active !== call) return;
    const ticket = await signal(call, "accept");
    accepted = true;
    await join(call, ticket);
  } catch (error) {
    if (active === call && error.name === "NotAllowedError") {
      void call.room?.disconnect().catch(() => {});
      call.stage = "incoming";
      ui["call-status"].textContent = `${call.name} — разрешите доступ к микрофону и ответьте ещё раз.`;
      drawCall();
    } else failed(call, error, accepted);
  }
}

async function checkAccepted(call) {
  if (active !== call || call.stage !== "outgoing" || call.checking) return;
  call.checking = true;
  let ticket;
  try {
    ticket = await signal(call, "ticket");
    if (ticket) await join(call, ticket);
    else if (active === call) ui["call-status"].textContent = `Вызываем: ${call.name}…`;
  } catch (error) {
    if (active !== call) return;
    if (!ticket && temporarySignalFailure(error)) {
      ui["call-status"].textContent = "Восстанавливаем соединение…";
      scheduleSignalRetry();
    } else failed(call, error, !!ticket);
  }
  finally { call.checking = false; }
}

function event({ data }) {
  const message = JSON.parse(data);
  if (message.type !== "direct_call") return;
  const { call_id: id, conversation_id: conversation, caller_id: caller, caller_name: name, status } = message;
  if (status === "ringing" && !active && caller !== user.id) {
    if (message.encrypted === true) {
      ui.status.textContent = `Защищённый вызов от ${name}. Ответьте в Коврике на Mac.`;
      return;
    }
    active = { id, conversation, name, stage: "incoming" };
    ui["call-status"].textContent = `Входящий звонок: ${name}`;
    drawCall();
    return;
  }
  const call = active;
  if (!call || call.id !== id) return;
  if (status === "accepted") {
    if (call.stage === "outgoing") void checkAccepted(call);
    if (call.stage === "incoming") finish(call, "Звонок принят на другом устройстве.");
    return;
  }
  const terminal = { ended: "Звонок завершён.", declined: "Собеседник отклонил звонок.", missed: "Собеседник не ответил." };
  if (Object.hasOwn(terminal, status)) finish(call, terminal[status]);
}

function connectEvents() {
  const url = new URL("/v1/events", location.href);
  url.protocol = url.protocol === "https:" ? "wss:" : "ws:";
  const connection = socket = new WebSocket(url);
  connection.onmessage = event;
  connection.onopen = () => {
    if (socket !== connection) return;
    retryDelay = 500;
    ui.status.textContent = `Вы вошли как ${user.name}`;
    drawCall();
    retryCallSignals();
  };
  connection.onclose = () => {
    if (socket !== connection) return;
    clearTimeout(signalRetry);
    signalRetry = undefined;
    ui.status.textContent = "Восстанавливаем связь с Ковриком…";
    drawCall();
    reconnect = setTimeout(async () => {
      try { await api("/v1/session/current"); }
      catch (error) {
        if (error.status === 401) { location.replace("/mobile"); return; }
      }
      connectEvents();
    }, retryDelay);
    retryDelay = Math.min(retryDelay * 2, 5000);
  };
}

ui.accept.onclick = () => { if (active?.stage === "incoming") void answer(active); };
ui.decline.onclick = () => { if (active?.stage === "incoming") void end(active, "decline"); };
ui.end.onclick = () => { if (active) void end(active); };
ui.mute.onclick = async () => {
  const call = active;
  if (call?.stage !== "connected") return;
  ui.mute.disabled = true;
  try {
    if (call.mic.isMuted) await call.mic.unmute();
    else await call.mic.mute();
    ui.mute.textContent = call.mic.isMuted ? "Включить микрофон" : "Выключить микрофон";
  } catch { ui.status.textContent = "Не удалось изменить состояние микрофона."; }
  finally { ui.mute.disabled = false; }
};
ui.audio.onclick = () => { void active?.room.startAudio().catch(() => {}); };
ui.share.onclick = () => {
  if (active?.stage !== "connected") return;
  const url = new URL(`/call-handoff/return/${active.returnCode}`, location.origin).href;
  void navigator.share({ title: "Продолжить звонок в Коврике на Mac", url }).catch(() => {});
};
ui.logout.onclick = async () => {
  try {
    await api("/v1/session", "DELETE");
    clearTimeout(reconnect);
    clearTimeout(signalRetry);
    const old = socket;
    socket = null;
    old?.close();
    location.replace("/mobile");
  } catch (error) { ui.status.textContent = error.message; }
};

(async () => {
  try {
    user = await api("/v1/session/current");
    const people = await api("/v1/users");
    for (const person of people.filter(person => person.id !== user.id)) {
      const item = document.createElement("li");
      const name = document.createElement("span");
      name.textContent = person.name;
      const button = document.createElement("button");
      button.textContent = "Позвонить";
      button.setAttribute("aria-label", `Позвонить: ${person.name}`);
      button.onclick = () => { void place(person); };
      buttons.push(button);
      item.append(name, button);
      ui.people.append(item);
    }
    ui.directory.hidden = false;
    ui.status.textContent = "Подключаемся к Коврику…";
    drawCall();
    connectEvents();
  } catch (error) {
    ui.status.textContent = error.status === 401 ? "Войдите, чтобы позвонить участнику команды." : error.message;
    ui.login.hidden = error.status !== 401;
  }
})();
