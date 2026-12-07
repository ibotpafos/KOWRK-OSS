"use strict";

const room = location.pathname.split("/")[2];
const HEALTH_MISSES = 5;
const FRESH_AUDIO_MS = 250;
const ui = Object.fromEntries(
  ["create", "join", "copy", "mute", "share", "sound", "leave", "invite", "status", "notice",
    "remote-audio", "remote-screen", "remote-video", "local-screen", "local-video"]
    .map((id) => [id, document.getElementById(id)]),
);
let call;

function status(text) {
  ui.status.textContent = text;
}

function notice(text = "") {
  ui.notice.textContent = text;
  ui.notice.hidden = !text;
}

function render() {
  ui.join.hidden = !room || Boolean(call);
  ui.leave.hidden = !call;
  ui.mute.hidden = !call?.mic;
  ui.mute.textContent = call?.mic?.enabled ? "Выключить микрофон" : "Включить микрофон";
  const peer = call?.peer;
  ui.share.hidden = !peer || !navigator.mediaDevices?.getDisplayMedia;
  ui.share.disabled = peer?.pc.connectionState !== "connected" || Boolean(peer?.screenPending);
  ui.share.textContent = peer?.screen ? "Остановить показ" : "Поделиться экраном";
}

function clearPeer(session) {
  const peer = session.peer;
  if (!peer) return;
  session.peer = undefined;
  clearTimeout(peer.connectTimeout);
  clearInterval(peer.healthTimer);
  clearRecovery(peer);
  peer.screen?.stop();
  peer.pc.close();
  ui["remote-audio"].srcObject = null;
  ui["remote-video"].srcObject = null;
  ui["local-video"].srcObject = null;
  ui["remote-screen"].hidden = true;
  ui["local-screen"].hidden = true;
  ui.sound.hidden = true;
  render();
}

function leave(session, message, detail = "") {
  if (call !== session) return;
  clearPeer(session);
  call = undefined;
  session.socket?.close();
  session.mic?.stop();
  render();
  status(message);
  notice(detail);
}

function send(session, peer, data) {
  if (call === session && session.peer === peer && session.socket.readyState === WebSocket.OPEN) {
    session.socket.send(JSON.stringify({ pair: peer.pair, data }));
  }
}

function queueSignal(session, action) {
  session.pendingSignal = (session.pendingSignal ?? Promise.resolve()).then(action).catch(() => {
    leave(session, "Связь прервалась", "Войдите в комнату снова.");
  });
}

function clearRecovery(peer) {
  clearTimeout(peer.restartTimeout);
  clearTimeout(peer.recoveryTimeout);
  peer.restartTimeout = undefined;
  peer.recoveryTimeout = undefined;
}

function recoverPeer(session, peer, early = false) {
  if (peer.recoveryTimeout !== undefined) return;
  status("Восстанавливаем связь…");
  peer.recoveryTimeout = setTimeout(() => {
    if (session.peer !== peer) return;
    if (peer.pc.connectionState === "connected") {
      clearRecovery(peer);
      status("Вы в звонке");
    } else {
      leave(session, "Не удалось восстановить связь", "Войдите в комнату снова.");
    }
  }, 20_000);
  // Only the original offerer restarts ICE, so the two peers cannot send competing offers.
  if (peer.offerer) {
    peer.restartTimeout = setTimeout(() => queueSignal(session, async () => {
      const { pc } = peer;
      if (session.peer !== peer || peer.recoveryTimeout === undefined) return;
      const lost = ["disconnected", "failed"].includes(pc.connectionState);
      if (!lost && !(early && peer.healthMisses >= HEALTH_MISSES)) {
        clearRecovery(peer);
        status("Вы в звонке");
        return;
      }
      await publishDescription(session, peer, await pc.createOffer({ iceRestart: true }));
    }), early || peer.pc.connectionState === "failed" ? 0 : 1_500);
  }
}

function sendHealthProbe(channel, message) {
  if (channel.readyState !== "open") return false;
  try {
    channel.send(message);
    return true;
  } catch {
    return false;
  }
}

