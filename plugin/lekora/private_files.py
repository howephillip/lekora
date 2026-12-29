"""A private chat's file tools (docs/private.md, "Files the agent makes").

The same names as in a normal chat, so agents use them as they always do, but everything goes into the sealed
private history and nowhere else: no path is ever read, nothing is written in the clear, and no Lekora or
Hermes store, cache or log hears of it. The room runs these itself (``private_room._dispatch_guard``), so the
normal tools of the same names are never reached from a private chat, and every agent has them.

What a reply can see and make is its ``Shelf``. A made file is kept with its chat, marked ``made_by`` the agent,
and attached to the reply. Only text can be made: nothing runs here that could produce anything else.
"""

from __future__ import annotations

import contextlib
import contextvars
import functools
import json
import os
from typing import Any, Callable, Optional

from . import private_room
from .artifacts import CODE_LANGUAGES, FILE_KINDS, KINDS, ArtifactError, _content, _kind, _title, apply_edits
from .files import safe_name
from .private_history import PrivateHistory, PrivateHistoryError
from .project_files_tool import PART, _find, _part

__all__ = ["Shelf", "SCHEMAS", "MAX_FILE_BYTES", "MAX_FILES_PER_MESSAGE", "shelving", "add_to_room"]

MAX_FILE_BYTES = 50 * 1024 * 1024        # as for the user's private uploads
MAX_FILES_PER_MESSAGE = 10
TOOLSET = "lekora-private"               # the room's own: not a Hermes toolset
_ENDINGS = {"html": ".html", "markdown": ".md", "svg": ".svg", "text": ".txt", "mermaid": ".mmd", "react": ".jsx"}
# Everything made here is text. Guessing from the ending would call a ".ts" program a video.
_MIMES = {".html": "text/html", ".htm": "text/html", ".md": "text/markdown", ".markdown": "text/markdown",
          ".svg": "image/svg+xml", ".csv": "text/csv", ".json": "application/json", ".css": "text/css"}
_NOT_TEXT = frozenset((".pdf .doc .docx .xls .xlsx .ppt .pptx .pages .numbers .key .zip .gz .tar .png .jpg .jpeg "
                       ".gif .webp .heic .bmp .mp3 .m4a .wav .mp4 .mov .exe .app .dmg .ipa .apk").split())
NO_PATHS = ("Private chats can't read files from this computer, so there is no path to give. Give the file's name "
            "and its whole content.")


class FileToolError(Exception):
    def __init__(self, reason: str) -> None:
        super().__init__(reason)
        self.reason = reason


class Shelf:
    """The files one private reply (or job run) can see and make.

    ``records()``: this chat's and its project's files, as the history keeps them (``orphaned``: made by an agent
    since deleted). ``read(record) -> bytes``. ``alive()``: False once the chat is being erased. ``wrote(chat_id)``:
    something in that holder changed. ``held``: the list ``records`` reads from, for a job (which can't read the
    store while phones are locked), kept up to date here."""

    def __init__(self, history: PrivateHistory, chat_id: str, agent: str, *, records: Callable[[], list],
                 read: Callable[[dict], bytes], alive: Callable[[], bool] = lambda: True,
                 wrote: Callable[[str], Any] = lambda holder: None, held: Optional[list] = None) -> None:
        self.history, self.chat_id, self.agent = history, chat_id, agent
        self.records, self.read = records, read
        self._alive, self._wrote, self._held = alive, wrote, held
        self.made: dict[str, dict] = {}       # {file_id: record}: what gets attached to the reply, in order
        self._new: list[str] = []             # created here (not changed): gone again if the work is thrown away

    def attach(self, record: dict) -> None:
        if record["file_id"] not in self.made and len(self.made) >= MAX_FILES_PER_MESSAGE:
            raise FileToolError(f"A reply can have {MAX_FILES_PER_MESSAGE} files at most.")
        self.made[record["file_id"]] = record

    def save(self, name: str, content: str, over: Optional[dict] = None) -> dict:
        """A new file in this chat, or new content for ``over`` under the same id."""
        data = content.encode("utf-8", "replace")
        if len(data) > MAX_FILE_BYTES:
            raise FileToolError("Private files can be up to 50 MB.")
        if not self._alive():
            raise FileToolError("This private chat is being deleted.")
        name = safe_name(name)
        mime = _MIMES.get(os.path.splitext(name)[1].lower(), "text/plain")
        if (over is None or over["file_id"] not in self.made) and len(self.made) >= MAX_FILES_PER_MESSAGE:
            raise FileToolError(f"A reply can have {MAX_FILES_PER_MESSAGE} files at most.")
        if over is None:
            record = self.history.add_file(self.chat_id, self.agent, name, data, mime,
                                           info={"source": "agent", "made_by": self.agent})
            self._new.append(record["file_id"])
        else:
            record = self.history.replace_file(over, data, name=name, mime=mime)
        if self._held is not None:
            self._held[:] = [f for f in self._held if f["file_id"] != record["file_id"]] + [{**record, "data": data}]
        self.attach(record)
        self._wrote(record["chat_id"])
        return record

    def discard(self) -> None:
        """A deleted job's run saves nothing: what it created goes."""
        for file_id in self._new:
            with contextlib.suppress(PrivateHistoryError):
                self.history.delete_file(self.chat_id, file_id)
            self.made.pop(file_id, None)
            if self._held is not None:
                self._held[:] = [f for f in self._held if f["file_id"] != file_id]
        self._new.clear()


