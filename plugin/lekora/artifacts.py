"""Artifacts (spec: docs/artifacts.md): web pages, documents, code and images an agent makes for
the user, kept on the Hermes instance with every version.

Agents make and change them with real tools (AGENTS.md rule 7), offered only in Lekora chats:
``lekora_create_artifact``, ``lekora_update_artifact``, ``lekora_read_artifact`` and
``lekora_list_artifacts``. Each one made or changed shows in the chat as a card. The user can edit
one in the app (a new version, by "you"), go back to an earlier version, or ask the agent to
change it (their message carries which artifact it's about).
"""

from __future__ import annotations

import asyncio
import json
import uuid
from typing import Any, Awaitable, Callable, Optional

from .threads import agent_of, is_extra

PAGE_STATE_LIMIT = 1_000_000   # characters a page may keep between openings
KINDS = ("html", "markdown", "code", "svg", "text", "mermaid", "react")
KIND_NAMES = {"html": "web page", "markdown": "document", "code": "code", "svg": "image", "text": "text",
              "mermaid": "diagram", "react": "interactive component"}
# For a card's preview: the first lines of text kinds (pages and images are drawn on the phone).
EXCERPT_LINES = 14
EXCERPT_CHARS = 900
MAX_CONTENT = 2_000_000          # characters per version
MAX_TITLE = 120


class ArtifactError(Exception):
    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code = code
        self.reason = reason


def excerpt(kind: str, content: str) -> Optional[str]:
    """The start of a code, document or text artifact, for its card's preview."""
    if kind not in ("code", "markdown", "text") or not content:  # diagrams are drawn on the phone
        return None
    lines = content.replace("\r\n", "\n").split("\n")[:EXCERPT_LINES]
    return "\n".join(line[:160] for line in lines)[:EXCERPT_CHARS]


def card(row: dict, content: Optional[str] = None) -> dict:
    """What a chat card and a list row show."""
    data = {"artifact_id": row["artifact_id"], "title": row["title"], "kind": row["kind"], "version": row["version"]}
    if content is not None and (start := excerpt(row["kind"], content)):
        data["excerpt"] = start
    if row.get("language"):
        data["language"] = row["language"]
    if row.get("updated_at"):
        data["updated_at"] = row["updated_at"]
    return data


def _title(value: Any) -> str:
    title = " ".join(str(value or "").split())[:MAX_TITLE]
    if not title:
        raise ArtifactError("INVALID_ARTIFACT", "Give the artifact a title.")
    return title


def _content(value: Any) -> str:
    if not isinstance(value, str) or not value.strip():
        raise ArtifactError("INVALID_ARTIFACT", "The artifact needs content.")
    if len(value) > MAX_CONTENT:
        raise ArtifactError("ARTIFACT_TOO_LARGE", f"Artifacts can be up to {MAX_CONTENT // 1_000_000} million characters.")
    return value


def _kind(value: Any) -> str:
    kind = str(value or "").strip().lower()
    aliases = {"md": "markdown", "document": "markdown", "doc": "markdown", "page": "html", "web": "html",
               "image": "svg", "txt": "text", "plain": "text", "diagram": "mermaid", "jsx": "react", "component": "react",
               "tsx": "react"}
    kind = aliases.get(kind, kind)
    if kind not in KINDS:
        raise ArtifactError("INVALID_ARTIFACT", f"Kind must be one of: {', '.join(KINDS)}.")
    return kind


# A file an agent sends that an artifact can show: its kind (and language, for code), by extension.
FILE_KINDS = {".html": "html", ".htm": "html", ".svg": "svg", ".md": "markdown", ".markdown": "markdown",
              ".mmd": "mermaid", ".mermaid": "mermaid", ".txt": "text"}
