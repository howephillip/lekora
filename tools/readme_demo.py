"""The made-up household behind the README screenshots. Everyday jobs, no real data.

    plugin/.venv/bin/python tools/readme_demo.py      (prints a pairing link)

It is tools/demo_host.py with its own people, chats and replies. What to type in a chat:
  Theo   "the movie server won't load on the TV"   -> an approval
         "make me a phone stand I can print"       -> a 3D file
  Rio    "pick whichever campsite you think"       -> a question, then a login card
         "will the battery run the fridge"         -> a calculator
  June   "compare internet plans for the new flat" -> three helpers
"""
import asyncio
import os
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import demo_host as base  # noqa: E402

base.INSTANCE_NAME = "Home Server"
base.GROUP = ("Friday dinner", ["juniper", "default", "atlas"])
base.PROFILES = [
    {"profile_id": "default", "name": "Maya", "avatar": "sparkles", "description": "Calendar, email and reminders"},
    {"profile_id": "scout", "name": "Theo", "avatar": "sparkles", "description": "The home server and gadgets"},
    {"profile_id": "juniper", "name": "June", "avatar": "sparkles", "description": "Writing, meals and shopping"},
    {"profile_id": "atlas", "name": "Rio", "avatar": "sparkles", "description": "Trips and weekends"},
]
base.SEED = {
    "atlas": [
        ("user", "Camping the first weekend of May? Somewhere on the water, under 2 hours."),
        ("assistant", "Two have space:\n\n- **Cedar Lake**: right on the water, no showers, 1h 20\n- **Pine Ridge**: showers, a short walk to the river, 1h 45\n\nBoth are about $30 a night."),
    ],
    "juniper": [
        ("user", "Dinner for 6 on Friday, one vegetarian. Nothing that keeps me in the kitchen all night"),
        ("assistant", "Mushroom risotto, so Priya eats what everyone else eats. Green salad, and a lemon tart you can make Thursday."),
        ("user", "perfect. shopping list?"),
        ("assistant", "- arborio rice, 500g\n- chestnut mushrooms, 800g\n- parmesan\n- 6 lemons\n- butter, eggs, cream\n- rocket and pears"),
    ],
    "scout": [
        ("user", "why does the wifi keep dropping in the back bedroom"),
        ("assistant", "That room is two brick walls from the router. Moving it to the hallway shelf should fix it. If not, your old router can work as a second access point and I can set it up."),
        ("user", "moved it, much better"),
        ("assistant", "Nice. Signal back there went from 1 bar to 3."),
    ],
    "default": [
        ("assistant", "**Morning brief**\n\n- 10:30 dentist. Leave by 10:10\n- 3:00 call with the landlord about the lease\n- Your package arrives between 1 and 4\n\nJess emailed asking if Friday dinner is still on."),
        ("user", "yes! tell Jess 7pm and don't bring anything"),
        ("assistant", "Here's the reply:\n\n\"Yes! 7pm at ours. Don't bring a thing, just yourselves.\"\n\nSend it?"),
    ],
}


# ---- chats from other apps ------------------------------------------------------------------

