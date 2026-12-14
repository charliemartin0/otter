# shellcheck shell=bash
# otter-installer: the role steps - the server's holt seam, the client's - and
# /etc/otter/host.conf.
#
# The installer no longer asks for a tailnet key and no longer joins the tailnet
# on the default path: pairing owns the server's first boot and
# `otter-client join` owns the client's, so the install asks nothing about the
# tailnet and records OTTER_TAILSCALE_JOINED=no. One path survives for
# automation: when TAILSCALE_AUTHKEY is in the live environment it is used once
# (never echoed, never written) and a failure is reported without stopping the
# install, so a scripted install still reaches a joined machine.

TS_SOCK=$RUN_DIR/tailscaled-installer.sock
TS_LOG=$RUN_DIR/tailscaled.log
TS_UP_LOG=$RUN_DIR/tailscale-up.log
TS_STATE=$TARGET/var/lib/tailscale/tailscaled.state
TS_PID=

role_tag() {
    case $1 in
        server) printf 'tag:raft-server' ;;
        client) printf 'tag:raft-client' ;;
        *) die "internal: no tailnet tag for role '$1'" ;;
    esac
}

# network_ready -> 0 when there is a default route and DNS resolves
network_ready() {
    ip -4 route show default 2>/dev/null | grep -q . || return 1
    getent ahostsv4 archlinux.org >/dev/null 2>&1 || return 1
    return 0
}

# control_plane_ready -> 0 when the Tailscale control plane resolves
control_plane_ready() {
    getent ahostsv4 controlplane.tailscale.com >/dev/null 2>&1
}

ts_start() {
    install -d -m 0755 "$RUN_DIR"
    install -d -m 0700 "$TARGET/var/lib/tailscale"
    : >"$TS_LOG"
    tailscaled --state="$TS_STATE" --socket="$TS_SOCK" --port=41641 >>"$TS_LOG" 2>&1 &
    TS_PID=$!
    local i
    for i in $(seq 1 150); do
        [[ -S $TS_SOCK ]] && return 0
        kill -0 "$TS_PID" 2>/dev/null || break
        sleep 0.1
    done
    die "tailscaled did not come up: $(tail -n 2 "$TS_LOG" | tr '\n' ' ')"
}

ts_stop() {
    [[ -n $TS_PID ]] || return 0
    kill "$TS_PID" 2>/dev/null || true
    wait "$TS_PID" 2>/dev/null || true
    TS_PID=
}

ts() { tailscale --socket="$TS_SOCK" "$@"; }

# Interactive login: stream what Tailscale says (the URL is the point), keep a
# copy for the classifier. No key is involved, so nothing here can echo one.
tailscale_up_url() {
    local rc=0
    set +e
    ts up "$@" 2>&1 | tee "$TS_UP_LOG"
    rc=${PIPESTATUS[0]}
    set -e
    return "$rc"
}

# Auth-key login: capture first, print afterwards with anything key-shaped
# redacted, so a rejected key can never be copied out of the console or a
# serial transcript. Tailscale names a key identifier in its rejection line
# ('backend error: invalid key: API key <id> not valid'), which is not the
# secret but is still a key-shaped token; mask it with the keys themselves.
tailscale_up_key() {
    local rc=0
    set +e
    ts up "$@" >"$TS_UP_LOG" 2>&1
    rc=$?
    set -e
    sed -E -e 's/tskey-[A-Za-z0-9_.-]+/tskey-REDACTED/g' \
           -e 's/(API key )[A-Za-z0-9_.-]+/\1REDACTED/g' "$TS_UP_LOG" | sed 's/^/  /'
    return "$rc"
}

