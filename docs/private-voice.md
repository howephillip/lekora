# Voice in private chats

Talk with an agent by voice in a private chat. The iPhone turns speech into text and text into speech itself; the Hermes computer only ever gets text, as a typed private message. Code: `app/Lekora/Views/Private/PrivateVoice.swift`. Plan: `designs/next/private-room-plan.md` (replaces its "voice off").

**Status (2026-12-28):** in the private chat screen; not tried on a phone.

## What you can do
- **Dictate:** speak, see the words, tap **Done**. They go into the message box for you to check and send. **Cancel** throws them away.
- **Talk:** hands-free. You talk, pause, it sends; the reply is read aloud; it listens again. **Send Now** ends your turn at once, **Skip** stops the reading, **End** finishes.
- **Listen:** under a reply, reads that one aloud.

You can't interrupt by talking over a reply (tap **Skip**). The microphone's sound is ignored while a reply is read.

## Rules
- **Nothing to the computer's voice tools:** no voice notes, transcription or cloud voices. No audio file is written, on the phone either.
- **Recognition is on the iPhone or not at all.** Without it, Talk and Dictate say they aren't available; a recording is never sent instead.
- **Only Apple's voices** read a private reply. The agent's chosen voice and speed are used when it's an Apple one.
- **Lock stops it at once** and drops what wasn't sent: the iPhone locking, leaving Lekora, Private locking, or losing the connection.
- A phone call, Siri, the app switcher, headphones taken out or a car connecting also stop it. Words not yet sent go to the message box.
- While it's on, the screen doesn't lock by itself. So it ends itself: 90 s with nothing said (Talk), 45 s without a new word or 5 minutes (Dictate, which keeps the words), 5 minutes without a reply.
- Never alongside a call. While it's on, voice notes and other chats' replies stay quiet.
- It logs nothing you say.

## Apple's on-device speech (checked 2026-12-28)
- Recognition uses `SpeechAnalyzer` with `SpeechTranscriber`, or `DictationTranscriber` where that isn't available. Apple: "`SpeechAnalyzer` transcriber modules don't send audio data of the user's voice to Apple's servers." ([Asking permission to use speech recognition](https://developer.apple.com/documentation/speech/asking-permission-to-use-speech-recognition)). The older `SFSpeechRecognizer`, which can use Apple's servers, isn't used.
- The first time for a language, the iPhone may download Apple's speech model ([AssetInventory](https://developer.apple.com/documentation/speech/assetinventory)). That needs a connection; no voice goes up.
- Reading aloud uses `AVSpeechSynthesizer`. Apple: "Speech generation occurs on device and isn't sent to a server for processing." ([Speech synthesis](https://developer.apple.com/documentation/avfoundation/speech-synthesis))
- The words themselves still go to the agent and its AI model company, as typed ones do. The keyboard's own microphone button is Apple's dictation, not this, and isn't covered by these rules.

## Permissions
No new keys and no new system question: `NSMicrophoneUsageDescription` and `NSSpeechRecognitionUsageDescription` are already there (`SpeechAnalyzer` doesn't ask the speech-recognition question). Their wording only mentions voice notes and hands-free; suggested, in `project.yml` and `Info.plist`:
- `NSMicrophoneUsageDescription`: "Lekora uses the microphone to record voice notes and to let you talk with your agents."
- `NSSpeechRecognitionUsageDescription`: "Lekora turns what you say into text on this iPhone, when you talk with or dictate to your agents."

## For the private chat screen
```swift
@StateObject private var voice = PrivateVoice()

voice.send = { text in ... }        // private.send; false if it didn't go
voice.onText = { text in ... }      // add to the message box (memory only)
voice.settings = agentVoiceSettings

PrivateVoiceBar(voice: voice)                                  // above the message box
PrivateListenButton(voice: voice, id: message.id, text: message.text)

voice.replyArrived(id:text:)        // each finished agent reply as it arrives, never history
voice.replyFailed()                 // the turn failed or was stopped
voice.lock()                        // private.locked, the Lock button, or the connection dropping
```
- Keep `PrivateVoiceBar` on screen the whole time: it ends voice when it leaves the screen.
- `lock()` must come from the screen. The iPhone locking and leaving Lekora are handled by `PrivateVoice` itself.
- `send` must go the private way only. A private message must never use `sendMessage` or a voice note.

## Only a real phone can show
- The words are right in the owner's voice and room, and Talk notices the end of a sentence at the right moment.
- A reply is really read aloud from start to finish, then it listens again. (The simulator's voice hung in testing, so this is unproven.)
- A reply read aloud isn't picked up as your next words, on the speaker and on AirPods.
- Starting with AirPods in doesn't stop itself at once.
- With the phone in airplane mode after the first use, recognition and reading still work (proof both are on the phone).
- The side button, leaving Lekora, a phone call and taking out an AirPod each stop it at once.
- The volume and the voice sound right. **It reads out loud even with the ringer switch on silent** (you asked for it, but others nearby hear it).
- A car that connects while it's reading stops it.