def chats():
    from lekora.continuity import MemoryRecords
    r = MemoryRecords()
    now, h = time.time(), 3600
    day = 24 * h

    def add(pid, sid, source, title, lines, ago, **kw):
        r.add(pid, sid, source, title, [(role, text, now - ago + i * 40, source == "lekora")
                                        for i, (role, text) in enumerate(lines)], **kw)

    order = {"default": 300, "scout": 2 * h, "atlas": 5 * h, "juniper": day + h}
    titles = {"default": "Today", "scout": "Wifi in the back bedroom", "atlas": "Camping in May", "juniper": "Shopping and the new flat"}
    for pid, msgs in base.SEED.items():
        add(pid, f"lk-{pid}", "lekora", titles[pid], msgs, order[pid])
        r.current_ids[pid] = f"lk-{pid}"
    add("default", "desk-lease", "desktop", "Lease questions", [
        ("user", "What should I ask before renewing the lease?"),
        ("assistant", "Ask about the rent increase, who pays for the boiler service, and the notice period.")], 3 * h, cost=0.11)
    add("juniper", "desk-cover", "desktop", "Cover letter", [
        ("user", "Make this cover letter sound less stiff"),
        ("assistant", "Done. I cut the first paragraph and led with the project you ran.")], 7 * h, cost=0.08)
    add("scout", "cli-photos", "cli", "Photo backup", [
        ("user", "Back up the camera folder every night"),
        ("assistant", "Set for 2am. Last run copied 214 photos.")], day + 3 * h, cost=0.34)
    add("default", "tg-gift", "telegram", "Gift ideas for Dad", [
        ("user", "ideas for dad's birthday, he has everything"),
        ("assistant", "A day at the steam railway, a good bread knife, or a framed print of the old house.")], 2 * day)
    add("atlas", "tui-pack", "tui", "Packing list", [
        ("user", "Packing list for two nights camping"),
        ("assistant", "Tent, mats, sleeping bags, stove, lighter, head torch, warm layers, rain jacket.")], 3 * day)
    add("scout", "tg-printer", "telegram", "Printer won't connect", [
        ("user", "printer says offline again"),
        ("assistant", "It picked up a new address. I fixed it to a permanent one, so it shouldn't happen again.")], 4 * day)
    add("default", "desk-car", "desktop", "Car insurance quotes", [
        ("user", "Find me three quotes before it renews"),
        ("assistant", "Cheapest like-for-like is $41 a month, $9 less than now.")], 6 * day, cost=0.52)
    for i in range(3):
        add("default", f"cron-brief-{i}", "cron", f"Morning brief · day {i + 1}",
            [("assistant", "Morning brief.")], i * day + 4 * h)
    return r


base.demo_chats = chats


# ---- files and pages ------------------------------------------------------------------------

def phone_stand_stl() -> str:
    """A phone stand, as a text STL: its side view pushed out to 70 mm wide."""
    outline = [(0, 0), (92, 0), (92, 8), (68, 8), (90, 74), (80, 78), (56, 8), (16, 8), (16, 20), (7, 20), (7, 8), (0, 8)]

    def cross(o, a, b):
        return (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0])

    def inside(p, a, b, c):
        return cross(a, b, p) >= 0 and cross(b, c, p) >= 0 and cross(c, a, p) >= 0

    left, ears = list(range(len(outline))), []
    while len(left) > 3:
        for k, i in enumerate(left):
            a, b, c = outline[left[k - 1]], outline[i], outline[left[(k + 1) % len(left)]]
            if cross(a, b, c) > 0 and not any(inside(outline[j], a, b, c) for j in left
                                              if outline[j] not in (a, b, c)):
                ears.append((a, b, c))
                left.pop(k)
                break
        else:
            break
    ears.append(tuple(outline[i] for i in left))
    faces = []
    for a, b, c in ears:  # the two sides
        faces.append([(a[0], 0, a[1]), (b[0], 0, b[1]), (c[0], 0, c[1])])
        faces.append([(a[0], 70, a[1]), (c[0], 70, c[1]), (b[0], 70, b[1])])
    for i, a in enumerate(outline):  # and the band around them
        b = outline[(i + 1) % len(outline)]
        faces.append([(a[0], 0, a[1]), (a[0], 70, a[1]), (b[0], 70, b[1])])
        faces.append([(a[0], 0, a[1]), (b[0], 70, b[1]), (b[0], 0, b[1])])
    out = ["solid phone_stand"]
    for f in faces:
        out.append("facet normal 0 0 0\n outer loop")
        out += [f"  vertex {x} {y} {z}" for x, y, z in f]
        out.append(" endloop\nendfacet")
    return "\n".join(out + ["endsolid phone_stand"]) + "\n"


STYLE = """<meta name="viewport" content="width=device-width,initial-scale=1">
<style>:root{color-scheme:dark}body{margin:0;padding:18px;font-family:-apple-system,system-ui,sans-serif;background:#0b1013;color:#e8eef0}
h1{font-size:22px;margin:4px 0 14px}.card{background:#151d22;border-radius:16px;padding:16px;margin-bottom:12px}
.big{font-size:44px;font-weight:700;color:#4fc0c4}small{color:#8a9aa0}label{display:flex;justify-content:space-between;margin-bottom:8px}
input[type=range]{width:100%;accent-color:#4fc0c4}li{margin:6px 0}h2{font-size:16px;margin:0 0 8px;color:#4fc0c4}</style>"""

