#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for version in v1 v2; do
  curl -fsSL --retry 3 "https://raw.githubusercontent.com/agentclientprotocol/agent-client-protocol/6cfd016aa671d049c7ae35a0354f09b68168050c/schema/$version/schema.json" -o "$tmp/$version.json"
done
crystal run scripts/schema_examples.cr -- "$tmp"
for payload in "$tmp"/v?-*Request.json; do
  check-jsonschema --schemafile "${payload%.json}.schema.json" "$payload"
done
