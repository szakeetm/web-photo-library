#!/usr/bin/env python3
"""Round 2 of the calibration: checks the rule chosen after round 1 on fresh clips.

Rule: Live when a face is found (in the still, by the app, or in the clip, by Vision), or when the
motion is sustained: the 3rd-smallest of the 9 frame-pair changes is at least THRESHOLD.

  python3 report2.py <scores.jsonl> <app database> <out.html>
"""
import html
import json
import random
import sqlite3
import sys

scores_path, db_path, out_path = sys.argv[1:4]
THRESHOLD = 0.028
random.seed(11)

clips = [c for c in map(json.loads, open(scores_path)) if not c.get("error") and c["changed12"]]
db = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
for c in clips:
    n, q, area = db.execute("SELECT COUNT(*), MAX(quality), MAX(w*h) FROM face WHERE assetId = ?", (c["id"],)).fetchone()
    c["stillFaces"], c["faceArea"] = n, max(area or 0, c["maxFace"])
    c["sustained"] = sorted(c["changed12"])[2]
    c["taken"] = (db.execute("SELECT takenAt FROM asset WHERE id = ?", (c["id"],)).fetchone()[0] or "")[:16]
    c["face"] = c["faces"] > 0 or n > 0

faces = [c for c in clips if c["face"]]
plain = [c for c in clips if not c["face"]]
lively = sorted([c for c in plain if c["sustained"] >= THRESHOLD], key=lambda c: c["sustained"])
static = sorted([c for c in plain if c["sustained"] < THRESHOLD], key=lambda c: -c["sustained"])


def card(c, label):
    who = []
    if c["stillFaces"]:
        who.append(f"{c['stillFaces']} face(s) in still")
    if c["faces"]:
        who.append(f"{c['faces']} face(s) in clip")
    if who:
        who.append(f"largest {c['faceArea'] * 100:.2f}% of the picture")
    return f"""
    <figure>
      <div class="label">{label}</div>
      <video src="/api/assets/{c['id']}/motion" poster="/api/thumb/{c['id']}?e=0&fmt=jpeg"
        muted loop playsinline preload="none" onmouseenter="this.play()" onclick="this.paused?this.play():this.pause()"></video>
      <figcaption>
        <b>sustained motion {c['sustained'] * 100:.1f}%</b><br>
        <span>{html.escape(', '.join(who)) or 'no faces'}</span><br>
        <span class="muted">{c['taken']}</span>
      </figcaption>
    </figure>"""


def section(title, note, items, prefix):
    return f"""
  <section>
    <h2>{title} <span class="muted">· {note}</span></h2>
    <div class="grid">{''.join(card(c, f'{prefix}-{i + 1}') for i, c in enumerate(items))}</div>
  </section>"""


smallest_faces = sorted(faces, key=lambda c: c["faceArea"])[:10]
far_static = random.sample(static[20:], min(10, len(static[20:])))
parts = [
    section("A. Would be made still, closest to the line", f"the 20 highest of {len(static)}: any worth keeping Live?",
            static[:20], "A"),
    section("B. Would stay Live for motion", f"all {len(lively)}, lowest first: really moving?", lively, "B"),
    section("C. Would stay Live for a face", f"the 10 with the smallest faces of {len(faces)}: real faces?",
            smallest_faces, "C"),
    section("D. Would be made still, far from the line", f"10 random of the other {len(static) - 20}", far_static, "D"),
]
labels = {f"A-{i + 1}": c["id"] for i, c in enumerate(static[:20])}
labels |= {f"B-{i + 1}": c["id"] for i, c in enumerate(lively)}
labels |= {f"C-{i + 1}": c["id"] for i, c in enumerate(smallest_faces)}
labels |= {f"D-{i + 1}": c["id"] for i, c in enumerate(far_static)}
json.dump(labels, open(out_path.rsplit("/", 1)[0] + "/labels2.json", "w"))
open(out_path, "w").write(f"""<!doctype html>
<html><head><meta charset="utf-8"><title>Live Photo calibration, round 2</title>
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
<h1>Live Photo calibration, round 2</h1>
<p class="muted">{len(clips)} fresh random Live Photos (none from round 1). The rule from round 1: Live when a face is found, or
when something keeps moving through the clip (sustained motion ≥ {THRESHOLD * 100:.1f}%: even the calmer moments change).
Result here: {len(faces)} Live for a face, {len(lively)} Live for motion, {len(static)} static ({len(static) / len(clips):.0%}).
Hover a clip to play it; tap or click to play or pause.</p>
<p>Tell me the labels of any clip in the wrong group (e.g. A-4 worth keeping, B-2 static, C-7 no face).</p>
{''.join(parts)}
</body></html>""")
print(f"{len(clips)} clips: {len(faces)} face, {len(lively)} lively, {len(static)} static")