BATTERY_HTML = "<!doctype html><html><head>" + STYLE + """</head><body><h1>Fridge on battery</h1>
<div class="card"><div class="big" id="n"></div><small>nights before it runs flat</small></div>
<div class="card"><label><span>Battery</span><b id="bv"></b></label><input id="b" type="range" min="250" max="2000" step="10" value="770"></div>
<div class="card"><label><span>Fridge draws</span><b id="wv"></b></label><input id="w" type="range" min="20" max="80" value="35"></div>
<div class="card"><label><span>Running time</span><b id="hv"></b></label><input id="h" type="range" min="4" max="24" value="9"></div>
<script>const $=i=>document.getElementById(i);function u(){const b=+$('b').value,w=+$('w').value,h=+$('h').value;
$('bv').textContent=b+' Wh';$('wv').textContent=w+' W';$('hv').textContent=h+' h a day';$('n').textContent=(b*0.85/(w*h)).toFixed(1)}
['b','w','h'].forEach(i=>$(i).oninput=u);u()</script></body></html>"""

CAMP_HTML = "<!doctype html><html><head>" + STYLE + """</head><body><h1>Cedar Lake, two nights</h1>
<div class="card"><h2>Friday</h2><ul><li>Leave by 3, about 1h 20</li><li>Set up before dark</li><li>Sausages and bread on the stove</li></ul></div>
<div class="card"><h2>Saturday</h2><ul><li>Coffee by the water</li><li>Lake loop, 7 km</li><li>Chilli, made at home, reheated</li></ul></div>
<div class="card"><h2>Sunday</h2><ul><li>Eggs, pack up</li><li>Home by 2</li></ul></div></body></html>"""


# ---- what the agents say --------------------------------------------------------------------

async def deliver(self, profile_id, text, message_id, files=None, instructions=None, spoken=False):
    gw = self.svc.gateway
    if profile_id.startswith("g."):
        return await self._group_turn(profile_id, text)
    raw = text.strip()
    t = raw.lower()
    st = self.settings_for(profile_id)
    if raw.startswith("/"):
        return await self._command(profile_id, raw, st)
    self.asking = profile_id
    now = self.chats.current(profile_id)
    if now:
        self.chats.say(profile_id, now, "user", raw, gateway=True)

    async def say(words, status=None):
        await base._stream(gw, profile_id, words, status)

    if "movie server" in t:
        await say("Jellyfin stopped about an hour ago, right after it updated itself. A restart should bring it back.",
                  "Checking the server…")
        await self.svc.prompts.ask_approval(profile_id, "demo", "sudo systemctl restart jellyfin",
                                            "Restarts the Jellyfin service", ["once", "session", "always", "deny"])
    elif "phone stand" in t:
        await say("Here's one that leans back, with a lip at the front to hold the phone. About 2 hours to print, no supports.",
                  "Modelling…")
        folder = Path(tempfile.mkdtemp(prefix="lekora-stl-"))
        stl = folder / "Phone stand.stl"
        stl.write_text(phone_stand_stl())
        await gw.publish_files(profile_id, [gw.files.add_agent_file(profile_id, stl, stl.name, "model/stl")], "")
    elif "campsite" in t or "pick" in t:
        await say("I'd go with Cedar Lake. Before I book it:", "Checking availability…")
        await self.svc.prompts.ask_question(profile_id, "demo", "Which pitch do you want at Cedar Lake?",
                                            ["Lakeside ($34 a night)", "In the trees ($28 a night)", "Hold off for now"], "demo-q")
    elif "fridge" in t or "battery" in t:
        await say("Just about. It's good for two nights if the fridge only runs when it needs to. Here's a calculator so you can play with it.",
                  "Working it out…")
        await gw.artifacts.create(profile_id, "Fridge on battery", "html", BATTERY_HTML)
    elif "internet plan" in t:
        await self._research(profile_id)
    else:
        await say("On it. I'll have something for you shortly.", "Thinking…")


