# Locked Recorder

An iPhone app that records for hours with the screen locked. It recovers from phone calls, Siri and AirPods connecting or disconnecting, and it measures what that costs: battery per hour, memory over time, and every gap in the recording with its cause.

Requires iOS 18 or later. Built with Xcode 27.

## Results

**Not measured yet.** These numbers can only come from a real iPhone, so they stay empty until the runs below are done.

| Run | Length | Screen locked | Audio captured | Battery per hour | Peak memory | Memory growth |
|---|---|---|---|---|---|---|
| Control, no recording | | | n/a | | n/a | n/a |
| Undisturbed | | | | | | |
| With calls, Siri and AirPods | | | | | | |

| Event | Times tried | Recovered while locked | Audio lost each time | Labelled correctly |
|---|---|---|---|---|
| Call answered | | | | |
| Call declined | | | | |
| Siri | | | | |
| AirPods connected | | | | |
| AirPods disconnected | | | | |

Phone, iOS version and battery health:

## What it couldn't solve

Limits known before testing:

- **iOS may refuse to give the microphone back after a call while the phone is locked.** Other developers [report this](https://developer.apple.com/forums/thread/813278). The app retries for about 10 seconds, then shows a notification asking you to open it. While recording is paused, another one repeats every five minutes, even if iOS has suspended the app. Everything until then is lost, and is logged as part of the gap.
- **Audio during an answered call or a Siri request is lost.** iOS gives them the microphone.
- **iOS doesn't tell apps that Siri was the interruption.** The app labels a gap "Siri (inferred)" when no call was active and the system changed its voice prompt style, which it does while Siri is talking. Otherwise the gap says "Other interruption".
- **Battery readings are coarse.** Since iOS 17, developers report that apps [see the level in 5% steps](https://developer.apple.com/forums/thread/732903). The app times the drop between two steps, so a useful number takes several hours.
- **If iOS or the user kills the app, recording stops until it is opened again.** Up to five minutes of audio from the unfinished file is lost too. The report counts everything up to the next launch as lost.
- **Some phones may record silence with no error.** There is [one report](https://developer.apple.com/forums/thread/859006) of an iPhone 18 Pro returning only zeros overnight. The app detects this and restarts the audio engine, but nobody has confirmed that a restart fixes it.

Found during testing: nothing yet.

## How it works

**Recording.** `AVAudioEngine` delivers the microphone in buffers of about 0.4 seconds. They are written as AAC to five-minute `.m4a` files, because an `.m4a` can't be played until it is closed.

**Recovering.** After any disruption the app builds a new audio engine instead of restarting the old one, which can [stop delivering audio after a call](https://developer.apple.com/forums/thread/805735).

| Event | What the app does |
|---|---|
| Call or Siri takes the microphone | Closes the current file, then takes the microphone back when iOS says the interruption is over, the call ends, or the app is opened. |
| Phone rings, not answered | Asks iOS not to interrupt the recording for this. |
| AirPods connect or disconnect | Rebuilds the engine in the new sample rate and starts a new file. |
| No audio for 3 s, or only zeros for 10 s | Restarts the engine, waiting longer each time until real audio arrives. Alerts you at the third restart. |
| Audio can't be saved | Stops, alerts you and shows the reason. Recording won't start with less than 500 MB free. |

**Finding gaps.** Each buffer's capture time is compared with the end of the previous one. A difference over 20 ms is a gap, and so is a second or more of exact zeros. This doesn't depend on iOS announcing anything. Times come from a clock that keeps running while the phone sleeps.

**Naming the cause.** The app logs calls, interruptions, route changes and restarts separately, then matches them to each gap by time. A gap with nothing nearby is reported as "Unknown". Each report also shows how much audio the gap list fails to explain, which should be close to zero.

**Battery and memory.** Sampled once a minute. Memory is `phys_footprint`, the figure iOS uses for its own limit.

## Run it

1. Open `LockedRecorder.xcodeproj` and choose your team under Signing & Capabilities. Change the bundle identifier if Xcode says it is taken.
2. Run it on your iPhone, then press Stop in Xcode and open the app from the Home Screen. A connected debugger changes the measurements.
3. Allow the microphone and notifications, tap **Start recording** and lock the phone.

Finished sessions open to a report. **Share the report** exports `report.md`, `gaps.csv`, `samples.csv` and the raw `events.jsonl`. The files are also in the Files app.

## Measure it

Unplug the phone for all three runs, and keep the brightness, network and other apps the same.

1. **Control, 4 hours or more.** Don't record. Leave the phone locked and note the battery percentage from Settings at the start and end. Subtract this from the other runs to get the cost of recording.
2. **Undisturbed, 4 hours or more.** Record with the phone locked and leave it alone.
3. **Disturbed, 2 hours or more.** Record with the phone locked. Do each event in the second table at least three times, a few minutes apart, without unlocking the phone. Write down the time of each one, so you can check the causes the app reports.

Repeat the AirPods part with **Use the AirPods microphone** turned off to see whether staying on the iPhone's microphone avoids those gaps.

## Tests

`swift test --package-path Core` covers gap detection, cause matching, the battery and memory calculations, recovery of a log cut off by a crash, and the rules for retries, restarts and alerts. Interruptions, the microphone and battery drain can't be tested without a phone.
