#!/bin/sh
set -eu

repo_dir="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

swiftc "$repo_dir/packages/ax-bridge/src/AXPressRetryPolicy.swift" \
  "$repo_dir/tests/ax-bridge/AXPressRetryPolicyTests.swift" \
  -o "$tmp_dir/axpress-retry-policy-tests"
"$tmp_dir/axpress-retry-policy-tests"