async def research(self, pid):
    gw = self.svc.gateway
    await base._stream(gw, pid, "Three providers cover that street. I'll check them all at once.", "Delegating…")
    goals = [("h1", "FibreOne: price, speed and contract", ["web_search", "browser_navigate", "web_search"],
              "$45 a month, 500 Mbps, 18 months."),
             ("h2", "CityNet: price, speed and contract", ["web_search", "browser_navigate", "read_file"],
              "$38 a month, 150 Mbps, monthly."),
             ("h3", "Metro Cable: price, speed and contract", ["web_search", "browser_navigate"],
              "$52 a month, 900 Mbps, 24 months.")]
    d = gw.delegations
    for hid, goal, _, _ in goals:
        await d.started(chat_id=pid, turn="demo-research", helper_id=hid, goal=goal)
    for step in range(3):
        await asyncio.sleep(1.1)
        for hid, _, tools, _ in goals:
            if step < len(tools):
                await d.used_tool(hid, tools[step])

    async def finish():
        await asyncio.sleep(float(os.environ.get("DEMO_RESEARCH_HOLD", "40")))
        for hid, _, _, summary in goals:
            await d.finished(helper_id=hid, status="completed", summary=summary, duration_ms=52000)
        await base._stream(gw, pid, "**CityNet** is the one I'd take: $38 a month and you can leave any time. "
                           "150 Mbps is plenty for two people.\n\nFibreOne is faster, but ties you in for 18 months.", "Comparing…")
    self.hold_research = asyncio.get_running_loop().create_task(finish())


async def group_turn(self, chat, text):
    member = chat.rsplit(".", 1)[-1]
    lines = {
        "juniper": "Risotto for the main, salad on the side, lemon tart after. The list is ready when you are.",
        "default": "You're free from 3 on Friday. I put a shopping run at 4:30 in your calendar.",
        "atlas": "The Friday market is open till 8 this week, and the mushroom stall will be there.",
    }
    await asyncio.sleep({"juniper": 0.3, "default": 0.9, "atlas": 1.5}.get(member, 0.6))
    await base._stream(self.svc.gateway, chat, lines.get(member, "(pass)"), "Thinking…", lead=0.4)


def resolvers(self):
    from lekora.prompts import Resolvers
    demo = self

    def approve(session_key, choice, reason, request_id=None):
        if choice == "deny":
            demo.follow_up(demo.asking, "OK, I've left it alone.")
        else:
            demo.follow_up(demo.asking, "Restarted. Jellyfin is back, try the TV again.", "Restarting Jellyfin…")
        return 1

    def answer(clarify_id, text):
        async def carry_on():
            await base._stream(demo.svc.gateway, demo.asking,
                               "Booking that now. The campground site wants you signed in first.", "Opening the site…")

            async def saved(card_id, data):
                return "saved"
            await demo.svc.prompts.ask_login(demo.asking, "demo", "https://cedarlake.example", "Rio", 300, saved)
        asyncio.get_running_loop().create_task(carry_on())
        return True

    async def confirm(session_key, confirm_id, choice):
        return True, "New conversation started."
    return Resolvers(approve=approve, answer=answer, approval_timeout=lambda: 300, confirm=confirm)


base.Demo.deliver_to_agent = deliver
base.Demo._research = research
base.Demo._group_turn = group_turn
base.Demo.resolvers = resolvers

_settings_for = base.Demo.settings_for


def settings_for(self, pid):
    state = _settings_for(self, pid)
    if state["title"] is None:
        state["title"] = {"default": "Today", "scout": "Wifi in the back bedroom", "atlas": "Camping in May",
                          "juniper": "Shopping and the new flat"}.get(pid)
    return state


base.Demo.settings_for = settings_for


# ---- board, schedules, projects and the rest ------------------------------------------------

_demo_board = base.demo_board


