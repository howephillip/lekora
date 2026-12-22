"""Tell Hermes' own notices apart from what an agent says.

Hermes sends lifecycle and status notices ("Hermes is restarting…", "Gateway
online…", "✅ Background task finished…", "⏳ Working — 12 min…", the board's
"✔ Kanban t_… done — …") through the same ``send`` as agent replies. It marks them as
non-conversational only for Discord; for Lekora they carry the same marker as genuine
agent commentary. So notices are recognised by Hermes' own message templates, read
from its translation catalogue (in the user's language), with the English templates
below as a fallback.

- ``NOTICE``: saved, shown on the phone as a small system line (role "system"), tagged
  with its group (below). Also memory add-ons' "👁️ Hindsight — recalled 181 memories"
  line, and stray tool-activity lines ("💻 Running …", "📄 Reading https://…").
- ``HEARTBEAT``: the periodic "Working — N min" bubble; dropped, because the phone's
  thinking line already shows that the agent is working and for how long.
- ``TOOL_PROGRESS``: tool-activity bubbles ("⚙️ tool_search: \"…\""). Lekora registers
  ``tool_progress: off``, but an agent's own ``display.tool_progress`` setting outranks a
  platform default in Hermes, so some agents still send them. Dropped: the thinking
  line already shows the same activity live, from Hermes' status text.
- ``None``: an agent message.

Groups (docs/status-updates.md): the chat's Status Updates setting decides which show.
Minimal (the default) hides every group but ``IMPORTANT`` (failures, and what needs the
user's decision); All shows everything.
"""

from __future__ import annotations

import logging
import re
from functools import lru_cache
from typing import Optional

log = logging.getLogger(__name__)

NOTICE = "notice"
HEARTBEAT = "heartbeat"
TOOL_PROGRESS = "tool_progress"

# Notice groups (the ``notice`` field of a system line; docs/protocol.md §29).
BOARD = "board"            # the task board's pings: done, blocked, ready for review…
MEMORY = "memory"          # memory add-ons' "recalled N memories"
BUSY = "busy"              # interrupted, redirected, steered, queued, compressing, iteration budget
LIFECYCLE = "lifecycle"    # Hermes restarting / back online, MCP servers or skills reloaded
BACKGROUND = "background"  # background task started / finished / still running
PROGRESS = "progress"      # tool activity that slipped through ("💻 Running …")
IMPORTANT = "important"    # failures, and anything that needs the user's decision
GROUPS = (BOARD, MEMORY, BUSY, LIFECYCLE, BACKGROUND, PROGRESS, IMPORTANT)
HIDDEN_WHEN_MINIMAL = frozenset(GROUPS) - {IMPORTANT}

