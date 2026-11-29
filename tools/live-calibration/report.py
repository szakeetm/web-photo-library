#!/usr/bin/env python3
"""Builds the calibration page from analyze's scores: clips without faces or people are split into
score bands (10 clips shown per band); clips with faces or people are shown apart.

  python3 report.py <scores.jsonl> <app database> <Photos.sqlite copy> <out.html>
"""
import html
import json
import random
import sqlite3
import statistics
import sys

scores_path, db_path, photos_db, out_path = sys.argv[1:5]
SERVER = ""
PER_BAND = 10
random.seed(7)

clips = [json.loads(l) for l in open(scores_path)]
clips = [c for c in clips if not c.get("error") and c["changed"]]

db = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
ids = [c["id"] for c in clips]
q = ",".join("?" * len(ids))
still_faces = dict(db.execute(f"SELECT assetId, COUNT(*) FROM face WHERE assetId IN ({q}) GROUP BY assetId", ids))
names = dict(db.execute(f"SELECT assetId, relPath FROM file WHERE assetId IN ({q})", ids))
taken = dict(db.execute(f"SELECT id, takenAt FROM asset WHERE id IN ({q})", ids))

apple = {}
pdb = sqlite3.connect(f"file:{photos_db}?mode=ro", uri=True)
for uuid, act, auto in pdb.execute(
    "SELECT a.ZUUID, m.ZACTIVITYSCORE, m.ZAUTOPLAYSUGGESTIONSCORE FROM ZASSET a "
    "LEFT JOIN ZMEDIAANALYSISASSETATTRIBUTES m ON m.ZASSET = a.Z_PK WHERE a.ZKINDSUBTYPE = 2"):
    apple[uuid] = (act, auto)

for c in clips:
    ch = sorted(c["changed12"], reverse=True)
    # motion: the mean of the 3 busiest frame pairs (a brief movement counts, one glitch doesn't dominate)
    c["motion"] = statistics.mean(ch[:3])
    c["stillFaces"] = still_faces.get(c["id"], 0)
    uuid = names.get(c["id"], "").rsplit("/", 1)[-1].split(".")[0]
    c["apple"] = apple.get(uuid)
    c["taken"] = (taken.get(c["id"]) or "")[:16]
    c["people_any"] = c["faces"] > 0 or c["people"] > 0 or c["stillFaces"] > 0

plain = sorted([c for c in clips if not c["people_any"]], key=lambda c: c["motion"])
people = sorted([c for c in clips if c["people_any"]], key=lambda c: c["motion"])

# Bands by fixed motion thresholds (share of the picture that changes between frames)
EDGES = [0, 0.005, 0.015, 0.03, 0.06, 0.1, 0.16, 0.25, 1.01]
bands = []
for i in range(len(EDGES) - 1):
    lo, hi = EDGES[i], EDGES[i + 1]
    members = [c for c in plain if lo <= c["motion"] < hi]
    if members:
        bands.append((i + 1, lo, hi, members))


def pct(v):
    return f"{v * 100:.1f}%"


def card(c, label):
    a = c["apple"]
    apple_txt = "Apple: —" if not a or a[0] is None else f"Apple activity {a[0]:.2f} · autoplay {a[1]:.2f}"
    who = []
    if c["stillFaces"]:
        who.append(f"{c['stillFaces']} face(s) in still")
    if c["faces"]:
        who.append(f"{c['faces']} face(s) in clip")
    if c["people"]:
        who.append(f"{c['people']} person(s) in clip")
    pan = f" · {c['maxShift']} of 9 frame pairs not aligned" if c["maxShift"] >= 2 else ""
    return f"""
    <figure>
      <div class="label">{label}</div>
      <video src="{SERVER}/api/assets/{c['id']}/motion" poster="{SERVER}/api/thumb/{c['id']}?e=0&fmt=jpeg"
        muted loop playsinline preload="none" onmouseenter="this.play()" onclick="this.paused?this.play():this.pause()"></video>
      <figcaption>
        <b>motion {pct(c['motion'])}</b>{pan}<br>
        <span>{html.escape(', '.join(who)) or 'no faces or people'}</span><br>
        <span class="muted">{apple_txt} · {c['taken']}</span>
      </figcaption>
    </figure>"""


def pick(members):
    if len(members) <= PER_BAND:
        return members
    # evenly over the band, so its low and high ends both show
    step = (len(members) - 1) / (PER_BAND - 1)
    return [members[round(i * step)] for i in range(PER_BAND)]


parts = []
for n, lo, hi, members in bands:
    shown = pick(members)
    parts.append(f"""
  <section>
    <h2>Band {n}: motion {pct(lo)} – {pct(min(hi, 1))} <span class="muted">· {len(members)} of {len(plain)} clips without people</span></h2>
    <div class="grid">{''.join(card(c, f'B{n}-{i + 1}') for i, c in enumerate(shown))}</div>
  </section>""")

pshown = pick(people)
parts.append(f"""
  <section>
    <h2>With faces or people <span class="muted">· {len(people)} clips; kept Live whatever their motion. Shown lowest motion first:
    is the face detection right?</span></h2>
    <div class="grid">{''.join(card(c, f'P-{i + 1}') for i, c in enumerate(pshown))}</div>
  </section>""")

summary = " · ".join(f"band {n}: {len(m)}" for n, _, _, m in bands)
open(out_path, "w").write(f"""<!doctype html>
<html><head><meta charset="utf-8"><title>Live Photo motion calibration</title>
<style>
  body {{ font: 14px -apple-system, system-ui, sans-serif; margin: 24px; color: #1d1d1f; background: #fafafa; }}
  h1 {{ font-size: 22px; margin: 0 0 4px; }}
  h2 {{ font-size: 16px; margin: 28px 0 10px; }}
  .muted {{ color: #86868b; font-weight: 400; }}
  .grid {{ display: grid; grid-template-columns: repeat(auto-fill, minmax(180px, 1fr)); gap: 12px; }}
  figure {{ margin: 0; background: #fff; border-radius: 10px; overflow: hidden; box-shadow: 0 1px 3px rgba(0,0,0,.08); position: relative; }}
  video {{ width: 100%; aspect-ratio: 3 / 4; object-fit: cover; display: block; background: #ddd; cursor: pointer; }}
  figcaption {{ padding: 6px 8px 8px; font-size: 12px; line-height: 1.45; }}
  .label {{ position: absolute; top: 6px; left: 6px; z-index: 1; background: rgba(0,0,0,.6); color: #fff; font-weight: 600;
           font-size: 12px; padding: 1px 7px; border-radius: 6px; }}
</style></head><body>
<h1>Live Photo motion calibration</h1>
<p class="muted">{len(clips)} random Live Photos from the Apple Photos library. Hover a clip to play it (click to pause).
"Motion" is the share of the picture that changes by more than 12% between frames, once the camera's own
movement (shake, panning, tilting) is cancelled out; the mean of the 3 busiest moments. Clips without people: {summary}.</p>
<p>For each band, tell me whether it's safe to call those clips <b>static</b>, or name the clips that aren't (e.g. B4-7).</p>
{''.join(parts)}
</body></html>""")
print(f"{len(clips)} clips; {len(plain)} without people ({summary}); {len(people)} with people")