def board():
    b = _demo_board()
    for store in (b.tasks_, b.links, b.files, b.logs, b.comments):
        store.clear()
    b.n = b.n_files = 0
    now, day = time.time(), 86400
    for title, status, who, pri, summary, more in [
            ("Book Cedar Lake for May", "running", "atlas", 2, "Lakeside pitch is free. Signing in to book it.",
             {"due_at": now + day, "body": "Two nights, first weekend of May. Lakeside if there's one."}),
            ("Fix the porch light timer", "ready", "scout", 1, None, {}),
            ("Call the landlord about the lease", "todo", "default", 2, None, {"due_at": now + 2 * day}),
            ("Plan camp meals", "triage", None, 0, None, {}),
            ("Check the tent and mats", "todo", "atlas", 0, None, {}),
            ("Compare internet plans", "done", "juniper", 0, "CityNet, $38 a month, no contract.", {}),
            ("Back up the family photos", "running", "scout", 0, "3,200 of 4,100 copied.", {}),
            ("Pick a photo for Dad's card", "blocked", "juniper", 0, None,
             {"needs": "Down to two: him on the boat, or the one with the dog. Which?", "block_kind": "needs_input"}),
            ("Draft the move-out email", "review", "juniper", 1, "Ready for you to read.", {}),
            ("Renew the car registration", "scheduled", "default", 1, None, {"due_at": now + 9 * day}),
            ("Print a phone stand", "done", "scout", 0, "Model made. Slicing took 2 minutes.", {})]:
        card = b.create("default", title=title, body=None, assignee=who, priority=pri, parents=[], triage=False, author="demo")
        b.tasks_[card["id"]].update(status=status, summary=summary, created_at=now - day, **more)
        if status == "running":
            b.tasks_[card["id"]]["running_since"] = now - (900 if who == "atlas" else 200)
        if status == "done":
            b.tasks_[card["id"]]["completed_at"] = now - 3600
    note = b"Cedar Lake\n\n- 2 adults\n- lakeside pitch\n- first weekend of May\n"
    b.files["t_1"] = [{"id": 1, "name": "Booking notes.txt", "mime": "text/plain", "size": len(note), "by": "Sam",
                       "created_at": now - 7000, "data": note}]
    b.n_files = 1
    b.comments["t_1"] = [{"id": 1, "author": "atlas", "body": "Lakeside pitch 4 is **free both nights**.",
                          "created_at": now - 900}]
    stl = phone_stand_stl().encode()
    b.files["t_11"] = [{"id": 2, "name": "Phone stand.stl", "mime": "model/stl", "size": len(stl), "by": "kanban_complete",
                        "created_at": now - 700, "data": stl}]
    b.links.add(("t_1", "t_4"))
    return b


base.demo_board = board


class Cron(base.DemoCron):
    def __init__(self, root):
        super().__init__(root)
        self.inner.jobs = {}
        for profile, name, prompt, when, last, state in [
                ("default", "Morning brief", "Check my calendar and email and send me the short version of today, anything urgent first.",
                 "weekdays at 8:00 AM", 0, "scheduled"),
                ("default", "Bin night", "Remind me to put the bins out, and say which colour it is this week.",
                 "Tuesdays at 7:00 PM", -7, "scheduled"),
                ("default", "Week ahead", "Tell me what's on this week and suggest dinners for the busy nights.",
                 "Sundays at 6:00 PM", -2, "scheduled"),
                ("atlas", "Campsite cancellations", "Check Cedar Lake for a lakeside pitch opening up in May and tell me if one does.",
                 "daily at 9:00 AM", -1, "scheduled"),
                ("scout", "Backup check", "Check last night's photo backup finished. Only message me if it didn't.",
                 "Mondays at 7:00 AM", -3, "paused")]:
            job = self.inner.create(profile, {"name": name, "prompt": prompt, "schedule": when, "deliver": "lekora:" + profile})
            then = self.dt.datetime.now().astimezone() + self.dt.timedelta(days=last, hours=-2)
            job.update(next_run_at=self.preview(when)["next"][0], last_run_at=then.isoformat(), last_status="ok",
                       schedule_display=when, schedule={"kind": "cron", "display": when, "expr": self.preview(when)["expr"]})
            if state == "paused":
                self.inner.pause(profile, job["id"])
        self.inner.created.clear()

    def output(self, profile, job_id, run_id):
        return "Sent to your Lekora chat."