# Hermes catalogue keys (locales/*.yaml) -> (kind, group, English text as of Hermes 0.22.5).
# Keys starting with "_" are Hermes texts written in code, not in the catalogue (English only).
# Order matters only where two could match the same text: the first wins.
_TEMPLATES: dict[str, tuple[str, str, str]] = {
    "gateway.progress.working_heartbeat": (HEARTBEAT, BUSY, "⏳ Working — {minutes} min{detail}"),
    # Hermes itself
    "gateway.startup.online": (NOTICE, LIFECYCLE, "♻️ Gateway online — Hermes is back and ready."),
    "gateway.startup.restarted": (NOTICE, LIFECYCLE, "♻ Gateway restarted successfully. Your session continues."),
    "gateway.restart.restarting": (NOTICE, LIFECYCLE, "♻ Restarting gateway. If you aren't notified within 60 "
                                                      "seconds, restart from the console with `hermes gateway restart`."),
    "gateway.draining": (NOTICE, LIFECYCLE, "⏳ Draining {count} active agent(s) before restart..."),
    "gateway.shutdown.notice_restart": (NOTICE, LIFECYCLE, "⚠️ Hermes is restarting — your current task will be "
                                                           "interrupted. Send any message after the restart and I'll "
                                                           "try to resume where you left off."),
    "gateway.shutdown.notice_shutdown": (NOTICE, LIFECYCLE, "⚠️ Hermes is shutting down — your current task will be "
                                                            "interrupted. When it is back online, send any message "
                                                            "and I'll try to pick up where we left off."),
    "gateway.reload_mcp.header": (NOTICE, LIFECYCLE, "🔄 **MCP Servers Reloaded**\n"),
    "gateway.reload_skills.header": (NOTICE, LIFECYCLE, "🔄 **Skills Reloaded**\n"),
    "gateway.reload_mcp.failed": (NOTICE, IMPORTANT, "❌ MCP reload failed: {error}"),
    # Background tasks
    "gateway.background.task_finished": (NOTICE, BACKGROUND, "✅ Background task finished"),
    "gateway.background.started": (NOTICE, BACKGROUND, "🔄 Background task started: \"{preview}\""),
    "gateway.background.still_running": (NOTICE, BACKGROUND, "⏳ Background task still running"),
    "gateway.background.task_failed": (NOTICE, IMPORTANT, "❌ Background task failed"),
    "gateway.background.failed": (NOTICE, IMPORTANT, "❌ Your background task \"{preview}\" failed before finishing."),
    "gateway.background.no_credentials": (NOTICE, IMPORTANT, "❌ The background task couldn't start because no AI "
                                                             "model sign-in is configured."),
    "gateway.progress.stuck_warning": (NOTICE, IMPORTANT, "⚠️ I seem to be stuck (no activity for {minutes} min)."),
    "gateway.progress.timeout_header": (NOTICE, IMPORTANT, "⏱️ Agent inactive for {minutes} min"),
    # Replies to a message sent while the agent is busy ("{head}{detail}{tail}").
    "gateway.busy.redirected_head": (NOTICE, BUSY, "↪ Redirected current run"),
    "gateway.busy.steered_subagents_head": (NOTICE, BUSY, "⏩ Steered into current run and its active subagent(s)"),
    "gateway.busy.steered_head": (NOTICE, BUSY, "⏩ Steered into current run"),
    "gateway.busy.queued_head": (NOTICE, BUSY, "⏳ Queued for the next turn"),
    "gateway.busy.interrupting_head": (NOTICE, BUSY, "⚡ Interrupting current task"),
    "gateway.busy.subagent_working_head": (NOTICE, BUSY, "⏳ Subagent working"),
    "gateway.busy.compressing_head": (NOTICE, BUSY, "⏳ Compressing context"),
    "gateway.busy.drain_queued": (NOTICE, BUSY, "⏳ Gateway {action} — queued for the next turn after it comes back."),
    # The message was not run: the user has to send it again.
    "gateway.busy.drain_rejected": (NOTICE, IMPORTANT, "⏳ Gateway is {action} and is not accepting another turn right now."),
    "gateway.busy.drain_rejected_new_work": (NOTICE, IMPORTANT, "⏳ Gateway is {action} and is not accepting new work right now."),
    "gateway.busy.draining_maintenance": (NOTICE, IMPORTANT, "⏳ This agent is draining for a maintenance action"),
    "gateway.busy.another_turn_running": (NOTICE, IMPORTANT, "⏳ Another turn is still running on this session."),
    "_iteration_budget_exhausted": (NOTICE, BUSY, "⚠️ Iteration budget exhausted ({used}/{max})"),
    # Scheduled jobs (cron/scheduler_failure_copy.py)
    "_cron_failed": (NOTICE, IMPORTANT, "⚠️ Cron '{job_name}' failed: {cause}"),
    "_cron_not_run": (NOTICE, IMPORTANT, "⛔ Cron '{job_name}' did not run: {cause}"),
    # The task board's pings (gateway/kanban_watchers_notifier.py). The Delegated card shows the
    # same progress, so only what needs the user is important: a task routed to triage for a
    # human decision, or one that kept failing and now waits for someone to fix it.
    "gateway.kanban.ping.triage@decision": (NOTICE, IMPORTANT, "🛑 {head} routed to TRIAGE — {why}"),
    "gateway.kanban.ping.gave_up": (NOTICE, IMPORTANT, "⛔ {head} is now blocked: {count}{last}."),
    "gateway.kanban.ping.triage@attention": (NOTICE, BOARD, "🛑 {head} routed to TRIAGE — {why}"),
    "gateway.kanban.ping.completed": (NOTICE, BOARD, "✔ {head} done — {title}{handoff}"),
    "gateway.kanban.ping.review_requested": (NOTICE, BOARD, "👀 {head} ready for review — {title}{handoff}"),
    "gateway.kanban.ping.changes_requested": (NOTICE, BOARD, "🛑 {board_tag}Kanban {task_id} review requested "
                                                             "changes/BLOCK: {reason}{provenance}"),
    "gateway.kanban.ping.timed_out": (NOTICE, BOARD, "⏱ {head} ran past {span} and was stopped; it will be retried "
                                                     "automatically."),
    "gateway.kanban.ping.blocked": (NOTICE, BOARD, "⏸ {head} blocked{reason}"),
    "gateway.kanban.ping.crashed": (NOTICE, BOARD, "✖ {head} — its worker stopped unexpectedly; it will be retried "
                                                   "automatically."),
    "gateway.kanban.ping.status": (NOTICE, BOARD, "🔄 {head} → {status}"),
}

