# CueComm (macOS)

Real-time voice intelligence for live production: transcribe, translate, automate.

## Build & run
Needs only Xcode Command Line Tools (macOS 14+, macOS 15+ for translation).

    ./build.sh && open build/CueComm.app

Grant Microphone, Speech Recognition and Local Network access when asked.
Config and history live in `~/Library/Application Support/CueComm/`.

## Sessions across networks
Bonjour discovery only reaches the local subnet. A Mac hosting a session shows its address and port (default
47800) in the Session sheet. On any other Mac, type that address under "Join by IP address" and press Join:
the Mac asks the address which session it hosts, switches to that session and connects at once, so no session
name has to be typed. The address is kept and redialled every 5 s if the link drops, and is forgotten when you
leave the session. A Mac already in a session can add another address with "Add a Mac by address" if it is in
the same session. Both sides may dial each other; one connection is kept. Each Mac connects straight to every
other Mac (no relaying). Traffic is plain TCP, so use a VPN over the internet.

A listener answers a normal hello only when the session name matches. The join request (hello with
`join: true`) is the one exception: a hosting Mac replies with a `welcome` frame carrying its session name and
closes, so anyone who can reach the port can learn the session name, but nothing else.

Test hooks: `CUECOMM_SUPPORT_DIR` (separate config per copy), `CUECOMM_NO_DISCOVERY=1` (disable Bonjour),
`CUECOMM_DEMO=manual` (open the Session sheet scrolled to the address section), `CUECOMM_DEMO_INPUT="<device uid>|<input, 0-based>"` (demo channel on that input), `CUECOMM_JOIN=host:port`
(join by address at launch and print the result to stderr).

## Soundcards, Dante Virtual Soundcard and recognition quality
**Every input of the card is read directly through CoreAudio** (`HALReader.swift`, an IOProc on the device). Capture used
to go through AVAudioEngine, whose input node reports an output format with one or two channels whatever the card has (a
64-input Waves SoundGrid reports 64 on `inputFormat` and 1 on `outputFormat`). Only the first inputs ever arrived: version
1.0 listened to input 1 or 2 for a channel set to input 32, and version 1.1 listened to nothing. The editor's meters had the
same limit. Now channel numbers run across all of the device's streams (one stream of 64, 8 mono streams, 4 x 16 ...), Float32
and 16/32-bit integer streams are read, and the outputs of a duplex device (Dante Virtual Soundcard has 64 out as well) are
handed silence.

The channel's status line says what is wrong instead of staying "Listening": the microphone permission is off or waiting,
the card could not be opened, it is not delivering audio at all (Dante Virtual Soundcard not started, or no clock), it drops
buffers (raise the latency in the Dante Virtual Soundcard window), the input does not exist on the chosen card, the signal is
very quiet, or it clips. A card that goes away is reopened when it comes back.

**Recognition engine.** On macOS 26 and later, a language the newer engine knows (Norwegian and English among them) runs
on `SpeechAnalyzer` with `DictationTranscriber` (`AnalyzerStream.swift`), always on the Mac. The older `SFSpeechRecognizer`
cannot keep up with several channels: with four people speaking at once it wrote down fragments of each (60-80 % of the
words wrong; one channel alone was at about 7 %). The newer engine stayed at about 7 % with ten parallel streams. It is
still used on macOS 14 and 15 and for other languages, so **there, expect only one channel at a time to be reliable**.
A speech model that is not on the Mac yet is downloaded from Apple the first time its language is used.

A meter that moves says there is signal, not that the signal suits a speech recogniser. A console or Dante send can be
30 dB quieter than a microphone, an open mic carries room noise, and a card can change its sample rate. Each listening
channel is therefore conditioned before it reaches Apple's recogniser (`InputConditioner.swift`):

1. resampled to a fixed 16 kHz mono stream (never changes under the recogniser when the card changes rate),
2. high-passed at 100 Hz (rumble, hum),
3. gated: speech passes with a 0.5 s lead-in, the noise between speech is dropped (`Ignore noise between speech`),
4. levelled to a steady speech level with a soft limiter (`Even out the level`). With that switched off, a manual gain
   (-12 to +36 dB) applies instead; the two never stack.

The channel editor lists every input of the card with its own meter and shows the peak level of the selected input in dBFS
with a plain verdict (no signal, very quiet, good, clipping). Audio that arrives while the recogniser restarts after a pause
is kept (up to 3 s) and handed to the next task, and errors back off instead of looping.

Measurement and checks (`open -n -W --stdout out.txt CueComm.app --args ...`, because macOS ties the permissions to the app):
- `--haltest selftest`: the reader against hand-made buffer lists, every stream layout and sample format, meters, dropouts, overruns.
- `--haltest devices "Name A,Name B" 3`: opens real devices read-only for 3 s and reports inputs, rate, frames per input, dropouts.
- `--mocktest <folder>`: two simulated soundcards (64 inputs at 48 kHz, 32 inputs at 96 kHz) through the app's own
  listening logic: four voices at once, faulty patches, repatching, a card that stalls, drops audio, changes rate or goes
  away, listening off and on. Needs six clips. `--classic` runs it on the older recogniser.
- `--haltest lifecycle`: opens and closes real devices many times, and changes and removes a private aggregate device
  under a running capture.
- `--speechtest <folder> --locale nb-NO`: word error rate of speech clips (`c01.wav` + `c01.txt`) at several levels and noise levels
  (`--levels -20,-45,-60,-70 --snrs none,15 --noise-only --verbose`); `--e2e-only` runs the whole path from a 64-input buffer
  list with speech on input 32 through the reader, the conditioner and the recogniser in real time.
These run on a temporary support folder, never your setup.

## Source map
- `HALReader.swift` – reads every input of a CoreAudio device (IOProc), rings per channel, meters, dropout counting
- `AnalyzerStream.swift` – recognition on the newer engine (macOS 26), one per channel
- `Capture.swift` – per-channel conditioning, the older recogniser, status of each channel, editor meters
- `InputConditioner.swift` – resample, high-pass, speech gate, level control per channel
- `SpeechTest.swift`, `HALTest.swift`, `MockTest.swift` – the measurement and test harnesses
- `Store.swift` – state, automation engine, persistence, import/export
- `OSC.swift`, `MIDIManager.swift` – OSC (UDP) and CoreMIDI in/out, incl. a virtual "CueComm" MIDI port
- `NetworkSync.swift` – Bonjour/TCP sharing of channels and groups, plus dialling by address
- `TranslationHost.swift` – Apple Translation framework bridge
- `*View.swift`, `ChannelEditor.swift` – SwiftUI interface