CODE_LANGUAGES = {".py": "python", ".js": "javascript", ".mjs": "javascript", ".ts": "typescript",
                  ".jsx": "javascript", ".tsx": "typescript", ".swift": "swift", ".go": "go", ".rs": "rust",
                  ".java": "java", ".kt": "kotlin", ".c": "c", ".h": "c", ".cpp": "cpp", ".cc": "cpp",
                  ".hpp": "cpp", ".cs": "csharp", ".rb": "ruby", ".php": "php", ".sh": "bash", ".bash": "bash",
                  ".zsh": "bash", ".css": "css", ".scss": "scss", ".sql": "sql", ".json": "json",
                  ".yaml": "yaml", ".yml": "yaml", ".toml": "toml", ".xml": "xml", ".lua": "lua", ".r": "r",
                  ".dart": "dart", ".scala": "scala", ".pl": "perl", ".ex": "elixir", ".hs": "haskell"}


def from_file(path: Any, name: Optional[str] = None) -> Optional[dict]:
    """``{title, kind, language, content}`` when an artifact can show this file (a web page,
    document, diagram, code or text in UTF-8, up to the artifact size); else None (docs/artifacts.md)."""
    from pathlib import Path
    path = Path(path)
    shown = Path(name or path.name)
    suffix = shown.suffix.lower() or path.suffix.lower()
    kind = FILE_KINDS.get(suffix) or ("code" if suffix in CODE_LANGUAGES else None)
    if kind is None:
        return None
    try:
        if path.stat().st_size > MAX_CONTENT * 4:
            return None
        content = path.read_bytes().decode("utf-8")
    except (OSError, UnicodeDecodeError):
        return None
    if not content.strip() or len(content) > MAX_CONTENT or "\x00" in content:
        return None
    title = shown.stem.replace("_", " ").replace("-", " ").strip() or shown.name
    return {"title": title[:1].upper() + title[1:], "kind": kind,
            "language": CODE_LANGUAGES.get(suffix) if kind == "code" else None, "content": content}


def apply_edits(content: str, edits: Any) -> str:
    """Line and find-and-replace edits (lekora_edit_artifact; private chats use it too)."""
    if not isinstance(edits, list) or not edits:
        raise ArtifactError("INVALID_ARTIFACT", "Which edits? Give a list of line or find/replace edits.")
    lines = content.split("\n")
    line_edits, replaces = [], []
    for edit in edits:
        if not isinstance(edit, dict):
            raise ArtifactError("INVALID_ARTIFACT", "Each edit is an object.")
        if "find" in edit:
            replaces.append(edit)
        else:
            try:
                start = int(edit["line_start"])
                end = int(edit.get("line_end", start))
            except (KeyError, TypeError, ValueError):
                raise ArtifactError("INVALID_ARTIFACT", "A line edit needs line_start (and line_end).")
            if start < 1 or end < start - 1 or start > len(lines) + 1:
                raise ArtifactError("INVALID_ARTIFACT", f"Lines {start}-{end} aren't in it (it has {len(lines)}).")
            line_edits.append((start, min(end, len(lines)), str(edit.get("replacement", ""))))
    # Bottom-up, so earlier line numbers stay right (they refer to the version read).
    for start, end, replacement in sorted(line_edits, key=lambda e: e[0], reverse=True):
        new = replacement.split("\n") if replacement != "" else []
        lines[start - 1:end] = new
    content = "\n".join(lines)
    for edit in replaces:
        find = str(edit.get("find") or "")
        if not find or find not in content:
            raise ArtifactError("INVALID_ARTIFACT", f"Couldn't find {find[:60]!r} in it.")
        content = content.replace(find, str(edit.get("replace", "")), 1 if not edit.get("all") else -1)
    return content


# (profile, payload) -> seq: a chat message (a card) saved and sent to the phones
Publish = Callable[[str, dict], Awaitable[int]]
# (profile, card) -> None: tell open phones an artifact changed
Changed = Callable[[str, dict], Awaitable[None]]


