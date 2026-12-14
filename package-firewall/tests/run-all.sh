#!/usr/bin/env bash
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

bash "$TEST_DIR/test-vscode.sh"
bash "$TEST_DIR/test-vscode-policy.sh"
bash "$TEST_DIR/test-vscode-codesign.sh"
bash "$TEST_DIR/test-nuget.sh"
bash "$TEST_DIR/test-bundler.sh"
bash "$TEST_DIR/test-gem.sh"
bash "$TEST_DIR/test-cargo.sh"
bash "$TEST_DIR/test-maven.sh"