# ---- the tools ---------------------------------------------------------------------------------------

def _schema(name: str, description: str, required: tuple = (), /, **properties: dict) -> dict:
    return {"name": name, "description": description,
            "parameters": {"type": "object", "properties": properties, "required": list(required)}}


def _string(description: str, **more: Any) -> dict:
    return {"type": "string", "description": description, **more}


_OFFSET = {"type": "integer", "description": "Where to carry on: the next_offset of the last answer."}
_ID = _string("The file's id (pf_…), or its name.")

SCHEMAS = (
    _schema("lekora_send_file",
            "Send a file to the user in this private chat. Nothing on this computer can be read here, so give the "
            "file's name and its whole content as text (a web page, a small app as one HTML file, a document, code, "
            "CSV and the like), or file_id to send again a file of this chat or its project. It is attached to your "
            "reply and kept with this private chat.",
            name=_string("The file's name, with its ending, e.g. calculator.html."),
            content=_string("The file's complete text."),
            file_id=_string("Instead of name and content: an existing private file to send.")),
    _schema("lekora_create_artifact",
            "Make a file in this private chat: a web page or small app (html: one self-contained HTML file), a "
            "document (markdown), code (with its language), an SVG image, plain text, a diagram (mermaid) or a "
            "React component. It is attached to your reply for the user to open, and kept with this private chat. "
            "Use it for anything substantial the user will want to keep, instead of pasting it into your reply. "
            "Give the complete content.",
            ("title", "kind", "content"),
            title=_string("Short title, used as the file's name."),
            kind=_string("What it is.", enum=list(KINDS)),
            content=_string("The complete content (HTML, Markdown, code, SVG or text)."),
            language=_string("For code: the language, e.g. python, swift.")),
    _schema("lekora_edit_artifact",
            "Make specific changes to a file you made in this private chat or its project: replace lines (by "
            "number, as lekora_read_artifact gives them) or find and replace text. It keeps its id; the earlier "
            "content isn't kept.",
            ("artifact_id", "edits"),
            artifact_id=_ID,
            edits={"type": "array", "items": {"type": "object"},
                   "description": "Line edits {line_start, line_end, replacement} (replacement may be several "
                                  "lines, or empty to delete) and/or {find, replace, all?} text edits."}),
    _schema("lekora_update_artifact",
            "Rewrite a file you made in this private chat or its project. It keeps its id; the earlier content "
            "isn't kept. Read it first with lekora_read_artifact if you don't have it: the user may see it has "
            "changed. Give the complete new content.",
            ("artifact_id", "content"),
            artifact_id=_ID,
            content=_string("The complete new content."),
            title=_string("Optional: a new title.")),
    _schema("lekora_read_artifact",
            "Read a text file of this private chat or its project, by id or name (a long one in parts, with "
            "offset).",
            ("artifact_id",), artifact_id=_ID, offset=_OFFSET),
    _schema("lekora_list_artifacts",
            "List the files agents made in this private chat and its project (id, name, kind, whether you made "
            "it)."),
    _schema("lekora_project_files",
            "List and read the files of this private chat and its project: what the user added or sent in its "
            "chats and what agents made. With no arguments: the list. With file (a name or file_id): its text (a long one in parts, with "
            "offset).",
            file=_string("What to read: a name or file_id. Leave out to list."), offset=_OFFSET),
)


