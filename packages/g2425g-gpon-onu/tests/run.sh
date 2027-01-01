#!/bin/sh
# Host tests for g2425g-gpon-onu: the activation engine, the laser safety
# controller and the identity parsers (../test, the same C files that go
# into gpon-onu.ko). The shell tools' traces are tested in package
# g2425g-gpon (tests/test-scripts.sh).
. "$(dirname "$0")/../../../tools/test/apart.sh"
set -e
here=$(cd "$(dirname "$0")" && pwd)
make -s -C "$here/../test"
