# Voice (Phase 4)

Talk to your agents and hear them back. Three features, built and confirmed in this order: **voice notes**, **hearing replies**, **hands-free conversation**.

Owner's decisions (2026-11-11): spoken replies use iPhone voices by default (instant, sentence by sentence) with a per-agent option to use Hermes' own voice when a cloud voice is set up there; voice note transcripts show in small print under the voice bubble, like Messages; hands-free is built in this phase.

## 1. Voice notes
- **Recording** (as in Messages; owner's request 2026-11-11): a waveform button inside the message bar, on the right, while nothing is typed (typing turns it into Send). Hold it for half a second (a red ring fills, so a stray tap does nothing); recording starts with a haptic and you can let go and talk. The bar becomes a red live waveform with the time and a stop button. Stopping (light haptic) turns the bar, with a spring animation, into: **×** on the far left to throw it away; in the bar, play it back (drag the waveform to skip), **+ 0:07** records more onto the end, and Send. Up to 10 minutes. A recording that stops by itself (that limit, a phone call) is kept; leaving the chat stops it and keeps it for when you're back (while the app runs). A note that doesn't send stays in the chat with Try Again (`message-delivery.md`).
- **In the chat:** a voice bubble with play/pause, a waveform you can drag to skip around, and the length. Under it, in small print, what Hermes heard (its transcript), once it arrives.
- **How:** the recording (AAC in .m4a) is uploaded like any file (`docs/files.md`) and sent with `voice` details (length, waveform). The plugin hands it to Hermes as a **voice message** (`MessageType.VOICE`), so Hermes transcribes it with its own speech-to-text (by default a free local Whisper, set up by Hermes on first use; or whatever `stt.provider` is set to) and the agent answers the words. Hermes posts the transcript back (`🎙️ "…"`, its `stt.echo_transcripts` setting, on by default); the plugin attaches it to the voice message instead of showing it as a separate line.
- If Hermes can't transcribe it, the agent still gets the recording's location (Hermes' own behaviour) and no transcript shows.

## 2. Hearing replies
Owner's feedback (2026-11-11): Hermes' voice must work with any voice a user has set up in Hermes (built in, a command provider or a plugin one), not a fixed list; voice mode must deliver replies as voice notes in that native voice, streamed, with a quick switch in the chat. (2026-11-12): it must be seamless (never text first, then swapped), play reliably to the end, and offer a **personality voice**: the reply turned into an expressive voice script with the user's own instructions before it's spoken; personality voice notes are burnt orange.

- **Voice mode** (Chat Settings › Voice › **Voice Replies**: Off / To My Voice Notes / Always; **Voice Style**, in More Voice Options: Plain Voice / Personality Voice; and the **speaker button** at the top of the chat: tap = on/off, hold = choose Off / Plain Voice / Personality Voice; its "…" menu has the style too. Off is quiet at once, also for the rest of a reply being spoken, and on again goes back to how it was last on. Greyed out until the instance has said how the agent's voice is set, so nothing is saved over it):
  - **Decided at the start of each reply.** The plugin decides when the reply begins (first streamed words, or before saving a reply that wasn't streamed) and tells the phones at once (`voice.reply`); the saved message carries `voicing`. The phone shows a voice note from the first word (spinner and shimmering waveform until the first audio, the text filling in underneath), never a text bubble.
  - **Voice:** finished sentences (very short ones joined to the next) are spoken with Hermes' `text_to_speech` in the agent's own voice and sent as they're made (`voice.segment`); the phone fetches and plays them strictly in order, each once, to the end of the reply. When it's saved and spoken, the parts are attached (`spoken`) and it stays a voice note (play, drag to skip, real waveform and length) with its text as the transcript.
  - **Personality Voice:** the agent itself writes its reply the way it talks, and exactly that is spoken. Burnt-orange voice notes. Per agent, More Voice Options › **Voice Personality**:
    - **Who's speaking:** the agent as itself (its own Hermes persona); one of Hermes' **personalities** (catgirl, helpful, hype… whatever that agent's Hermes lists; described to the agent); or **My Own** (written in the app). Plus **Cadence**: Filler Words None / Some / Lots ("uh", "um", "like", "you know"), Pauses Few / Natural / Lots, Pace Calm / Natural / Lively; and built-in speech rules (contractions, varied sentences, the odd restart, numbers said out, delivery tags like `[laughs]` inline where the voice understands them; no Markdown).
    - **Priority:** a custom or Hermes personality comes first in the instruction and takes priority over the agent's usual tone, style and wording rules (its persona file, skills) for that chat, while its knowledge, memory, facts and tools stay as they are. Lekora filters nothing; the model or its provider may still hold some things back.
    - **How:** for each message you send while it's on, the plugin passes Hermes' own per-turn chat instruction (`MessageEvent.channel_prompt`: part of the agent's system prompt for that turn, not your message) saying the reply will be spoken and how to sound. AGENTS.md rule 7 exception, owner 2026-11-12.
    - **Why not a hidden rewrite:** the first version rewrote replies into speech with a second model call. On 2026-11-12 that rewrite made up a story (a bar incident) the agent had never said, and the agent couldn't follow up because it only knew its written reply. Now what you hear, what you read and what the agent remembers are the same, and there's no second call.
  - **Transcripts are compact:** two lines under the voice note with a chevron; tap to read it all (owner, 2026-11-12).
  - **Audio the iPhone can play:** Hermes voices can produce Ogg/Opus and other formats iPhone can't play. The plugin checks each file's real format and converts it with ffmpeg when the Hermes machine has it; if not, the reply shows as text with a plain explanation ("install ffmpeg or set the voice's output_format to mp3"), instead of a silent "playing" bubble. If the phone still can't play a file, the bubble says so.
  - Without a Hermes voice: the iPhone voice reads the reply aloud as it's written (and, once it starts, to the end); the reply stays text.
  - Turning it off keeps existing voice notes; the next replies come as text with the Listen button. "To My Voice Notes": only replies to a voice note you sent.
- **Listen:** the speaker under a text reply. iPhone voice by default (sentence by sentence; voice and speed per agent, every iPhone voice, Personal Voice), or **Listen With Hermes' Voice** per agent (all of Hermes' audio parts, in order).
- **Hermes' voice is offered** whenever Hermes can speak with that agent's settings (`check_tts_requirements` in the agent's profile, with its keys; checked at most once a minute per agent). A failed attempt is retried once and logged in Hermes' log.
- **Where settings live:** the plugin's store (`app_settings`, per agent), so every phone and a new phone get them (rule 3); other phones update straight away. Nothing is written to Hermes' config.

### The voice pages (2026-12-24, in Home's look)
Chat Settings keeps **Voice Replies**; everything else is one tap away in **More Voice Options**, per agent:
- **At the top:** whose voice you hear, big ("ElevenLabs", or "iPhone voice" when the agent has none in Hermes).
- **Voice Style** (only with a Hermes voice): Plain Voice or Personality Voice, with a tick on the chosen one. With Personality Voice, **Voice Personality** opens who's speaking (the agent's own, My Own, or one of Hermes' personalities as chips) and how it talks (Filler Words, Pauses, Pace as chips). Your own words are saved when you leave the text or the page, however you leave it. If that fails, they're still there when you go back.
- **Voice** isn't in here: it has its own row in Chat Settings, and only there (2026-12-24). With a Hermes voice that row opens the page **Voice** (it was called Direct Voice; §4). The name at the top is the voice you really hear, also when it comes from a service chosen there.
- **Listening to Text Replies:** Listen With Hermes' Voice (only with a Hermes voice). When it's off, or there's no Hermes voice: **iPhone Voice** (every voice, yours first, then the best; tap to choose and hear it) and **Speed**, saved once when the slider comes to rest, with Hear It.
- Changes are saved one after another, each only its own part. If one can't be saved, the page goes back to what's saved and says so. Not connected: what's saved shows, and the switches wait.
- The Voice page has a Save button that shows while something isn't saved. Going back then asks: **Save**, **Discard** or **Cancel**; swiping back or pulling the sheet down can't lose it either. If saving fails you stay on the page. The question only says that a key was typed, never the key. A key typed for one service is dropped when you switch to another.
- Tests: `VoiceOptionsTests` (in `HearingRepliesTests.swift`).

## 3. Hands-free conversation
Owner's choices (2026-11-12): full-screen like a call; talking over the agent interrupts it; keeps going with the screen locked (background audio). Plus: a choice of plain or personality voice on the call screen, and (for speed) the iPhone's own speech recognition instead of uploading a recording for Hermes to transcribe.

- **Start:** the phone (Call) button at the top of a chat.
- **The call screen** (new look, 2026-12-24; every state is in `live-calls.md`, "The call screen"): full screen, readable at arm's length.
  - The agent's name and its face, big, on its own colour. What surrounds the face shows the state: rings that swell with your voice while it listens, waves while it speaks.
  - What's happening, in big words: Listening, Thinking or Working, Speaking, You're Muted, Reconnecting…
  - An approval or question the agent waits on: its whole card, answered right there; the call goes on.
  - **Mute** and **End**, big and always on screen. Above them, smaller: **Engine** (your agent or a live voice), **Voice** (Plain or Personality, for an agent with a Hermes voice) and **Call Model**.
- **Your turn:** the app listens continuously (microphone with the iPhone's echo cancellation, so it doesn't hear the agent). It measures the room for the first two seconds, then notices talking (well above the background noise, which it keeps adapting to) and the end of it (about a second of quiet; one turn at most a minute).
- **Words, not loudness, decide.** The iPhone's on-device speech recognition (Apple's SpeechTranscriber, or the dictation recognizer on iPhones without it) transcribes as you talk; when your turn ends, the **words are sent straight to the agent** as a message (no upload, no waiting for Hermes' speech-to-text). A turn with no words (a cough, a door, background noise) is never sent. Talking over the agent stops it only once words are heard.
- Without on-device recognition (some older iPhones, the simulator): the recording is sent as a voice note for Hermes to transcribe, and only if it's long enough and mostly sound.
- **The agent's turn:** messages sent hands-free always get a spoken reply (`hands_free` on `chat.send`): the agent's Hermes voice, plain or personality (voice notes streamed as in §2), or the iPhone voice if it has none. When it's done, the app listens again. Everything stays in the chat as normal messages and voice notes.
- **Interrupting, only by you** (owner, 2026-11-13: "picking up random noises and interrupting"; the call log showed the agent's voice leaking back into the microphone at -30 to -46 dB, yours close to the phone at about -20 dB): while the agent talks, only sound louder than -30 dB can start a turn, and it stops the agent only once two recognised words aren't in what the agent is saying. A turn made while it talked that holds only its words (or one stray word) is dropped, not sent.
- **Only the call makes sound** (owner, 2026-11-13: a voice note playing when the call started went on under it): starting a call stops every other player and iPhone voice in the app, and none can start during the call (a note still loading when the call opened stays quiet).
- **A gap isn't the end** (owner, 2026-11-13: "the reply starts but can't keep going so the call defaults to the user's turn"): the agent's turn ends only when its reply is saved and all its sound has been heard; a pause while more is on its way (slow internet, the next sentence being made) keeps waiting, up to 20 s of nothing.
- **A Hermes voice turn:** words said in a call reach Hermes as a voice message (Hermes' `MessageType.VOICE`, text already recognised, no audio), as a voice note on any platform would. Hermes then treats the turn as a spoken one: it can run on the agent's voice-chat model (`auxiliary.voice_chat` in the agent's Hermes settings, e.g. a faster model) instead of its main one. Nothing is added to the message or the system prompt. (Checked: the owner's Lekora chats have no Hermes `/voice` mode, so Hermes doesn't also speak the reply itself.)
- **The agent knows it's a call** (owner, 2026-11-13, AGENTS.md rule 7 exception): with words said in a call, the plugin passes Hermes' per-turn chat instruction (`channel_prompt`, never the message) `CALL_NOTE` (`plugin/lekora/voice_replies.py`): it's a live voice call transcript; the reply is spoken, so short plain sentences; longer work goes to a background task (`delegate_task` with `background=true`, if the agent has the delegation tool) while it keeps talking, and the result is shared when it comes back; no guessing, no claiming success early. Modelled on Hermes' own note for its live voice conversations (`tools/voice_live.py`). Personality voice's instruction follows it when that's on. Nothing is added outside a call.
- **One voice at a time** (owner, 2026-11-13: "it layers the voice API and iPhone voice"): the plugin tells phones a reply is a voice reply before its first words appear, and in a call the iPhone voice is only used for an agent without a Hermes voice (or for a finished reply that never got one); if a voice arrives, any iPhone reading of that reply stops.
- **Background:** the app declares background audio, so the conversation goes on with the screen locked; iOS shows its microphone indicator. It stops when you tap End or leave the chat.
- **No transcript on the call screen** (owner, 2026-11-12): what was said lives in the chat history.
- **The vibe** (owner, 2026-11-12: "wish the user's laughter could be understood"): alongside the words, Apple's built-in sound recognition (SoundAnalysis, on the iPhone, free; no paid service such as Fish) listens for laughing, giggling, chuckling, sighs, gasps, crying, whispering, shouting, singing, humming, whistling and clapping. Each one heard with enough confidence is written into your words where it happened, e.g. "that's hilarious [laughs] okay so…", so the agent knows how it was said. Sounds go only with words (a laugh alone is never a turn, and never interrupts). Coughs and sneezes are left out. Second round (owner, 2026-11-13: sighs and whispers came through, laughs and shouts never did): laughing and shouting, which score much lower when mixed with talking, need less certainty (laughs 0.3, shouts 0.4; sighs 0.6, whispers 0.75). Each turn's timing line also lists the strongest sounds noticed and how sure the iPhone was, so the bars can be tuned from real calls. (Switching off the iPhone's call sound processing while you talk, and its volume levelling, was tried on 2026-11-13 and undone the same day: afterwards the call stopped recognising speech.)
- **Diagnostics:** during a call the phone sends short lines to the Hermes log (`Lekora phone call (<agent>)`, never your words): the microphone's format, whether on-device recognition started (or why not), every 10 s the loudest sound, the room's level and the bar for talking, and each turn's length and outcome (sent, no words, dropped). Message `voice.log` (`protocol.md` §15).
- **Speed** (owner, 2026-11-12: 5–10 s from speaking to the reply): every hands-free turn writes one line to the Hermes log (`Lekora hands-free timing`): waiting for quiet, recognition, the agent's first words, its first sentence, making the voice, sending it, the phone receiving and starting it, and the total from your last word to the first sound. Quicker already: the end of your turn after 0.9 s of quiet (was 1.2 s; the words tell a turn from noise); the reply's first sentence is spoken at once however short (later short ones still join the next); a small first voice part travels with its `voice.segment` so the phone plays it without fetching it.
- **What the first measurements showed** (owner's calls, 2026-11-12/13; from your last word to the first sound): at home 5.0–8.2 s = waiting for quiet 0.9 + recognition 0.15 + **the agent writing its first words 2.0–5.0** + **making the first sentence's voice 1.1–2.3** + getting it to the phone 0.1–0.2 + starting it 0.05. Away from home (over the internet) the trip between phone and instance added 0.7–1.4 s, once 9.6 s. Lekora's own steps are now a fraction of a second; the rest is the agent (Hermes and its model) and the voice service.
- **A photo in the chat slowed calls** (owner, 2026-12-25: "the latency on an agent call is really bad right now"): 33–53 s from the last word to the first sound, of which 31–51 s was Hermes uploading a 7.8 MB photo from that chat again with every reply. Agents now get a small copy of a photo (`files.md`, "Photos for agents").
- **Polished (owner, 2026-11-22: "rough around the edges and not fast")**:
  - **Speed: a call model per agent.** Words said in a call already reach Hermes as voice turns, which
    Hermes runs on the agent's `auxiliary.voice_chat` model when one is set.
    - The call screen's **Call Model** picks it: the main model, or an OpenRouter one. Quick picks are the
      eight cheapest flash/haiku/mini/fast/lite/instant models; any other, from the search or OpenRouter's
      whole list, asks first, with its price.
    - Only `auxiliary.voice_chat` in that agent's config.yaml changes, through Hermes' config writer,
      after a backup (rule 8 exception, like OpenRouter routing). Typed chats keep the main model.
    - The measured wait was the agent's first words: 4.5–13 s on the owner's calls (2026-11-20/21).
      Making the voice took about 0.5 s.
  - **No dead air.**
    - A soft two-note sound every 2.4 s while the agent works (after 0.7 s; made on the phone,
      quiet, stops the moment it answers).
    - The call screen shows what the agent is doing ("Working", and under it "Searching the web…"), and
      how long once it takes over 10 seconds.
  - **Short replies.** CALL_NOTE now asks for one to three short sentences, the headline first, and
    an offer to go on.
  - **Pause, then resume.** Talking over the agent **pauses** it. If the turn turns out not to be you
    (no words, its own voice, a stray word or "mm-hm"), it goes on where it was. Before, it stopped
    for good.
  - **Words meant for it.** While it talks, these pause it:
    - a stop word that isn't its own ("wait", "stop", "hold on", "hang on", "sorry", "actually"…), at once;
    - otherwise, two words that aren't its own and aren't acknowledgements ("yeah", "okay", "mm-hm",
      "right", "got it"…).
    Acknowledgements alone never interrupt.
  - **What you heard** (owner, 2026-11-22, and again 2026-12-25: "if I cut it off in the first 10%, I don't know what
    the other 90% was"). Each streamed part's last `voice.stream` carries its words (`text`). The phone counts what has
    actually played, up to the moment you cut in. Cutting in sends `heard` with the turn, covering all of the agent's
    messages of that turn; `""` when none of it was heard, and nothing when you heard it all.
    - The plugin finds that point in the reply (`plugin/lekora/heard.py`; when unsure, it counts less as heard, never
      more) and hands Hermes a note for that turn: "They heard it only up to «…». Everything you wrote after that, from
      «…» up to this message, was never spoken. The user does not know any of it. Never say or imply that you already
      told them… If it still matters, say it as new."
    - The note goes through Hermes' own notes for one turn (rule 7 call exception). Hermes keeps them with your message
      in the model's copy only and sends the same copy on every later turn, so the agent still knows ten turns on. Chat
      apps show your message as you said it, and the agent's whole reply. Until 2026-12-25 the note was part of the
      system prompt for one turn only: after that the agent saw its whole reply in its history and said "I already told
      you that".
    - Limits: it's gone once Hermes summarises that part of a long chat; a turn with a picture attached is told for that
      turn only (Hermes would show the note); on a Hermes without these notes, one turn as before.
    - Once you've cut in, the plugin stops making and sending the voice of that reply. A message that was still waiting
      to be spoken shows its text ("You talked over this before it was spoken.").
    - If you speak while a reply's first sound is still on its way, the phone doesn't know of it: then the plugin says
      what you heard (the messages of that turn it had sent all of).
    - Only what the agent has said by now counts as its own voice leaking back; words from further on in its reply are
      yours. A noise while it's thinking doesn't hold its reply back.
  - **The microphone comes back** after an incoming phone call or a change of headphones: iOS stops it, and the call
    checks a few times a second and starts it again. (Before, the agent talked on without hearing you.)
  - **Tests.** App:
    - `testOnlyWordsMeantForTheAgentInterruptIt`;
    - `testWhatWasHeardIsTrackedAndAPauseHoldsTheRest` (real audio playback);
    - `testTheThinkingSoundIsAShortQuietLoop`;
    - `testHeardTextTravelsOnlyWithCallTurns`;
    - `CallReplyTests` (what you know of the agent's messages, however they were spoken and in whatever order they came);
    - `CallVoiceTests` (when sound plays and waits, what counts as heard, Opus).

    Plugin:
    - `test_cutting_in_tells_the_agent_what_was_actually_heard`;
    - `test_a_call_model_changes_only_hermes_voice_chat_slot`;
    - `test_the_phone_sets_a_call_model`.

    Real Hermes (a copy of Bruce's settings): it reads the slot, and its voice-turn route picks the
    call model.
- Tests: `HandsFreeTests` (turns start and end on talking and quiet, coughs and blips aren't turns, noise raises the bar, noise that starts later stops counting, a long stretch of talking stays one turn); sounds woven in by time, once each, only meaningful ones; plugin `test_hands_free_replies_are_always_spoken`, `test_timings_are_logged_for_the_first_sound_and_the_phones_half`, first sentence at once and inline audio (`test_a_streamed_reply_is_a_voice_note_from_the_first_word`); app inline audio kept as a fetched file (`HearingRepliesTests`); simulator: the call screen, mute, style switch, end, 110 s of silence sends nothing, a spoken phrase (the Mac's voice) goes through and is answered.

## 4. Direct voice
Owner's choice (2026-11-13): to cut the wait for the voice (1–2.3 s for the first sentence, measured), Lekora talks to the voice service itself, "whether ElevenLabs, Fish, or another OpenAI compatible provider", and the sound streams to the phone while it's being made.

- **Where:** in the plugin, on the Hermes instance (keys never go to the phone). Per agent: the **Voice** row in Chat Settings (called Direct Voice until 2026-12-24), saved on the instance (Lekora's store; nothing in Hermes' settings changes).
- **Voice From:** **Automatic** (default): the agent's own Hermes voice through Hermes' own streaming voices (ElevenLabs, OpenAI-compatible, Gemini, xAI, plugin voices that stream), with Hermes' settings and keys; nothing to set up. When Hermes can't stream that voice (e.g. a custom voice script), replies are made a sentence at a time as before. **Fish Audio** (voice ID, model, speed), **ElevenLabs** (voice ID, model), **OpenAI-compatible** (server, model, voice): Lekora connects to that service with plain HTTPS, asking for streamed 16-bit mono PCM. **Sentence by Sentence** (it was called Off, which on a page named Voice read as no voice at all): as before.
- **Keys:** the one already in the agent's Hermes `.env` (Fish: `FISH_API_KEY`, `FISH_AUDIO_API_KEY` or `FISH_AUDIO`; `ELEVENLABS_API_KEY`; `OPENAI_API_KEY`), or one pasted in the app, kept on the instance and never sent back (the app only learns where the key comes from). "Forget Saved Key" asks first, then goes back to the instance's key.
- **Streaming:** each piece of the reply (the first sentence at once, then pieces of 40+ characters) is spoken by the service; its sound goes to the phones as `voice.stream` messages: the first after 0.1 s of audio, then every 0.3 s. A hands-free call plays them on its own audio player (not the microphone's engine: wiring it into the microphone's engine stopped calls recognising speech, 2026-11-13). Whatever of an earlier reply still arrives after you've spoken is not played. Each piece is also kept as a voice-note part (AAC with ffmpeg, else WAV) and sent as `voice.segment` as before, for the chat, replay and other phones; making that file no longer holds up the next piece, and during a call the phone doesn't fetch it.
- **Smooth over a slow connection** (owner, 2026-12-25: "it keeps stuttering… it stops, and then it'll continue and stop").
  - **Cause, measured:** the sound was sent uncompressed: 64 KB for every second of talking. The owner's Hermes machine could upload 47 KB/s that evening, with pauses of 1.2 to 2.2 s, and the phone began again after only 0.3 s in hand, so it broke off again and again. The voice service wasn't the cause: it makes speech three to four times faster than it's spoken.
  - **Small sound:** during a call the plugin sends Opus (`plugin/lekora/voice_codec.py`, with ffmpeg on the instance): about 7 KB for a second of talking. Without an ffmpeg that can make Opus, the sound goes uncompressed as before, and the Hermes log says so once.
  - **Only where it's needed:** the phone tells the plugin when a call is on (`call.state`), and the sound goes only to that phone. Once you've cut in, nothing more of the old reply is made or sent.
  - **When it plays** (`VoicePacing` in `StreamSpeaker.swift`): 1 s in hand before an unfinished sentence starts (a short sentence that's all there starts at once), so a pause falls between sentences and not inside a word; after a pause, 1 s in hand again; 2 s before the first sound once a call has had trouble. Nothing is kept back for good: a part that ended plays after 0.7 s without news.
  - **Checked:** `tools/call_link_check.py` plays 200 made-up replies over a modelled connection. On that evening's: silence 47.5% of the time before, 0.3% now; breaks inside a sentence 182 a minute before, 0.24 now; first sound 1.5 s before, 0.9 s now.
  - **In the log:** after each reply the call log says how much played, how often it broke off and how long it was silent.
- **If the service fails** before any sound (wrong key, no credit, unknown voice): that piece and the rest of the reply use the agent's Hermes voice the usual way; the reason goes to the Hermes log. **Hear a Sample** speaks a short line, so a wrong setting shows straight away (it costs a few seconds of speech).
- **Text:** Hermes' own clean-up before speaking (numbers, symbols); [tags] like [laughs] are kept for voices that act them (e.g. Fish drama-3).
- **Not Live 3:** Fish's Live 3 is a whole conversation model that would talk instead of the Hermes agent; it's being considered separately by the owner.
- Tests: plugin `test_voice_codec.py` (Opus made and read back, ffmpeg missing, failing or hanging), `test_heard.py` and `test_heard_hermes.py` (the note's words, and that a real Hermes keeps it in the model's copy only).
- Tests: plugin `test_direct_voice.py` (settings cleaned, each service asked for streamed PCM with its key and voice, whole samples only, keys from the instance or the app and never sent back, Automatic uses Hermes' streaming voice or the old way, a reply streamed as it's made and kept as a voice note, a service failure falls back, settings and a sample from the phone, real chunked HTTP against a local server, readable errors); app `HearingRepliesTests.testDirectVoiceSettingsSampleAndStream`; checked against the real Hermes on the owner's Pi: its Fish voice is a custom script Hermes can't stream, its Fish key is found, [tags] survive Hermes' clean-up.

## Protocol
`protocol.md` §12, §17.

## Tests (hearing replies)
- **Plugin** (`tests/test_voice_replies.py`): phones told a reply is a voice note before any audio and the saved reply marked so (streamed or not, with the id its parts arrive under); short sentences joined; every word spoken once, in order, and attached; personality rewrites before speaking with the visible text unchanged; audio iPhone can't play explained instead of sent; off / no voice means text; "to my voice notes" only after a voice note; speech trouble never stops a reply.
- **Plugin** (`tests/test_voice_settings.py`): settings checked and kept per agent (deleted with it), Hermes' voice offered only for cloud voices, speech made once per reply, the requests over the connection, other phones told.
- **App** (`HearingRepliesTests`): sentences spoken as they arrive (nothing twice, the rest at the end), Markdown and code cleaned, speeds, settings loaded/saved/followed from another phone, Hermes' speech fetched.

## Tests (voice notes)
- **Plugin:** a voice chat.send is stored with its details and handed to Hermes as a voice message; Hermes' transcript line is attached to the voice note it belongs to (of several sent within a minute, the oldest without one; every phone updated) instead of being shown; ordinary messages that start with 🎙️ but don't follow a voice note are left alone.
- **App:** sending a voice note (upload + details), the transcript arriving on the bubble, decoding and caching voice details, waveform from a recording.
- **Simulator** with the real plugin and a stand-in Hermes that echoes a transcript: record (simulator microphone), play, scrub, transcript under the bubble.