def _ok(**data: Any) -> str:
    return json.dumps({"success": True, **data}, ensure_ascii=False)


def _no(error: str, **data: Any) -> str:
    return json.dumps({"success": False, "error": error, **data}, ensure_ascii=False)


def _ending(record: dict) -> str:
    return os.path.splitext(record["name"])[1].lower()


def _file_kind(record: dict) -> str:
    ending = _ending(record)
    if ending == ".jsx":
        return "react"
    return FILE_KINDS.get(ending) or ("code" if ending in CODE_LANGUAGES else "text")


def _by_agent(record: dict) -> Optional[str]:
    return (record.get("info") or {}).get("made_by")


def _yours(shelf: Shelf, record: dict) -> bool:
    return _by_agent(record) == shelf.agent and not record.get("orphaned")


def _entry(shelf: Shelf, record: dict) -> dict:
    by = _by_agent(record)
    return {"file_id": record["file_id"], "name": record["name"], "size": record["size"],
            "from": f"made by {'you' if _yours(shelf, record) else by}" if by else "added by the user"}


def _wanted(shelf: Shelf, value: Any) -> dict:
    """The one file of this chat or its project that ``value`` (an id or a name) means."""
    wanted = str(value or "").strip()
    if not wanted:
        raise FileToolError("Which file? Give its id or name.")
    items = [(f["file_id"], f["name"], False, f) for f in shelf.records()]
    found = _find(items, wanted)
    if not found:
        names = ", ".join(name for _, name, _, _ in items[:30])
        raise FileToolError(f"There's no file called \"{wanted}\" here. "
                            + (f"There is: {names}" if names else "There are none yet."))
    if len(found) > 1:
        raise FileToolError(f"More than one is called \"{wanted}\"; ask again with the id: "
                            + ", ".join(i for i, _, _, _ in found[:10]))
    return found[0][3]


def _bytes_of(shelf: Shelf, record: dict) -> bytes:
    data = shelf.read(record)
    try:
        if b"\0" in data:
            raise ValueError
        data.decode("utf-8")
    except ValueError:
        raise FileToolError(f"\"{record['name']}\" isn't a text file, so it can't be opened here.") from None
    return data


def _mine(shelf: Shelf, value: Any) -> dict:
    record = _wanted(shelf, value)
    if not _yours(shelf, record):
        raise FileToolError("You can only change files you made. Make a new one instead.")
    return record


def _attached(record: dict, how: str) -> str:
    return _ok(message=f"{how} \"{record['name']}\". It's attached to your reply.", artifact_id=record["file_id"],
               file_id=record["file_id"], name=record["name"])


def _send(shelf: Shelf, args: dict) -> str:
    if args.get("path"):
        return _no(NO_PATHS)
    if args.get("file_id"):
        record = _wanted(shelf, args["file_id"])
        shelf.attach(record)
        return _attached(record, "Sent")
    name = str(args.get("name") or "").strip()
    if not name:
        return _no("Give the file's name (with its ending) and its whole content.")
    if os.path.splitext(name)[1].lower() in _NOT_TEXT:
        return _no("Only text files can be made in a private chat. A web page, document, table (CSV) or code works.")
    return _attached(shelf.save(name, _content(args.get("content"))), "Sent")


def _create(shelf: Shelf, args: dict) -> str:
    title, kind, content = _title(args.get("title")), _kind(args.get("kind")), _content(args.get("content"))
    ending = _ENDINGS.get(kind)
    if ending is None:
        language = str(args.get("language") or "").strip().lower()
        ending = next((e for e, name in CODE_LANGUAGES.items() if name == language), ".txt")
    stem = title[:-len(ending)] if title.lower().endswith(ending) else title
    name = safe_name(stem.replace("/", "-").replace("\\", "-") + ending)
    return _attached(shelf.save(name, content), "Made")