class Artifacts:
    def __init__(self, store: Any, publish: Publish, changed: Optional[Changed] = None) -> None:
        self.store = store
        self._publish = publish
        self._changed = changed
        # The chat an artifact belongs to: a member's chat of a group is the group's (docs/group-chats.md).
        self.key: Callable[[str], str] = lambda chat_id: chat_id

    def _owner(self, chat_id: str) -> str:
        """Whose an artifact made in this chat is: the agent's, not the one chat's (docs/multiple-chats.md)."""
        return agent_of(self.key(chat_id))

    def _chat_of(self, owner: str, artifact_id: str) -> str:
        """For a change no chat asked for: the chat with the artifact's last card, else the agent's main one."""
        for event in reversed(self.store.events_for_profile(owner)):
            shown = event.payload.get("artifact")
            if isinstance(shown, dict) and shown.get("artifact_id") == artifact_id:
                return event.chat
        return owner

    def _own(self, profile_id: str, artifact_id: Any) -> dict:
        row = self.store.get_artifact(str(artifact_id or ""))
        if row is None or row["profile_id"] != self._owner(profile_id):
            raise ArtifactError("UNKNOWN_ARTIFACT", "There's no artifact with that id in this chat.")
        return row

    async def _announce(self, profile_id: str, row: dict, role: str, action: str, text: str = "",
                        outside: bool = False) -> int:
        latest = self.store.artifact_version(row["artifact_id"])
        shown = {**card(row, latest["content"] if latest else None), "action": action}
        if outside:  # posted wherever the chat is now: not that chat's doing (docs/projects.md)
            shown["outside"] = True
        self.store.set_announced(row["artifact_id"], row["version"])
        seq = await self._publish(profile_id, {"role": role, "text": text, "artifact": shown})
        if self._changed is not None:
            await self._changed(profile_id, card(row))
        return seq

    async def create(self, profile_id: str, title: Any, kind: Any, content: Any,
                     language: Any = None) -> dict:
        title, kind, content = _title(title), _kind(kind), _content(content)
        language = " ".join(str(language).split())[:40] if language and kind == "code" else None
        artifact_id = "art_" + uuid.uuid4().hex[:16]
        await asyncio.to_thread(self.store.add_artifact, artifact_id, self._owner(profile_id), title, kind, language,
                                content, "agent")
        row = self.store.get_artifact(artifact_id)
        await self._announce(profile_id, row, "assistant", "created")
        return card(row)

    async def create_from_file(self, profile_id: str, made: dict, caption: str = "") -> tuple[int, dict]:
        """A file the agent sent, shown as an artifact (``from_file``), with its caption."""
        title, kind, content = _title(made["title"]), _kind(made["kind"]), _content(made["content"])
        language = made.get("language") if kind == "code" else None
        artifact_id = "art_" + uuid.uuid4().hex[:16]
        await asyncio.to_thread(self.store.add_artifact, artifact_id, self._owner(profile_id), title, kind, language,
                                content, "agent")
        row = self.store.get_artifact(artifact_id)
        seq = await self._announce(profile_id, row, "assistant", "created", text=caption or "")
        return seq, card(row)

    async def update(self, profile_id: str, artifact_id: Any, content: Any, *, note: Any = None,
                     title: Any = None, author: str = "agent", base: Optional[int] = None) -> dict:
        row = self._own(profile_id, artifact_id)
        content = _content(content)
        new_title = _title(title) if title else None
        note = " ".join(str(note).split())[:300] if note else None
        try:
            await asyncio.to_thread(self.store.add_artifact_version, row["artifact_id"], content, author, note,
                                    new_title, base)
        except ValueError as exc:
            raise ArtifactError("ARTIFACT_CHANGED",
                                f"It was changed meanwhile (now version {exc.args[0]}); open it again to see the latest.")
        row = self.store.get_artifact(row["artifact_id"])
        if author == "user" and not is_extra(profile_id):  # the app's editor names only the agent
            profile_id = self._chat_of(row["profile_id"], row["artifact_id"])
        await self._announce(profile_id, row, "user" if author == "user" else "assistant",
                             "edited" if author == "user" else "updated")
        return card(row)

    async def edit(self, profile_id: str, artifact_id: Any, edits: Any, note: Any = None) -> dict:
        """Changes to some lines, or find-and-replace, applied to the latest version (a new one)."""
        row = self._own(profile_id, artifact_id)
        content = apply_edits(self.store.artifact_version(row["artifact_id"])["content"], edits)
        return await self.update(profile_id, row["artifact_id"], content, note=note, base=row["version"])

    async def announce_outside_changes(self) -> int:
        """Changes made some other way (not these tools): a card all the same, at the newest message."""
        count = 0
        for row in await asyncio.to_thread(self.store.unannounced_artifacts):
            if row.get("announced") is None:
                self.store.set_announced(row["artifact_id"], row["version"])  # existed before this check
                continue
            await self._announce(self._chat_of(row["profile_id"], row["artifact_id"]), row, "assistant", "updated",
                                 outside=True)
            count += 1
        return count

    def read(self, profile_id: str, artifact_id: Any, version: Any = None) -> dict:
        row = self._own(profile_id, artifact_id)
        try:
            number = int(version) if version not in (None, "") else None
        except (TypeError, ValueError):
            raise ArtifactError("INVALID_ARTIFACT", "Version must be a number.")
        got = self.store.artifact_version(row["artifact_id"], number)
        if got is None:
            raise ArtifactError("UNKNOWN_VERSION", f"There's no version {number}.")
        out = {**card(row), "shown_version": got["version"], "content": got["content"],
               "versions": self.store.artifact_history(row["artifact_id"])}
        state = self.store.artifact_page_state(row["artifact_id"])
        if state:
            out["page_state"] = state
        return out

    def save_page_state(self, profile_id: str, artifact_id: Any, state: Any) -> dict:
        """What the artifact's page remembers (its localStorage, from the phone): kept for the next opening."""
        row = self._own(profile_id, artifact_id)
        if not isinstance(state, dict) or not all(isinstance(k, str) and isinstance(v, str) for k, v in state.items()):
            raise ArtifactError("INVALID_ARTIFACT", "Page data must be text keys and values.")
        if sum(len(k) + len(v) for k, v in state.items()) > PAGE_STATE_LIMIT:
            raise ArtifactError("TOO_LARGE", "This page keeps too much data to save (over 1 MB).")
        self.store.set_artifact_page_state(row["artifact_id"], row["profile_id"], state)
        return {"artifact_id": row["artifact_id"], "saved": True}

    def list(self, profile_id: str) -> list[dict]:
        return [card(row) for row in self.store.list_artifacts(self._owner(profile_id))]

    def describe_for_agent(self, profile_id: str, artifact_id: Any) -> Optional[dict]:
        """For a user's "ask to change" message: which artifact it's about (None if not here)."""
        try:
            return card(self._own(profile_id, artifact_id))
        except ArtifactError:
            return None


