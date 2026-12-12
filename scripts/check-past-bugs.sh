#!/bin/bash
# Reapplies each past bug in scripts/past-bugs and checks that every test named on its "# expect:" line fails.
# A check that passes on a past bug guards nothing. Usage: scripts/check-past-bugs.sh [patch ...]
set -uo pipefail
cd "$(dirname "$0")/.."

patches=("$@")
[ ${#patches[@]} -eq 0 ] && patches=(scripts/past-bugs/*.patch)
missed=0

for patch in "${patches[@]}"; do
    if ! git apply --check "$patch" 2>/dev/null; then
        echo "FAIL $patch no longer applies. Rewrite it against the current code; keep the bug it replays."
        missed=1
        continue
    fi
    expected=$(sed -n 's/^# expect: //p' "$patch")
    if [ -z "$expected" ]; then
        echo "FAIL $patch has no # expect: line, so no test checks it"
        missed=1
        continue
    fi
    git apply "$patch"
    trap 'git apply -R "$patch"' EXIT
    output=$(swift test --filter "$expected" 2>&1)
    IFS='|' read -ra tests <<< "$expected"
    for test in "${tests[@]}"; do
        # An assertion in the named test must fail; a build error or a crash proves nothing.
        if grep -Eq "error: -\[BetterMeetingTests\.([A-Za-z]+ )?[A-Za-z ]*$test[A-Za-z ]*\] : " <<< "$output"; then
            echo "ok   $test catches $(basename "$patch")"
        else
            echo "FAIL $test does not fail on an assertion with $(basename "$patch") applied, so it does not catch that bug"
            missed=1
        fi
    done
    git apply -R "$patch"
    trap - EXIT
done

exit $missed
