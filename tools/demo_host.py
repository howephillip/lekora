"""A pretend Hermes for README screenshots and demos. No real Hermes, no personal data.

Runs the real Lekora plugin with made-up agents and scripted replies, on 127.0.0.1.
Start:  plugin/.venv/bin/python tools/demo_host.py     (prints a pairing link)
In a chat, type: "approve" (an approval card), "ask" (a question card),
"/model" (model picker), anything else (a streamed reply).
The AIML API screens run on a few made-up-priced entries kept with the tests: no network, no key.
"""
import asyncio, io, json, mimetypes, os, secrets, sys, tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "plugin"))
from lekora.aimlapi_catalog import AimlapiCatalog
from lekora.pairing import run_pair
from lekora.plugin import LekoraConfig, LekoraService
from lekora.prompts import Resolvers

PROFILES = [
    {"profile_id": "default", "name": "Default", "avatar": "sparkles"},
    {"profile_id": "scout", "name": "Scout", "avatar": "sparkles"},
    {"profile_id": "juniper", "name": "Juniper", "avatar": "sparkles"},
    {"profile_id": "atlas", "name": "Atlas", "avatar": "sparkles"},
]
SEED = {
    "default": [("assistant", "**Morning brief** (scheduled, weekdays 8:00)\n\n**Calendar**\n- 10:00 Invoice review with Priya\n- 14:00 Call with Dana about the launch\n\n**Email**: 3 need a reply, 1 is urgent (Dana: contract draft)\n\n**Weather**: dry, 14°C. Good for the walk you planned.\n\nWant me to draft the replies?"),
                ("user", "Yes, start with the one to Dana. And block an hour for the launch announcement after lunch."),
                ("assistant", "Done. The reply to Dana is saved as a draft for you to check, and **13:00 to 14:00** is blocked as \"Write launch announcement\".")],
    "scout": [("user", "Find me a quiet cafe near the office with good wifi."),
              ("assistant", "Found two:\n\n- **Fernwood Coffee**: 8 min walk, power outlets at every table\n- **The Quiet Cup**: 12 min walk, no music before noon\n\nFernwood is the better bet for a long work session.")],
    "juniper": [("user", "Can you summarise the meeting notes from Monday?"),
                ("assistant", "Done. Main decisions: ship the beta on **Friday**, move the design review to **Tuesday**, and Priya owns the launch checklist. I added the open questions to the board.")],
    "atlas": [("user", "I'd love a relaxed weekend by the coast. Can you help plan it?"),
              ("assistant", "Absolutely. Do you want something active (hikes, kayaking) or slow (cafes, long walks)? And roughly how far are you happy to drive?")],
}
COMMANDS = [
    {"name": "new", "description": "Start a new conversation", "args": "", "choices": [], "aliases": ["reset"], "group": "hermes"},
    {"name": "model", "description": "Show or change the model", "args": "[model]", "choices": [], "aliases": [], "group": "hermes"},
    {"name": "reasoning", "description": "Set how hard the agent thinks", "args": "[level]", "choices": ["low", "medium", "high"], "aliases": [], "group": "hermes"},
    {"name": "fast", "description": "Toggle fast mode", "args": "", "choices": ["on", "off"], "aliases": [], "group": "hermes"},
    {"name": "approvals", "description": "Choose how approvals work", "args": "[mode]", "choices": ["manual", "smart", "off"], "aliases": [], "group": "hermes"},
    {"name": "summarize", "description": "Summarise a page or file", "args": "<url>", "choices": [], "aliases": [], "group": "skill"},
    {"name": "research", "description": "Dig into a topic and report back", "args": "<topic>", "choices": [], "aliases": [], "group": "skill"},
]

ITINERARY_HTML = """<!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
<style>body{font-family:-apple-system,system-ui,sans-serif;margin:0;background:#f4f7fb;color:#1d2733}
header{background:linear-gradient(135deg,#2f80ed,#56ccf2);color:#fff;padding:28px 20px}
h1{margin:0 0 4px;font-size:26px}p.sub{margin:0;opacity:.9}
main{padding:16px}.day{background:#fff;border-radius:16px;padding:16px;margin-bottom:14px;box-shadow:0 2px 8px rgba(0,0,0,.06)}
.day h2{margin:0 0 10px;font-size:18px}.row{display:flex;gap:12px;padding:8px 0;border-top:1px solid #eef1f5}
.row:first-of-type{border-top:0}.t{width:56px;color:#2f80ed;font-weight:600}</style></head><body>
<header><h1>Coast weekend</h1><p class="sub">Port Ellis · Sat 9 – Sun 6</p></header><main>
<div class="day"><h2>Saturday</h2>
<div class="row"><span class="t">9:00</span><span>Leave home, scenic coast road</span></div>
<div class="row"><span class="t">12:30</span><span>Lunch at The Salt House (fish tacos)</span></div>
<div class="row"><span class="t">15:00</span><span>Cliff walk to Lantern Point, 5 km</span></div>
<div class="row"><span class="t">19:00</span><span>Sunset on the pier, dinner nearby</span></div></div>
<div class="day"><h2>Sunday</h2>
<div class="row"><span class="t">10:00</span><span>Slow breakfast at Harbour Bakery</span></div>
<div class="row"><span class="t">11:30</span><span>Kayak rental, calm bay (2 hrs)</span></div>
<div class="row"><span class="t">15:00</span><span>Drive home, ice cream stop</span></div></div>
</main></body></html>"""


def _settings_state():
    return {
        "model": {"model": "claude-sonnet-5-5", "provider": "anthropic", "this_chat": False},
        "reasoning": {"effort": "medium", "this_chat": False},
        "show_reasoning": False, "fast": "normal", "yolo": False,
        "personality": {"current": "none", "options": [
            {"name": "concise", "description": "Short, direct answers with no filler."},
            {"name": "friendly", "description": "Warm and encouraging, like a helpful friend."},
            {"name": "coach", "description": "Motivating and practical; asks good questions."},
            {"name": "pirate", "description": "Answers like a swashbuckling pirate."}]},
        "approvals": "manual", "title": None,
        "usage": {"input_tokens": 18420, "output_tokens": 2310, "total_tokens": 20730,
                  "context_tokens": 20730, "context_length": 200000, "cost_usd": 0.083},
    }


def _model_info(provider, model):
    prices = {"claude-sonnet-5-5": (3.0, 15.0, 200000), "claude-opus-5-5": (15.0, 75.0, 200000),
              "claude-haiku-5-5": (0.8, 4.0, 200000)}
    if model not in prices:
        return None
    i, o, c = prices[model]
    return {"input": i, "output": o, "context": c, "reasoning": True, "vision": True, "tools": True}


