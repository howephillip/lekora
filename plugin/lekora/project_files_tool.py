"""``lekora_project_files``: an agent lists and reads the files and documents of the project its chat
is in (docs/projects.md, "Adding your own files"; docs/agent-command.md).

The same work runs for the plugin's tool and for the ``lekora project-files`` command. ``file`` is
only ever matched against the project's own list (a file's name or id, a document's title or id),
never used as a path, so nothing outside the current chat's project can be read this way. Text comes
back itself, a part at a time, so it works even when the agent's file tools can't see Lekora's
folder. Documents are the artifacts made in the project's chats, by any agent: they are read here,
and only their own agent can change them.
"""

from __future__ import annotations

import codecs
import json
import logging
import os
import unicodedata
from typing import Any, Optional

from .groups import CHAT_PREFIX
from .hermes_files import TEXT_EXTENSIONS
from .threads import agent_of, is_extra

log = logging.getLogger(__name__)

TOOL_NAME = "lekora_project_files"

# Bytes of a file (or characters of the list) per call: within what Hermes keeps of a terminal
# command's output, so the lekora command's answer isn't cut short.
PART = 30_000
# The most a part's text may take once written as JSON (quotes, new lines and control characters grow):
# Hermes keeps 50,000 characters of a command's output and drops the middle of anything longer.
WRITTEN = 45_000

TEXT_TYPES = {
    "application/json", "application/xml", "application/yaml", "application/x-yaml", "application/toml",
    "application/javascript", "application/x-javascript", "application/sql", "application/x-sh",
    "application/x-python-code", "application/csv", "application/x-ndjson",
}
MORE_TEXT_EXTENSIONS = {".svg", ".mmd", ".mermaid", ".jsonl", ".vue", ".lua", ".dart", ".scala", ".ps1", ".bat"}

SCHEMA = {
    "name": TOOL_NAME,
    "description": (
        "List and read the files and documents of the project this Lekora chat is in: files the user "
        "added or sent in its chats, and documents (artifacts) any agent made in them. Use it whenever "
        "the user mentions the project's files or documents. With no arguments: the list. With file (a "
        "name, title, file_id or artifact_id): the text (a long one in parts, with offset), or the path "
        "of a file that isn't text, to open with your own tools. This is how to read another agent's "
        "document (lekora_read_artifact only reads your own chat's); you can't change another agent's."),
    "parameters": {
        "type": "object",
        "properties": {
            "file": {"type": "string",
                     "description": "What to read: a name, title, file_id or artifact_id. Leave out to list."},
            "offset": {"type": "integer", "description": "Where to carry on: the next_offset of the last answer."},
        },
    },
}


def _ok(**data: Any) -> str:
    return json.dumps({"success": True, **data}, ensure_ascii=False)


def _no(error: str, **data: Any) -> str:
    return json.dumps({"success": False, "error": error, **data}, ensure_ascii=False)


def run_tool(args: dict, *, platform: str, chat_id: str, gateway: Any) -> str:
    """The tool call, in Hermes' tool thread (reading blocks, so it stays off the event loop)."""
    if platform != "lekora" or not chat_id:
        return _no(f"{TOOL_NAME} only works in Lekora chats")
    if gateway is None:
        return _no("Lekora isn't running")
    return project_files(args, chat_id, getattr(gateway, "projects", None))


def project_files(args: dict, chat_id: str, projects: Any) -> str:
    """The list, or one file, of the project that the chat ``chat_id`` (its key) is in. Blocks."""
    # A group member's chat is "g.<group>.<agent>": groups are in no project, and the agent's own
    # chat's project must not show there.
    if chat_id.startswith(CHAT_PREFIX) and not is_extra(chat_id):  # (an agent may be called "g")
        return _no("Group chats aren't in projects, so there are no project files here")
    if projects is None:
        return _no("Projects aren't available on this Lekora")
    try:
        offset = int(args.get("offset") or 0)
    except (TypeError, ValueError, OverflowError):
        offset = -1
    if offset < 0:
        return _no("offset must be a whole number, 0 or more")
    try:
        got = projects.chat_files(chat_id)
    except Exception as exc:
        log.warning("Lekora: couldn't get the project files for %s", chat_id, exc_info=True)
        return _no(f"Couldn't get the project's files: {getattr(exc, 'reason', None) or exc}")
    if got is None:
        return _no("This chat isn't in a project, so there are no project files to read")
    project = got["project"]
    # (id, name, is it a document, the record), files first: the list's order.
    items = ([(f["file_id"], f["name"], False, f) for f in got.get("files") or []]
             + [(d["artifact_id"], d.get("title") or "Untitled", True, d) for d in got.get("documents") or []])
    wanted = str(args.get("file") or "").strip()
    if not wanted:
        return _list(project, items, chat_id, offset)
    matches = _find(items, wanted)
    if not matches:
        names = ", ".join(name for _, name, _, _ in items[:30])
        return _no(f"The project \"{project}\" has no file or document called \"{wanted}\". "
                   + (f"It has: {names}" if names else "It has none yet."))
    if len(matches) > 1:
        return _no(f"More than one is called \"{wanted}\"; ask again with the file_id or artifact_id",
                   matches=[_entry(item, chat_id) for item in matches[:30]])
    _, _, is_document, record = matches[0]
    if is_document:
        return _read_document(project, record, chat_id, projects, offset)
    return _read(project, record, offset)