# ---- the agent's tools ----------------------------------------------------------------

# Lekora's own tools join Hermes' Lekora platform set ("hermes-lekora"), which every agent's
# Lekora chats include, so they never depend on an agent's own tool list (owner, 2026-11-20:
# agents whose list lacked the separate "lekora" set couldn't make artifacts or send files).
TOOLSET = "hermes-lekora"

CREATE_SCHEMA = {
    "name": "lekora_create_artifact",
    "description": (
        "Create an artifact in this Lekora chat: a web page (html: one self-contained HTML file; scripts and "
        "online libraries from CDNs work), a document (markdown), code (with its language), an SVG image (svg), "
        "plain text, a diagram (mermaid: Mermaid syntax, e.g. flowchart, sequence, gantt, timeline), or an "
        "interactive component (react: one JSX file with a default-exported React component; React hooks are "
        "available, plus Tailwind CSS classes; import other libraries by full https URL). The user sees it as a card "
        "with a preview that opens full screen, and can edit it, comment on lines, share it (file or PDF) and go "
        "back to earlier versions. Use it for anything substantial the user will want to view, keep or reuse (a "
        "page, report, plan, chart, tool, script) instead of pasting it into your reply; then say in a sentence "
        "what it is. Give the complete content. Anything a page should remember when the user changes it "
        "(ticked items, counts, inputs, settings) goes in localStorage: Lekora keeps it, so it's still there the "
        "next time the card opens, on any of the user's phones."),
    "parameters": {
        "type": "object",
        "properties": {
            "title": {"type": "string", "description": "Short title shown on the card."},
            "kind": {"type": "string", "enum": list(KINDS), "description": "What it is."},
            "content": {"type": "string", "description": "The complete content (HTML, Markdown, code, SVG or text)."},
            "language": {"type": "string", "description": "For code: the language, e.g. python, swift."},
        },
        "required": ["title", "kind", "content"],
    },
}
EDIT_SCHEMA = {
    "name": "lekora_edit_artifact",
    "description": (
        "Make specific changes to an artifact in this Lekora chat, saved as a new version the user sees as a "
        "card: replace lines (by number, as in the latest version) or find and replace text. Best for review "
        "comments and small fixes. Always change artifacts with these tools (this one, or lekora_update_artifact "
        "for a rewrite); never by editing Lekora's files or database, which the user won't see."),
    "parameters": {
        "type": "object",
        "properties": {
            "artifact_id": {"type": "string", "description": "The artifact's id (art_…)."},
            "edits": {
                "type": "array",
                "description": "Line edits {line_start, line_end, replacement} (replacement may be several lines, or "
                               "empty to delete) and/or {find, replace, all?} text edits.",
                "items": {"type": "object"},
            },
            "note": {"type": "string", "description": "What changed, in a few words."},
        },
        "required": ["artifact_id", "edits"],
    },
}
UPDATE_SCHEMA = {
    "name": "lekora_update_artifact",
    "description": (
        "Rewrite an artifact in this Lekora chat: saves a new version (earlier ones are kept) that the user sees "
        "as a card. For a few lines, lekora_edit_artifact is simpler. Read it first with lekora_read_artifact if "
        "you don't have its latest content: the user may have edited it. Give the complete new content. Never "
        "change artifacts by editing Lekora's files or database."),
    "parameters": {
        "type": "object",
        "properties": {
            "artifact_id": {"type": "string", "description": "The artifact's id (art_…)."},
            "content": {"type": "string", "description": "The complete new content."},
            "note": {"type": "string", "description": "Optional: what changed, in a few words."},
            "title": {"type": "string", "description": "Optional: a new title."},
        },
        "required": ["artifact_id", "content"],
    },
}
READ_SCHEMA = {
    "name": "lekora_read_artifact",
    "description": "Read an artifact in this Lekora chat (its latest version, or an earlier one), including the user's own edits.",
    "parameters": {
        "type": "object",
        "properties": {
            "artifact_id": {"type": "string", "description": "The artifact's id (art_…)."},
            "version": {"type": "integer", "description": "Optional: an earlier version's number."},
        },
        "required": ["artifact_id"],
    },
}
LIST_SCHEMA = {
    "name": "lekora_list_artifacts",
    "description": "List the artifacts in this Lekora chat (id, title, kind, latest version), most recently changed first.",
    "parameters": {"type": "object", "properties": {}},
}
SCHEMAS = (CREATE_SCHEMA, EDIT_SCHEMA, UPDATE_SCHEMA, READ_SCHEMA, LIST_SCHEMA)


