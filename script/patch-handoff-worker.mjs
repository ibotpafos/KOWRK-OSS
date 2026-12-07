// Input: package/dist/livekit-client.e2ee.worker.js from npm livekit-client@2.25.0.
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";

let worker = readFileSync(process.argv[2], "utf8");
if (createHash("sha256").update(worker).digest("hex") !==
    "6f8f42f16ec7b5c4fe582391a8a090ed1bdd1989ac89ecf5aadb5c32740d9354") {
  throw new Error("Unexpected upstream LiveKit worker; review the transform again before upgrading");
}
function replace(from, to) {
  if (worker.split(from).length !== 2) throw new Error(`Missing or ambiguous upstream anchor: ${from}`);
  worker = worker.replace(from, to);
}
// This worker is used only in protected calls. No plaintext or server-injected audio.
replace('case"setSifTrailer":o=a.trailer,Un=o,An.decode.forEach((e=>{e.setSifTrailer(o)}))',
        'case"setSifTrailer":break');
replace("if(!In)return this.appendFrameMetadata(t),n.enqueue(t);", "if(!In)return;");
replace("if(!e)return n.enqueue(t);if(function", "if(!e)return;if(function");
// Report one proof per track, only after the frame passed authenticated decryption.
replace("if(this.keys.decryptionSuccess(r),e)return n.enqueue(e)",
        `if(this.keys.decryptionSuccess(r),e){
          const participantIdentity=this.participantIdentity,trackId=this.trackId;
          const proof=JSON.stringify([participantIdentity,trackId]);
          if(this.kowrkProof!==proof){
            this.kowrkProof=proof;
            postMessage({kind:"kowrk-decrypted-frame",data:{participantIdentity,trackId}});
          }
          return n.enqueue(e)
        }`);
replace("//# sourceMappingURL=livekit-client.e2ee.worker.js.map", "");
process.stdout.write("// LiveKit JS SDK 2.25.0 (Apache-2.0); patched by script/patch-handoff-worker.mjs.\n" + worker.trimEnd() + "\n");