# Why the join failed, in words a person standing at the console can act on.
tailscale_failure() {
    local log=$1 text
    # Tailscale's settings error ends with a suggested command line holding
    # --auth-key and --timeout; classifying on it would report a timeout for a
    # failure that never waited on one.
    text=$(grep -vE '^[[:space:]]+(tailscale|ts) up|re-run your command' "$log" 2>/dev/null || true)
    if ! control_plane_ready; then
        printf '%s' "Cannot reach the Tailscale control plane (controlplane.tailscale.com does not resolve).
    Nothing joined the tailnet. Check the network first: 'ip -br address',
    'ip route', 'resolvectl status'. A VM needs its NAT/slirp interface up."
        return
    fi
    if grep -qiE 'non-default flags' <<<"$text"; then
        printf '%s' "Tailscale refused to change its settings: an earlier attempt left a non-default flag set, usually an --advertise-tags the auth key could not grant.
    Nothing joined the tailnet. On the installed system, 'sudo tailscale up
    --reset' clears the stale flags and starts a fresh login."
        return
    fi
    if grep -qiE 'expired|too many|auth ?key|invalid key|not permitted|unauthori[sz]ed|401|blocked' <<<"$text"; then
        printf '%s' "The Tailscale auth key was rejected: it is invalid, expired or already used.
    Nothing joined the tailnet. Create a new key in the Tailscale admin console
    (Settings -> Keys; give the key the raft tag if this machine should carry
    one) and run the installer again. You can also join later on the installed
    system with 'sudo tailscale up'."
        return
    fi
    if grep -qiE 'timeout|timed out|deadline exceeded' <<<"$text"; then
        printf '%s' "Tailscale ran out of time waiting for the sign-in to be approved.
    The machine is not on the tailnet. Run 'sudo tailscale up' on the installed
    system when you have a browser at hand: it prints the same login URL."
        return
    fi
    if grep -qiE 'dial tcp|no such host|connection refused|network is unreachable|i/o timeout|tls' <<<"$text"; then
        printf '%s' "Cannot reach the Tailscale control plane from this machine.
    Nothing joined the tailnet. Check the network ('ip route', 'resolvectl
    status') and try again."
        return
    fi
    printf '%s' "Tailscale did not join the tailnet. The installer's copy of its output is
    $TS_UP_LOG; nothing was configured that would pretend otherwise."
}

# join_tailnet <role> <hostname> -> sets TS_NAME, TS_TAGGED (yes/no)
join_tailnet() {
    local role=$1 hostname=$2 tag key mode
    tag=$(role_tag "$role")
    key=${TS_AUTH_KEY:-}
    mode=url
    [[ -n $key ]] && mode=key

    if ! control_plane_ready; then
        ts_stop
        say ""
        say "$(tailscale_failure "$TS_LOG")"
        return 1
    fi

    if [[ $mode == key ]]; then
        info "joining the tailnet as $hostname with the auth key"
    else
        info "joining the tailnet as $hostname through a browser login URL"
    fi
    ts_start

    local up=tailscale_up_url
    # --reset: tailscaled keeps the previous flags in its prefs, and `up` refuses
    # to change settings unless every non-default flag is mentioned again. A
    # fresh join must not inherit a half-finished one (measured: the untagged
    # retry below died on that rule after a tag was refused, 2026-12-06).
    local -a args=(--reset --hostname="$hostname" --advertise-tags="$tag" --timeout=600s)
    local -a ssh_args=()
    # The server also answers SSH through Tailscale's own identity-based path
    # (design D8, amended by #9): the tailnet ACL decides who may log in, so no
    # key has to be handed to a client for `tailscale ssh` to work. Its sshd
    # stays, admin-only, for the tailnet whose policy does not grant it - the
    # client prefers Tailscale SSH and falls back to OpenSSH.
    if [[ $role == server ]]; then
        args+=(--ssh)
        ssh_args+=(--ssh)
    fi
    if [[ $mode == key ]]; then
        up=tailscale_up_key
        args+=(--authkey="$key")
    fi

    if "$up" "${args[@]}"; then
        TS_TAGGED=yes
    elif [[ $mode == key ]] && grep -qiE 'requested tags|not permitted|invalid or not permitted|tags? .*(denied|invalid)' "$TS_UP_LOG"; then
        # D8 says "auth key permitting": a key created without tags cannot give
        # the node one. Join untagged rather than fail the install, and say so
        # in words the admin can act on (re-tag the node, or recreate the key).
        warn "this auth key is not allowed to apply $tag (tags are fixed when the key is created)"
        warn "joining without the tag: re-tag the node in the Tailscale admin console, or recreate the key with the tag"
        # The tagged attempt already set --advertise-tags on the backend, and
        # 'tailscale up' then refuses to change any setting unless every
        # non-default flag is mentioned again. --reset clears them first.
        if "$up" --reset --hostname="$hostname" --authkey="$key" --timeout=600s "${ssh_args[@]}"; then
            TS_TAGGED=no
        else
            ts_stop
            say ""
            say "$(tailscale_failure "$TS_UP_LOG")"
            return 1
        fi
    else
        ts_stop
        say ""
        say "$(tailscale_failure "$TS_UP_LOG")"
        return 1
    fi
    TS_AUTH_KEY=

    local json state name tags online
    json=$(ts status --json 2>/dev/null || true)
    state=$(printf '%s' "$json" | jq -r '.BackendState // "unknown"' 2>/dev/null || echo unknown)
    name=$(printf '%s' "$json" | jq -r '.Self.DNSName // ""' 2>/dev/null | sed 's/\.$//')
    tags=$(printf '%s' "$json" | jq -r '(.Self.Tags // []) | join(", ")' 2>/dev/null)
    online=$(printf '%s' "$json" | jq -r '.Self.Online // false' 2>/dev/null)

    if [[ $state != Running ]]; then
        ts_stop
        say ""
        say "Tailscale reports backend state '$state', not Running: the machine did not join the tailnet.
    Run 'sudo tailscale status' on the installed system to see why."
        return 1
    fi

    TS_NAME=${name%%.*}
    info "tailnet: $state"
    info "node:    $name"
    info "tags:    ${tags:-none}"
    info "online:  $online"

    # Tailscale takes a node's tags from the auth key, not from the role, so a
    # key minted for the other role silently lands this machine in the wrong
    # place on the tailnet. Say it here, where the fix can still be acted on.
    if [[ -n $tags ]] && ! printf '%s\n' "$tags" | grep -qF "$tag"; then
        warn "this node joined the tailnet with $tags, but the $role role expects $tag"
        warn "mint an auth key carrying $tag for a $role, or re-tag this node in the Tailscale admin console"
    fi
    ts_stop
}

# join_if_scripted -> joins the tailnet only when a key was handed to the live
# environment, and never asks. The default path skips the join entirely.
join_if_scripted() {
    TS_JOINED=no
    TS_TAGGED=no
    TS_NAME=$HOSTNAME
    if [[ -z ${TAILSCALE_AUTHKEY:-} ]]; then
        info "tailnet: not joined at install time (first boot owns pairing)"
        return 0
    fi
    TS_AUTH_KEY=$TAILSCALE_AUTHKEY
    info "tailnet: joining with the key from TAILSCALE_AUTHKEY (used once, never written)"
    if join_tailnet "$ROLE" "$HOSTNAME"; then
        TS_JOINED=yes
        return 0
    fi
    # An unattended install must not die here: the machine is installed, the
    # join is the one step a person can do later in one command.
    warn "the tailnet join failed; the install continues and host.conf records OTTER_TAILSCALE_JOINED=no"
    TS_TAGGED=no
    TS_NAME=$HOSTNAME
    return 0
}

# ---------------------------------------------------------------------------
# The server role: steps 1-7 of pkg/otter-holt/README.md, in its order.

# The server's role packages, in one place so the installer's test suite can
# assert the list by name. github-cli is on it because a server's kit clones
# private repositories and a person at its console may need to push (CHA-166);
# it is a distro package, not one of ours. aws-cli-v2 sits next to it (#165):
# a kit and a person at this console both need `aws`. The name `aws-cli` is
# still v1 and also ships /usr/bin/aws, so the set names v2. Nothing here
# writes credentials, a config file, or a default region.
# otter-twg is Atlassian's Teamwork Graph CLI (#182), the same shape and for the
# same reason: a kit working a ticket needs `twg`. It is our package only
# because the release is a binary this tree installs unchanged; nothing here
# writes a token, and `twg login` stays the person's own first run.
#
# otter-bookmarks is on both role lists because the two halves of it are on
# different machines: the server runs `put`, `get` and `stored`, and a client
# runs `push`, `pull` and `status` against them (docs/bookmarks.md). A server
# without it could not hold a client's bookmarks; a client without it could not
# give the runbook the two commands that survive a reinstall.
#
# Docker is on both role lists for the reason git, gh and aws are: a machine we
# ship is a machine a person runs a container on, and which role it is does not
# change that. `docker` is the engine; `docker-buildx` is an optdepend of it and
# `docker-compose` is a package of its own, so pacman installs neither and the
# set has to name both for `docker compose` and `docker buildx` to exist after
# the install. docker.service is enabled in the configure phase (lib/target.sh,
# with tailscaled) rather than started here, and nobody is added to the `docker`
# group - the installer adds no supplementary group to anybody - so `docker` is
# `sudo docker`. Rootless podman stays the kit's runtime
# (docs/design/server-role.md); nothing here replaces it.
server_role_packages() {
    printf '%s\n' \
        git ripgrep fd \
        otter-holt otter-raft otter-secret otter-first-boot otter-apps otter-bookmarks \
        otter-update otter-panel github-cli aws-cli-v2 otter-twg \
        docker docker-buildx docker-compose
}

server_install_holt() {
    # git, ripgrep and fd are role packages, not catalog items: a kit clones
    # repositories and an agent searches them, so the machine every role installs
    # has them before anybody is asked what applications they want. Offered as a
    # picker toggle they were an opt-in nobody opts into, and a `dev` entry that
    # is really "the tools the product needs" belongs on this line.
    #
    # otter-apps is here for the first-boot wizard's second step, not as a
    # role tool: the picker is what otter-first-boot calls once the kit is
    # paired, and a machine without it would have nothing to offer. It is not a
    # dependency of otter-first-boot's PKGBUILD because scripts/build-repo.sh
    # builds packages in name order against a host pacman with no [otter] repo,
    # and an [otter] dependency there fails the build. otter-update is the
    # machine's maintenance command (docs/updates.md) and owns the kit image
    # rebuild, so the server role is exactly where it belongs.
    local -a pkgs=()
    mapfile -t pkgs < <(server_role_packages)
    in_target <<EOF
set -euo pipefail
pacman -S --noconfirm --needed ${pkgs[*]}
pacman -Q ${pkgs[*]}
EOF
    [[ -x $TARGET/usr/bin/otter-apps ]] ||
        die "otter-apps is not executable in the target: the first boot would have no picker to offer"
    [[ -x $TARGET/usr/bin/otter-raft ]] ||
        die "otter-raft is not executable in the target: the server could not mint a client's join key"
    [[ -x $TARGET/usr/bin/otter-secret ]] ||
        die "otter-secret is not executable in the target: the machine would have no way to list or rotate its credentials"
    [[ -x $TARGET/usr/bin/otter-pair ]] ||
        die "otter-pair is not executable in the target: the machine would boot with no way to pair it"
    [[ -x $TARGET/usr/bin/otter-update ]] ||
        die "otter-update is not executable in the target: the machine could not check for or apply updates"
    [[ -x $TARGET/usr/bin/otter-bookmarks ]] ||
        die "otter-bookmarks is not executable in the target: the server could not hold a client's bookmarks"
    [[ -x $TARGET/usr/bin/gh ]] ||
        die "gh is not executable in the target: a machine at this console could not push or open a pull request"
    [[ -x $TARGET/usr/bin/aws ]] ||
        die "aws is not executable in the target: a machine at this console could not talk to AWS"
    # --version writes to stderr, and v1's /usr/bin/aws would pass the path
    # check. aws-cli/2 is what this package prints (2.37.9: aws-cli/2.37.9 ...).
    in_target_sh 'aws --version 2>&1 | grep -q aws-cli/2' ||
        die "aws --version does not report aws-cli/2: the target has the v1 CLI, not aws-cli-v2"
    [[ -x $TARGET/usr/bin/twg ]] ||
        die "twg is not executable in the target: the machine could not reach Atlassian from a console"
    # twg --version answers the release and nothing else (1.5.0 today), and it
    # answers offline: a token is only needed once someone logs in.
    in_target_sh 'twg --version 2>&1 | grep -qx 1.5.0' ||
        die "twg --version does not report 1.5.0: the target's otter-twg is not the pinned release"
    info "role packages: ${pkgs[*]} (the otter-* ones from [otter], the rest from the mirrors)"
}

# Step 4: build the kit image as the agent user, with the target's agent home
# and kit state bind-mounted at the paths the package uses, so the image and
# its storage land in the target owned 1000:1000 - the uid the installed
# machine's otter-agent has.
server_build_image() {
    [[ -f $TARGET/usr/share/otter/holt/Containerfile ]] ||
        die "the target has no /usr/share/otter/holt/Containerfile: otter-holt did not install"

    if ! getent passwd otter-agent >/dev/null; then
        getent passwd 1000 >/dev/null &&
            die "uid 1000 is taken in the live environment: cannot build the image as the agent user"
        useradd -u 1000 -U -M -d /var/lib/otter-agent -s /usr/bin/nologin otter-agent
    fi
    usermod -v 100000-165535 -w 100000-165535 otter-agent
    # Linger plus the user manager linger would start at boot, so podman finds
    # a session bus and a delegated cgroup in the live environment too: without
    # them it falls back to cgroupfs and crun fails with "sd-bus call:
    # Permission denied" (measured in the VM, 2026-12-06).
    loginctl enable-linger otter-agent >/dev/null 2>&1 || true
    systemctl start "user@$(id -u otter-agent).service" >/dev/null 2>&1 || true
    local i
    for i in $(seq 1 50); do
        [[ -S /run/user/1000/bus ]] && break
        sleep 0.2
    done
    # The bus (and the TMPDIR below) are for this build only. Exporting them
    # into the installer's environment leaks into every later `arch-chroot`:
    # mkinitcpio in the bootloader phase inherited TMPDIR=/mnt/var/lib/...,
    # a path that does not exist inside the chroot, and died with "Failed to
    # create temporary working directory" (measured in a VM, 2026-12-07).
    local -a build_env=()
    if [[ ! -S /run/user/1000/bus ]]; then
        warn "no systemd user manager for otter-agent in the live environment; the image build may fall back to cgroupfs"
    else
        build_env+=(DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus)
    fi

    install -d -m 0755 /var/lib/otter /etc/otter
    install -d -o 1000 -g 1000 -m 0700 /var/lib/otter-agent
    mountpoint -q /var/lib/otter || mount --bind "$TARGET/var/lib/otter" /var/lib/otter
    mountpoint -q /var/lib/otter-agent ||
        mount --bind "$TARGET/var/lib/otter-agent" /var/lib/otter-agent
    LIVE_OTTER_MOUNTS=1
    install -m 0644 "$TARGET/etc/otter/holt.conf" /etc/otter/holt.conf

    # Buildah stages its build-context overlay under $TMPDIR, which is a tmpfs
    # in the live environment and cannot host it ("not supported as upperdir").
    # Point it at the target's ext4, inside the agent home, owned by the agent.
    TMPDIR_TARGET=$TARGET/var/lib/otter-agent/tmp
    install -d -o 1000 -g 1000 -m 0700 "$TMPDIR_TARGET"

    # A phase that is repeated (--resume after a later failure, --phase
    # configure) must not spend five minutes rebuilding an image that is
    # already in the target. The image store is inside the bind mounts above,
    # so this reads the target's store, not the live environment's.
    local existing
    existing=$(cd / && runuser -u otter-agent -- env HOME=/var/lib/otter-agent XDG_RUNTIME_DIR=/run/user/1000 \
        "${build_env[@]}" podman images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null |
        grep -E '^(.*/)?otter-holt:local$' || true)
    if [[ -n $existing ]]; then
        info "kit image: $existing already in the target's agent home, kept"
        return 0
    fi

    # The live environment's copy of the package, so `rebuild` runs the same
    # code the installed machine has.
    pacman -S --noconfirm --needed otter-holt >/dev/null
    info "kit image: building as otter-agent (pulls a Debian base; a few minutes)"
    # From / : the installer's cwd is root's home, which otter-agent cannot
    # enter, and runuser keeps the caller's cwd ("cannot chdir to /root").
    (cd / && env TMPDIR=$TMPDIR_TARGET "${build_env[@]}" otter-holt rebuild) ||
        die "the kit image build failed: holt has nothing to run, so it was not enabled"

    local image
    # From / for the same reason as the build: runuser keeps the caller's cwd
    # and otter-agent cannot enter root's home. podman >= 4 names a short-tag
    # build "localhost/otter-holt:local" in `images`, so match its tail.
    image=$(cd / && runuser -u otter-agent -- env HOME=/var/lib/otter-agent XDG_RUNTIME_DIR=/run/user/1000 \
        "${build_env[@]}" podman images --format '{{.Repository}}:{{.Tag}}' 2>&1 |
        grep -E '^(.*/)?otter-holt:local$' || true)
    [[ -n $image ]] ||
        die "the build finished but otter-holt:local is not in the agent's image store:
$(cd / && runuser -u otter-agent -- env HOME=/var/lib/otter-agent XDG_RUNTIME_DIR=/run/user/1000 "${build_env[@]}" podman images 2>&1 | sed 's/^/    /')"
    info "image: $image present in the target's agent home"
}

server_enable_holt() {
    # otter-panel is enabled with the rest of the server's units: the collector's
    # loop fills the cache and its socket answers the window (docs/panel.md). It
    # is enabled, not started, like holt - and it degrades honestly at a boot
    # where the tailnet is not up yet: the view says the inventory is missing and
    # fills in on the first pass after tailscaled joins.
    in_target_sh 'systemctl enable holt.service otter-first-boot.service otter-first-boot-serial.service otter-panel.service otter-panel.socket'
    [[ -L $TARGET/etc/systemd/system/multi-user.target.wants/holt.service ]] ||
        die "holt.service is not enabled in the target (multi-user.target.wants is missing)"
    [[ -L $TARGET/etc/systemd/system/getty.target.wants/otter-first-boot.service ]] ||
        die "otter-first-boot.service is not enabled: nothing would offer pairing at the first boot"
    [[ -L $TARGET/etc/systemd/system/sockets.target.wants/otter-panel.socket ]] ||
        die "otter-panel.socket is not enabled: no window could read this machine's panel"
    info "holt.service enabled (it starts at boot and parks itself until the kit is paired)"
    info "otter-first-boot enabled: the first boot pairs at the console, gives the kit its GitHub token, then offers the apps"
    info "otter-panel enabled (loop and socket): the collector merges every node's contract behind /run/otter/panel.sock"
}

# Step 6 is no longer the installer's.
#
# Pairing used to be offered at the end of the install. The v0.1 acceptance run
# proved that is the worst place for it: a failure costs the install, and
# `capy dock` holds the tty in raw mode, so the installer could not take its
# console back afterwards - that run had to pair by hand. The installed machine
# now pairs at its first boot, where the network is up, the machine already
# boots, and a failed approval costs nothing: otter-first-boot runs otter-pair
# (QR, link and code, a fresh code on expiry, one success line), asks for the
# kit's GitHub token and proves it inside the kit, and then offers the app
# picker. Nothing is offered here, and nothing here can fail.
server_motd() {
    install -d -m 0755 "$TARGET/etc"
    cat >"$TARGET/etc/motd" <<EOF
Otter server - role: server, host name: $HOSTNAME, tag: $(role_tag "$ROLE")

  pairing   sudo otter-pair        (the kit is parked at pairing-needed until then)
  github    sudo otter-secret set github-token   (the token the kit's agents clone with)
  wizard    sudo otter-first-boot --redo   (pairing, the GitHub token, then the app picker)
  wifi      sudo otter-wifi connect   (no ethernet socket? join a wireless network)
  tailnet   sudo tailscale up --hostname=$HOSTNAME --advertise-tags=$(role_tag "$ROLE") --ssh
  clients   sudo otter-raft add-client    (the new machine runs the line it prints)
  secrets   sudo otter-secret list         (what this machine stores; never a value)
  aws       aws --version                  (AWS CLI v2; the kit's profiles come from: sudo otter-secret set aws-config)
  atlassian twg doctor                     (Teamwork Graph CLI; run twg login yourself, it stores no token)
  docker    sudo docker ps                 (Docker Engine, compose and buildx; docker.service is enabled at boot)
  updates   sudo otter-update apply        (packages first, then the kit image)
  health    sudo otter-holt doctor
  config    /etc/otter/host.conf
EOF
}

cleanup_live_mounts() {
    [[ ${LIVE_OTTER_MOUNTS:-0} == 1 ]] || return 0
    umount /var/lib/otter 2>/dev/null || true
    umount /var/lib/otter-agent 2>/dev/null || true
    LIVE_OTTER_MOUNTS=0
}

# ---------------------------------------------------------------------------
# The client role: find a server by tailnet identity and SSH to it, bounded.
# Design: docs/design/client-role.md. Nothing here writes an address, a host
# name or a key: the server is whatever carries tag:raft-server right now, and
# /etc/otter/host.conf records only that tag (this host's identity) plus this
# machine's own tailnet name.

# The client's role packages. github-cli is here because a fresh client is a
# machine a person (or an agent) works on, and the documented git flow needs
# `gh` (#109). It is a distro package, not one of ours; authentication is
# still the person's `gh auth login`, never a token written for them.
# aws-cli-v2 is the same shape (#165): `aws` is on the machine, and nothing
# here writes credentials, a config file, or a default region. The package
# named `aws-cli` is still v1, so the set names v2. otter-twg (#182) is the
# third: Atlassian's own CLI, installed as the release binary, logged in by the
# person and never by the installer.
#
# qemu-desktop and edk2-ovmf are here because a client is the machine Otter is
# tested *from* (#111): qemu-desktop runs x86_64 guests, while qemu-full would
# drag every emulated architecture and triple the installed size, and every
# Otter VM test boots UEFI, which needs OVMF from edk2-ovmf. No libvirt and no
# virt-manager: a management layer is a separate decision, and QEMU alone boots
# an ISO.
#
# docker, docker-buildx and docker-compose are the trio the server's list also
# carries, and for the same reason: a client is a machine a person works on, and
# that includes building and running a container. docker.service is enabled with
# tailscaled in the configure phase; the admin is in wheel and kvm, not docker,
# so `docker` is `sudo docker` here too.
client_role_packages() {
    printf '%s\n' git ripgrep fd \
        otter-client otter-apps otter-bookmarks \
        otter-update otter-wifi github-cli aws-cli-v2 otter-twg \
        qemu-desktop edk2-ovmf \
        docker docker-buildx docker-compose
}

client_install_packages() {
    # git, ripgrep and fd are the same three the server role installs: a client
    # that can clone a repository and search it is the client this product
    # promises, and asking "do you want git?" at first boot is a question with one
    # useful answer. The editor is a catalog item; these are not.
    #
    # otter-apps is the picker the client's docs point a person at (and the same
    # catalog a server's first boot offers); otter-update is the maintenance
    # command both roles own. They are role tools, so they sit on the role's
    # package line rather than in the desktop session's package list.
    local -a pkgs=()
    mapfile -t pkgs < <(client_role_packages)
    in_target <<EOF
set -euo pipefail
pacman -S --noconfirm --needed ${pkgs[*]}
pacman -Q ${pkgs[*]}
EOF
    info "role packages: ${pkgs[*]} (the otter-* ones from [otter], the rest from the mirrors)"
}

# Discovery and the SSH bound are only real if the two programs they need
# are the ones the installed machine will boot with.
client_assert_install() {
    in_target_sh 'test -x /usr/bin/otter-client' ||
        die "otter-client is not executable in the target"
    in_target_sh 'test -x /usr/bin/otter-apps' ||
        die "otter-apps is not executable in the target: the machine would have no app picker"
    in_target_sh 'test -x /usr/bin/otter-update' ||
        die "otter-update is not executable in the target: the machine could not check for or apply updates"
    in_target_sh 'test -x /usr/bin/otter-bookmarks' ||
        die "otter-bookmarks is not executable in the target: this machine could not push or pull its bookmarks"
    in_target_sh 'test -x /usr/bin/otter-wifi' ||
        die "otter-wifi is not executable in the target: this machine could not join a wireless network"
    in_target_sh 'test -x /usr/bin/gh' ||
        die "gh is not executable in the target: a fresh machine could not push or open a pull request"
    in_target_sh 'test -x /usr/bin/aws' ||
        die "aws is not executable in the target: a fresh machine could not talk to AWS"
    # Same trap as the server: v1 also ships /usr/bin/aws, and --version is stderr.
    in_target_sh 'aws --version 2>&1 | grep -q aws-cli/2' ||
        die "aws --version does not report aws-cli/2: the target has the v1 CLI, not aws-cli-v2"
    in_target_sh 'test -x /usr/bin/twg' ||
        die "twg is not executable in the target: this client could not reach Atlassian from a console"
    in_target_sh 'twg --version 2>&1 | grep -qx 1.5.0' ||
        die "twg --version does not report 1.5.0: the target's otter-twg is not the pinned release"
    in_target_sh "id -nG $(printf %q "$ADMIN_USER") | grep -qw kvm" ||
        die "the admin is not in the kvm group: /dev/kvm would need sudo for every VM test"
    # The desktop's terminal is kitty, the account's shell is fish, and the
    # prompt is otter-oh-my-posh's 1_shell. Each one is asserted by
    # the thing it would fail as: a missing binary, a shell the login does not
    # use, or a kdeglobals that still names a terminal the image does not ship.
    in_target_sh 'test -x /usr/bin/kitty' ||
        die "kitty is not executable in the target: the desktop would have no terminal"
    in_target_sh 'test -x /usr/bin/fish' ||
        die "fish is not executable in the target: the desktop set did not install the shell"
    in_target_sh 'grep -qx /usr/bin/fish /etc/shells' ||
        die "/etc/shells does not list /usr/bin/fish: chsh would refuse the shell this machine uses"
    in_target_sh "getent passwd $(printf %q "$ADMIN_USER") | cut -d: -f7 | grep -qx /usr/bin/fish" ||
        die "the admin's login shell is not /usr/bin/fish: kitty would start the old shell"
    in_target_sh 'test -x /usr/bin/oh-my-posh' ||
        die "oh-my-posh is not executable in the target: fish would have no prompt"
    in_target_sh 'oh-my-posh --version 2>&1 | grep -qx 33.4.2' ||
        die "oh-my-posh is not 33.4.2: the target's otter-oh-my-posh is not the pinned release"
    in_target_sh 'test -f /usr/share/oh-my-posh/themes/1_shell.omp.json' ||
        die "the 1_shell theme is missing: /etc/fish/config.fish sources it on every prompt"
    in_target_sh 'test -f /etc/fish/config.fish' ||
        die "/etc/fish/config.fish is missing: a fresh user would get fish with no prompt"
    in_target_sh 'grep -qx TerminalApplication=kitty /etc/xdg/kdeglobals' ||
        die "/etc/xdg/kdeglobals does not make kitty the terminal: everything would open konsole"
    in_target_sh 'test -x /usr/bin/qemu-system-x86_64' ||
        die "qemu-system-x86_64 is not in the target: this client could not boot the ISO it came from"
    [[ -f $TARGET/etc/ssh/ssh_config.d/50-otter.conf ]] ||
        die "the target has no /etc/ssh/ssh_config.d/50-otter.conf: ssh would not be bounded"
    grep -q '^Include /etc/ssh/ssh_config.d/\*.conf' "$TARGET/etc/ssh/ssh_config" ||
        die "the target's /etc/ssh/ssh_config does not include ssh_config.d: 50-otter.conf would be ignored"
    info "ssh: bounded by /etc/ssh/ssh_config.d/50-otter.conf (ConnectTimeout $(ssh_config_timeout))"
}

ssh_config_timeout() {
    local t
    t=$(sed -nE 's/^[[:space:]]*ConnectTimeout[[:space:]]+([0-9]+).*/\1/p' \
        "$TARGET/etc/ssh/ssh_config.d/50-otter.conf" 2>/dev/null | head -n1)
    printf '%s' "${t:-?}"
}

client_motd() {
    install -d -m 0755 "$TARGET/etc"
    cat >"$TARGET/etc/motd" <<EOF
Otter client - role: client, host name: $HOSTNAME, tag: $(role_tag "$ROLE")

  desktop   KDE Plasma on Wayland, started by SDDM (a console is Ctrl+Alt+F2)
  join      sudo otter-client join <key>   (the server prints the whole line)
  tailnet   sudo tailscale status
  servers   otter-client find          (members carrying $(role_tag server))
  connect   otter-client ssh [name]    bounded; /etc/ssh/ssh_config.d/50-otter.conf
  apps      sudo otter-apps        (browsers, chat clients, the Capy app)
  wifi      nmcli device wifi list   (or the network applet in the panel)
  bluetooth sudo bluetoothctl        (pair from a console; no panel applet yet)
  updates   sudo otter-update apply
  github    gh auth login            (GitHub CLI; it stores no token for you)
  aws       aws --version            (AWS CLI v2; the kit's profiles come from: sudo otter-secret set aws-config)
  atlassian twg doctor               (Teamwork Graph CLI; run twg login yourself, it stores no token)
  docker    sudo docker ps           (Docker Engine, compose and buildx; docker.service is enabled at boot)
  health    otter-client doctor
  config    /etc/otter/host.conf

Sessions run in Capy's cloud against the server's kit: open Capy in a browser
on any machine. Nothing here pairs a kit or starts a session for you.
EOF
}

# ---------------------------------------------------------------------------
# Step 7: this host's record. Nothing else on the machine hard-codes a name or
# an address; a second server or client in v0.5 is another one of these files.

write_host_conf() {
    local role=$1 hostname=$2 tname=$3 tagged=$4 admin=$5
    local conf=$TARGET/etc/otter/host.conf
    install -d -m 0755 "$TARGET/etc/otter"
    cat >"$conf" <<EOF
# /etc/otter/host.conf - this machine's Otter identity.
#
# Written by otter-installer; safe to edit. Shell-sourceable, and a valid
# systemd EnvironmentFile. Design: docs/design/server-role.md, D8 - the tailnet
# carries identity, never addresses, so nothing here names another host by IP
# or URL.
OTTER_ROLE="$role"
OTTER_HOSTNAME="$hostname"
OTTER_TAILSCALE_NAME="$tname"
OTTER_TAILSCALE_TAG="$(role_tag "$role")"
OTTER_TAILSCALE_JOINED="${TS_JOINED:-no}"
OTTER_TAILSCALE_TAG_APPLIED="$tagged"
OTTER_ADMIN_USER="$admin"
OTTER_TAILSCALE_STATE="/var/lib/tailscale/tailscaled.state"
OTTER_INSTALLED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
EOF
    chmod 0644 "$conf"
    if [[ $role == client ]]; then
        cat >>"$conf" <<EOF
# What this client looks for (design D8): a tag, not an address. Every tailnet
# member carrying it is a candidate server, so a second one needs no change here.
OTTER_RAFT_SERVERS_TAG="$(role_tag server)"
EOF
    fi
    say ""
    say "  /etc/otter/host.conf on the installed machine:"
    grep -v '^#' "$conf" | sed 's/^/    /'
}
