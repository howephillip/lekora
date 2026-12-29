# Voice in private chats

The same voice controls as a normal chat, in the same places. The iPhone turns speech into text and text into speech itself; the Hermes computer only ever gets text, as a typed private message. Code: `app/Lekora/Views/Private/PrivateVoice.swift`. Plan: `designs/next/private-room-plan.md` (replaces its "voice off").

**Status (2026-12-29):** matched to the normal chat after the owner's first try; tried in the simulator with a stand-in microphone. Keeping a memo's recording with its chat (the owner's second try) isn't checked on a phone yet.

## What you can do
- **Voice memo:** hold the waveform button. The normal recording bar, then the normal review bar: play it, add more, throw it away or send. It stays a voice note, as in a normal chat: it plays back after leaving or locking, and on another iPhone with your key. The agent gets only the **words** (long press: Copy Transcript).
- **Voice replies:** the speaker button. Tap for on or off, hold for the menu. New replies are read aloud by the iPhone. Off for a new chat, set per chat, forgotten when Lekora is fully closed.
- **Call:** the phone button opens the normal call screen. You talk, pause, it sends; the reply is read; it listens again. **Send Now** ends your turn at once, **Skip** stops the reading, **Mute**, **End**.
- **Listen:** under a reply, reads that one aloud.

## What differs from a normal chat, and why
- **No Personality Voice or agent's cloud voice, and replies aren't sent as voice notes:** those are made on the computer or by an outside service, which would get the private words.
- **No live-voice engines, call model or talking over a reply** (tap **Skip**): a call uses only the iPhone's speech. The microphone is ignored while a reply is read.
- **A memo with no words the iPhone can make out isn't kept,** since words are all the agent is sent.

## Rules
- **Nothing to the computer's voice tools, or the AI model:** no voice notes, transcription or cloud voices. No plain audio file is written on either machine; the phone holds a memo's sound in memory.
- **A memo's recording is kept with its chat,** sealed in the private store like every private file. It isn't one of the chat's or project's files: no list or file card shows it, no agent or agent's tool can list or open it, and it's erased with its chat or project. The longest (10 minutes) is under 50 MB, the most a private file can be.
- **An older Hermes plugin** is sent only the words; the sound then plays on this iPhone until Private locks.
- **Recognition is on the iPhone or not at all.** Without it, a call and a memo say they aren't available; a recording is never sent instead.
- **Only Apple's voices** read a private reply. The agent's chosen voice and speed are used when it's an Apple one.
- **Lock stops it at once** and drops what wasn't sent: the iPhone locking, leaving Lekora, Private locking, or losing the connection. Coming back asks for the PIN and returns to the same screen.
- A phone call, Siri, the app switcher, Control Center, headphones taken out or a car connecting also stop it. A memo keeps what it had; a call's unsent words go to the message box.
- While it's on, the screen doesn't lock by itself. So it ends itself: 90 s with nothing said (call), 10 minutes (memo), 5 minutes without a reply.
- Never alongside another call. While it's on, voice notes and other chats' replies stay quiet.
- It logs nothing you say.

## Apple's on-device speech (checked 2026-12-28)
- Recognition uses `SpeechAnalyzer` with `SpeechTranscriber`, or `DictationTranscriber` where that isn't available. Apple: "`SpeechAnalyzer` transcriber modules don't send audio data of the user's voice to Apple's servers." ([Asking permission to use speech recognition](https://developer.apple.com/documentation/speech/asking-permission-to-use-speech-recognition)). The older `SFSpeechRecognizer`, which can use Apple's servers, isn't used.
- The first time for a language, the iPhone may download Apple's speech model ([AssetInventory](https://developer.apple.com/documentation/speech/assetinventory)). That needs a connection; no voice goes up.
- Reading aloud uses `AVSpeechSynthesizer`. Apple: "Speech generation occurs on device and isn't sent to a server for processing." ([Speech synthesis](https://developer.apple.com/documentation/avfoundation/speech-synthesis))
- The words themselves still go to the agent and its AI model company, as typed ones do. The keyboard's own microphone button is Apple's dictation, not this, and isn't covered by these rules.

## Permissions
No new keys and no new system question: `NSMicrophoneUsageDescription` and `NSSpeechRecognitionUsageDescription` are already there (`SpeechAnalyzer` doesn't ask the speech-recognition question). Their wording only mentions voice notes and hands-free; suggested, in `project.yml` and `Info.plist`:
- `NSMicrophoneUsageDescription`: "Lekora uses the microphone to record voice notes and to let you talk with your agents."
- `NSSpeechRecognitionUsageDescription`: "Lekora turns what you say into text on this iPhone, when you talk with your agents or record for them."

## For the screen
- `PrivateVoice` is owned by the chat screen: `send` (false if it didn't go), `onText` (into the message box), `settings`.
- `record()` / `takeMemo()` / `discardMemo()`, `converse()` in `PrivateCallView`, `speakReply` for voice replies, `replyArrived` for each finished reply (never history), `replyFailed()`, `lock()`.
- `PrivateVoiceNotice` shows why voice stopped. The screen must call `leave()` when it goes (not when its call screen covers it).
- `send` must go the private way only. A private message must never use `sendMessage` or a voice note.

## Only a real phone can show
- The words are right in the owner's voice and room, and a call notices the end of a sentence at the right moment.
- A memo sounds right when played back.
- A reply is really read aloud from start to finish, then a call listens again. (The simulator's voice hung in testing, so this is unproven.)
- A reply read aloud isn't picked up as your next words, on the speaker and on AirPods.
- With the phone in airplane mode after the first use, recognition and reading still work (proof both are on the phone).
- The side button, leaving Lekora, a phone call and taking out an AirPod each stop it at once.
- **It reads out loud even with the ringer switch on silent** (others nearby hear it).
- A car that connects while it's reading stops it.

## Web pages an agent makes
Opened inside Private (`PrivateFileViewer.swift`), so a small app works. It has no network: every load, link, popup and connection is refused, nothing it stores outlives the view, and it can't copy or share. A page that needs code from the internet won't work. Behind the page's rules is a second stop, a dead-end proxy on the iPhone, so something the rules missed still wouldn't reach the internet.
