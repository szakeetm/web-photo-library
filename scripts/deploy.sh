#!/bin/bash
# Rebuilds the server and web app from a git ref and restarts the live server with it.
#
#   scripts/deploy.sh              # latest origin/main
#   scripts/deploy.sh <ref>        # a branch, tag or commit (e.g. main, db99023)
#
# The live server runs from its own checkout (a git worktree, by default deployed/ inside this repo,
# git-ignored), so work in progress in the main checkout is never served. Everything is built and
# tested first; the running server is only stopped once that succeeded. A failed server test is run once
# more (a few depend on timing). SKIP_TESTS=1 deploys without the tests.
#
# The port belongs to one server. When PhotoServer.app's own server holds it, the app is quit first
# and opened again afterwards: it then finds this server running and only opens the photos (its
# menu says "Using the server already running"). Any other process on the port is left alone unless
# FORCE=1. Settings: DEPLOY_DIR, PORT (8787), LOG, FORCE, SKIP_TESTS.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
DEPLOY_DIR=${DEPLOY_DIR:-$REPO/deployed}
PORT=${PORT:-8787}
LOG=${LOG:-$HOME/Library/Logs/PhotoServer.log}
REF=${1:-origin/main}
APP_ID=local.photoserver.app

step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
fail() { echo "$*" >&2; exit 1; }

command -v python3 >/dev/null || fail "python3 is required to start the server in its own session."

step "Fetching"
if ! git -C "$REPO" fetch --quiet origin; then
	# offline: a local ref still deploys; origin/… would be stale, so say so
	echo "Warning: could not fetch from origin; deploying $REF as this checkout knows it." >&2
fi

if [ ! -d "$DEPLOY_DIR" ]; then
	step "Creating the deploy checkout at $DEPLOY_DIR"
	git -C "$REPO" worktree add --detach "$DEPLOY_DIR" "$REF"
fi

step "Checking out $REF"
cd "$DEPLOY_DIR"
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
	echo "The deploy checkout has local changes; refusing to overwrite them:" >&2
	git status --short --untracked-files=no >&2
	exit 1
fi
git checkout --quiet --detach "$REF"
git log -1 --format='%h  %s  (%cr)'
WANT=$(git rev-parse --short HEAD)

step "Building the web app"
cd "$DEPLOY_DIR/web"
# The main checkout's dependencies are shared while both lockfiles agree; otherwise this checkout
# gets its own, exactly as its lockfile says.
if cmp -s package-lock.json "$REPO/web/package-lock.json" && [ -d "$REPO/web/node_modules" ]; then
	if [ ! -L node_modules ]; then rm -rf node_modules; ln -s "$REPO/web/node_modules" node_modules; fi
else
	echo "package-lock.json differs from the main checkout's: installing this checkout's own dependencies."
	[ -L node_modules ] && rm node_modules
	npm ci --silent
fi
# Built beside the live folder (which the running server serves) and swapped in at the restart, so
# a failed server build doesn't leave the old server serving the new web app.
rm -rf build.next
WEB_OUT=build.next npm run build --silent
[ -d build.next ] || fail "The web build didn't go to build.next (does $REF's vite.config.ts know WEB_OUT?)."

if [ "${SKIP_TESTS:-0}" != 1 ]; then
	step "Testing the web app"
	npm run check --silent || fail "The web app's type check failed: nothing was deployed (SKIP_TESTS=1 to deploy anyway)."
	npm test --silent || fail "Web tests failed: nothing was deployed (SKIP_TESTS=1 to deploy anyway)."
	step "Testing the server"
	"$DEPLOY_DIR/scripts/test-server.sh" || { echo "Once more:"; "$DEPLOY_DIR/scripts/test-server.sh"; } ||
		fail "Server tests failed: nothing was deployed (SKIP_TESTS=1 to deploy anyway)."
fi

step "Building the server (release)"
cd "$DEPLOY_DIR/server"
swift build -c release
# What was compiled, for /api/health and Settings → About (BuildInfo reads it beside the binary).
printf '{"commit":"%s","commitDate":"%s","dirty":false}\n' "$WANT" "$(git log -1 --format=%cI)" > .build/release/build-info.json

step "Restarting on port $PORT"
REOPEN_APP=0
OLD=$(lsof -tiTCP:"$PORT" -sTCP:LISTEN || true)
if [ -n "$OLD" ]; then
	# the program's own file (its command line may be a relative path)
	CMD=$(lsof -a -p "$OLD" -d txt -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)
	OURS=$(cd "$DEPLOY_DIR/server" && realpath .build/release/PhotoServer 2>/dev/null || true)
	case "$CMD" in
		"$OURS") ;;   # the server deployed last time
		*PhotoServer.app/Contents/Helpers/PhotoServer*)
			# The app would start its own server again as soon as this one stops.
			echo "PhotoServer.app is serving port $PORT: quitting it (it's opened again afterwards)."
			osascript -e "tell application id \"$APP_ID\" to quit" >/dev/null 2>&1 || true
			REOPEN_APP=1 ;;
		*)
			[ "${FORCE:-0}" = 1 ] || fail "Port $PORT is held by another program (pid $OLD: $CMD). Stop it, or run with FORCE=1." ;;
	esac
	kill $OLD 2>/dev/null || true
	for _ in $(seq 1 100); do lsof -tiTCP:"$PORT" -sTCP:LISTEN >/dev/null || break; sleep 0.1; done
	if lsof -tiTCP:"$PORT" -sTCP:LISTEN >/dev/null; then
		echo "The old server didn't stop within 10 s: killing it."
		kill -9 $(lsof -tiTCP:"$PORT" -sTCP:LISTEN) 2>/dev/null || true
		sleep 0.5
	fi
	lsof -tiTCP:"$PORT" -sTCP:LISTEN >/dev/null && fail "Port $PORT is still in use; not starting."
fi
# the new web app goes live with the new server
rm -rf "$DEPLOY_DIR/web/build.old"
[ -d "$DEPLOY_DIR/web/build" ] && mv "$DEPLOY_DIR/web/build" "$DEPLOY_DIR/web/build.old"
mv "$DEPLOY_DIR/web/build.next" "$DEPLOY_DIR/web/build"
rm -rf "$DEPLOY_DIR/web/build.old"
mkdir -p "$(dirname "$LOG")"
# A separate session keeps the server alive after the invoking command session exits.
PORT=$PORT nohup python3 -c 'import os, sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' \
	"$DEPLOY_DIR/server/.build/release/PhotoServer" >>"$LOG" 2>&1 </dev/null &
disown

for _ in $(seq 1 150); do
	if HEALTH=$(curl -sf "http://127.0.0.1:$PORT/api/health"); then
		echo "$HEALTH"
		case "$HEALTH" in
			*"\"commit\":\"$WANT"*) ;;
			*) fail "The server on port $PORT reports a different commit than $WANT: another server took the port." ;;
		esac
		if [ $REOPEN_APP = 1 ]; then open -g -b "$APP_ID" || true; fi
		printf '\n\033[32mRunning %s on http://127.0.0.1:%s\033[0m (log: %s)\n' "$WANT" "$PORT" "$LOG"
		exit 0
	fi
	sleep 0.2
done
echo "The server did not answer on port $PORT; last log lines:" >&2
tail -n 20 "$LOG" >&2
exit 1