# Placeholders filled with another catalogue text before matching ("{head}" is itself a template;
# "{why}" tells a human decision apart from orchestration attention).
_PARTS: dict[str, str] = {
    "head": "gateway.kanban.ping.head",
}
_KEY_PARTS: dict[str, dict[str, str]] = {
    "gateway.kanban.ping.triage@decision": {"why": "gateway.kanban.ping.triage_decision"},
    "gateway.kanban.ping.triage@attention": {"why": "gateway.kanban.ping.triage_attention"},
}
_ENGLISH_PARTS: dict[str, str] = {
    "gateway.kanban.ping.head": "{board_tag}{assignee_tag}Kanban {task_id}",
    "gateway.kanban.ping.triage_decision": "needs a human decision",
    "gateway.kanban.ping.triage_attention": "for orchestration attention",
}

# Hermes' friendly tool verbs (catalogue ``display.verb.<tool>``): the "{emoji} {verb} {preview}"
# activity lines ("💻 Running ls -la", "📄 Reading https://…").
_VERBS: dict[str, str] = {
    "web_search": "Searching the web", "web_extract": "Reading", "browser_navigate": "Browsing",
    "browser_click": "Clicking", "browser_type": "Typing", "read_file": "Reading", "write_file": "Writing",
    "patch": "Editing", "search_files": "Searching files", "terminal": "Running", "execute_code": "Running code",
    "image_generate": "Generating image", "video_generate": "Generating video", "text_to_speech": "Generating speech",
    "vision_analyze": "Looking at the image", "session_search": "Searching past sessions",
    "skill_view": "Reading skill", "skills_list": "Listing skills", "skill_manage": "Updating skill",
    "delegate_task": "Delegating", "cronjob_manage": "Scheduling", "clarify": "Asking",
    "memory": "Updating memory", "todo_list": "Updating tasks",
}

# Hermes' tool-activity lines (gateway.progress.tool_preview / tool_pending / tool_verbose,
# the "{emoji} {Verb}ing …" form, and thinking_prefix "💬 …"). Each line starts with an emoji.
_EMOJI = r"[^\w\s\"'`*_#>\-\[(]{1,4}"
_TOOL = r"[a-z][a-z0-9_.\-]*"
# The tool name in each form is captured so it can be checked (see _real_tool).
_TOOL_FORMS = (
    re.compile(rf"^{_EMOJI}\s+({_TOOL}): \".*\"$"),   # ⚙️ tool_search: "Searching tools · …"
    re.compile(rf"^{_EMOJI}\s+({_TOOL})\.\.\.$"),      # ⚙️ terminal...
    re.compile(rf"^{_EMOJI}\s+({_TOOL})\(.*\)$"),      # ⚙️ terminal(command, cwd)   (verbose head)
)
# Memory add-ons' recall line, built by Hermes' MemoryManager.describe_recall (not in the
# translation catalogue): "{glyph} {provider} — recalled N memories", several joined by "  ".
_RECALL_SEGMENT = r"\S+\s+[^—\n]+? — recalled (?:\d+ memor(?:y|ies)|relevant memory)"
_RECALL_LINE = re.compile(rf"^\s*{_RECALL_SEGMENT}(?:\s+{_RECALL_SEGMENT})*\s*$")

_VERB_LINE = re.compile(rf"^{_EMOJI}\s+[A-Z][a-z]+ing\b.*$")   # 🔍 Searching the web for …
_THINKING_LINE = re.compile(r"^💬 .+$")
# What a tool's preview looks like (a command, path, URL, quoted text, or cut short with "..."),
# so an agent's own "📖 Reading the docs now, back soon" is never taken for one.
_TOOLISH = re.compile(r"[/\\_=~:\"$|<>+]|\w\.\w|\.\.\.|…|\S-\S|\s-\w")


def _hermes_tool_names() -> Optional[set[str]]:
    try:
        from tools.registry import registry  # Hermes internal; absent outside Hermes
        return set(registry.get_all_tool_names())
    except Exception:
        return None


def _real_tool(name: str) -> bool:
    """A tool Hermes knows; without Hermes, something shaped like one (has "_" or ".")."""
    known = _hermes_tool_names()
    if known:
        return name in known
    return "_" in name or "." in name


def _hermes_template(key: str) -> Optional[str]:
    """The template in the user's language, from Hermes (internal API; may be absent)."""
    if key.startswith("_"):
        return None
    key = key.split("@", 1)[0]
    try:
        from agent.i18n import t
    except Exception:
        return None
    try:
        value = t(key)  # no format arguments: Hermes returns the raw template
    except Exception:
        return None
    return value if isinstance(value, str) and value and value != key else None