function bindHealthChannel(session, peer, channel) {
  peer.healthChannel = channel;
  let lastPair;
  channel.onmessage = ({ data }) => {
    if (session.peer !== peer) return;
    if (!peer.offerer && data === "ping") {
      sendHealthProbe(channel, "pong");
    } else if (peer.offerer && data === "pong") {
      peer.healthMisses = 0;
      lastPair = undefined;
      if (peer.recoveryTimeout !== undefined &&
          peer.pc.connectionState === "connected" && peer.pc.signalingState === "stable") {
        clearRecovery(peer);
        status("Вы в звонке");
      }
    }
  };
  if (!peer.offerer) return;
  channel.onopen = () => {
    if (session.peer !== peer) return;
    peer.healthTimer = setInterval(async () => {
      if (!peer.connected) return;
      const timestamp = peer.audioReceiver?.getSynchronizationSources?.()[0]?.timestamp;
      if (peer.healthMisses !== undefined && peer.recoveryTimeout === undefined &&
          timestamp !== undefined && performance.timeOrigin + performance.now() - timestamp <= FRESH_AUDIO_MS) {
        peer.healthMisses = 0;
        lastPair = undefined;
        return;
      }
      if (!sendHealthProbe(channel, "ping")) return;
      // Arm the watchdog only after the remote peer has answered a probe.
      if (peer.healthMisses === undefined || peer.recoveryTimeout !== undefined) return;
      const misses = ++peer.healthMisses;
      if (misses < HEALTH_MISSES) return;
      const stats = await peer.pc.getStats().catch(() => undefined);
      if (!stats || session.peer !== peer || peer.healthMisses !== misses) return;
      const transport = [...stats.values()].find((item) =>
        item.type === "transport" && item.selectedCandidatePairId);
      const pair = stats.get(transport?.selectedCandidatePairId);
      // ICE connectivity checks do not count as payload on a candidate pair.
      if (misses > HEALTH_MISSES && pair?.id === lastPair?.id &&
          Number.isFinite(pair?.bytesReceived) && pair.bytesReceived === lastPair?.bytesReceived) {
        recoverPeer(session, peer, true);
      }
      lastPair = pair;
    }, 500);
  };
  channel.onclose = () => {
    clearInterval(peer.healthTimer);
    peer.healthMisses = undefined;
  };
}

function showRemoteScreen(peer, { sharing, revision } = {}) {
  if (typeof sharing !== "boolean") return;
  if (revision !== undefined) {
    if (!Number.isSafeInteger(revision) || revision <= (peer.remoteScreenRevision ?? 0)) return;
    peer.remoteScreenRevision = revision;
  }
  ui["remote-screen"].hidden = !sharing;
}

function bindScreenChannel(session, peer, channel) {
  if (channel.label !== "screen" || peer.screenChannel) {
    channel.close();
    return;
  }
  peer.screenChannel = channel;
  channel.onmessage = ({ data }) => {
    if (session.peer !== peer || typeof data !== "string") return;
    try {
      showRemoteScreen(peer, JSON.parse(data) ?? {});
    } catch {
      // Ignore malformed control messages.
    }
  };
  channel.onclose = () => {
    if (session.peer === peer && peer.remoteScreenChannel && peer.screenRevision) {
      sendScreenState(session, peer, Boolean(peer.screen));
    }
  };
}

function sendScreenState(session, peer, sharing) {
  peer.screenRevision = (peer.screenRevision ?? 0) + 1;
  const update = { sharing, revision: peer.screenRevision };
  if (peer.remoteScreenChannel && peer.screenChannel?.readyState === "open") {
    try {
      peer.screenChannel.send(JSON.stringify(update));
      return;
    } catch {
      // The channel can close before send completes.
    }
  }
  send(session, peer, update);
}

async function playAudio() {
  const audio = ui["remote-audio"];
  const stream = audio.srcObject;
  try {
    await audio.play();
    if (audio.srcObject === stream) ui.sound.hidden = true;
  } catch {
    if (stream && audio.srcObject === stream) ui.sound.hidden = false;
  }
}

