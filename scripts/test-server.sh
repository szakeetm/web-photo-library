#!/bin/bash
# Runs the server test suite and prints the failures (and a count of compiler warnings).
#
#   scripts/test-server.sh                 # everything
#   scripts/test-server.sh --filter Album  # any `swift test` options
#
# Two test processes at a time (-j 2) unless -j is given: with Command Line Tools (no Xcode), full
# parallelism makes the Swift Testing macro plugin fail to load at random ("plugin for module
# 'TestingMacros' not found"); the build is retried when that is the only problem.
#
# At most half as many tests at once as there are cores: tests block their thread while Apple's image and
# Vision frameworks work, and when they hold every thread of Swift's shared pool, all wait forever.
cd "$(dirname "$0")/../server" || exit 1
export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH="${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-$(( ($(sysctl -n hw.ncpu) + 1) / 2 ))}"
args=("$@")
[[ " $* " == *" -j "* || " $* " == *" --jobs "* ]] || args=(-j 2 "${args[@]}")
mkdir -p .build
for attempt in 1 2 3 4 5; do
  swift test "${args[@]}" > .build/test-output.log 2>&1
  rc=$?
  if [ $rc -ne 0 ] && grep -q "plugin for module 'TestingMacros' not found" .build/test-output.log; then
    continue
  fi
  break
done
clean=$(sed 's/\x1b\[[0-9;]*m//g' .build/test-output.log)
warnings=$(grep -E "^/.*: warning:" <<<"$clean" | grep -v "/.build/checkouts/" | sort -u | wc -l | tr -d ' ')
grep -E "error:|✘|Test run with|Expectation failed|recorded an issue" <<<"$clean" | grep -v -E "SwiftCompile|swift-frontend" | head -60
[ "$warnings" -gt 0 ] && echo "$warnings compiler warning(s) in this project's code (files rebuilt this run): see server/.build/test-output.log"
exit $rc
