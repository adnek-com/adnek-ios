#!/usr/bin/env bash
# Runs a command, and if it fails, turns the failing lines of its output into GitHub annotations
# (readable on the PR/check page without log access). Usage: .github/scripts/annotate.sh swift test
set -uo pipefail
log=$(mktemp)
"$@" 2>&1 | tee "$log"
status=${PIPESTATUS[0]}
[ "$status" -eq 0 ] && exit 0

# Compiler and XCTest errors, swift-testing issues, fatal errors, crashes. Deduplicated, first 30.
lines=$(grep -E 'error:|[Ff]atal error|recorded an issue|failed \(|signal code|Exited with' "$log" | grep -v '^ *|' | awk '!seen[$0]++' | head -30)
# Nothing recognised: the end of the output usually says why.
[ -z "$lines" ] && lines=$(grep -v '^[[:space:]]*$' "$log" | tail -25)
n=0
while IFS= read -r line; do
  [ -z "$line" ] && continue
  msg=${line//%/%25}
  # GitHub shows at most 10 error annotations per step: 9 with file/line, the 10th lists all lines.
  if [ $n -lt 9 ] && [[ $line =~ ([^ :\'\"]+\.swift):([0-9]+) ]]; then
    file=${BASH_REMATCH[1]#"${GITHUB_WORKSPACE:-$PWD}/"}
    echo "::error file=$file,line=${BASH_REMATCH[2]}::$msg"
    n=$((n + 1))
  fi
done <<< "$lines"
all=$(printf '%s' "$lines" | sed 's/%/%25/g' | awk '{printf "%s%%0A", $0}')
echo "::error::exit $status: $*%0A$all"
exit "$status"
