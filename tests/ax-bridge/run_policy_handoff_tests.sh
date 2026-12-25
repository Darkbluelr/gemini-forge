#!/bin/sh
set -eu

repo_dir="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
src_dir="$repo_dir/packages/ax-bridge/src"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

swiftc -parse-as-library \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreAudio \
  -framework Security \
  "$src_dir/BrandDefaults.swift" \
  "$src_dir/Config.swift" \
  "$src_dir/AXHelper.swift" \
  "$src_dir/AXElicitation.swift" \
  "$src_dir/AXInputGuard.swift" \
  "$src_dir/SafetyGuard.swift" \
  "$src_dir/ChatInspector.swift" \
  "$src_dir/SwarmBoardAndJudge.swift" \
  "$repo_dir/tests/ax-bridge/PolicyHandoffTests.swift" \
  -o "$tmp_dir/policy-handoff-tests"
"$tmp_dir/policy-handoff-tests"