base.DemoCron = Cron


async def draft(instructions, text):
    return {"name": "Week ahead", "prompt": "Tell me what's on this week and suggest dinners for the busy nights.",
            "schedule": "Sundays at 6:00 PM"}


base.demo_draft = draft


async def projects(svc, demo, tmp):
    p = svc.gateway.projects

    def make(name, icon, goal, chat_ids, task_ids):
        project_id = p.create({"name": name, "icon": icon, "goal": goal})["project"]["project_id"]
        for pid, session_id in chat_ids:
            p.assign({"profile_id": pid, "session_id": session_id, "project_id": project_id})
        for task_id in task_ids:
            p.task({"project_id": project_id, "board": "default", "task_id": task_id, "on": True})

    make("The move", "\N{PACKAGE}", "Out of the old flat by the 1st",
         [("default", "desk-lease"), ("juniper", "desk-cover")], ["t_3", "t_6", "t_9"])
    make("May camping", "\N{TENT}", "Two nights on the water, first weekend of May",
         [("atlas", "tui-pack"), ("atlas", "lk-atlas")], ["t_1", "t_4", "t_5"])
    packing = Path(tmp) / "Packing list.txt"
    packing.write_text("Tent\nMats\nSleeping bags\nStove and lighter\nHead torch\nRain jacket\n")
    await svc.gateway.publish_files(
        "atlas", [svc.gateway.files.add_agent_file("atlas", packing, packing.name, "text/plain")], "The packing list.")
    await svc.gateway.artifacts.create("atlas", "Cedar Lake weekend", "html", CAMP_HTML)


base.seed_demo_projects = projects


# ---- smaller screens ------------------------------------------------------------------------

base.DEMO_LOGINS = [
    ("https://trains.example.com", "sam@example.com", "trains.example.com", {"atlas": "demo-only-orchid-41"}),
    ("https://energy.example.com", "sam@example.com", "energy.example.com", {"default": "demo-only-maple-07"}),
    ("https://library.example.org", "sam.reads", "library.example.org",
     {"default": "demo-only-harbour-22", "juniper": "demo-only-harbour-22"}),
    ("https://market.example.net", "sam@example.com", "market.example.net", {"juniper": "demo-only-lantern-63"}),
    ("https://broadband.example", "sam@example.com", "broadband.example",
     {"scout": "demo-only-pier-18", "default": "demo-only-pier-18"}),
]


def skills(root):
    folder = root / "skills"
    if (folder / ".bundled_manifest").exists():
        return
    for rel, name, desc in (("productivity/calendar-digest", "calendar-digest", "Sum up the day's calendar"),
                            ("research/web-brief", "web-brief", "Short researched answers with sources"),
                            ("home/meal-plan", "meal-plan", "Plan the week's dinners and the shopping"),
                            ("hermes-agent", "hermes-agent", "How Hermes works")):
        home = folder / rel
        home.mkdir(parents=True, exist_ok=True)
        (home / "SKILL.md").write_text(f"---\nname: {name}\ndescription: \"{desc}\"\n---\n\n## When to use\n\n{desc}.\n")
    (folder / ".bundled_manifest").write_text("hermes-agent:x\nweb-brief:y\n")


base.seed_demo_skills = skills

_demo_mcp = base.demo_mcp


def mcp():
    backend = _demo_mcp()
    backend.configs = {"default": {"linear": {"url": "https://mcp.linear.app/mcp", "auth": "oauth"},
                                   "home-assistant": {"url": "http://homeassistant.local:8123/mcp_server/sse"}},
                       "scout": {"home-assistant": {"url": "http://homeassistant.local:8123/mcp_server/sse"}}}
    return backend


base.demo_mcp = mcp

_demo_keys = base.demo_keys


def keys(root):
    pretend = _demo_keys(root)
    pretend.token_names = lambda home: set()  # no password manager in this house
    return pretend


base.demo_keys = keys

if __name__ == "__main__":
    asyncio.run(base.main())