def _aimlapi_catalog():
    """AIML API's screens without the network: a few entries of its list, read by the real parser."""
    import json
    fixture = Path(__file__).resolve().parents[1] / "plugin" / "tests" / "aimlapi_fixture.json"
    return AimlapiCatalog(None, fetch=lambda url: json.loads(fixture.read_text(encoding="utf-8")))


def _openrouter_picks():
    """A few real OpenRouter models for the picker, from their public list (offline: a fallback)."""
    import json, urllib.request
    fallback = ["anthropic/claude-sonnet-4.5", "google/gemini-2.5-pro", "deepseek/deepseek-chat-v3.1"]
    try:
        with urllib.request.urlopen("https://openrouter.ai/api/v1/models", timeout=10) as r:
            ids = [m["id"] for m in json.load(r)["data"]]
    except Exception:
        return fallback
    picks = []
    for prefix in ("anthropic/", "openai/", "google/", "deepseek/", "meta-llama/"):
        found = [i for i in ids if i.startswith(prefix) and ":" not in i]
        if found:
            picks.append(found[0])
    return picks or fallback


async def _stream(gw, pid, text, status=None, delay=0.05, lead=0.8):
    await gw.publish_typing(pid, True, status)
    await asyncio.sleep(lead)
    words = text.split(" ")
    draft = "d" + os.urandom(4).hex()
    for i in range(1, len(words) + 1):
        await gw.publish_draft(pid, draft, " ".join(words[:i]))
        await asyncio.sleep(delay)
    await gw.publish_typing(pid, False)
    await gw.publish_message(pid, text, draft_id=draft)


TOOLSETS = [("web", "Web search", "Search the web and read pages"),
            ("terminal", "Terminal", "Run commands on the Hermes computer"),
            ("file", "Files", "Read, write and organise files"),
            ("kanban", "Task board", "Create and manage tasks on the board"),
            ("tts", "Speech", "Speak replies aloud"),
            ("x_search", "X search", "Search posts on X")]
_enabled = {}


def tools_read(profile):
    on = _enabled.setdefault(profile, {"web", "terminal", "file", "kanban"})
    return {"toolsets": [{"key": k, "label": l, "description": d, "enabled": k in on} for k, l, d in TOOLSETS],
            "elsewhere": {"telegram": ["kanban", "terminal", "web", "x_search"]}}


def tools_write(profile, enable, disable):
    on = _enabled.setdefault(profile, {"web", "terminal", "file", "kanban"})
    on.update(enable)
    on.difference_update(disable)


_demo_configs: dict = {}  # agents' config.yaml, in memory (the demo has no Hermes config writer)


def seed_demo_skills(root):
    """A few made-up skills for the Skills screen (docs/skills.md)."""
    import json as _json
    skills = root / "skills"
    if (skills / ".bundled_manifest").exists():
        return
    for rel, name, desc in (("productivity/calendar-digest", "calendar-digest", "Sum up the day's calendar"),
                            ("research/web-brief", "web-brief", "Short researched briefs with sources"),
                            ("hermes-agent", "hermes-agent", "How Hermes works"),
                            ("travel/coast-weekend", "coast-weekend", "Plan a slow weekend by the coast")):
        folder = skills / rel
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "SKILL.md").write_text(f"---\nname: {name}\ndescription: \"{desc}\"\n---\n\n## When to use\n\n{desc}.\n\n## Steps\n\n1. Gather what's needed.\n2. Write it up.\n")
    (skills / ".bundled_manifest").write_text("hermes-agent:x\nweb-brief:y\n")


async def demo_cli(args):
    """Hermes' CLI as the demo needs it: a skills catalog search."""
    import json as _json
    if list(args[:2]) == ["skills", "search"]:
        return 0, _json.dumps([{"name": "pdf", "identifier": "skills-sh/anthropics/skills/pdf", "source": "skills.sh",
                                "trust_level": "trusted", "description": "Read, fill and merge PDF files"},
                               {"name": "spreadsheet-helper", "identifier": "clawhub/someone/spreadsheet-helper",
                                "source": "clawhub", "trust_level": "community", "description": "Tidy up spreadsheets"}])
    return 1, "Not available in the demo"


def demo_scan(identifier):
    community = "clawhub" in identifier
    return {"name": identifier.rsplit("/", 1)[-1], "identifier": identifier, "source": "demo",
            "trust_level": "community" if community else "trusted",
            "verdict": "caution" if community else "safe",
            "summary": "Runs a shell command from its script." if community else "No issues found.",
            "policy": "ask" if community else "allow", "policy_reason": None,
            "findings": [{"severity": "high", "category": "execution", "file": "scripts/run.sh", "line": 4,
                          "description": "Runs a downloaded script"}] if community else []}


async def demo_skill_llm(instructions, text):
    return {"name": "weekly-review", "description": "Sum up my week every Friday", "category": "productivity",
            "instructions": "## When to use\n\nOn Fridays, or when asked for a weekly review.\n\n## Steps\n\n1. Read this week's calendar.\n2. List what got done and what slipped.\n3. Suggest three priorities for next week."}


class DemoAnalytics:
    """Made-up usage for the Analytics screen (docs/analytics.md)."""
    PER_AGENT = {"default": 0.9, "scout": 0.4, "juniper": 2.6, "atlas": 0.25}

    def read_usage(self, profile, since):
        import datetime as dt, random
        rnd = random.Random(profile)
        start = dt.date.fromtimestamp(since)
        days = (dt.date.today() - start).days + 1
        scale = self.PER_AGENT.get(profile, 0.1)
        main, background = [], []
        for i in range(days):
            day = (start + dt.timedelta(days=i)).isoformat()
            for source, share in (("lekora", 0.5), ("cron", 0.2), ("kanban", 0.3)):
                cost = round(scale * share * rnd.uniform(0.3, 1.6), 4)
                main.append({"day": day, "source": source, "sessions": rnd.randint(1, 9), "cost_usd": cost, "tokens": int(cost * 900_000)})
            background.append({"day": day, "cost_usd": round(scale * 0.05, 4), "tokens": 20_000})
        total = sum(r["cost_usd"] for r in main)
        model = "anthropic/claude-sonnet-5.5" if profile == "juniper" else "deepseek/deepseek-v4.1-flash"
        return {"main": main, "background": background,
                "models": [{"model": model, "provider": "openrouter", "cost_usd": total * 0.9, "tokens": int(total * 800_000)},
                           {"model": "anthropic/claude-haiku-5.5", "provider": "openrouter", "cost_usd": total * 0.1, "tokens": int(total * 90_000)}]}

    def accounts(self, pairs):
        return [{"provider": "openrouter", "title": "Account limits",
                 "windows": [{"label": "API key quota", "used_percent": 38.6, "detail": "$61.40 of $100.00 remaining • resets monthly"}],
                 "details": ["Credits balance: $61.40", "API key usage: $138.60 total • $1.12 today • $9.84 this week • $38.60 this month"],
                 "agents": sorted({p for p, _ in pairs})}]

    def configured_provider(self, profile):
        return "openrouter"


