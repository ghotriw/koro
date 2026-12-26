# Phase 0: results

Done on 26 December 2026. The plan is in [plan.md](plan.md#phase-0-proof-of-the-skeleton).

## Phonon on the Redmi 10C

26 December 2026. Snapdragon 680 without dotprod and fp16, Android 13, Phonon 40m with q8 weights, four threads on the
four fast cores. Run with `adb shell`, without an app, by a program that spoke
the text in groups of its own; it is gone, since the fork does that now.

| | |
|---|---|
| Loading | 0.2 s |
| First sound | 0.35 s |
| Speed, 15 minutes without a pause | 2.20× real time; every minute between 2.15× and 2.23× |
| Battery after it | 36 °C, from about 30 °C |
| Peak memory, short runs | 260 MB |

| Threads, 8 s each | Speed |
|---|---:|
| 1 | 0.87× |
| 2 | 1.35× |
| 3 | 1.78× |
| 4 | 1.83× |
| 4, held to the fast cores | 1.98× |
| 8 | 1.37× |

- It passes the limit of 2×, but with little to spare: listening faster than about 2× cannot be kept up.
- A build tuned for its cores, with link-time optimization, is not faster (2.0× against 2.13×).
- One build serves all phones: the library `xn` asks the CPU for dotprod when it runs.

In the test app `android/app`, one run:

| | |
|---|---|
| Loading Phonon | 0.36 s |
| First sound of a chapter of 47,000 characters | 0.62 s |
| Speed over 25 s | 2.47× real time |
| Return after a stop from inside the callback | 0.74 s: the engine first finishes the frames it has begun |
| Loading the alignment model | 2.7 s |
| Aligning 166 words | 8.1 s, all found |
| Peak memory | 436 MB speaking, 452 MB with the alignment after it |

## iPhone 14 Pro

27 December 2026, the test app `apple/Probe` with Core ML, run twice: right after an installation and again.

| | |
|---|---|
| Loading Phonon, first use after an installation | 9.6 s |
| Loading Phonon, the app started again | 1.0 s |
| First sound of a chapter of 47,000 characters | 0.42 s; the whole chapter is planned first |
| Speed | 26× real time |
| Return after a stop from inside the callback | 8 ms |
| Sound to the app | 1,213 blocks in 25 s of work, the first of 0.08 s, the others of up to 0.5 s |
| Loading the alignment model, first use and again | 4.0 s and 0.1 s |
| Aligning 166 words | 0.38 s, all found |
| Aligning a chapter of 56 minutes | 10.1 s, 8,757 of 8,775 words found |
| Peak memory | 171 MB |

The code that UniFFI makes compiles with the strict concurrency of Swift 6 without a warning.

## Decided

- **The CPU engine of xn-ptts does what the Core ML one does.** `ptts_speak_with_groups` tells the ends of groups, and
  `ptts_set_duration_delta` changes the speed without a reload. Both were for Core ML only. The core uses this one
  interface on all systems and cuts no text itself.
- **One library** holds Phonon, speech-align and the interface: 29 MB for Android, with ONNX Runtime inside. The app for
  iPhone has an executable of 9 MB.
- **No lock is held while the app is called back.** A call takes the engine out, and another one meanwhile gets `Busy`.
- **No field named `message` in an error:** Kotlin's exceptions have one, and the bindings do not compile.

- **Blocks of sound grow,** each up to twice the one before it, from 0.08 to 0.5 s. With 0.5 s right after the first one the
  sound broke off once at the start on the Redmi. Tested in the core, not yet again on the phone.

## Left for later

- **A jump to another place on the Redmi** costs the stop and the first sound, about 1.4 s together. Phase 3b sees to it.
- **The app for Android needs the alignment model:** the test app gets it by `adb`. It is downloaded like Phonon, in phase 4.
- **Again on the Redmi,** with the first real app for Android in phase 2: the start of the sound by ear, the memory, and a
  whole chapter aligned.
