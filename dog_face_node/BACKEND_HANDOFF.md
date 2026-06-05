# Backend handoff — mood endpoint for the dog-face Android node

The Android dog-face app (`dog_face_node`) now talks to the HappyScoopy
backend in two halves:

1. **Uploads** a camera frame every 7s — `POST /api/hardware/image` (already
   exists).
2. **Polls** for the latest analysed mood every 4s — `GET /api/hardware/mood`
   (**new — needs to be added**).

The app plays a dog sound when a *new* mood arrives. It only acts on four
emotions: `happiness`, `sadness`, `fear`, `anger` (case-insensitive). Anything
else (`surprise`, `disgust`, `unknown`) is ignored — map those to one of the
four if you want a reaction.

---

## 1. Upload endpoint — no change needed, just confirm

`POST /api/hardware/image` (in `hardware-bridge/image-poller.ts`).

The app sends `multipart/form-data` with:
- field **`image`** — the JPEG file (matches your `upload.single("image")`) ✅
- field **`deviceId`** — e.g. `android-01` (already optional in your payload) ✅

No change required. Just make sure the `deviceId` is carried through to
wherever the analysis result is stored, so the mood can be looked up per device.

---

## 2. NEW endpoint — `GET /api/hardware/mood`

**Request:** `GET /api/hardware/mood?deviceId=android-01`

**Response (200):**
```json
{ "status": "success", "mood": "fear", "capturedAt": "2026-06-05T15:40:00.000Z" }
```
- `mood` — one of `happiness | sadness | fear | anger` (lowercase is fine).
- `capturedAt` — ISO timestamp of the frame that produced this mood. The app
  keys on `mood + capturedAt`, so a fresh analysis re-triggers the sound even
  if the emotion is unchanged.

**Before the first analysis exists:**
```json
{ "status": "pending" }
```
(Any non-`success` status, or a 404, makes the app simply wait and re-poll.)

---

## Paste-ready implementation (`hardware-bridge/image-poller.ts`)

Add a small per-device store + a recorder + the GET route:

```ts
import type { EmotionName } from "../butterbase/ai-gateway.js";

/** Latest analysed mood per device, keyed by deviceId. */
interface DeviceMood {
  mood: EmotionName;
  capturedAt: string;
}
const latestMoodByDevice = new Map<string, DeviceMood>();

/**
 * Call this from the pipeline once an emotion has been determined for a frame
 * (e.g. from VisualAnalysisResult.dominantEmotion in
 * rocketride/nodes/vision-analysis.ts, or PsychologyAnalysisResult.currentMood).
 */
export function recordDeviceMood(
  deviceId: string,
  mood: EmotionName,
  capturedAt: string,
): void {
  latestMoodByDevice.set(deviceId, { mood, capturedAt });
}

// GET /api/hardware/mood?deviceId=android-01
imagePollerRouter.get("/mood", (req: Request, res: Response): void => {
  const deviceId = String(req.query.deviceId ?? "");
  const latest = deviceId ? latestMoodByDevice.get(deviceId) : undefined;
  if (!latest) {
    res.status(200).json({ status: "pending" });
    return;
  }
  res.status(200).json({
    status: "success",
    mood: latest.mood,
    capturedAt: latest.capturedAt,
  });
});
```

### Wiring it to the real vision analysis

The `POST /image` handler currently has `// TODO: forward to
rocketride/nodes/ingestion.ts`. To make the mood real, after the RocketRide
vision node runs (`analyzeVisuals` → `VisualAnalysisResult.dominantEmotion`),
call:

```ts
recordDeviceMood(deviceId, dominantEmotion as EmotionName, capturedAt);
```

`dominantEmotion` is already an `EmotionName` (`butterbase/ai-gateway.ts`), so
the four the app cares about pass straight through. If `dominantEmotion` is
`surprise`/`disgust`/`unknown`, either skip the `recordDeviceMood` call or map
it (e.g. `disgust → anger`, `surprise → fear`).

> Note: this in-memory store resets on restart and isn't multi-instance safe —
> fine for the hackathon demo. For persistence, read the latest `MoodSnapshot`
> for the device from Butterbase instead.

---

## 3. Make it reachable from the phone

The phone can't hit `localhost`, and the venue WiFi has client isolation, so
expose the backend publicly (same tunnel approach the README uses for Telegram):

```bash
npx cloudflared tunnel --url http://127.0.0.1:3000
```

Send me the resulting `https://….trycloudflare.com` URL — the app reads it at
build time:

```bash
flutter run --dart-define=BACKEND_URL=https://your-tunnel.trycloudflare.com \
            --dart-define=DEVICE_ID=android-01 -d <phone>
```

(Default if unset: `http://localhost:3000`, device id `android-01`.)