class DemoCron:
    """Made-up Hermes cron jobs (docs/scheduler.md), in memory."""

    def __init__(self, root):
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "plugin"))
        from tests.test_schedules import FakeCron
        import datetime as dt
        self.dt = dt
        self.inner = FakeCron(root)
        self.inner.preview = self.preview
        self.inner.runs = self.runs
        self.inner.output = self.output
        now = dt.datetime.now().astimezone()

        def at(days, hour, minute=0):
            return (now + dt.timedelta(days=days)).replace(hour=hour, minute=minute, second=0, microsecond=0).isoformat()
        seed = [
            ("default", "Morning brief", "Check my calendar and unread email and send me a short brief of the day, urgent things first.",
             "weekdays at 8:00 AM", at(1, 8), at(0, 8), "ok", "scheduled"),
            ("default", "Friday wrap-up", "List what I got done this week from my calendar and the board, and what slipped to next week.",
             "Fridays at 4:00 PM", at(1, 16), at(-6, 16), "ok", "scheduled"),
            ("scout", "Coffee price watch", "Check the price of the Fernwood Coffee house blend and tell me if it drops below $14.",
             "daily at 7:00 PM", at(0, 19), at(-1, 19), "ok", "scheduled"),
            ("juniper", "Standup notes", "Before standup, summarise yesterday's board activity in five bullet points.",
             "weekdays at 9:45 AM", at(1, 9, 45), at(-3, 9, 45), "ok", "paused"),
        ]
        for profile, name, prompt, when, nxt, last, status, state in seed:
            job = self.inner.create(profile, {"name": name, "prompt": prompt, "schedule": when, "deliver": "lekora:" + profile})
            job.update(next_run_at=self.preview(when)["next"][0], last_run_at=last, last_status=status, schedule_display=when,
                       schedule={"kind": "cron", "display": when, "expr": self.preview(when)["expr"]})
            if state == "paused":
                self.inner.pause(profile, job["id"])
        self.inner.created.clear()

    def __getattr__(self, name):
        return getattr(self.inner, name)

    def preview(self, text):
        import re
        low = text.lower()
        cron = re.fullmatch(r"(\d+) (\d+) \* \* (\S+)", text.strip())
        if cron:  # the app asks again with the expression itself
            minute, hour = int(cron.group(1)), int(cron.group(2))
            dow = cron.group(3)
            want = set(range(7)) if dow == "*" else (set(range(5)) if dow == "1-5" else {(int(x) - 1) % 7 for x in dow.split(",")})
            return self._upcoming(text, hour, minute, want, dow)
        m = re.search(r"(\d{1,2})(?::(\d\d))?\s*(am|pm)", low)
        hour = (int(m.group(1)) % 12) + (12 if m and m.group(3) == "pm" else 0) if m else 9
        minute = int(m.group(2)) if m and m.group(2) else 0
        days = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
        want = {d for d in range(7) if days[d][:3] in low} or (set(range(5)) if "weekday" in low else set(range(7)))
        dow = "*" if len(want) == 7 else ("1-5" if want == set(range(5)) else ",".join(str((d + 1) % 7) for d in sorted(want)))
        return self._upcoming(text, hour, minute, want, dow)

    def _upcoming(self, text, hour, minute, want, dow):
        now = self.dt.datetime.now().astimezone()
        out, day = [], 0
        while len(out) < 3 and day < 30:
            d = (now + self.dt.timedelta(days=day)).replace(hour=hour, minute=minute, second=0, microsecond=0)
            if d.weekday() in want and d > now:
                out.append(d.isoformat())
            day += 1
        return {"kind": "cron", "display": text, "expr": f"{minute} {hour} * * {dow}", "next": out}

    def runs(self, profile, job_id):
        now = self.dt.datetime.now().timestamp()
        return [{"id": f"cron_output:{job_id}:{i}", "started_at": now - 86400 * i, "ended_at": now - 86400 * i + 41,
                 "status": "ok", "title": "Brief"} for i in range(1, 4)]

    def output(self, profile, job_id, run_id):
        return "Calendar: 2 events. Email: 3 to reply, 1 urgent. Brief sent to your Lekora chat."


async def demo_draft(instructions, text):
    """Stands in for Hermes' model drafting a cron job from the person's words."""
    return {"name": "Friday update", "prompt": "Remind me to send the weekly update to the team, and list what I got done this week from my calendar and the board.",
            "schedule": "fridays at 3:00 PM"}


async def demo_key_name(instructions, text):
    """Stands in for the agent's model asked what a key's name means: "hostingr api" is Hostinger, a tool."""
    typed = json.loads(text)["typed_name"].lower()
    known = "hosting" in typed
    return {"title": "Hostinger" if known else None, "name": None, "group": "tools" if known else None}