def _find(items: list[tuple], wanted: str) -> list[tuple]:
    """By id, else by exact name, else by name whatever its capitals (and however its accents are
    stored: names from a phone can carry them apart from their letters)."""
    def plain(name: str) -> str:
        return unicodedata.normalize("NFC", name).casefold()

    for same in (lambda i: i[0] == wanted,
                 lambda i: i[1] == wanted,
                 lambda i: plain(i[1]) == plain(wanted),
                 # A long name as the project note gives it: cut short, ending in "…".
                 lambda i: wanted.endswith("…") and plain(i[1]).startswith(plain(wanted[:-1].rstrip()))):
        found = [i for i in items if same(i)]
        if found:
            return found
    return []


def _entry(item: tuple, chat_id: str) -> dict:
    id_, name, is_document, record = item
    if is_document:
        return {"title": name, "artifact_id": id_, "kind": record.get("kind"), "by": record.get("profile_id"),
                "yours": record.get("profile_id") == agent_of(chat_id)}
    return {"name": name, "file_id": id_, "size": record.get("size"), "mime": record.get("mime"),
            "from": "added by the user" if record.get("added") else "sent in a chat", "path": record.get("path")}


def _list(project: str, items: list[tuple], chat_id: str, offset: int) -> str:
    if not items:
        return _ok(project=project, files=[], documents=[], message="The project has no files or documents yet")
    files: list[dict] = []
    documents: list[dict] = []
    used, end = 0, offset
    for item in items[offset:]:
        entry = _entry(item, chat_id)
        used += len(json.dumps(entry, ensure_ascii=False))
        if end > offset and used > PART:
            break
        (documents if item[2] else files).append(entry)
        end += 1
    more = {"next_offset": end, "message": f"There are more: ask again with offset {end}"} if end < len(items) else {
        "message": "To read one, ask again with file set to its file_id or artifact_id"}
    return _ok(project=project, total=len(items), files=files, documents=documents, **more)


def _is_text(name: str, mime: str) -> bool:
    mime = (mime or "").split(";")[0].strip().lower()
    ext = os.path.splitext(name.lower())[1]
    return (mime.startswith("text/") or mime in TEXT_TYPES or mime.endswith(("+json", "+xml"))
            or ext in TEXT_EXTENSIONS or ext in MORE_TEXT_EXTENSIONS)


def _boundary(data: bytes, cut: int) -> int:
    """``cut``, moved back where it would split a character."""
    lowest = cut - 3
    while lowest < cut < len(data) and data[cut] & 0xC0 == 0x80:
        cut -= 1
    return cut


def _part(data: bytes, offset: int, size: int) -> dict:
    """One part of a text: ``data`` is its bytes from ``offset``, up to PART + 1 of them."""
    start = len(codecs.BOM_UTF8) if offset == 0 and data.startswith(codecs.BOM_UTF8) else 0
    cut = _boundary(data, min(len(data), PART))
    while True:
        content = data[start:cut].decode("utf-8", errors="replace")
        written = len(json.dumps(content, ensure_ascii=False))
        if written <= WRITTEN:
            break
        cut = _boundary(data, start + (cut - start) * WRITTEN // written)
    part = {"offset": offset, "size": size, "content": content}
    if offset + cut < size:
        part["next_offset"] = offset + cut
        part["message"] = f"There's more: ask again with offset {offset + cut}"
    return part


def _past_end(name: str, offset: int, size: int) -> str:
    return _no(f"offset {offset} is past the end of \"{name}\" ({size} bytes)")


def _read_document(project: str, d: dict, chat_id: str, projects: Any, offset: int) -> str:
    try:
        got = projects.chat_document(chat_id, d["artifact_id"])
    except Exception as exc:
        log.warning("Lekora: couldn't read a project document for %s", chat_id, exc_info=True)
        return _no(f"Couldn't read that document: {getattr(exc, 'reason', None) or exc}")
    if got is None:
        return _no(f"\"{d.get('title') or 'That document'}\" isn't in this chat's project any more")
    raw = str(got.get("content") or "").encode("utf-8", errors="replace")
    if offset and offset >= len(raw):
        return _past_end(got["title"], offset, len(raw))
    out = {"project": project, "title": got["title"], "artifact_id": d["artifact_id"], "kind": got.get("kind"),
           "version": got.get("version"), "by": d.get("profile_id"), "yours": d.get("profile_id") == agent_of(chat_id),
           **_part(raw[offset:offset + PART + 1], offset, len(raw))}
    if not out["yours"]:
        note = "Another agent made this document: you can read it but not change it"
        out["message"] = f"{note}. {out['message']}" if "message" in out else note
    return _ok(**out)


def _read(project: str, f: dict, offset: int) -> str:
    name, path = f["name"], str(f.get("path") or "")
    about = {"project": project, "name": name, "file_id": f["file_id"], "path": path}
    if not path or not os.path.isfile(path):
        return _no(f"\"{name}\" is listed, but the file isn't on this machine any more")
    other = {**about, "mime": f.get("mime"), "size": f.get("size"),
             "message": "This isn't a text file. Open it at path with your own tools."}
    if not _is_text(name, str(f.get("mime") or "")):
        return _ok(**other)
    try:
        with open(path, "rb") as handle:
            size = os.fstat(handle.fileno()).st_size
            if offset and offset >= size:
                return _past_end(name, offset, size)
            handle.seek(offset)
            data = handle.read(PART + 1)
    except OSError as exc:
        return _no(f"Couldn't read \"{name}\": {exc.strerror or exc}. Its path is {path}")
    if b"\0" in data:   # named like text, but it isn't (or it's UTF-16)
        return _ok(**other)
    return _ok(**about, **_part(data, offset, size))
