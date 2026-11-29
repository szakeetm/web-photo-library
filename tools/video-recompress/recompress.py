#!/usr/bin/env python3
"""One-time re-encode of a remote (rclone) source's inefficient or outdated videos to HEVC, replacing
the originals there; the originals are moved to a backup folder on the same remote.

Targets (measured in tools/live-calibration's sibling benchmark): MJPEG (incl. OpenDML dmb1), H.263 and
MPEG-4 Part 2 (always replaced: they play almost nowhere), and H.264 above 10 Mb/s (replaced only when the
new file is at most 70% of the original). Encoder: Apple's hardware HEVC (VideoToolbox, -q:v 60), which
matched x265 CRF 23 in size and VMAF on the owner's files at a fraction of the time.

Steps (each resumable; state in <work>/state.json):
  plan      list the targets from the app's database
  download  fetch them (rclone, parallel transfers)
  encode    re-encode + verify; decide replace/keep per file
  swap      on the remote: move originals (and renamed files' sidecars) to the backup folder, upload the
            new files (and renamed sidecars), verify by hash
  db        point the app's file rows of renamed files at their new names (so a rescan relinks
            albums, favourites…) and drop stale mirror copies
  clean     delete the local work files

  recompress.py <step> --db <library.sqlite> --work <dir> [--root remote-1]

Redo (re-encode files an earlier run replaced, from the originals in the backup folder, overwriting
that run's files in place; nothing is moved or renamed again):
  recompress.py plan --redo-of <earlier work dir> --group mjpeg --work <new dir> --db …
  then download / encode --encoder x265 --crf 20 / swap / db / clean as above, with the new --work.
"""
import argparse, json, os, re, shutil, sqlite3, subprocess, sys, time

FF, FP = "/opt/homebrew/bin/ffmpeg", "/opt/homebrew/bin/ffprobe"
RCLONE = shutil.which("rclone") or "/opt/homebrew/bin/rclone"
BACKUP = "Photos/Replaced_video_originals"
KEEP_EXT = {".mov": "mov", ".mp4": "mp4", ".m4v": "mp4"}   # containers HEVC goes into as they are
H264_MIN_SAVING = 0.70        # H.264: replaced only if the new file is at most 70% of the original
TRANSFERS = 16

ap = argparse.ArgumentParser()
ap.add_argument("step")
ap.add_argument("--db", required=True)
ap.add_argument("--work", required=True)
ap.add_argument("--root", default="remote-1")
ap.add_argument("--remote-path")
ap.add_argument("--encoder", choices=["vt", "x265"], default="vt",
                help="vt: Apple's hardware HEVC (-q:v 60); x265: software HEVC at --crf (higher quality per byte)")
ap.add_argument("--crf", default="20")
ap.add_argument("--redo-of", help="plan: take the replaced videos of this earlier work dir")
ap.add_argument("--group", help="plan with --redo-of: only this group (mjpeg, old, h264)")
args = ap.parse_args()
W = args.work
os.makedirs(W, exist_ok=True)
STATE = f"{W}/state.json"
state = json.load(open(STATE)) if os.path.exists(STATE) else {}


def save():
    json.dump(state, open(STATE + ".tmp", "w"), indent=1)
    os.replace(STATE + ".tmp", STATE)


def log(*a):
    line = time.strftime("%H:%M:%S ") + " ".join(str(x) for x in a)
    print(line, flush=True)
    open(f"{W}/log.txt", "a").write(line + "\n")


def remote_base():
    if args.remote_path:
        return args.remote_path
    db = sqlite3.connect(f"file:{args.db}?mode=ro", uri=True)
    srcs = json.loads(db.execute("SELECT value FROM setting WHERE key='remoteSources'").fetchone()[0])
    n = int(args.root.split("-")[1])
    return next(s["path"] for s in srcs if s["id"] == n)


def rclone(*a, check=True):
    log("rclone", *a[:3], "…")
    r = subprocess.run([RCLONE, *a], capture_output=True, text=True)
    if check and r.returncode:
        raise SystemExit(f"rclone failed ({r.returncode}): {r.stderr[-2000:]}")
    return r


