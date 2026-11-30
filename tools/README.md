# tools/

Helpers that run outside the server. The first two are maintained (their output is committed and the
README's setup steps use them); the other two were made for one job and are kept as a record of how
it was done.

| Tool | Status | What it does |
|---|---|---|
| `face-model/` | maintained | Converts FaceNet (Inception-ResNet-v1, VGGFace2 weights) to Core ML and installs it in the data location: `tools/face-model/make.sh`. |
| `geonames/` | maintained | Rebuilds the offline place table bundled with the server (`server/Sources/PhotoCore/Places/geonames.deflate`): `tools/geonames/build.sh`. |
| `live-calibration/` | one-off (prototype) | Measured what Live Photo clips show (motion, faces, Vision labels) on a copy of a Photos library, to pick the thresholds the server's Live Photo analysis (`PhotoCore/Analysis/LiveAnalysis.swift`) now uses. Not built with the server. |
| `video-recompress/` | one-off | Re-encodes inefficient videos of an rclone source to HEVC in place, keeping the originals in a backup folder on the remote, resumable step by step (`recompress.py --help`). Reads the app's database; run with the server stopped or between scans. |
