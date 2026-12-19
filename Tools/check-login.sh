#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/qa
swiftc -target arm64-apple-macos14.4 -swift-version 5 -parse-as-library \
    Sources/LoginItem.swift Tools/CheckLogin.swift -o .build/qa/CheckLogin
.build/qa/CheckLogin
