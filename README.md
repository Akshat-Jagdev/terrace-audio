# Terrace Audio

**Built with AI coding agents** (Claude Code and Codex), directed and tested by me.

A native macOS app that plays your Mac's audio through two different Bluetooth speakers as one pair. It uses the Mac's microphone to measure how far apart the speakers are in time, loudness and tone, then corrects all three. I made it for a noisy city terrace, listening from 15 feet or more, with voices, traffic and a kitchen exhaust in the background.

Swift and SwiftUI for the app, C with Core Audio for the real-time renderer, Accelerate for signal processing. No third-party dependencies.

## The problem that shaped it

The first outdoor calibrations failed. The app played short system sounds and listened for them with the Mac's microphone. Turned down, they were lost among voices and the kitchen exhaust. Turned up, they overloaded the microphone.

Three changes fixed it:

- **A test sound that carries further.** The outdoor test plays a half-second sweep at the same peak level as before. It holds that level throughout, so it carries far more energy than a short system sound.
- **Overload detection.** If the microphone overloads, the app halves the test level and tries again. This happened in the second run below, and the calibration still finished.
- **Noise rejection.** The app searches the recording for the exact shape of the sweep and plays down steady sounds such as fan hum and low voices. If the match is not clear, it rejects the reading instead of guessing.

## Results so far

Two live outdoor calibrations on 24 December 2026, with a JBL PartyBox Club 120 and a PartyPal 300. The app accepts a calibration only after three readings in a row within 6 ms.

| Run | Delay correction | Last three readings | EQ bands measured |
|---|---|---|---|
| 1 | -40 ms | 3, 4, 5 ms | 3 of 3 |
| 2, speakers swapped in the app | +61 ms | -5, 0, -1 ms | 3 of 3 |

**Not proven yet**
- Whether the speakers stay in sync over a long session.
- The needed delay moved by about 21 ms after the app was restarted, so recalibrate after every restart or reconnection.
- How the stereo mode and limiter sound to a listener. They are checked in code only.
- Other speakers and other Macs.

## How it works

1. **Capture:** a private Core Audio tap takes the Mac's output and sends it to both speakers.
2. **Measure:** outdoors, each speaker plays a half-second sweep from 80 Hz to 10 kHz. A matched filter finds it in the microphone signal, and the first strong arrival is used so a later echo is not mistaken for the speaker.
3. **Correct:** the renderer delays the earlier speaker, balances loudness and applies three EQ bands per speaker. A peak limiter prevents clipping.
4. **Check:** it measures again. If the microphone overloads, the test level is halved and the run repeats.

The render callback does not allocate memory or wait for locks. New filter settings are prepared on another thread and picked up only when they are ready.

## Build

Needs an Apple silicon Mac with macOS 15 or later and Apple's Command Line Tools.

```bash
bash build.sh
open "Terrace Audio.app"
```

macOS asks for permission to capture audio and to use the microphone. Audio is processed on the Mac. Start with a low volume.

## Tests

```bash
./test.sh
```

The offline checks feed synthetic audio into the renderer. They cover 101 delay settings, 84 outdoor test cases at 44.1 and 48 kHz, independent volume, live EQ changes and the limiter. `build.sh` also runs the app's own `--check`, which tests the timing and loudness measurements against synthetic noise, echoes and clipping.
