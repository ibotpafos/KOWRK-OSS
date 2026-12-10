const room = new LivekitClient.Room();
const report = sample => fetch("/sample", { method: "POST", body: JSON.stringify(sample) });

async function publish(source, color) {
  const canvas = document.createElement("canvas");
  canvas.width = 640;
  canvas.height = 240;
  const context = canvas.getContext("2d");
  const timer = setInterval(() => {
    context.fillStyle = color;
    context.fillRect(0, 0, canvas.width, canvas.height);
    context.fillStyle = "white";
    context.fillText(String(performance.now()), 24, 24);
  }, 100);
  const [track] = canvas.captureStream(10).getVideoTracks();
  track.addEventListener("ended", () => clearInterval(timer), { once: true });
  await room.localParticipant.publishTrack(track, { source });
  return track;
}

async function run() {
  const ticket = await (await fetch("/ticket")).json();
  await room.connect(ticket.url, ticket.token);
  const camera = await publish(LivekitClient.Track.Source.Camera, "green");
  await publish(LivekitClient.Track.Source.ScreenShare, "blue");
  await report({ connected: true });
  while (!(await (await fetch("/hide-camera")).json())) {
    await new Promise(resolve => setTimeout(resolve, 200));
  }
  await room.localParticipant.unpublishTrack(camera);
}

run().catch(error => report({ error: String(error) }));
