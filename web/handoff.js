"use strict";

const ui = Object.fromEntries(["status", "join", "mute", "leave", "return-tip", "protected", "key", "share", "audio"].map(id => [id, document.getElementById(id)]));
const fragment = location.hash.slice(1);
const encrypted = fragment.startsWith("e2ee/");
const code = encrypted ? fragment.slice(5) : fragment;
const uuid = /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i;
if (fragment) history.replaceState(null, "", location.pathname);
const sdk = window.LivekitClient;

if (!uuid.test(code)) {
  ui.status.textContent = "Откройте ссылку переноса из текущего звонка на Mac.";
} else if (!sdk || !navigator.mediaDevices) {
  ui.status.textContent = "Не удалось загрузить звонок. Откройте ссылку в Safari.";
} else if (encrypted && (!window.isSecureContext || !sdk.isE2EESupported?.() || !window.RTCRtpScriptTransform || !window.Worker || !crypto.subtle)) {
  ui.status.textContent = "В этой версии Safari нет сквозного шифрования звонков. Звонок остаётся на Mac.";
} else {
  if (encrypted) {
    ui.protected.hidden = false;
    ui.status.textContent = "Введите тот же общий код. Переносится только звук, код не отправляется на сервер.";
  }
  ui.join.disabled = false;
  ui.join.onclick = connect;
}

function keyBytes(code) {
  const match = /^K1-([A-Za-z0-9_-]{43})$/.exec(code.trim());
  if (!match) return null;
  const base64 = match[1].replace(/-/g, "+").replace(/_/g, "/") + "=";
  const bytes = atob(base64);
  return btoa(bytes) === base64 ? Uint8Array.from(bytes, char => char.charCodeAt(0)) : null;
}

async function mediaKey(raw, id) {
  const text = new TextEncoder();
  const key = await crypto.subtle.importKey("raw", raw, "HKDF", false, ["deriveBits"]);
  return crypto.subtle.deriveBits({
    name: "HKDF", hash: "SHA-256", salt: text.encode(id.toUpperCase()),
    info: text.encode("KOWRK/LiveKit/frame-encryption/v1"),
  }, key, 256);
}

