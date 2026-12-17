#!/bin/zsh
# Check the decision-making against a pretend player. Never touches Music or Spotify.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
swiftc -swift-version 5 Sources/Ledge/Players.swift Sources/Ledge/PlayerModel.swift Tests/main.swift -o "$OUT/ledge-tests"
"$OUT/ledge-tests"