_VS16 = "\uFE0F"  # "show as emoji" marker: "↪" and "↪️" are the same notice
_PLACEHOLDER = re.compile(r"\{([a-zA-Z_]+)\}")


def _plain(text: str) -> str:
    return (text or "").replace(_VS16, "")


def _filled(template: str, parts: dict[str, str], hermes: bool) -> str:
    """Fill placeholders that stand for other catalogue texts ("{head}")."""
    def part(m: re.Match) -> str:
        key = parts.get(m.group(1))
        if key is None:
            return m.group(0)
        english = _ENGLISH_PARTS[key]
        return (_hermes_template(key) or english) if hermes else english
    return _PLACEHOLDER.sub(part, template)


def _pattern(template: str) -> re.Pattern:
    """Template text as a prefix pattern: placeholders match anything on the line; extra trailing
    detail (e.g. " — `cd …` (7m 19s)") is allowed."""
    parts = _PLACEHOLDER.split(_plain(template).strip())[::2]
    body = "[^\\n]*?".join(re.escape(p) for p in parts)
    return re.compile(r"\s*" + body, re.DOTALL)


@lru_cache(maxsize=1)
def _patterns() -> tuple[tuple[str, str, re.Pattern], ...]:
    found: list[tuple[str, str, re.Pattern]] = []
    for key, (kind, group, english) in _TEMPLATES.items():
        parts = {**_PARTS, **_KEY_PARTS.get(key, {})}
        hermes = _hermes_template(key)
        texts = {_filled(english, parts, hermes=False)}
        if hermes:
            texts.add(_filled(hermes, parts, hermes=True))
        for template in texts:
            # Only the first line: long notices are matched by their opening sentence.
            first = template.split("\n", 1)[0]
            if first.strip():
                found.append((kind, group, _pattern(first)))
    return tuple(found)


@lru_cache(maxsize=1)
def _verbs() -> tuple[str, ...]:
    verbs = set(_VERBS.values())
    for tool in _VERBS:
        verbs.add(_hermes_template(f"display.verb.{tool}") or _VERBS[tool])
    return tuple(sorted((_plain(v) for v in verbs if v), key=len, reverse=True))


def _tool_line(line: str) -> bool:
    for form in _TOOL_FORMS:
        m = form.match(line)
        if m and _real_tool(m.group(1)):
            return True
    return False


def _verb_activity(line: str, loose: bool = False) -> bool:
    """Hermes' friendly activity line: "{emoji} {verb}{connector}{preview}". ``loose``: any
    preview (for the other lines of a bubble already shown to be activity)."""
    m = re.match(rf"^{_EMOJI}\s+(.*)$", line)
    if not m:
        return False
    rest = m.group(1)
    for verb in _verbs():
        if rest == verb:
            return True
        if rest.startswith(verb + " "):
            return loose or bool(_TOOLISH.search(rest[len(verb):]))
    return False


_REPEATED = re.compile(r"\s*\(×\d+\)$")  # Hermes' "(×3)": the same activity three times


def _lines(text: str) -> list[str]:
    lines = (_REPEATED.sub("", line.strip()) for line in _plain(text).splitlines())
    return [line for line in lines if line]


def _is_tool_progress(text: str) -> bool:
    lines = _lines(text)
    if not lines:
        return False
    # Every line must be activity, and at least one must name a real tool the Hermes way
    # (not just "🔍 Searching…"), so an agent's own short emoji sentence is never hidden.
    named = [line for line in lines if _tool_line(line)]
    return bool(named) and all(
        line in named or _VERB_LINE.match(line) or _THINKING_LINE.match(line) for line in lines)


def _is_stray_activity(text: str) -> bool:
    """Only Hermes' friendly activity lines ("💻 Running ls…", "📄 Reading https://…")."""
    lines = _lines(text)
    return bool(lines) and any(_verb_activity(line) for line in lines) and all(
        _verb_activity(line, loose=True) or _tool_line(line) or _THINKING_LINE.match(line) for line in lines)


def describe(text: str) -> Optional[tuple[str, str]]:
    """(kind, group) for one of Hermes' notices, or None for an agent message."""
    plain = _plain(text)
    for kind, group, pattern in _patterns():
        if pattern.match(plain):
            return kind, group
    if _RECALL_LINE.match(plain):
        return NOTICE, MEMORY
    if _is_tool_progress(plain):
        return TOOL_PROGRESS, PROGRESS
    if _is_stray_activity(plain):
        return NOTICE, PROGRESS
    return None


def classify(text: str) -> Optional[str]:
    found = describe(text)
    return found[0] if found else None


def group_of(text: str) -> Optional[str]:
    found = describe(text)
    return found[1] if found else None