def _result(ok: bool, **data: Any) -> str:
    return json.dumps({"success": ok, **data})


def run_tool(name: str, args: dict, *, platform: str, chat_id: str, service: Optional[Artifacts],
             loop: Optional[asyncio.AbstractEventLoop], timeout: float = 60) -> str:
    """A tool call, in Hermes' tool thread: the work runs on the Lekora service's event loop."""
    if platform != "lekora" or not chat_id:
        return _result(False, error=f"{name} only works in Lekora chats")
    if service is None or loop is None:
        return _result(False, error="Lekora isn't running")
    try:
        if asyncio.get_running_loop() is loop:
            return _result(False, error="Lekora can't do that from here")
    except RuntimeError:
        pass
    try:
        return asyncio.run_coroutine_threadsafe(call_tool(name, args, chat_id, service), loop).result(timeout=timeout)
    except Exception as exc:
        return _result(False, error=f"Couldn't do that: {getattr(exc, 'reason', None) or exc}")


async def call_tool(name: str, args: dict, chat_id: str, service: Artifacts) -> str:
    """An artifacts tool's work, on the Lekora service's loop: from the tool, or the lekora command
    (docs/agent-command.md)."""
    try:
        if name == "lekora_create_artifact":
            made = await service.create(chat_id, args.get("title"), args.get("kind"), args.get("content"),
                                        args.get("language"))
            return _result(True, message=f"Created \"{made['title']}\" (version 1); the user sees it as a card.", **made)
        if name == "lekora_update_artifact":
            made = await service.update(chat_id, args.get("artifact_id"), args.get("content"), note=args.get("note"),
                                        title=args.get("title"))
            return _result(True, message=f"Saved \"{made['title']}\" as version {made['version']}.", **made)
        if name == "lekora_edit_artifact":
            made = await service.edit(chat_id, args.get("artifact_id"), args.get("edits"), note=args.get("note"))
            return _result(True, message=f"Saved \"{made['title']}\" as version {made['version']}.", **made)
        if name == "lekora_read_artifact":
            got = service.read(chat_id, args.get("artifact_id"), args.get("version"))
            history = [{"version": v["version"], "by": "the user" if v["author"] == "user" else "an agent",
                        "note": v.get("note")} for v in got.pop("versions")]
            return _result(True, **got, versions=history)
        if name == "lekora_list_artifacts":
            return _result(True, artifacts=service.list(chat_id))
    except ArtifactError as exc:
        return _result(False, error=exc.reason)
    except Exception as exc:
        return _result(False, error=f"Couldn't do that: {getattr(exc, 'reason', None) or exc}")
    return _result(False, error=f"Unknown tool {name}")


