#!/bin/bash
# Compatibility alias. Protocol tests are not tied to any NAS vendor.
exec "$(dirname "$0")/test-storage-protocols.sh" "$@"