const freshTransfer = "Ссылка подключения истекла. Откройте новый Handoff, AirDrop или QR-код на Mac.";
let ticket;
let ticketExpiresAt = 0;
let session;
const ticketExpired = () => ticket && Date.now() >= ticketExpiresAt;
async function connect() {
  if (ticketExpired()) {
    ui.key.value = "";
    ui.status.textContent = freshTransfer;
    ui.join.hidden = ui.join.disabled = ui.protected.hidden = true;
    return;
  }
  const raw = encrypted ? keyBytes(ui.key.value) : null;
  if (encrypted && !raw) {
    ui.status.textContent = "Проверьте общий код: он начинается с K1-.";
    ui.key.focus();
    return;
  }
  ui.key.value = "";
  ui.join.disabled = true;
  ui.status.textContent = "Подключаемся…";
  const { Room, RoomEvent, Track, createLocalAudioTrack } = sdk;
  let worker, room;
  const current = session = { mic: null, ready: false, published: false, sawMac: false, reconnecting: false, audio: new Set() };
  const stop = (message, retry) => {
    if (session !== current) return;
    session = null;
    clearTimeout(current.deadline);
    clearTimeout(current.peerDeadline);
    current.mic?.stop();
    for (const element of current.audio) element.remove();
    void room?.disconnect().catch(() => {});
    worker?.terminate();
    if (current.ready) history.replaceState(null, "", "/call-handoff");
    if (retry && ticketExpired()) {
      retry = false;
      message = freshTransfer;
    }
    ui.status.textContent = message;
    ui.mute.hidden = ui.leave.hidden = ui["return-tip"].hidden = ui.share.hidden = ui.audio.hidden = true;
    ui.protected.hidden = !retry || !encrypted;
    ui.join.hidden = !retry;
    ui.join.disabled = !retry;
  };
  const returning = participant => Boolean(ticket?.return_code)
    && participant.identity === ticket.source_identity
    && participant.metadata === `kowrk-return:${ticket.return_code}`;
  const hasPeer = () => [...room.remoteParticipants.values()].some(participant =>
    participant.identity !== ticket.source_identity || returning(participant));
  const waitForPeer = () => {
    if (session !== current || !current.ready || current.reconnecting || hasPeer()) {
      clearTimeout(current.peerDeadline);
      current.peerDeadline = undefined;
    } else if (current.peerDeadline === undefined) {
      current.peerDeadline = setTimeout(() => {
        current.peerDeadline = undefined;
        if (session === current && !current.reconnecting && !hasPeer()) {
          stop("Собеседник отключился. Звонок на iPhone завершён.", false);
        }
      }, 30_000);
    }
  };
  const ready = () => {
    if (session !== current || !current.published || current.ready) return;
    if (encrypted && (!current.sawMac || room.remoteParticipants.has(ticket.source_identity))) return;
    clearTimeout(current.deadline);
    current.ready = true;
    if (uuid.test(ticket.return_code ?? "")) {
      // Safari advertises the public return URL only after the source Mac has left.
      const path = `/call-handoff/return/${ticket.return_code}`;
      history.replaceState(null, "", path);
      ui["return-tip"].hidden = false;
      ui.share.hidden = typeof navigator.share !== "function";
      ui.share.onclick = () => {
        if (session !== current || !current.ready) return;
        void navigator.share({ title: "Продолжить звонок в Коврике на Mac", url: new URL(path, location.origin).href }).catch(() => {});
      };
    }
    ui.status.textContent = encrypted ? "Защищённый звонок на iPhone" : "Звонок на iPhone";
    ui.join.hidden = ui.protected.hidden = true;
    ui.mute.hidden = ui.leave.hidden = false;
    ui.audio.hidden = room.canPlaybackAudio;
    waitForPeer();
  };

  try {
    if (encrypted) {
      worker = new Worker("/call-handoff-worker.js");
      worker.addEventListener("error", () => stop("Safari не запустил шифрование. Попробуйте ещё раз.", !current.ready));
      worker.addEventListener("message", ({ data: message }) => {
        if (session !== current || !current.ready || message?.kind !== "kowrk-decrypted-frame") return;
        const { participantIdentity, trackId } = message.data;
        const participant = room.remoteParticipants.get(participantIdentity);
        if (participant && returning(participant)
            && [...participant.audioTrackPublications.values()].some(pub =>
              pub.source === Track.Source.Microphone && pub.isEncrypted && pub.track?.mediaStreamID === trackId)) {
          stop("Защищённый звонок перенесён на Mac.", false);
        }
      });
    }
    const keyProvider = encrypted ? new sdk.ExternalE2EEKeyProvider() : null;
    room = new Room(encrypted ? { encryption: { keyProvider, worker } } : {});
    const subscribe = (publication, participant) => {
      if (publication.kind === Track.Kind.Audio
          && (!encrypted || (publication.isEncrypted && publication.source === Track.Source.Microphone))
          && (participant.identity !== ticket?.source_identity || returning(participant))) {
        publication.setSubscribed(true);
      }
    };
    room.on(RoomEvent.TrackPublished, subscribe);
    room.on(RoomEvent.ParticipantConnected, participant => {
      if (participant.identity === ticket?.source_identity && !returning(participant)) current.sawMac = true;
      waitForPeer();
    });
    room.on(RoomEvent.ParticipantDisconnected, participant => {
      if (participant.identity === ticket?.source_identity && !returning(participant)) ready();
      waitForPeer();
    });
    room.on(RoomEvent.ParticipantMetadataChanged, (_metadata, participant) => {
      if (returning(participant)) {
        for (const publication of participant.audioTrackPublications.values()) subscribe(publication, participant);
      }
    });
    room.on(RoomEvent.TrackSubscribed, (track, publication, participant) => {
      if (session !== current) return;
      if (!encrypted && current.ready && publication.source === Track.Source.Microphone && returning(participant)) {
        stop("Звонок перенесён на Mac.", false);
        return;
      }
      if (participant.identity !== ticket.source_identity && (!encrypted || publication.isEncrypted)) {
        const element = track.attach();
        current.audio.add(element);
        document.body.append(element);
      }
    });
    room.on(RoomEvent.TrackUnsubscribed, track => track.detach().forEach(element => {
      current.audio.delete(element);
      element.remove();
    }));
    room.on(RoomEvent.AudioPlaybackStatusChanged, () => {
      if (session === current) ui.audio.hidden = !current.ready || room.canPlaybackAudio;
    });
    ui.audio.onclick = () => { if (session === current) void room.startAudio().catch(() => {}); };
    room.on(RoomEvent.Reconnecting, () => {
      current.reconnecting = true;
      waitForPeer();
      if (encrypted) {
        stop("Соединение защищённого звонка прервано.", !current.ready);
      } else {
        ui.status.textContent = "Восстанавливаем соединение…";
      }
    });
    room.on(RoomEvent.Reconnected, () => {
      if (session !== current) return;
      current.reconnecting = false;
      ui.status.textContent = "Звонок на iPhone";
      waitForPeer();
    });
    room.on(RoomEvent.Disconnected, () => {
      stop(current.ready ? "Звонок на iPhone завершён." : "Не удалось подключиться. Попробуйте ещё раз.", !current.ready);
    });

    // Unlock audio during the tap, before permission prompts and network requests.
    const unlock = room.startAudio().catch(() => {});
    const mic = await createLocalAudioTrack();
    if (session !== current) {
      mic.stop();
      return;
    }
    current.mic = mic;
    await unlock;
    if (!ticket) {
      const response = await fetch("/v1/call-handoff", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ code, encrypted }),
      });
      if (response.status === 404) {
        stop("Ссылка переноса истекла или уже использована. Откройте новую на Mac.", false);
        return;
      }
      if (!response.ok) throw new Error("Ticket unavailable");
      ticket = await response.json();
      const encoded = ticket.token.split(".")[1].replace(/-/g, "+").replace(/_/g, "/");
      const expires = JSON.parse(atob(encoded)).exp;
      // Only controls retry UI; LiveKit still authenticates and validates the JWT.
      ticketExpiresAt = Number.isFinite(expires) ? expires * 1000 : 0;
    }
    if (session !== current) return;
    if (ticketExpired()) {
      stop(freshTransfer, false);
      return;
    }
    if ((ticket.encrypted === true) !== encrypted) throw new Error("Ticket mode mismatch");
    if (encrypted) {
      if (!uuid.test(ticket.call_id ?? "")) throw new Error("Missing call ID");
      await keyProvider.setKey(await mediaKey(raw, ticket.call_id));
      raw.fill(0);
      await room.setE2EEEnabled(true);
    }
    if (session !== current) return;
    await room.connect(ticket.url, ticket.token, { autoSubscribe: false });
    if ((room.name.startsWith("kowrk-e2ee-")) !== encrypted
        || (encrypted && !room.localParticipant.isE2EEEnabled)) {
      throw new Error("Room mode mismatch");
    }
    current.sawMac ||= room.remoteParticipants.has(ticket.source_identity);
    for (const participant of room.remoteParticipants.values()) {
      for (const publication of participant.audioTrackPublications.values()) {
        subscribe(publication, participant);
      }
    }
    await room.startAudio().catch(() => {});
    if (session !== current) return;
    // Do not release captured audio before the sender actually has a transform.
    if (encrypted) mic.mediaStreamTrack.enabled = false;
    const publication = await room.localParticipant.publishTrack(mic, {
      source: Track.Source.Microphone, ...(encrypted ? { dtx: false, red: false } : {}),
    });
    if (session !== current) return;
    if (encrypted) {
      if (!publication.isEncrypted || !mic.sender?.transform) throw new Error("Microphone encryption not confirmed");
      mic.mediaStreamTrack.enabled = true;
    }
    current.published = true;
    if (encrypted) {
      ui.status.textContent = "Ждём подтверждения от Mac…";
      ui.leave.hidden = false;
      current.deadline = setTimeout(() =>
        stop("Mac не подтвердил перенос. Проверьте общий код и попробуйте ещё раз.", true), 30_000);
    }
    ready();
    ui.mute.textContent = "Выключить микрофон";
    ui.mute.onclick = async () => {
      ui.mute.disabled = true;
      try {
        if (current.mic.isMuted) await current.mic.unmute();
        else await current.mic.mute();
        ui.mute.textContent = current.mic.isMuted ? "Включить микрофон" : "Выключить микрофон";
      } catch {
        ui.status.textContent = "Не удалось изменить состояние микрофона.";
      } finally {
        ui.mute.disabled = false;
      }
    };
    ui.leave.onclick = () => {
      const moved = current.ready;
      stop(moved ? "Звонок на iPhone завершён." : "Перенос отменён. Звонок остаётся на Mac.", !moved);
    };
  } catch {
    stop(encrypted ? "Не удалось подключить защищённый звонок. Проверьте доступ к микрофону и попробуйте снова."
                   : "Не удалось подключиться. Проверьте доступ к микрофону и попробуйте снова.", true);
  } finally {
    raw?.fill(0);
  }
}