def _update(shelf: Shelf, args: dict) -> str:
    record = _mine(shelf, args.get("artifact_id"))
    name = record["name"]
    if args.get("title"):
        ending = os.path.splitext(name)[1]
        title = _title(args["title"]).replace("/", "-").replace("\\", "-")
        name = (title[:-len(ending)] if ending and title.lower().endswith(ending.lower()) else title) + ending
    return _attached(shelf.save(name, _content(args.get("content")), over=record), "Saved")


def _edit(shelf: Shelf, args: dict) -> str:
    record = _mine(shelf, args.get("artifact_id"))
    content = apply_edits(_bytes_of(shelf, record).decode("utf-8"), args.get("edits"))
    return _attached(shelf.save(record["name"], _content(content), over=record), "Saved")


def _offset(args: dict) -> int:
    try:
        offset = int(args.get("offset") or 0)
    except (TypeError, ValueError, OverflowError):
        offset = -1
    if offset < 0:
        raise FileToolError("offset must be a whole number, 0 or more")
    return offset


def _text(shelf: Shelf, record: dict, offset: int) -> str:
    data = _bytes_of(shelf, record)
    if offset and offset >= len(data):
        return _no(f"offset {offset} is past the end of \"{record['name']}\" ({len(data)} bytes)")
    return _ok(**{**_entry(shelf, record), **_part(data[offset:offset + PART + 1], offset, len(data))})


def _read(shelf: Shelf, args: dict) -> str:
    return _text(shelf, _wanted(shelf, args.get("artifact_id")), _offset(args))


def _list_made(shelf: Shelf, args: dict) -> str:
    made = sorted((f for f in shelf.records() if _by_agent(f)),
                  key=lambda f: f.get("updated_at") or f["created_at"], reverse=True)
    return _ok(artifacts=[{"artifact_id": f["file_id"], "title": f["name"], "kind": _file_kind(f),
                           "yours": _yours(shelf, f)} for f in made[:200]])


def _project_files(shelf: Shelf, args: dict) -> str:
    offset = _offset(args)
    if str(args.get("file") or "").strip():
        return _text(shelf, _wanted(shelf, args["file"]), offset)
    records = shelf.records()
    entries, used = [], 0
    for record in records[offset:]:
        entry = _entry(shelf, record)
        used += len(json.dumps(entry, ensure_ascii=False))
        if entries and used > PART:
            break
        entries.append(entry)
    end = offset + len(entries)
    more = {"next_offset": end, "message": f"There are more: ask again with offset {end}"} if end < len(records) else {}
    return _ok(total=len(records), files=entries, **more)


_WORK = {"lekora_send_file": _send, "lekora_create_artifact": _create, "lekora_edit_artifact": _edit,
         "lekora_update_artifact": _update, "lekora_read_artifact": _read, "lekora_list_artifacts": _list_made,
         "lekora_project_files": _project_files}


# ---- in the room -------------------------------------------------------------------------------------

_SHELF: contextvars.ContextVar[Optional[Shelf]] = contextvars.ContextVar("lekora_private_shelf", default=None)


@contextlib.contextmanager
def shelving(shelf: Optional[Shelf]):
    """Around one reply: where its file tools look and write. None: it has no file tools."""
    token = _SHELF.set(shelf)
    try:
        yield
    finally:
        _SHELF.reset(token)


def _run(name: str, args: Any) -> str:
    """One call of one of these tools. Never raises: an error's words could quote the chat."""
    shelf = _SHELF.get()
    if shelf is None:
        return _no("Files aren't available here.")
    try:
        return _WORK[name](shelf, args if isinstance(args, dict) else {})
    except (FileToolError, ArtifactError, PrivateHistoryError) as exc:
        return _no(exc.reason)
    except Exception as exc:
        return _no(f"That didn't work ({type(exc).__name__}).")


def _blocker() -> Optional[str]:
    return None if _SHELF.get() is not None else "there's nowhere private to keep files"


def add_to_room() -> None:
    for schema in SCHEMAS:
        private_room.register_tool(private_room.PrivateTool(
            schema["name"], TOOLSET, __name__,
            traces="a normal chat's tool keeps the file on disk and in Lekora's database",
            contained_by="the room runs its own instead, which writes only to the sealed private history",
            blocker=_blocker, schema=schema, run=functools.partial(_run, schema["name"])))