# ---- reviews: comments on lines, sent together (docs/artifacts.md, "Comments") ---------

MAX_COMMENTS = 100


def clean_review(value: Any) -> Optional[list[dict]]:
    """Comments from the phone: [{line_start, line_end, quote, comment}], or None if not a review."""
    if not isinstance(value, list) or not value:
        return None
    out = []
    for item in value[:MAX_COMMENTS]:
        if not isinstance(item, dict):
            continue
        comment = str(item.get("comment") or "").strip()[:4000]
        try:
            start = max(int(item.get("line_start")), 1)
            end = max(int(item.get("line_end", start)), start)
        except (TypeError, ValueError):
            continue
        if not comment:
            continue
        quote = str(item.get("quote") or "")[:2000]
        out.append({"line_start": start, "line_end": end, "quote": quote, "comment": comment})
    return out or None


def review_text(about: dict, review: list[dict], note: str) -> str:
    """What the agent receives for a review: every comment with its lines, in order."""
    count = len(review)
    head = (f'Review of the artifact "{about["title"]}" (id {about["artifact_id"]}, version {about["version"]}): '
            f'{count} comment{"s" if count != 1 else ""} on specific lines.')
    parts = [head]
    if note.strip():
        parts.append(note.strip())
    for n, item in enumerate(sorted(review, key=lambda c: (c["line_start"], c["line_end"])), start=1):
        where = (f'Line {item["line_start"]}' if item["line_start"] == item["line_end"]
                 else f'Lines {item["line_start"]}-{item["line_end"]}')
        block = f"{n}. {where}:"
        if item["quote"].strip():
            quoted = "\n".join("   > " + line for line in item["quote"].splitlines())
            block += "\n" + quoted
        block += "\n   " + item["comment"].replace("\n", "\n   ")
        parts.append(block)
    return "\n\n".join(parts)
