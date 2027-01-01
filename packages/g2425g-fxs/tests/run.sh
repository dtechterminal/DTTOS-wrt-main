#!/bin/sh
# Host tests for g2425g-fxs (shell only, no OpenWrt tree needed).
. "$(dirname "$0")/../../../tools/test/apart.sh"
set -e
here=$(cd "$(dirname "$0")" && pwd)
sh "$here/test-init.sh"
