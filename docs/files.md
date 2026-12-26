# Files both ways (Phase 3)

Send photos and files to an agent, and get files back, in any chat. Owner's decisions (2026-11-10): files are kept forever like chats, with the space used shown on the instance's page; 100 MB per file; voice notes wait for Phase 4 (Voice).

## What you see
- **Sending:** a **+** button next to the message box: **Photo Library** (up to 10), **Take Photo**, **Choose Files**. Attachments show as small previews above the message box (tap × to remove); add text or not, then send. The message shows in the chat at once with its progress, and goes to the agent it was sent to even when you open another chat; the phone keeps its copy until the instance has it, and a failed one offers Try Again (`message-delivery.md`).
- **In the chat:** photos as pictures in the bubble; everything else as a file row (icon, name, size). Tap any of them to open it: photos, PDFs, Office files, audio and video in the iPhone's preview (share or save from there), 3D models, code, text and web pages in Lekora's own viewer (`file-viewer.md`).
- **Instance page** (Hermes Instances → an instance): "Files: 1.2 GB · 340 files".

## Limits
- 100 MB per file, 10 files per message, both directions. Bigger files are refused with a plain message.

## Where files live (rule 3)
- On each Hermes instance, in the plugin's own folder `<Hermes>/lekora-files/<agent>/<file id>/<name>`, recorded in the plugin's database with `instance_id` and `profile_id` (rule 6). Kept forever; deleting an agent deletes its files with its chats.
- Hermes' own media cache (cleared after 24 h) only gets a copy for the agent to read.
- The phone keeps the files you sent and opened (iOS doesn't clear them; they stay out of iCloud backups). Forgetting an instance deletes this phone's copies of its files, and only those; they stay on the instance and are fetched again if you pair it again.

## How it works
- **Transfers** use the existing encrypted connection, in 384 KB pieces (`file.upload.*`, `file.read`; protocol §11). An interrupted upload starts again; unfinished uploads are cleaned up after a day.
- **You → agent:** `chat.send` carries the file ids. The plugin copies each file into Hermes' media cache with Hermes' own `cache_media_bytes` and hands Hermes a normal message with `media_urls` / `media_types`, exactly as Telegram does. Hermes then does what it always does: images to vision (or a description first), small text files (≤100 KB) included in the message, other documents saved for the agent to open.
- **Photos for agents** (2026-12-25; `plugin/lekora/photos.py`): a photo over 200 KB goes to the agent as a small copy: a JPEG of about 1280×960 (a long screenshot's short side stays at least 640), aiming for 200 KB, turned the right way up, without camera details such as where it was taken. The chat keeps your original. Why: Hermes sends a chat's newest pictures to the model again with every reply, and an 8 MB photo made each reply wait 31–51 s for its upload. Smaller photos, moving pictures and other files go as they are, and so does a picture Pillow (it comes with Hermes) can't read.
- **Agent → you**, two ways (both rule 7, no prompting):
  1. Hermes' own file sending (`MEDIA:` files from its image, speech and other tools): the adapter implements `send_image_file`, `send_document`, `send_video`, `send_voice` and `send_animation` / `send_image` for local files. Each path is checked with Hermes' own `validate_media_delivery_path` first.
  2. A real tool, **`lekora_send_file`** (`path`, optional `caption`), offered only in Lekora chats: the agent sends any file it made or found. Same path check and limits.
- Remote images (`https://…` links in a reply) stay links.

## Protocol
`protocol.md` §11.

## Tests
- **Plugin** (`tests/test_files.py`): upload in pieces, size and order checks, too large, wrong agent, reading back, chat.send with files (payload, dispatch, other phones), agent files published, usage, stale uploads cleaned, deleting an agent's files, the tool (outside Lekora, missing file, success). `tests/test_photos.py`: the agent's small copy (camera, iPhone HDR, see-through and long screenshots), what's left alone, and the original when no copy can be made.
- **App** (`FilesTests`): upload then send, progress, failure, too large refused locally, download and cache, file messages decode and survive the cache, usage.
- **Simulator** with the real plugin and a stand-in Hermes that echoes files back: photo, document, both directions, preview, instance storage line.

## Small fixes (2026-12-24)
- Easier to hit: × on an attachment, play, and the bar to jump in an audio file. An attachment's name stays inside its square at every text size.
- The message bar says "Message Juniper"; when that doesn't fit on one line (large text, a long name) it says "Message" instead of running under the mic.

## Audio files play in the chat (owner, 2026-11-19)
- An audio file from an agent (not a voice note) shows as a player: play/pause, a bar to tap to jump, its name and size. Formats the iPhone can't play (Ogg/Opus, WebM…) are converted to AAC on the Hermes machine when it has ffmpeg (as Hermes voice replies are); without ffmpeg it is sent as it is and can still be opened as a file. The agent's own file is never changed.
