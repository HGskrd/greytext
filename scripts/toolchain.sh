#!/bin/bash
# Sourced by project scripts. Never changes xcode-select or accepts a license.
if [[ -z "${DEVELOPER_DIR:-}" ]] && ! /usr/bin/xcrun --find swift >/dev/null 2>&1; then
  if [[ -x /Library/Developer/CommandLineTools/usr/bin/swift ]]; then
    export DEVELOPER_DIR=/Library/Developer/CommandLineTools
  fi
fi
