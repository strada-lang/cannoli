#!/bin/bash
# Cannoli test runner
# Run from cannoli directory: ./t/run_tests.sh

set -e

CANNOLI_DIR="$(cd "$(dirname "$0")/.." && pwd)"

# Tests honor $STRADA (forwarded to build_test.sh); default: installed strada
export STRADA="${STRADA:-strada}"

# a make started here is one of its own, not part of a `make` that ran this
unset MAKEFLAGS MFLAGS MAKELEVEL

# Build cannoli first
echo "Building Cannoli..."
cd "$CANNOLI_DIR"
make -s

# Run tests
echo ""
echo "Running Cannoli tests..."
echo ""

FAILED=0
PASSED=0

for test in t/test_*.strada; do
    name=$(basename "$test" .strada)
    echo "Running $name..."

    # Compile test
    if ./build_test.sh "$test" > /tmp/cannoli_test_build.log 2>&1; then
        # Run test
        if "/tmp/$name" > /tmp/cannoli_test_output.log 2>&1; then
            echo "  PASS"
            PASSED=$((PASSED + 1))
        else
            echo "  FAIL (runtime error)"
            cat /tmp/cannoli_test_output.log
            FAILED=$((FAILED + 1))
        fi
    else
        echo "  FAIL (compile error)"
        cat /tmp/cannoli_test_build.log
        FAILED=$((FAILED + 1))
    fi
done

# Shell tests (need the built ./cannoli, e.g. process lifecycle)
for test in t/test_*.sh; do
    [ -e "$test" ] || continue
    name=$(basename "$test" .sh)
    echo "Running $name..."
    if bash "$test" > /tmp/cannoli_test_output.log 2>&1; then
        echo "  PASS"
        PASSED=$((PASSED + 1))
    else
        echo "  FAIL"
        cat /tmp/cannoli_test_output.log
        FAILED=$((FAILED + 1))
    fi
done

echo ""
echo "========================================"
echo "Tests: $((PASSED + FAILED))  Passed: $PASSED  Failed: $FAILED"
echo "========================================"

if [ $FAILED -gt 0 ]; then
    exit 1
fi
exit 0
