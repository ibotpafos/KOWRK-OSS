// Chrome's encoded receiver exposes Opus packets independently of the output device.
const report = sample => fetch("/sample", { method: "POST", body: JSON.stringify(sample) });
const PeerConnection = window.RTCPeerConnection;
window.RTCPeerConnection = class extends PeerConnection {
  constructor(options) {
    super({ ...options, encodedInsertableStreams: true });
    this.addEventListener("track", ({ receiver, track }) => {
      const { readable, writable } = receiver.createEncodedStreams();
      const decoder = track.kind === "audio" ? toneDecoder() : null;
      readable.pipeThrough(new TransformStream({ transform(frame, controller) {
        if (decoder?.state === "configured") {
          const type = frame.getMetadata().payloadType;
          const codec = receiver.getParameters().codecs.find(item => item.payloadType === type)?.mimeType;
          let data = new Uint8Array(frame.data);
          if (codec?.toLowerCase() === "audio/red") {
            let header = 0, redundant = 0;
            while (header + 4 <= data.length && (data[header] & 0x80)) {
              redundant += ((data[header + 2] & 3) << 8) | data[header + 3];
              header += 4;
            }
            data = data.subarray(header + 1 + redundant);
          }
          if (data.length && !codec?.includes("telephone-event")) {
            decoder.decode(new EncodedAudioChunk({ type: "key", timestamp: frame.timestamp, data }));
          }
        }
        controller.enqueue(frame);
      }})).pipeTo(writable).catch(error => report({ error: String(error) }));
    });
  }
  setConfiguration(options) {
    super.setConfiguration({ ...options, encodedInsertableStreams: true });
  }
};

function toneDecoder() {
  let samples = [];
  const decoder = new AudioDecoder({
    error: error => report({ error: String(error) }),
    output(frame) {
      const pcm = new Float32Array(frame.numberOfFrames);
      frame.copyTo(pcm, { planeIndex: 0, format: "f32-planar" });
      samples.push(...pcm);
      if (samples.length >= 4800) {
        const window = samples.splice(0, 4800);
        const step = 2 * Math.PI * 997 / frame.sampleRate;
        let re = 0, im = 0;
        window.forEach((value, i) => {
          const weighted = value * (0.5 - 0.5 * Math.cos(2 * Math.PI * i / window.length));
          re += weighted * Math.cos(step * i);
          im += weighted * Math.sin(step * i);
        });
        void report({ db: 20 * Math.log10(Math.max(1e-8, Math.hypot(re, im) * 4 / window.length)) });
      }
      frame.close();
    },
  });
  decoder.configure({ codec: "opus", numberOfChannels: 2, sampleRate: 48000 });
  return decoder;
}

const room = new LivekitClient.Room();
room.on(LivekitClient.RoomEvent.Disconnected, () => report({ connected: false }));
room.on(LivekitClient.RoomEvent.TrackSubscribed, (track, publication) => {
  if (publication.source !== LivekitClient.Track.Source.ScreenShare) return;
  const video = track.attach();
  video.muted = true;
  document.body.append(video);
  video.play().then(() => video.requestVideoFrameCallback((_, frame) =>
    report({ screenVideo: `${frame.width}x${frame.height}` })))
    .catch(error => report({ error: String(error) }));
});
fetch("/ticket").then(response => response.json())
  .then(ticket => room.connect(ticket.url, ticket.token))
  .then(() => report({ connected: true }))
  .catch(error => report({ error: String(error) }));