function openPeer(session, pair, turn, offerer) {
  clearPeer(session);
  const iceServers = [{ urls: "stun:stun.l.google.com:19302" }];
  if (turn) iceServers.push(turn);
  const pc = new RTCPeerConnection({ iceServers, bundlePolicy: "max-bundle" });
  const peer = { pc, pair, offerer };
  session.peer = peer;
  peer.connectTimeout = setTimeout(() => {
    if (session.peer === peer && pc.connectionState !== "connected") {
      leave(session, "Не удалось установить соединение", "Войдите в комнату снова.");
    }
  }, 15_000);

  pc.onicecandidate = ({ candidate }) => {
    if (!candidate) return;
    if (peer.localCandidates) peer.localCandidates.push(candidate);
    else send(session, peer, { candidate });
  };
  pc.ondatachannel = ({ channel }) => {
    if (channel.label === "health" && !offerer && !peer.healthChannel) {
      bindHealthChannel(session, peer, channel);
    } else {
      bindScreenChannel(session, peer, channel);
    }
  };
  pc.ontrack = ({ track, receiver }) => {
    if (session.peer !== peer) return;
    if (track.kind === "audio") {
      peer.audioReceiver = receiver;
      ui["remote-audio"].srcObject = new MediaStream([track]);
      void playAudio();
    } else {
      ui["remote-video"].srcObject = new MediaStream([track]);
    }
  };
  pc.onconnectionstatechange = () => {
    if (session.peer !== peer) return;
    if (pc.connectionState === "connected") {
      clearTimeout(peer.connectTimeout);
      clearRecovery(peer);
      peer.connected = true;
      status("Вы в звонке");
    } else if (peer.connected && ["disconnected", "failed"].includes(pc.connectionState)) {
      recoverPeer(session, peer);
    } else if (pc.connectionState === "failed") {
      leave(session, "Не удалось установить соединение",
        "Попробуйте снова или подключитесь через другую сеть.");
    }
    render();
  };

  status("Соединяем с собеседником…");
  render();
  return peer;
}

function screenSender(transceiver) {
  const codecs = RTCRtpReceiver.getCapabilities?.("video")?.codecs;
  if (codecs?.length && transceiver.setCodecPreferences) {
    const preferred = ["video/av1", "video/vp9"].flatMap((mimeType) =>
      codecs.filter((codec) => codec.mimeType.toLowerCase() === mimeType));
    transceiver.setCodecPreferences([...preferred, ...codecs.filter((codec) => !preferred.includes(codec))]);
  }
  return transceiver.sender;
}