class Demo:
    svc = None
    state: dict = {}
    asking = "default"

    def settings_for(self, pid):
        return self.state.setdefault(pid, _settings_state())

    async def deliver_to_agent(self, profile_id, text, message_id, files=None, instructions=None, spoken=False):
        gw = self.svc.gateway
        if profile_id.startswith("g."):
            return await self._group_turn(profile_id, text)
        raw = text.strip()
        t = raw.lower()
        st = self.settings_for(profile_id)
        if raw.startswith("/"):
            return await self._command(profile_id, raw, st)
        self.asking = profile_id
        chats, now = self.chats, self.chats.current(profile_id)
        if now:
            chats.say(profile_id, now, "user", raw, gateway=True)  # Hermes keeps Lekora's turns too
        if t == "desktop":
            # Pretend the desktop app takes a turn on this conversation: it shows up here within seconds.
            chats.say(profile_id, now, "user", "(typed on the desktop) Add the receipts to the shared folder too.")
            chats.say(profile_id, now, "assistant", "Done. The receipts are in Shared/Taxes/2026 as well.")
            return
        if "download" in t:
            await _stream(gw, profile_id, "On it. I found **14 old installers** in ~/Downloads, about 2.3 GB, all older than 90 days. "
                          "I'll remove that folder now.", "Reading ~/Downloads…")
            await self.svc.prompts.ask_approval(profile_id, "demo", "rm -rf ~/Downloads/old-installers",
                "Deletes 14 files (2.3 GB) from your Downloads folder", ["once", "session", "always", "deny"])
        elif "coast" in t or "trip" in t or "active" in t or "slow" in t:
            await _stream(gw, profile_id, "Slow it is. I'll plan around cafes, an easy cliff walk and a sunset on the pier. "
                          "One question before I lock it in:", "Searching the web…")
            await self.svc.prompts.ask_question(profile_id, "demo", "Which day would you like the kayak outing on?",
                                                ["Saturday", "Sunday", "Skip kayaking"], "demo-q")
        elif "supplier" in t:
            await self._research(profile_id)
        elif "itinerary" in t or "page" in t:
            await _stream(gw, profile_id, "Here's the plan as a page you can keep and edit:", "Writing the itinerary…")
            await gw.artifacts.create(profile_id, "Coast weekend itinerary", "html", ITINERARY_HTML)
        else:
            await _stream(gw, profile_id, "Sure, I'm on it. I'll gather what I need, draft a first version, and "
                          "check with you before anything is sent.", "Thinking…")

    async def _research(self, pid):
        """Helpers working in parallel, shown as a live tree in the chat (docs/delegation.md)."""
        gw = self.svc.gateway
        await _stream(gw, pid, "Good idea. I'll have three helpers look at the suppliers at the same time, then compare what they find.",
                      "Delegating…")
        d = gw.delegations
        goals = [("h1", "Roast & Co: prices, delivery and minimum order", ["web_search", "browser_navigate", "web_search"],
                  "Beans from $13.20/kg, free delivery over $80, no minimum order."),
                 ("h2", "Fernwood Wholesale: prices, delivery and minimum order", ["web_search", "browser_navigate", "read_file"],
                  "Beans from $14.80/kg, delivery $9, minimum 5 kg."),
                 ("h3", "Harbour Beans: prices, delivery and minimum order", ["web_search", "browser_navigate"],
                  "Beans from $12.50/kg, delivery $12, minimum 10 kg.")]
        for hid, goal, _, _ in goals:
            await d.started(chat_id=pid, turn="demo-research", helper_id=hid, goal=goal)
        for step in range(3):
            await asyncio.sleep(1.1)
            for hid, _, tools, _ in goals:
                if step < len(tools):
                    await d.used_tool(hid, tools[step])
        self.hold_research = asyncio.get_running_loop().create_task(self._finish_research(pid, goals))

    async def _finish_research(self, pid, goals):
        d = self.svc.gateway.delegations
        await asyncio.sleep(float(os.environ.get("DEMO_RESEARCH_HOLD", "40")))
        for hid, _, _, summary in goals:
            await d.finished(helper_id=hid, status="completed", summary=summary, duration_ms=52000)
        await _stream(self.svc.gateway, pid, "All three are back. **Harbour Beans** is cheapest per kilo ($12.50) but needs a 10 kg minimum. "
                      "**Roast & Co** has the best deal for you: $13.20/kg, free delivery over $80 and no minimum. I'd order from them.", "Comparing…")

    async def _group_turn(self, chat, text):
        """A member's turn in a group chat (docs/group-chats.md): a short scripted reply."""
        member = chat.rsplit(".", 1)[-1]
        newest = text.strip().split("\n")[-1].lower()
        lines = {
            "scout": "Harbour Bakery opens at 8 and does a great cinnamon bun, with seats outside if it stays dry. It's a 2-minute walk from the pier.",
            "juniper": "I'll keep the notes: dates, budget and who's bringing what. @atlas, can you check the cliff walk?",
            "atlas": "A slow weekend suits the coast: an easy cliff walk, the pier at sunset and a long breakfast on Sunday. I can draft a plan.",
            "default": "I'll put it in your calendar once you're happy with the plan.",
        }
        mentioned = {n for n in ("scout", "juniper", "atlas", "default") if "@" + n in newest}
        everyone = "@all" in newest or "@everyone" in newest
        reply = lines.get(member, "Sounds good to me.")
        if member == "atlas" and "@atlas" in newest:
            reply = "Yes, the Lantern Point trail is open: 5 km, about two hours, and the path is dry this week. Best light is around 5 pm."
        if mentioned and not everyone and member not in mentioned:
            reply = "(pass)"
        await asyncio.sleep({"scout": 0.3, "juniper": 0.9, "atlas": 1.5}.get(member, 0.6))
        await _stream(self.svc.gateway, chat, reply, "Thinking…", lead=0.4)

    def follow_up(self, pid, text, status=None):
        asyncio.get_running_loop().create_task(_stream(self.svc.gateway, pid, text, status, lead=1.0))

    def resolvers(self):
        demo = self

        def approve(session_key, choice, reason, request_id=None):
            pid = demo.asking
            if choice == "deny":
                demo.follow_up(pid, "Understood, I left your Downloads folder as it is. Tell me if you'd like me to try a smaller clean-up instead.")
            else:
                demo.follow_up(pid, "Done. I removed the 14 installers and freed **2.3 GB**. Your laptop now has 11.4 GB free.", "Running the command…")
            return 1

        def answer(clarify_id, text):
            demo.follow_up(demo.asking, f"{text} it is. I'll book the kayaks for then and add the plan to your calendar. "
                           "I've also put the full itinerary on a page for you to keep.", "Booking…")
            asyncio.get_running_loop().create_task(demo._itinerary(demo.asking))
            return True

        async def confirm(session_key, confirm_id, choice):
            # /new confirmed: the chat moves to a fresh conversation (as Hermes does), so deleting
            # the chat Lekora is on works here too (docs/continuity.md).
            pid, demo.pending_new = getattr(demo, "pending_new", None), None
            if choice == "cancel":
                return True, "Cancelled /new."
            if pid:
                import time as _time
                fresh = f"lk-{pid}-{int(_time.time() * 1000)}"
                demo.chats.add(pid, fresh, "lekora", None, [], started_at=_time.time())
                demo.chats.current_ids[pid] = fresh
            return True, "New conversation started."
        return Resolvers(approve=approve, answer=answer, approval_timeout=lambda: 300, confirm=confirm)

    async def _itinerary(self, pid):
        await asyncio.sleep(9)
        await self.svc.gateway.artifacts.create(pid, "Coast weekend itinerary", "html", ITINERARY_HTML)

    async def _command(self, pid, raw, st):
        gw = self.svc.gateway
        cmd, _, arg = raw[1:].partition(" ")
        arg = arg.strip()
        if cmd == "model" and not arg:
            async def chosen(*a, **k): return "ok"
            await self.svc.prompts.ask_model(pid, "demo", [
                {"slug": "anthropic", "name": "Anthropic", "is_current": True,
                 "models": ["claude-sonnet-5-5", "claude-opus-5-5", "claude-haiku-5-5"]},
                {"slug": "openrouter", "name": "OpenRouter", "models": _openrouter_picks()},
                {"slug": "aimlapi", "name": "AIML API", "models": self.svc.gateway.models.aimlapi.ids()},
            ], st["model"]["model"], st["model"]["provider"], chosen)
            return
        if cmd == "resume" and arg:
            target = arg.split()[0]
            row = self.chats.get(pid, target)
            if row is None:
                await gw.publish_message(pid, f"Session not found: {target}", role="system")
                return
            if row["source"] != "lekora" and "--all" not in arg.split():
                await gw.publish_message(pid, f"⚠️ /resume blocked: '{target}' belongs to a different user or chat.",
                                         role="system")
                return
            self.chats.resume(pid, target)
            await gw.publish_message(pid, f"↻ Resumed session {row['title'] or target} ({row['messages']} messages). "
                                     "Conversation restored.", role="system")
            return
        if cmd == "reasoning" and arg:
            st["reasoning"] = {"effort": "none" if arg == "off" else arg, "this_chat": True}
        elif cmd == "fast":
            st["fast"] = "fast" if arg in ("fast", "on", "") and st["fast"] != "fast" else "normal"
        elif cmd == "approvals" and arg:
            st["approvals"] = arg
        elif cmd == "personality" and arg:
            st["personality"]["current"] = arg
        elif cmd == "title" and arg:
            st["title"] = arg
        elif cmd == "yolo":
            st["yolo"] = not st["yolo"]
        elif cmd == "new":
            self.pending_new = pid
            await self.svc.prompts.ask_confirm(pid, "demo", "Confirm /new",
                                               "This ends the current chat. Earlier chats stay in Past Chats.", "demo-c")
            return
        await gw.publish_message(pid, "Done.", role="system")