def group(codec, size, dur):
    if codec in ("jpeg", "dmb1"):
        return "mjpeg"
    if codec in ("h263", "mp4v"):
        return "old"
    if codec == "h264" and dur and size * 8 / dur > 10e6:
        return "h264"
    return None


def new_name(rel):
    stem, ext = os.path.splitext(rel)
    return rel if ext.lower() in KEEP_EXT else stem + ".mp4"


# ---------------------------------------------------------------------------------------------------
if args.step == "plan" and args.redo_of:
    old = json.load(open(f"{args.redo_of}/state.json"))
    assets = {}
    for id, a in old["assets"].items():
        if a.get("swapped") and (not args.group or a["group"] == args.group):
            a = {k: v for k, v in a.items() if k not in ("result", "swapped")}
            for p in a["paths"]:
                p.pop("sidecar_new", None)
            assets[id] = a
    remote = old["remote"]
    state = {"remote": remote, "redo": True, "source": remote.split(":", 1)[0] + ":" + BACKUP, "assets": assets}
    save()
    log(f"redo of {len(assets)} videos from {state['source']}, overwriting their files in {remote}")

elif args.step == "plan":
    db = sqlite3.connect(f"file:{args.db}?mode=ro", uri=True)
    rows = db.execute("""
        SELECT a.id, a.videoCodec, a.duration, f.relPath, f.sidecarRelPath, f.size, f.mtime
        FROM asset a JOIN file f ON f.assetId = a.id
        WHERE a.kind = 'video' AND a.missingSince IS NULL AND f.root = ? AND a.duration > 0
          AND a.contentId IS NULL   -- never a Live Photo movie (even one not paired with its still)
        ORDER BY f.relPath""", (args.root,)).fetchall()
    assets = {}
    for id, codec, dur, rel, sc, size, mtime in rows:
        g = group((codec or "").lower(), size, dur)
        if not g:
            continue
        a = assets.setdefault(id, {"id": id, "codec": codec, "group": g, "duration": dur, "paths": []})
        a["paths"].append({"rel": rel, "sidecar": sc, "size": size, "mtime": mtime, "new": new_name(rel)})
    state = {"remote": remote_base(), "assets": assets}
    save()
    by = {}
    for a in assets.values():
        by.setdefault(a["group"], [0, 0, 0])
        by[a["group"]][0] += 1
        by[a["group"]][1] += len(a["paths"])
        by[a["group"]][2] += sum(p["size"] for p in a["paths"])
    for g, (n, f, b) in by.items():
        log(f"{g}: {n} videos, {f} files, {b / 1e9:.2f} GB")
    log("renamed:", sum(p["new"] != p["rel"] for a in assets.values() for p in a["paths"]))

elif args.step == "download":
    os.makedirs(f"{W}/src", exist_ok=True)
    files = sorted({a["paths"][0]["rel"] for a in state["assets"].values()})
    open(f"{W}/download.txt", "w").write("\n".join(files) + "\n")
    rclone("copy", state.get("source", state["remote"]), f"{W}/src", "--files-from-raw", f"{W}/download.txt", "--transfers", str(TRANSFERS),
           "--checkers", "32", "--retries", "5", "--stats", "0")
    missing = [f for f in files if not os.path.exists(f"{W}/src/{f}")]
    log(f"downloaded {len(files) - len(missing)} of {len(files)}", "missing:", missing[:5])


def probe(path):
    r = subprocess.run([FP, "-v", "error", "-show_streams", "-show_format", "-of", "json", path], capture_output=True, text=True)
    if r.returncode:
        return None
    j = json.loads(r.stdout)
    v = next((s for s in j["streams"] if s["codec_type"] == "video"), None)
    a = next((s for s in j["streams"] if s["codec_type"] == "audio"), None)
    return {"dur": float(j["format"].get("duration") or 0), "vcodec": v and v["codec_name"], "acodec": a and a["codec_name"],
            "pix": v and v.get("pix_fmt"), "w": v and v["width"], "h": v and v["height"]}


