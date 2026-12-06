#!/bin/sh
# deb postrm
set -e
if [ -d /run/systemd/system ]; then
  systemctl daemon-reload
fi
# The unit keeps /run/host-agent across restarts (RuntimeDirectoryPreserve),
# so systemd no longer removes it on stop. Clean up on real removal only.
if [ "$1" = "remove" ] || [ "$1" = "purge" ]; then
  rm -rf /run/host-agent
fi