def demo_chats():
    """Every agent's conversations from other apps (docs/continuity.md): made up, kept in memory.
    Each agent's Lekora chat is conversation "lk-<agent>"; "Golf weekend" on Default's Desktop can be continued."""
    import time as _time
    from lekora.continuity import MemoryRecords
    r = MemoryRecords()
    now = _time.time()
    h = 3600
    day = 24 * h

    def add(pid, sid, source, title, lines, ago, **kw):
        r.add(pid, sid, source, title, [(role, text, now - ago + i * 40, source == "lekora")
                                        for i, (role, text) in enumerate(lines)], **kw)

    for pid, msgs in SEED.items():
        add(pid, f"lk-{pid}", "lekora", None, msgs, 600)
        r.current_ids[pid] = f"lk-{pid}"
    add("default", "desk-golf", "desktop", "Golf weekend", [
        ("user", "Find tee times for Saturday morning near the lake, two players."),
        ("assistant", "Lakeside has 7:40 and 8:10, Pine Hollow has 9:00. All under $60 each."),
        ("user", "Hold the 8:10 at Lakeside if you can."),
        ("assistant", "I can't book without your card, but 8:10 is still open. Want me to keep an eye on it?")], 25 * 60,
        cost=0.42)
    add("default", "tui-invoices", "tui", "Invoice script", [
        ("user", "Why does the invoice export skip December?"),
        ("assistant", "The date filter ends on the 30th. I changed it to the end of the month and re-ran it.")], 3 * h,
        cost=1.87)
    add("default", "tg-dentist", "telegram", None, [
        ("user", "remind me to book the dentist next week"),
        ("assistant", "Reminder set for Monday at 9:00.")], day + 2 * h)
    add("default", "desk-taxes", "desktop", "Tax documents checklist", [
        ("user", "What do I need for the tax appointment?"),
        ("assistant", "Payslips, the mortgage statement, receipts for donations, and last year's return.")], 4 * day,
        cost=0.06)
    add("scout", "tg-cafe", "telegram", "Cafe with wifi", [
        ("user", "any cafe near the station open after 8pm?"),
        ("assistant", "Night Owl Espresso, open until 11, 3 minutes from the north exit.")], 5 * h)
    add("scout", "cli-hike", "cli", "Hike options", [
        ("user", "Easy hikes under 2 hours within 30 minutes' drive"),
        ("assistant", "Lantern Point loop (5 km), Mill Creek trail (4 km), and the Ridge path (6 km).")], 2 * day)
    add("juniper", "desk-notes", "desktop", "Meeting notes template", [
        ("user", "Make me a template for weekly meeting notes."),
        ("assistant", "Done: Attendees, Decisions, Open questions, Next steps. Saved as notes-template.md.")], 8 * h)
    add("atlas", "tui-packing", "tui", "Packing list", [
        ("user", "Packing list for two nights by the coast"),
        ("assistant", "Layers, a rain jacket, walking shoes, swimwear, and a power bank.")], day)
    add("atlas", "hermes-app-1", "hermes_app", "Train times", [
        ("user", "Trains to Port Ellis on Saturday morning?"),
        ("assistant", "08:12 and 09:40, both direct, about 2 hours.")], 3 * day)
    # A long one, for Most Messages.
    add("default", "desk-recipes", "desktop", "Week of dinners", [
        ("user" if i % 2 == 0 else "assistant", line) for i, line in enumerate([
            "Plan five dinners for next week, nothing over 40 minutes.", "Mon: lemon pasta. Tue: tacos. Wed: curry.",
            "Swap Wednesday for something without coconut.", "Wed: miso salmon with rice.",
            "And Thursday and Friday?", "Thu: shakshuka. Fri: homemade pizza.",
            "Make a shopping list.", "Done: 18 items, grouped by aisle.",
            "Add breakfast for two days.", "Added overnight oats and eggs on toast."])], 6 * day, cost=0.31)
    # Automated runs (cron, Board work, helpers): hidden in the app.
    for i in range(4):
        add("default", f"cron-brief-{i}", "cron", f"Morning brief · day {i + 1}",
            [("assistant", f"Morning brief: 3 meetings, 2 emails need a reply, dry and {12 + i}°C.")], i * day + 4 * h)
    add("juniper", "kanban-1", "kanban", "Board: tidy the launch checklist", [
        ("user", "Work on task: tidy the launch checklist"),
        ("assistant", "Merged duplicate items and moved 4 done items to the archive.")], 6 * h)
    add("scout", "sub-1", "subagent", "Compare cafe opening hours", [
        ("assistant", "Night Owl Espresso is open latest (11pm).")], 5 * h + 60)
    return r