if args.step == "encode":
    os.makedirs(f"{W}/out", exist_ok=True)
    todo = [a for a in state["assets"].values() if "result" not in a]
    log(f"encoding {len(todo)} of {len(state['assets'])}")
    for i, a in enumerate(todo, 1):
        p0 = a["paths"][0]
        src = f"{W}/src/{p0['rel']}"
        dst = f"{W}/enc/{a['id']}{os.path.splitext(p0['new'])[1]}"
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        s = probe(src)
        if not s or not s["vcodec"]:
            a["result"] = {"action": "keep", "why": "source unreadable"}
            save()
            log(i, "KEEP (unreadable)", p0["rel"])
            continue
        ten = bool(s["pix"] and "10" in s["pix"])
        if args.encoder == "x265":   # 4:2:0 always: a 4:2:2 MJPEG would otherwise give Rext HEVC, which Apple doesn't play
            vargs = ["-c:v", "libx265", "-crf", args.crf, "-preset", "medium", "-tag:v", "hvc1",
                     "-x265-params", "log-level=error", "-pix_fmt", "yuv420p10le" if ten else "yuv420p"]
        else:
            vargs = ["-c:v", "hevc_videotoolbox", "-q:v", "60", "-tag:v", "hvc1"]
            if ten:
                vargs += ["-profile:v", "main10", "-pix_fmt", "p010le"]
        aargs = ["-c:a", "copy"] if s["acodec"] == "aac" else ["-c:a", "aac", "-b:a", "160k"]
        fmt = KEEP_EXT.get(os.path.splitext(p0["new"])[1].lower(), "mp4")
        t = time.time()
        r = subprocess.run([FF, "-v", "error", "-y", "-i", src, "-map", "0:v:0", "-map", "0:a:0?", *vargs, *aargs,
                            "-map_metadata", "0", "-movflags", "+faststart+use_metadata_tags", "-f", fmt, dst],
                           capture_output=True, text=True)
        secs = time.time() - t
        n = probe(dst) if r.returncode == 0 else None
        ok = (n and n["vcodec"] == "hevc" and abs(n["dur"] - s["dur"]) <= max(0.5, 0.02 * s["dur"])
              and (n["acodec"] is not None) == (s["acodec"] is not None))
        if not ok:
            a["result"] = {"action": "keep", "why": f"encode/verify failed: {r.stderr[-300:] if r.returncode else n}"}
            log(i, "KEEP (failed)", p0["rel"], a["result"]["why"][:200])
        else:
            ratio = os.path.getsize(dst) / p0["size"]
            if a["group"] == "h264" and ratio > H264_MIN_SAVING:
                a["result"] = {"action": "keep", "why": f"only {ratio:.2f} of the original", "ratio": ratio}
            else:   # MJPEG and the old formats: replaced whatever the size, for compatibility
                os.utime(dst, (p0["mtime"], p0["mtime"]))   # the original's date
                a["result"] = {"action": "replace", "file": dst, "ratio": ratio, "bytes": os.path.getsize(dst)}
            log(i, a["result"]["action"].upper(), a["group"], f"{ratio:.2f}", f"{secs:.1f}s", p0["rel"])
        save()
    rep = [a for a in state["assets"].values() if a.get("result", {}).get("action") == "replace"]
    before = sum(p["size"] for a in rep for p in a["paths"])
    after = sum(a["result"]["bytes"] * len(a["paths"]) for a in rep)
    log(f"replace {len(rep)} videos: {before / 1e9:.2f} GB -> {after / 1e9:.2f} GB; keep {len(state['assets']) - len(rep)}")