async function publishDescription(session, peer, description) {
  const candidates = (peer.localCandidates = []);
  await peer.pc.setLocalDescription(description);
  const { type, sdp } = peer.pc.localDescription;
  // Advertise shorter Opus packets without changing the browser's local SDP.
  const sections = sdp.split(/(?=^m=)/m).map((section) => {
    if (!section.startsWith("m=audio ") || !/^a=rtpmap:\d+ opus\//im.test(section)) return section;
    const packetTime = /^a=ptime:[^\r\n]*/m;
    return packetTime.test(section)
      ? section.replace(packetTime, "a=ptime:10")
      : section + "a=ptime:10\r\n";
  });
  send(session, peer, {
    description: { type, sdp: sections.join("") },
    screenChannel: typeof peer.pc.createDataChannel === "function",
  });
  peer.localCandidates = undefined;
  for (const candidate of candidates) send(session, peer, { candidate });
}

async function handleSignal(session, message) {
  if (call !== session) return;
  switch (message.type) {
    case "waiting":
      status("Ждём собеседника");
      return;
    case "full":
      leave(session, "В комнате уже два участника");
      return;
    case "left":
      clearPeer(session);
      status("Собеседник вышел. Ждём подключения");
      return;
    case "paired": {
      const peer = openPeer(session, message.pair, message.turn, message.offer);
      if (message.offer) {
        peer.pc.addTransceiver(session.mic, { direction: "sendrecv" });
        peer.video = screenSender(peer.pc.addTransceiver("video", { direction: "sendrecv" }));
        if (peer.pc.createDataChannel) {
          bindScreenChannel(session, peer, peer.pc.createDataChannel("screen"));
          bindHealthChannel(session, peer, peer.pc.createDataChannel("health", {
            ordered: false,
            maxRetransmits: 0,
          }));
        }
        await publishDescription(session, peer, await peer.pc.createOffer());
      }
      return;
    }
    case "signal":
      break;
    default:
      return;
  }

  const peer = session.peer;
  if (!peer || peer.pair !== message.pair) return;
  const { pc } = peer;
  const { description, candidate, screenChannel } = message.data ?? {};

  if (description) {
    peer.remoteScreenChannel = screenChannel === true;
    await pc.setRemoteDescription(description);
    for (const queued of peer.pendingCandidates ?? []) {
      await pc.addIceCandidate(queued);
    }
    peer.pendingCandidates = undefined;
    if (description.type === "offer") {
      if (!peer.connected) {
        for (const transceiver of pc.getTransceivers()) {
          transceiver.direction = "sendrecv";
          if (transceiver.receiver.track.kind === "audio") {
            await transceiver.sender.replaceTrack(session.mic);
          } else {
            peer.video = screenSender(transceiver);
          }
        }
      }
      await publishDescription(session, peer, await pc.createAnswer());
    }
  } else if (candidate) {
    if (pc.remoteDescription) {
      await pc.addIceCandidate(candidate);
    } else {
      const queued = (peer.pendingCandidates ??= []);
      if (queued.length < 128) queued.push(candidate);
    }
  } else {
    showRemoteScreen(peer, message.data ?? {});
  }
}

async function join() {
  const session = {};
  call = session;
  render();
  notice();

  try {
    status("Запрашиваем доступ к микрофону…");
    const stream = await navigator.mediaDevices.getUserMedia({ audio: true });
    const [mic] = stream.getAudioTracks();
    if (call !== session) {
      mic.stop();
      return;
    }
    session.mic = mic;
    render();
  } catch {
    leave(session, "Микрофон недоступен", "Проверьте разрешения браузера и войдите снова.");
    return;
  }

  status("Подключаемся к комнате…");
  const url = new URL(`/ws/${room}`, location.href);
  url.protocol = location.protocol === "https:" ? "wss:" : "ws:";
  const socket = new WebSocket(url);
  session.socket = socket;

  socket.onmessage = ({ data }) => {
    queueSignal(session, () => handleSignal(session, JSON.parse(data)));
  };
  socket.onclose = () => {
    // The last message may explain why the server closed the connection.
    queueSignal(session, () => leave(session, "Связь с сервером прервалась", "Войдите в комнату снова."));
  };
}

async function share(session, peer) {
  peer.screenPending = true;
  render();
  notice();

  try {
    if (peer.screen) {
      const previous = peer.screen;
      peer.screen = undefined;
      previous.stop();
      ui["local-video"].srcObject = null;
      ui["local-screen"].hidden = true;
      sendScreenState(session, peer, false);
      await peer.video.replaceTrack(null);
      return;
    }

    const stream = await navigator.mediaDevices.getDisplayMedia({
      video: {
        width: { max: 1920 },
        height: { max: 1080 },
        frameRate: { ideal: 60, max: 60 },
      },
    });
    const [track] = stream.getVideoTracks();
    if (session.peer !== peer) {
      track.stop();
      return;
    }
    try {
      await peer.video.replaceTrack(track);
    } catch (error) {
      track.stop();
      throw error;
    }
    if (session.peer !== peer || track.readyState !== "live") {
      track.stop();
      return;
    }

    peer.screen = track;
    track.onended = () => {
      if (session.peer === peer && peer.screen === track) void share(session, peer);
    };
    ui["local-video"].srcObject = stream;
    ui["local-screen"].hidden = false;
    sendScreenState(session, peer, true);
  } catch (error) {
    if (session.peer === peer && !["NotAllowedError", "AbortError"].includes(error.name)) {
      notice("Не удалось показать экран. Попробуйте ещё раз.");
    }
  } finally {
    peer.screenPending = false;
    render();
  }
}

if (room) {
  ui.copy.hidden = false;
  ui.invite.value = location.href;
  status("Комната на двоих");
} else {
  ui.create.hidden = false;
}
if (!window.isSecureContext) {
  notice("Для микрофона и демонстрации экрана откройте сайт по HTTPS.");
}
render();

ui.create.onclick = () => {
  const roomId = Array.from(crypto.getRandomValues(new Uint8Array(16)), (byte) =>
    byte.toString(16).padStart(2, "0")).join("");
  location.assign(`/r/${roomId}`);
};
ui.copy.onclick = async () => {
  try {
    await navigator.clipboard.writeText(ui.invite.value);
    ui.copy.textContent = "Ссылка скопирована";
  } catch {
    ui.invite.hidden = false;
    ui.invite.select();
  }
};
ui.join.onclick = join;
ui.leave.onclick = () => leave(call, "Вы вышли из звонка");
ui.mute.onclick = () => {
  call.mic.enabled = !call.mic.enabled;
  render();
};
ui.sound.onclick = playAudio;
ui.share.onclick = () => void share(call, call.peer);
