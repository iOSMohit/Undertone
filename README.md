# Undertone

An iPhone app that records for hours with the screen locked. It recovers from phone calls, Siri and AirPods connecting or disconnecting, and it measures what that costs: battery per hour, memory over time, and every gap in the recording with its cause. It can also [upload the recordings](#sync), offline-first.

It records with the iPhone's microphone only. AirPods and headset microphones aren't used.

Requires iOS 27. Built with Xcode 27.

## Results

**Calls, Siri and AirPods are tested on an iPhone, but only one to three times each. Battery and memory over several hours are not measured yet.** Those rows stay empty until the runs below are done.

| Run | Length | Screen locked | Audio captured | Battery per hour | Peak memory | Memory growth |
|---|---|---|---|---|---|---|
| Control, no recording | | | n/a | | n/a | n/a |
| Undisturbed | | | | | | |
| With calls, Siri and AirPods | | | | | | |

| Event | Times tried | Recovered while locked | Audio lost each time | Labelled correctly |
|---|---|---|---|---|
| Call answered | 3 | 3 of 3 | The call plus about 0.6 s | 3 of 3 |
| Call declined | 1 | Never stopped (unlocked partway) | None | No gap to label |
| Siri | 2 | 1 of 1 | 13.6 s and 14.3 s, the request plus about 0.4 s | 2 of 2 |
| AirPods connected | 2 | 1 of 1 | 1.9 s and 1.6 s | 2 of 2 |
| AirPods disconnected | 2 | Never stopped | None | No gap to label |

Phone: iPhone 15 Pro Max, iOS 27.2.1. Everything except the first two calls comes from two recordings on commit `8839a29`, 7 and 2.5 minutes long. All five audio files were undamaged, and the gap lists explained all but 0.3 s of each. In the first one the phone was unlocked during Siri and when the AirPods connected, so only the second counts as recovering while locked.

The three answered calls:

| Commit | Gap | Recording restarted after the call ended |
|---|---|---|
| `628592c` | 84.3 s | 0.6 s |
| `628592c` | 612.2 s | 0.6 s |
| `8839a29` | 66.7 s | 0.6 s |

## What it couldn't solve

Known limits:

- **iOS may refuse to give the microphone back after a call while the phone is locked.** Other developers [report this](https://developer.apple.com/forums/thread/813278). The app retries for about 10 seconds, then shows a notification asking you to open it. While recording is paused, another one repeats every five minutes, even if iOS has suspended the app. Everything until then is lost, and is logged as part of the gap.
- **Audio during an answered call or a Siri request is lost.** iOS gives them the microphone.
- **AirPods microphones aren't supported.** Switching to them stops the audio engine and changes the sample rate, so the app stays on the iPhone's microphone. The sound suffers if the iPhone is in a bag or pocket.
- **iOS doesn't tell apps that Siri was the interruption.** The app labels a gap "Siri (inferred)" when no call was active and the system changed its voice prompt style, which it does while Siri is talking. Otherwise the gap says "Other interruption".
- **Battery readings are coarse.** Since iOS 17, developers report that apps [see the level in 5% steps](https://developer.apple.com/forums/thread/732903). The app times the drop between two steps, so a useful number takes several hours.
- **If iOS or the user kills the app, recording stops until it is opened again.** Up to five minutes of audio from the unfinished file is lost too. The report counts everything up to the next launch as lost.
- **Some phones may record silence with no error.** There is [one report](https://developer.apple.com/forums/thread/859006) of an iPhone 18 Pro returning only zeros overnight. The app detects this and restarts the audio engine, but nobody has confirmed that a restart fixes it.

Found during testing:

- **Connecting AirPods still costs about 2 seconds,** even though the iPhone's microphone stays in use. Both times, audio stopped for 0.4 to 0.7 s, then the microphone returned only zeros for 1.2 s.
- **iOS can suspend the app during a call.** In all three calls above it took back the app's background time after about 31 seconds, and the app was running again when the call ended. Apple doesn't promise this, so a longer call could behave differently.
- **An earlier version was terminated during a call.** It asked for more background time every five seconds while paused. The app now asks once when a pause starts and once when it recovers, and all three calls since then have passed. That this was the cause is likely but not proven, because there was no crash log.

## How it works

**Recording.** `AVAudioEngine` delivers the microphone in buffers of about 0.4 seconds. They are written as AAC to five-minute `.m4a` files, because an `.m4a` can't be played until it is closed.

**Recovering.** After any disruption the app builds a new audio engine instead of restarting the old one, which can [stop delivering audio after a call](https://developer.apple.com/forums/thread/805735).

| Event | What the app does |
|---|---|
| Call or Siri takes the microphone | Closes the current file, then takes the microphone back when iOS says the interruption is over, the call ends, or the app is opened. |
| Phone rings, not answered | Asks iOS not to interrupt the recording for this. |
| AirPods connect or disconnect | Stays on the iPhone's microphone. If iOS stops the engine anyway, rebuilds it and starts a new file. |
| No audio for 3 s, or only zeros for 10 s | Restarts the engine, waiting longer each time until real audio arrives. Alerts you at the third restart. |
| You can't be alerted, for example because notifications are off | Keeps recording, and notes it in the log. |
| Audio can't be saved | Stops, alerts you and shows the reason. Recording won't start with less than 500 MB free. |

**Finding gaps.** Each buffer's capture time is compared with the end of the previous one. A difference over 20 ms is a gap, and so is a second or more of exact zeros. This doesn't depend on iOS announcing anything. Times come from a clock that keeps running while the phone sleeps.

**Naming the cause.** The app logs calls, interruptions, route changes and restarts separately, then matches them to each gap by time. A gap with nothing nearby is reported as "Unknown". The number of active calls is logged with each interruption, so call waiting doesn't confuse it.

**Checking the files.** Each report opens every finished audio file and measures its real length. It shows how many are damaged, and how much audio the gap list fails to explain, which should be close to zero. If any lines of the log can't be read, the report says how many.

**Battery and memory.** Sampled once a minute. Memory is `phys_footprint`, the figure iOS uses for its own limit.

## Sync

Finished files can be uploaded to a server, offline-first: recording never waits for a network, and every file is queued on the phone until the server confirms it. It is off until you choose a server on the **Sync** screen. There is no real backend, so you can choose a fake server inside the app, or run the small one in `Tools`.

```
Recorder -> Syncer -> UploadQueue (decides)
               |
               +----> UploadTransport: BackgroundUploader (URLSession) or FakeServer
```

| What happens | What the app does |
|---|---|
| A five-minute file is closed | Adds it to a queue on disk, then hands it to iOS at once, online or not. |
| There is no network | The background `URLSession` waits for one by itself, for up to seven days at a time. |
| An upload fails | Tries again after 10 s, 20 s, 40 s and so on, up to an hour, with up to half taken off at random. It never gives up. |
| The app is opened, or you tap **Try again now** | Cuts the wait short, and hands over again every file that hasn't started sending. iOS can hold back what was handed over in the background. |
| The server asks for a wait | Waits at least that long, even if you tap **Try again now**. |
| The server refuses the file (most 4xx errors) | Stops, keeps the file and shows it on the Sync screen. Sending the same file again would get the same answer. |
| The reply is lost after the server stored the file | Sends it again. The address contains the file's SHA-256, so the server recognises it and keeps one copy. |
| Something else answers 200, such as a Wi-Fi login page | Doesn't count. The server has to send back the hash of what it stored. |
| The app is killed | On the next launch, compares the queue with the uploads iOS still has and with the recordings on the phone, and starts whatever is missing. |
| The queue file is damaged | Sets it aside and rebuilds it from the recordings. Files are sent again, and the server ignores the repeats. |
| A recording is deleted | Cancels its uploads. Copies already on the server stay there. |

**No timers.** A retry is given to iOS straight away with an `earliestBeginDate`. A timer in the app would stop when the app is suspended.

**Only decisions in the queue.** `UploadQueue` has no iOS, files or network in it, like `RecoveryPolicy`. `Syncer` saves every change before acting on it.

### What has been checked

| | Checked by |
|---|---|
| Queue, backoff and duplicate rules | Package tests |
| Picking up after the app is killed while offline, slow, failing, busy or losing replies | Package tests, with real files and the fake server. Killing is simulated by throwing away everything in memory. |
| Sending a file, and a repeat of it, through a background `URLSession` | One simulator test, against `Tools/upload_server.py` |
| Uploads continuing with the app suspended or killed | **Not tested yet. It needs an iPhone.** |
| Battery cost of uploading | **Not measured yet** |

### What it doesn't solve

- **iOS decides when to upload.** It [treats uploads started in the background as optional](https://developer.apple.com/documentation/foundation/downloading-files-in-the-background), which includes everything recorded with the screen locked. They may wait for Wi-Fi or a charger, or until you open the app. Developers [report waits of hours or days](https://developer.apple.com/forums/thread/849761) when the battery is the only power.
- **Force quitting the app stops its uploads.** iOS [cancels them and won't relaunch the app](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/background(withidentifier:)). They start again when the app is opened.
- **The unfinished file isn't uploaded after a crash,** because it can't be played. That is up to five minutes of audio.
- **An interrupted upload may start from zero.** iOS can resume one only if the server supports [resumable uploads](https://developer.apple.com/documentation/foundation/pausing-and-resuming-uploads), and the test server doesn't. Files are a few megabytes, so little is repeated.
- **Only audio is uploaded,** not the log or the report. There are no accounts or sign-in, and no setting for Wi-Fi only.

### Try it

**Fake server:** choose it on the Sync screen, pick a behaviour such as Offline, and record. Then kill the app, open it again and watch the files arrive. It runs inside the app, so it can't show background uploads.

**Background uploads:** run `python3 Tools/upload_server.py` on a Mac on the same Wi-Fi, and enter `http://<your-mac>.local:8080` in the app. `--help` lists ways to make it slow, busy or unreliable. It has no password, so use it only on a network you trust.

## Run it

1. Open `Undertone.xcodeproj` and choose your team under Signing & Capabilities. Change the bundle identifier if Xcode says it is taken.
2. Run it on your iPhone, then press Stop in Xcode and open the app from the Home Screen. A connected debugger changes the measurements.
3. Allow the microphone and notifications, tap **Start recording** and lock the phone.

Finished sessions open to a report. **Share the report** exports `report.md`, `gaps.csv`, `samples.csv` and the raw `events.jsonl`. The files are also in the Files app. Swipe left on a session to delete it.

## Measure it

Unplug the phone for all three runs, and keep the brightness, network and other apps the same. Note the battery percentage from Settings at the start and end of each one: Settings shows 1% steps, while the app may only see 5%.

1. **Control, 3 hours or more.** Don't record. Leave the phone locked. Subtract this from the other runs to get the cost of recording. Without it, the battery numbers are for the whole phone.
2. **Undisturbed, 3 hours or more.** Record with the phone locked and leave it alone.
3. **Disturbed, 2 hours or more.** Record with the phone locked. Do each event in the second table at least three times, a few minutes apart, without unlocking the phone. Write down the time of each one, so you can check the causes the app reports.

## Tests

`swift test --package-path Core` covers gap detection, cause matching, the battery and memory calculations, recovery of a log cut off by a crash, damaged logs, the exported files, and the rules for retries, restarts and alerts. It also covers the upload queue and its recovery after a crash.

The app's own tests run in the simulator with **Product > Test** in Xcode. They cover splitting audio into files, failed saves, late audio, finding, recovering and exporting sessions, and reading a server's answers. One test needs `Tools/upload_server.py` running and its address in `TEST_RUNNER_UPLOAD_SERVER`, and is skipped without it.

Interruptions, the microphone and battery drain can't be tested without a phone.
