#!/usr/bin/env bash
# One-time pairing.
#
# `capy dock` refuses to pair without an interactive terminal, so this is the
# only step in the recipe that needs a person at a keyboard: run it, approve
# the code in Capy (Settings -> Devices -> Pair a device), confirm the prompts,
# then press Ctrl-C. The pairing lands in the `capy-dock-home` volume, and every
# later start (systemd, rebuilds, recreates) reuses it without asking again.
set -euo pipefail

image=${CAPY_DOCK_IMAGE:-capy-dock:local}
volume=${CAPY_DOCK_VOLUME:-capy-dock-home}
src=${CAPY_DOCK_SRC:-$HOME/.capy/work/dock-spike/src}

exec podman run --rm -it \
  --name capy-dock-pair \
  --hostname capy-dock \
  --userns=keep-id \
  -v "$volume:/home/capy/.capy" \
  -v "$src:/home/capy/repos" \
  "$image" dock --dir /home/capy/repos