# Made-up logins for the Vault screen (docs/vault.md): (website, username, label, {agent: password}).
DEMO_LOGINS = [
    ("https://accounts.example.com", "dana@example.com", "accounts.example.com",
     {"default": "demo-only-orchid-41", "scout": "demo-only-orchid-41", "juniper": "demo-only-orchid-41",
      "atlas": "demo-only-orchid-41"}),
    ("https://fernwood.example", "dana@example.com", "fernwood.example", {"scout": "demo-only-maple-07"}),
    ("https://mail.example.org", "dana.notes", "mail.example.org",
     {"default": "demo-only-harbour-22", "juniper": "demo-only-harbour-99"}),  # the two differ
    ("https://shop.example.net", "+15550100", "shop.example.net", {"atlas": "demo-only-lantern-63"}),
    ("https://harbourbeans.example", "orders@example.com", "Harbour Beans orders",
     {"scout": "demo-only-pier-18", "default": "demo-only-pier-18"}),
]


def demo_vault(root):
    """Hermes' credential vault, pretend, with the logins above and one card (only its name is shown)."""
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "plugin"))
    from tests.test_vault import FakeVault, identifier_type
    vault = FakeVault()

    def of(pid):
        return vault.open((root if pid == "default" else root / "profiles" / pid) / "vault")
    if not any(of(p["profile_id"]).path.exists() for p in PROFILES):
        for website, username, label, holders in DEMO_LOGINS:
            for pid, password in holders.items():
                of(pid).add_item("login", label, {"identifier_type": identifier_type(username),
                                                  "identifier": username, "password": password}, origin=website)
        of("default").add_item("payment", "Everyday card", {"card_number": "not-a-card"})
    return vault


def seed_demo_backups(root):
    """Each made-up agent's main and backup models (docs/backup-models.md)."""
    for agent in PROFILES:
        home = root if agent["profile_id"] == "default" else root / "profiles" / agent["profile_id"]
        home.mkdir(parents=True, exist_ok=True)
        _demo_configs[str(home / "config.yaml")] = {
            "model": {"provider": "openrouter", "default": "deepseek/deepseek-v4.1-flash"},
            "fallback_providers": [{"provider": "openrouter", "model": "deepseek/deepseek-v4.1-flash-1214"},
                                   {"provider": "openrouter", "model": "google/gemini-3.8-flash"}]}


def demo_mcp():
    """MCP servers (docs/mcp.md) for made-up agents, in memory; the public registry search is real."""
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "plugin"))
    from tests.test_mcp import Backend
    backend = Backend()
    backend.configs = {"default": {"linear": {"url": "https://mcp.linear.app/mcp", "auth": "oauth"},
                                   "deepwiki": {"url": "https://mcp.deepwiki.com/mcp"}},
                       "scout": {"deepwiki": {"url": "https://mcp.deepwiki.com/mcp", "enabled": False}}}
    backend.has_runner = lambda command: command == "npx"
    return backend


def demo_keys(root):
    """Keys (docs/keys.md) for made-up agents, in memory: every value is plainly not a real key."""
    from lekora.keys import AgentKeys, KeyInfo
    catalog = [KeyInfo(*row) for row in (
        ("OPENROUTER_API_KEY", "OpenRouter", "models", "https://openrouter.ai/keys"),
        ("ANTHROPIC_API_KEY", "Anthropic", "models", "https://console.anthropic.com/settings/keys"),
        ("AIMLAPI_API_KEY", "AIML API", "models", "https://aimlapi.com"),
        ("ELEVENLABS_API_KEY", "ElevenLabs", "voice", "https://elevenlabs.io"),
        ("FISH_API_KEY", "Fish Audio", "voice", "https://fish.audio"),
        ("TAVILY_API_KEY", "Tavily", "tools", "https://app.tavily.com"),
        ("FIRECRAWL_API_KEY", "Firecrawl", "tools", "https://firecrawl.dev"),
        ("GITHUB_TOKEN", "GitHub", "skills", "https://github.com/settings/tokens"),
        ("TELEGRAM_BOT_TOKEN", "Telegram Bot", "chat_apps", "https://t.me/BotFather"))]
    agents = [p["profile_id"] for p in PROFILES]
    env: dict = {pid: {} for pid in agents}

    def give(name, ending, *holders):
        for pid in holders:
            env[pid][name] = f"not-a-real-key-{ending}"
    give("OPENROUTER_API_KEY", "3f2a", *agents)
    give("ANTHROPIC_API_KEY", "91c4", "default", "scout")
    give("ELEVENLABS_API_KEY", "7d10", "default")
    give("ELEVENLABS_API_KEY", "b852", "juniper")  # the two differ
    give("TAVILY_API_KEY", "0e6b", "scout")
    give("TELEGRAM_BOT_TOKEN", "55aa", "default")
    give("HOME_SERVER_TOKEN", "c3d9", "default", "atlas")

    class DemoKeys:
        def catalog(self):
            return catalog

        def refused(self, name):
            return False

        def _of(self, home):
            return env["default" if Path(home) == root else Path(home).name]

        def env(self, home):
            return dict(self._of(home))

        def read(self, home, names):
            pid = "default" if Path(home) == root else Path(home).name
            return AgentKeys(env=self.env(home), password_manager={"GITHUB_TOKEN"} if pid == "juniper" else set(),
                             outside={"FIRECRAWL_API_KEY"} if pid == "default" else set(),
                             signed_in={"ANTHROPIC_API_KEY"} if pid == "default" else set())

        def save(self, home, name, value):
            self._of(home)[name] = value

        def remove(self, home, name):
            self._of(home).pop(name, None)

        def restart_needed(self, home, name, value):
            return Path(home) == root and name == "ELEVENLABS_API_KEY"

        def refresh(self):
            pass

        def allow_in_commands(self, names):
            pass
    return DemoKeys()


