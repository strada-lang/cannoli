#!/bin/bash
# Build a Cannoli test file
# Usage: ./build_test.sh t/test_config.strada

set -e

CANNOLI_DIR="$(cd "$(dirname "$0")" && pwd)"

if [ -z "$1" ]; then
    echo "Usage: $0 <test.strada>"
    exit 1
fi

TEST_FILE="$1"
TEST_NAME=$(basename "$TEST_FILE" .strada)

# Compile using $STRADA (defaults to the installed strada). Test programs are
# built unoptimized for speed; override with STRADA_TEST_FLAGS.
STRADA="${STRADA:-strada}"
STRADA_TEST_FLAGS="${STRADA_TEST_FLAGS--O0 --no-lto}"
cd "$CANNOLI_DIR"
"$STRADA" $STRADA_TEST_FLAGS -L lib "$TEST_FILE" -o "/tmp/$TEST_NAME" -l z $("$CANNOLI_DIR/tools/have_lib.sh" crypt)

echo "Built /tmp/$TEST_NAME"