elif args.step == "swap":
    remote, out = state["remote"], f"{W}/out"
    backup = remote.split(":", 1)[0] + ":" + BACKUP
    rep = [a for a in state["assets"].values() if a.get("result", {}).get("action") == "replace" and not a.get("swapped")]
    if not rep:
        raise SystemExit("nothing to swap")
    shutil.rmtree(out, ignore_errors=True)
    move, upload = [], []
    for a in rep:
        for p in a["paths"]:
            dst = f"{out}/{p['new']}"
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(a["result"]["file"], dst)
            upload.append(p["new"])
            move.append(p["rel"])
            if p["new"] != p["rel"] and p["sidecar"] and not state.get("redo"):
                # the renamed file's Google sidecar: renamed alike, its title naming the new file
                sc_old = p["sidecar"]
                base_old = os.path.basename(p["rel"])
                sc_new = os.path.join(os.path.dirname(sc_old), os.path.basename(p["new"]) + os.path.basename(sc_old)[len(base_old):]) \
                    if os.path.basename(sc_old).startswith(base_old) else None
                if not sc_new:
                    log("sidecar name not derived, left as is:", sc_old)
                    continue
                r = rclone("cat", f"{remote}/{sc_old}")
                j = json.loads(r.stdout)
                if j.get("title") == base_old:
                    j["title"] = os.path.basename(p["new"])
                os.makedirs(os.path.dirname(f"{out}/{sc_new}"), exist_ok=True)
                json.dump(j, open(f"{out}/{sc_new}", "w"), indent=2, ensure_ascii=False)
                p["sidecar_new"] = sc_new
                upload.append(sc_new)
                move.append(sc_old)
    open(f"{W}/move.txt", "w").write("\n".join(move) + "\n")
    open(f"{W}/upload.txt", "w").write("\n".join(upload) + "\n")
    log(f"uploading {len(upload)} files over the earlier run's" if state.get("redo")
        else f"moving {len(move)} originals/sidecars to {backup}, uploading {len(upload)} files")
    # 1. originals to the backup folder (server-side move, same structure): nothing is overwritten.
    #    A redo leaves them there; it overwrites the earlier run's files only.
    if not state.get("redo"):
        rclone("move", remote, backup, "--files-from-raw", f"{W}/move.txt", "--transfers", str(TRANSFERS), "--stats", "0")
    # 2. the new files into their places
    rclone("copy", out, remote, "--files-from-raw", f"{W}/upload.txt", "--transfers", str(TRANSFERS), "--retries", "5", "--stats", "0")
    # 3. verify by hash, and that every original is in the backup
    r = rclone("check", out, remote, "--files-from-raw", f"{W}/upload.txt", "--one-way", check=False)
    if r.returncode:
        raise SystemExit(f"upload check failed: {r.stderr[-2000:]}")
    r = rclone("lsf", "-R", "--files-only", backup, check=False)
    inbackup = set(r.stdout.splitlines())
    lost = [m for m in move if m not in inbackup]
    if lost:
        raise SystemExit(f"originals not found in the backup: {lost[:10]}")
    for a in rep:
        a["swapped"] = True
    save()
    log(f"swapped {len(rep)} videos; originals in {backup}")

elif args.step == "db":
    db = sqlite3.connect(args.db, timeout=30)
    mirror = os.path.join(os.path.dirname(args.db), "originals", args.root)
    n = 0
    for a in state["assets"].values():
        if not a.get("swapped"):
            continue
        for p in a["paths"]:
            if p["new"] != p["rel"] and not state.get("redo"):   # a redo's files were renamed by the earlier run
                db.execute("UPDATE file SET relPath = ?, sidecarRelPath = COALESCE(?, sidecarRelPath) WHERE root = ? AND relPath = ?",
                           (p["new"], p.get("sidecar_new"), args.root, p["rel"]))
                n += 1
            for stale in {p["rel"], p["new"]}:
                f = os.path.join(mirror, stale)
                if os.path.exists(f):
                    os.remove(f)
    db.commit()
    log(f"renamed {n} file rows in the database; stale mirror copies removed")

elif args.step == "clean":
    for d in ("src", "enc", "out"):
        shutil.rmtree(f"{W}/{d}", ignore_errors=True)
    log("local work files deleted (state.json and log.txt kept)")
elif args.step not in ("plan", "download"):
    raise SystemExit("unknown step")