def demo_board():
    """A made-up board (docs/kanban.md), in memory, shaped like Hermes' own."""
    import time
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "plugin"))
    from tests.test_kanban import FakeBoards

    class DemoBoards(FakeBoards):
        def workflow(self):
            keys = ["triage", "todo", "scheduled", "ready", "running", "blocked", "review", "done"]
            moves = {"triage": ["todo", "ready"], "todo": ["triage", "scheduled", "ready"],
                     "scheduled": ["triage", "todo", "ready"], "ready": ["triage", "todo", "scheduled", "blocked", "review", "done"],
                     "running": ["triage", "todo", "ready", "blocked", "review", "done"],
                     "blocked": ["triage", "todo", "ready", "done"], "review": ["triage", "todo", "ready", "done"],
                     "done": ["triage", "todo", "ready"], "archived": ["triage", "todo", "ready"]}
            for k in keys:
                moves[k] = moves[k] + ["archived"]
            return [{"key": k, "label": k.capitalize()} for k in keys], moves

        def card(self, board, task_id):
            t = super().card(board, task_id)
            t.setdefault("created_at", time.time() - 3600)
            return t

        def comment(self, board, task_id, body, author):
            self._require(task_id)
            self.comments.setdefault(task_id, []).append(
                {"id": len(self.comments.get(task_id, [])) + 1, "author": author, "body": body, "created_at": time.time()})
            self._touch(task_id)
            return self.card(board, task_id)

        def task(self, board, task_id):
            got = super().task(board, task_id)
            got["parents"] = [{"id": p, "title": self.tasks_[p]["title"], "status": self.tasks_[p]["status"]}
                              for p, c in self.links if c == task_id]
            got["children"] = [{"id": c, "title": self.tasks_[c]["title"], "status": self.tasks_[c]["status"]}
                               for p, c in self.links if p == task_id]
            now = time.time()
            got["runs"] = [{"id": 1, "profile": got["task"].get("assignee") or "default", "status": "done",
                            "outcome": "completed", "started_at": now - 5400, "ended_at": now - 4800,
                            "summary": "Collected the numbers and drafted an outline.", "error": None}] \
                if got["task"]["status"] in ("done", "review", "running") else []
            got["events"] = [{"id": 1, "kind": "created", "created_at": now - 7200, "summary": "Created"}]
            return got

    b = DemoBoards()
    now = time.time()
    day = 86400
    for title, status, who, pri, summary, more in [
            ("Book the venue for the launch party", "running", "scout", 2, "Called three places; waiting on one quote.",
             {"due_at": now + day, "body": "Somewhere for 40 people, near the river. Under $2,000."}),
            ("Draft the beta announcement", "ready", "juniper", 1, None, {"due_at": now + 3 * day}),
            ("Review the Q3 invoices", "blocked", "default", 3, None,
             {"needs": "The October statement is missing. Can you send it, or should I go ahead without it?",
              "block_kind": "needs_input", "due_at": now - day}),
            ("Plan the coast weekend", "todo", "atlas", 0, None, {}),
            ("Sort the inbox newsletters", "triage", None, 0, None, {}),
            ("Summarise the meeting notes", "done", "juniper", 0, "Ship beta Friday; review moved to Tuesday.", {}),
            ("Find a quiet cafe near the office", "done", "scout", 0, "Fernwood Coffee, 8 min walk.", {}),
            ("Pick the photo for the invite", "blocked", "juniper", 0, None,
             {"needs": "I narrowed it to two: the bridge at dusk or the garden table. Which one?", "block_kind": "needs_input"}),
            ("Check the new pricing page", "review", "atlas", 2, "All three tiers updated; ready for your eyes.", {}),
            ("Compare flights to Lisbon", "running", "atlas", 0, "Looking at Thursday departures.", {}),
            ("Renew the domain", "scheduled", "default", 1, None, {"due_at": now + 9 * day}),
            ("Write the thank-you notes", "todo", "juniper", 0, None, {})]:
        card = b.create("default", title=title, body=None, assignee=who, priority=pri, parents=[], triage=False, author="demo")
        t = b.tasks_[card["id"]]
        t.update(status=status, summary=summary, created_at=now - day, **more)
        if status == "running":
            t["running_since"] = now - (1500 if who == "scout" else 200)
        if status == "done":
            t["completed_at"] = now - 3600
    for i in range(40):  # older finished work, for search
        card = b.create("default", title=f"Weekly report {40 - i}", body=None, assignee="default", priority=0, parents=[],
                        triage=False, author="demo")
        b.tasks_[card["id"]].update(status="done", completed_at=now - (i + 2) * day, created_at=now - (i + 3) * day,
                                    summary="Sent to the team.")
    plan = b"Launch party\n\n- 40 guests\n- River side\n- Budget: $2,000\n"
    b.files["t_1"] = [{"id": 1, "name": "Party brief.txt", "mime": "text/plain", "size": len(plan), "by": "Phillip",
                       "created_at": now - 7000, "data": plan}]
    b.n_files = 1
    b.logs["t_1"] = "Reading the brief…\nSearching venues near the river\nCalled Mill House: free on the 12th\n" * 6
    b.comments["t_1"] = [{"id": 1, "author": "scout", "body": "Mill House is **free on the 12th**. Waiting for their quote.",
                          "created_at": now - 900}]
    b.links.add(("t_4", "t_12"))
    b.links.add(("t_3", "t_2"))
    if files := demo_files():  # DEMO_FILES=<folder>: a finished task with them (docs/file-viewer.md)
        card = b.create("default", title="Make a water bottle to print", body="With a cap that fits.", assignee="juniper",
                        priority=0, parents=[], triage=False, author="demo")
        b.tasks_[card["id"]].update(status="done", completed_at=now - 600, created_at=now - 5000,
                                    summary="The bottle and its cap, ready to print.")
        b.files[card["id"]] = [{"id": 100 + i, "name": f.name, "size": f.stat().st_size, "by": "kanban_complete",
                                "mime": mimetypes.guess_type(f.name)[0] or "application/octet-stream",
                                "created_at": now - 700, "data": f.read_bytes()} for i, f in enumerate(files)]
    return b


def demo_files():
    folder = os.environ.get("DEMO_FILES")
    return sorted(f for f in Path(folder).iterdir() if f.is_file() and not f.name.startswith(".")) if folder else []


