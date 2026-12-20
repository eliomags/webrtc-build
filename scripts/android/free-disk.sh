#!/bin/bash
# Frees disk space on a GitHub-hosted Ubuntu runner by removing preinstalled toolchains
# that the WebRTC build does not use (it brings its own clang, JDK, Android SDK and NDK).
# Prints the chosen work directory (the volume with the most free space) on the last line.
set -euo pipefail

echo "Before:" >&2
df -h / /mnt >&2 2>/dev/null || df -h / >&2

for d in \
  /usr/share/dotnet \
  /usr/local/lib/android \
  /opt/ghc /usr/local/.ghcup \
  /opt/hostedtoolcache/CodeQL /opt/hostedtoolcache/go /opt/hostedtoolcache/PyPy /opt/hostedtoolcache/Ruby \
  /usr/local/share/boost \
  /usr/share/swift \
  /usr/local/share/powershell \
  /usr/local/share/chromium \
  /usr/local/lib/node_modules \
  /opt/microsoft /opt/google /opt/az /opt/pipx \
  /usr/lib/jvm \
  /usr/local/julia* \
  /usr/share/miniconda \
  /usr/local/aws-cli /usr/local/aws-sam-cli; do
  if [ -e "$d" ] || compgen -G "$d" > /dev/null; then
    sudo rm -rf $d
  fi
done
if command -v docker > /dev/null; then
  sudo docker system prune --all --force > /dev/null 2>&1 || true
fi
sudo apt-get clean > /dev/null 2>&1 || true

echo "After:" >&2
df -h / /mnt >&2 2>/dev/null || df -h / >&2

root_free=$(df --output=avail -B1G / | tail -1 | tr -d ' ')
mnt_free=0
if mountpoint -q /mnt 2>/dev/null; then
  mnt_free=$(df --output=avail -B1G /mnt | tail -1 | tr -d ' ')
fi
if [ "$mnt_free" -gt "$root_free" ]; then
  work=/mnt/webrtc
else
  work="$HOME/webrtc"
fi
sudo mkdir -p "$work"
sudo chown "$(id -u):$(id -g)" "$work"
echo "Work directory: $work (/: ${root_free}G free, /mnt: ${mnt_free}G free)" >&2
echo "$work"