class DemoRestart:
    """Restarting Hermes (docs/restart.md), pretended: after DEMO_RESTART seconds (3 for "now") the phones are
    dropped and come back to "another run". Nothing really stops."""

    def __init__(self):
        self.boot, self.pending, self.gateway = secrets.token_hex(8), False, None

    def hello(self):
        return {"restart": True, "boot": self.boot, **({"restarting": True} if self.pending else {})}

    def answer(self, type_, data, device_id):
        if type_ == "hermes.restart" and data.get("boot") == self.boot and (data.get("now") or not self.pending):
            if self.pending:
                self.task.cancel()  # stop waiting
            self.pending = True
            wait = 3 if data.get("now") else float(os.environ.get("DEMO_RESTART", "30"))
            self.task = asyncio.get_running_loop().create_task(self._go(wait))
        return {"restarting": self.pending, "busy": 2, "background": 1}

    async def _go(self, wait):
        await asyncio.sleep(wait)
        self.boot, self.pending = secrets.token_hex(8), False
        for conn in list(self.gateway._conns):
            await conn.ws.close(1012, "restart")


async def seed_demo_projects(svc, demo, tmp):
    """Two made-up projects (docs/projects.md): chats, Board tasks, a file, a document and a question
    that waits."""
    projects = svc.gateway.projects

    def make(name, icon, goal, chats, tasks):
        project_id = projects.create({"name": name, "icon": icon, "goal": goal})["project"]["project_id"]
        for pid, session_id in chats:
            projects.assign({"profile_id": pid, "session_id": session_id, "project_id": project_id})
        for task_id in tasks:  # demo_board()'s, numbered in the order it makes them
            projects.task({"project_id": project_id, "board": "default", "task_id": task_id, "on": True})

    make("Launch party", "\N{PARTY POPPER}", "40 guests by the river, under $2,000",
         [("scout", "tg-cafe"), ("juniper", "desk-notes"), ("juniper", "lk-juniper")], ["t_1", "t_2", "t_6", "t_8"])
    make("Coast weekend", "\N{WATER WAVE}", "Two quiet nights by the sea in spring",
         [("atlas", "tui-packing"), ("atlas", "hermes-app-1"), ("atlas", "lk-atlas"), ("scout", "cli-hike")],
         ["t_4", "t_7"])
    plan = tmp / "Coast weekend.txt"
    plan.write_text("Coast weekend\n\nSat: cliff walk, sunset on the pier\nSun: slow breakfast, home by 6\n")
    await svc.gateway.publish_files(
        "atlas", [svc.gateway.files.add_agent_file("atlas", plan, plan.name, "text/plain")], "Here's the plan so far.")
    await svc.gateway.artifacts.create("atlas", "Coast weekend itinerary", "html", ITINERARY_HTML)
    demo.asking = "atlas"
    await svc.prompts.ask_question("atlas", "demo", "Which day should we go kayaking?",
                                   ["Saturday", "Sunday", "Skip kayaking"], "demo-project-q")


INSTANCE_NAME = "Demo Hermes"
GROUP = ("Weekend trip", ["scout", "juniper", "atlas"])


async def main():
    keep = os.environ.get("DEMO_DATA")
    tmp = Path(keep) if keep else Path(tempfile.mkdtemp(prefix="lekora-demo-"))
    tmp.mkdir(parents=True, exist_ok=True)
    demo = Demo()
    demo.chats = chats = demo_chats()
    (tmp / "hermes").mkdir(parents=True, exist_ok=True)
    (tmp / "hermes" / "config.yaml").touch()  # Default's settings file (its contents live in _demo_configs)
    cfg = LekoraConfig(db_path=str(tmp / "lekora.db"), listen_host="127.0.0.1",
                       instance_name=INSTANCE_NAME, extra_hosts=["127.0.0.1"], profiles=PROFILES,
                       hermes_root=str(tmp / "hermes"))
    restart = DemoRestart()
    svc = LekoraService(demo, cfg, hermes_version="0.22.5", hermes_restart=restart,
                        commands_provider=lambda pid: COMMANDS, kanban_boards=demo_board(),
                        settings_reader=lambda pid: demo.settings_for(pid), model_info=_model_info,
                        resolvers=demo.resolvers(), tools_reader=tools_read, tools_writer=tools_write,
                        hermes_analytics=DemoAnalytics(), hermes_schedules=DemoCron(tmp / "cron"), draft_llm=demo_draft, run_cli=demo_cli, hermes_mcp=demo_mcp(), hermes_vault=demo_vault(tmp / "hermes"),
                        hermes_keys=demo_keys(tmp / "hermes"), key_llm=demo_key_name,
                        skills_scan=demo_scan, skill_llm=demo_skill_llm,
                        chat_sessions_reader=chats.lekora_sessions, current_session_reader=chats.current,
                        chat_records=chats,
                        config_io=(lambda path: _demo_configs.get(str(path), {}),
                                   lambda path, data: _demo_configs.__setitem__(str(path), data)))
    demo.svc = svc
    seed_demo_skills(tmp / "hermes")
    seed_demo_backups(tmp / "hermes")
    await svc.start()
    restart.gateway = svc.gateway
    catalog = _aimlapi_catalog()
    catalog.models()  # loaded now, so the picker has it from the start
    svc.gateway.models.aimlapi = catalog
    svc.prompts.aimlapi_model_ids = catalog.peek_ids
    svc.gateway.call_model._has_aimlapi_key = lambda pid: True  # every demo agent "has a key"
    # Routing choices are kept in memory here (a real host writes the agent's Hermes config).
    from lekora.routing_config import RoutingConfig
    saved = {}
    svc.gateway.models.routing = RoutingConfig(tmp / "backups", read=lambda path: saved.get(str(path), {}),
                                               write=lambda path, data: saved.__setitem__(str(path), data))
    if not svc.store.list_groups():  # a group chat to try (docs/group-chats.md)
        await svc.gateway.groups.create(*GROUP)
    if not svc.store.fetch_events_since(0):  # a fresh store: seed the opening conversations
        for pid, msgs in SEED.items():
            for role, text in msgs:
                svc.store.append_event(pid, "chat.message", {"role": role, "text": text})
        if files := demo_files():  # and one message with them all, in Juniper's chat
            keep = svc.gateway.files.add_agent_file
            await svc.gateway.publish_files("juniper", [keep("juniper", f) for f in files], "Here's the bottle.")
    if not svc.store.list_projects():
        await seed_demo_projects(svc, demo, tmp)
    out = io.StringIO()
    run_pair(svc.store, out, extra_hosts=["127.0.0.1"], listening=lambda p: True)
    print(out.getvalue(), flush=True)
    await asyncio.Event().wait()

if __name__ == "__main__":
    asyncio.run(main())
