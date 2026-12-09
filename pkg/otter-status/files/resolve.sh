# shellcheck shell=bash
# /usr/lib/otter/resolve.sh - the one implementation of "where is the server,
# can I reach it, and as whom".
#
# Sourced by /usr/bin/otter-client (find, ssh, doctor), /usr/bin/otter-status
# and /usr/bin/otter-resolve. There is no second code path for the question:
# otter#35 was `doctor` probing a different account from the one `ssh` dialled,
# and every repeat of that class of bug is a resolver that drifted.
#
# The caller sets $prog before sourcing (messages are prefixed with it) and
# nothing here prompts, writes to disk or needs root. Overrides, for tests and
# for a hand-built machine:
#   OTTER_HOST_CONF      the per-host record (default /etc/otter/host.conf)
#   OTTER_CLIENT_STATUS  a saved `tailscale status --json` document
#   OTTER_CONNECT_TIMEOUT

HOST_CONF=${OTTER_HOST_CONF:-/etc/otter/host.conf}
FALLBACK_SERVERS_TAG=tag:raft-server
# What `otter-raft add-client` tags a client key with, so `join` can assert the
# node came out as a client whatever a hand-written host.conf says.
# Where this machine's own Otter commands live. /usr/bin on an installed
# machine; OTTER_BIN_DIR is the seam the tests use, because a device that runs
# Otter has /usr/bin/otter-client for real and a probe that read it would answer
# for the host instead of for the fixture (that is how five checks went red on
# the device, for reasons that were not the code).
OTTER_BIN_DIR=${OTTER_BIN_DIR:-/usr/bin}
FALLBACK_CLIENTS_TAG=tag:raft-client
DEFAULT_SSH_USER=root
DEFAULT_CONNECT_TIMEOUT=${OTTER_CONNECT_TIMEOUT:-10}

otter_die() {
    printf '%s: %s\n' "${prog:-otter}" "$*" >&2
    exit 1
}

otter_warn() {
    printf '%s: %s\n' "${prog:-otter}" "$*" >&2
}

# This host's own record, as the installer wrote it. Missing is not fatal: the
# defaults are the design's convention, and a hand-built client still works.
host_conf() {
    local key=$1 line
    [[ -r $HOST_CONF ]] || return 0
    line=$(sed -nE "s/^${key}=\"?([^\"]*)\"?[[:space:]]*$/\1/p" "$HOST_CONF" | tail -n1)
    printf '%s' "$line"
}

servers_tag() {
    local tag
    tag=$(host_conf OTTER_RAFT_SERVERS_TAG)
    printf '%s' "${tag:-$FALLBACK_SERVERS_TAG}"
}

# The tag a join has to produce. It comes from this host's own record or the
# environment, never from a fixed value in the command: a raft that names its
# clients differently is a file edit, not a package rebuild.
client_tag() {
    local tag
    tag=$(host_conf OTTER_RAFT_CLIENT_TAG)
    printf '%s' "${tag:-${OTTER_RAFT_CLIENT_TAG:-$FALLBACK_CLIENTS_TAG}}"
}

# A tailnet member is named, never addressed. The discovery contract is a tag
# in host.conf plus an optional preference that is a MagicDNS name; an address
# written there would be a second discovery mechanism that goes stale the
# moment the tailnet changes (and the one a NATed guest can follow by accident).
valid_tailnet_name() {
    local name=$1
    [[ -n $name && $name != *[[:space:]]* ]] || return 1
    [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9.-]*\.?$ ]] || return 1
    [[ ! $name =~ ^[0-9.]+$ ]] || return 1
    [[ $name != *:* && $name != */* ]] || return 1
    return 0
}

# The optional default server: a name from host.conf, or nothing. It is read
# through the same file the installer owns, and a value that is an address is a
# refusal, not a fallback, because a configured address is exactly the thing
# this contract exists to prevent.
preferred_server() {
    local name
    name=$(host_conf OTTER_RAFT_PREFERRED_SERVER)
    [[ -n $name ]] || return 1
    if ! valid_tailnet_name "$name"; then
        otter_die "OTTER_RAFT_PREFERRED_SERVER=$name is not a tailnet name. The discovery contract records a tag and an optional name, never an address: run 'otter-client prefer <name>'"
    fi
    printf '%s' "$name"
}

# The machine's role: what the record says, else what is installed. A server
# carries otter-holt; a client carries otter-client.
otter_role() {
    local role
    role=$(host_conf OTTER_ROLE)
    case $role in
        server | client)
            printf '%s' "$role"
            return 0
            ;;
    esac
    if [[ -e $OTTER_BIN_DIR/otter-holt || -d /var/lib/otter/kits ]]; then
        printf 'server'
    elif [[ -e $OTTER_BIN_DIR/otter-client ]]; then
        printf 'client'
    else
        printf 'unknown'
    fi
}

# ssh_account <REQUESTED>: the account a Tailscale SSH session opens as. The
# raft's `ssh` rule maps the whole raft to root, so that is the documented path,
# and --user asks for another one.
ssh_account() {
    printf '%s' "${1:-$DEFAULT_SSH_USER}"
}

# The tailnet as tailscaled sees it.
status_json() {
    local out
    if [[ -n ${OTTER_CLIENT_STATUS:-} ]]; then
        [[ -r $OTTER_CLIENT_STATUS ]] || otter_die "OTTER_CLIENT_STATUS=$OTTER_CLIENT_STATUS is not readable"
        cat -- "$OTTER_CLIENT_STATUS"
        return 0
    fi
    command -v tailscale >/dev/null 2>&1 ||
        otter_die "tailscale is not installed: this machine cannot see a tailnet"
    if ! out=$(tailscale status --json 2>&1); then
        case $out in
            *"failed to connect to local tailscaled"* | *"connection refused"*)
                otter_die "tailscaled is not running (systemctl status tailscaled)"
                ;;
            *)
                otter_die "tailscale status failed: ${out//$'\n'/ }"
                ;;
        esac
    fi
    printf '%s' "$out"
}

# One `tailscale status --json` read per process. The document is kept in
# _OTTER_DOC because every check and every resolution needs a piece of the same
# answer, and a health command should not ask tailscaled four times.
_OTTER_DOC=''
_OTTER_DOC_LOADED=0
# shellcheck disable=SC2034  # read by otter-status and otter-resolve
OTTER_STATUS_ERROR=''

otter_status_load() {
    ((_OTTER_DOC_LOADED)) && return 0
    local err
    err=$(mktemp 2>/dev/null || printf '/dev/null')
    if _OTTER_DOC=$(status_json 2>"$err"); then
        _OTTER_DOC_LOADED=1
        rm -f "$err"
        return 0
    fi
    # shellcheck disable=SC2034  # read by otter-status and otter-resolve
OTTER_STATUS_ERROR=$(cat "$err" 2>/dev/null || true)
    rm -f "$err"
    return 1
}

# otter_self_field <jq filter> on the loaded document.
otter_self_field() {
    printf '%s' "$_OTTER_DOC" | jq -r "$1 // empty"
}

# The peer list as tab-separated rows, sorted by name:
#   fqdn <TAB> short name <TAB> online <TAB> tailscale-ssh <TAB> tags <TAB> last seen
peers_tsv() {
    local doc
    if ((_OTTER_DOC_LOADED)); then doc=$_OTTER_DOC; else doc=$(status_json); fi
    printf '%s' "$doc" | jq -r '
        [ (.Peer // {})[] ]
        | map({
            name: ((.DNSName // "") | sub("\\.$"; "")),
            short: (.HostName // ""),
            online: (.Online // false),
            ssh: (((.SSH_HostKeys // .sshHostKeys // []) | length) > 0),
            tags: ((.Tags // []) | join(",")),
            seen: (.LastSeen // "")
          })
        | sort_by(.name)
        | .[]
        | [.name, .short, (.online | tostring), (.ssh | tostring), .tags, .seen]
        | @tsv'
}

# filter_peers <name> <tag> on peers_tsv: a row matches when its short name,
# its FQDN, or the FQDN's first label equals NAME (case-insensitively), and,
# when TAG is set, when the row carries it.
filter_peers() {
    local name=${1,,} tag=${2,,}
    name=${name%.}
    awk -F'\t' -v n="$name" -v t="$tag" '
        {
            if (n != "") {
                s = tolower($2); f = tolower($1)
                if (s != n && f != n && index(f, n ".") != 1) next
            }
            if (t != "") {
                k = split(tolower($5), tags, ","); found = 0
                for (i = 1; i <= k; i++) if (tags[i] == t) found = 1
                if (!found) next
            }
            print
        }'
}

# The rows this invocation is about, or a failure that lists what the tailnet
# does have, so a wrong tag is a one-line diagnosis instead of a mystery.
# Returns 2 when nothing matches and 0 otherwise.
resolve_rows() {
    local name=$1 tag=$2 tsv rows
    tsv=$(peers_tsv)
    rows=
    if [[ -n $tsv ]]; then
        rows=$(printf '%s\n' "$tsv" | filter_peers "$name" "$tag")
    fi
    if [[ -z $rows ]]; then
        local what=
        if [[ -n $name ]]; then what="host '$name'"; fi
        if [[ -n $tag ]]; then what="${what:+$what }tag $tag"; fi
        printf '%s: nothing in the tailnet matches %s. Members this machine can see:\n' \
            "${prog:-otter}" "$what" >&2
        if [[ -n $tsv ]]; then
            printf '%s\n' "$tsv" |
                awk -F'\t' '{ printf "  %-38s %s%s\n", $1, ($3 == "true" ? "online" : "offline"), ($5 == "" ? "" : "  [" $5 "]") }' >&2
        else
            printf '  (none: is any machine on the tailnet besides this one?)\n' >&2
        fi
        return 2
    fi
    printf '%s\n' "$rows"
}

online_rows() {
    awk -F'\t' '$3 == "true"'
}

row_field() {
    local row=$1 n=$2
    printf '%s' "$row" | cut -f"$n"
}

# otter_peer_latency HOST [SECONDS]
#
# One Tailscale-level ping: the tailnet round trip and the route it took,
# without touching sshd. This is the latency `otter-client servers` reports;
# `tailscale ping` is the only tool that measures the tailnet path itself, and
# a peer that answers it is a peer whose tailnet entry is live.
#
# Results: pl_latency_ms (integer, empty on failure), pl_route (direct|derp).
# Returns 0 when a pong came back.
otter_peer_latency() {
    local host=$1 secs=${2:-3} out line ms route s
    pl_latency_ms='' pl_route=''
    command -v tailscale >/dev/null 2>&1 || return 1
    if out=$(timeout $((secs + 2)) tailscale ping --c 1 --until-direct=false \
        --timeout "${secs}s" "$host" 2>&1); then
        :
    else
        return 1
    fi
    line=$(printf '%s\n' "$out" | grep -E 'pong from .* in ' | tail -n1)
    [[ -n $line ]] || return 1
    ms=$(printf '%s\n' "$line" | sed -nE 's/.* in ([0-9]+(\.[0-9]+)?)ms.*/\1/p')
    if [[ -z $ms ]]; then
        s=$(printf '%s\n' "$line" | sed -nE 's/.* in ([0-9]+(\.[0-9]+)?)s.*/\1/p')
        [[ -n $s ]] && ms=$(awk -v s="$s" 'BEGIN { printf "%d", s * 1000 }')
    fi
    [[ -n $ms ]] || return 1
    route=$(printf '%s\n' "$line" | sed -nE 's/.* via ([^ ]+) in .*/\1/p')
    case $route in
        DERP*) pl_route=derp ;;
        *:*) pl_route=direct ;;
        *) pl_route='' ;;
    esac
    pl_latency_ms=${ms%.*}
    return 0
}

# otter_list_servers [--tag TAG] [--name NAME] [--timeout S] [--no-ping]
#
# Every tailnet member that matches, with the fields a fleet listing needs:
#   fqdn <TAB> short <TAB> online <TAB> ssh <TAB> tags <TAB> last seen
#        <TAB> latency ms <TAB> route
#
# Latency is measured for online members only (`tailscale ping`); an offline
# member is never dialled, so its latency and route stay empty. --no-ping is
# for selection prompts, which do not need a measurement per server.
#
# Results: ls_rows (the rows), ls_matches (how many). Returns 2 when nothing
# matches (resolve_rows already printed what the tailnet does have).
otter_list_servers() {
    local tag='' name='' secs=3 ping=1
    while (($#)); do
        case $1 in
            --tag) tag=${2:-}; shift 2 || shift ;;
            --tag=*) tag=${1#*=}; shift ;;
            --name) name=${2:-}; shift 2 || shift ;;
            --name=*) name=${1#*=}; shift ;;
            --timeout) secs=${2:-}; shift 2 || shift ;;
            --timeout=*) secs=${1#*=}; shift ;;
            --no-ping) ping=0; shift ;;
            *) otter_die "list_servers: unknown argument '$1'" ;;
        esac
    done
    [[ $secs =~ ^[0-9]+$ ]] || otter_die "list_servers: --timeout wants a number of seconds"
    [[ -n $tag || -n $name ]] || tag=$(servers_tag)

    local rows
    rows=$(resolve_rows "$name" "$tag") || return 2
    # shellcheck disable=SC2034  # ls_matches is this library's documented result
    ls_matches=$(printf '%s\n' "$rows" | grep -c . || true)

    local -a out=()
    local fqdn short online ssh tags seen lat route
    while IFS=$'\t' read -r fqdn short online ssh tags seen; do
        [[ -n $fqdn || -n $short ]] || continue
        lat='' route=''
        if ((ping)) && [[ $online == true ]]; then
            if otter_peer_latency "${fqdn:-$short}" "$secs"; then
                lat=$pl_latency_ms
                route=$pl_route
            fi
        fi
        out+=("$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
            "$fqdn" "$short" "$online" "$ssh" "$tags" "$seen" "$lat" "$route")")
    done <<<"$rows"
    ((${#out[@]})) || return 2
    # shellcheck disable=SC2034  # ls_rows is this library's documented result
    ls_rows=$(printf '%s\n' "${out[@]}")
    printf '%s\n' "$ls_rows"
}

# otter_resolve_path [--name HOST] [--tag TAG] [--user USER] [--transport MODE] [--timeout S] [--no-probe]
#
# The one resolution: which tailnet member is the server, which transport ssh
# uses, which account it dials, and - when a probe runs - whether that exact
# path answers and what identity the server sees.
#
# Results, all set before returning:
#   rp_found        yes|no
#   rp_rows         every member that matched, as peers_tsv rows
#   rp_matches      how many matched
#   rp_server       the member's MagicDNS name
#   rp_node         its short host name
#   rp_online       yes|no
#   rp_last_seen    the tailnet's last-seen stamp when offline
#   rp_transport    tailscale|openssh (the transport a session would use)
#   rp_user         the account requested with --user, empty when none
#   rp_account      the account the path dials (root over Tailscale SSH, this
#                   machine's user over OpenSSH unless --user)
#   rp_target       what the dial hands to the transport: [account@]fqdn
#   rp_reachable    yes|no|unknown
#   rp_probe        the human classification ("reachable, tailscale ssh", ...)
#   rp_identity_user / rp_identity_source / rp_identity_port
#                   what the server reported, from SSH_CLIENT
#   rp_self_ip      this node's own tailnet address (from the same document)
#   rp_cause        why it is not reachable, in words a person can act on
#
# Returns 0 when the path answers (or the probe was skipped), 1 when the server
# is found but nothing answers, 2 when nothing in the tailnet matches.
otter_resolve_path() {
    local name='' tag='' user='' timeout=$DEFAULT_CONNECT_TIMEOUT do_probe=1
    local want_transport=auto
    while (($#)); do
        case $1 in
            --name) name=${2:-}; shift 2 || shift ;;
            --name=*) name=${1#*=}; shift ;;
            --tag) tag=${2:-}; shift 2 || shift ;;
            --tag=*) tag=${1#*=}; shift ;;
            --user | -l) user=${2:-}; shift 2 || shift ;;
            --user=*) user=${1#*=}; shift ;;
            --timeout) timeout=${2:-}; shift 2 || shift ;;
            --timeout=*) timeout=${1#*=}; shift ;;
            --transport) want_transport=${2:-}; shift 2 || shift ;;
            --transport=*) want_transport=${1#*=}; shift ;;
            --no-probe) do_probe=0; shift ;;
            -h | --help)
                printf 'usage: otter_resolve_path [--name HOST] [--tag TAG] [--user USER] [--timeout S] [--no-probe]\n'
                return 0
                ;;
            *) otter_die "resolve: unknown argument '$1'" ;;
        esac
    done
    [[ -n $name || -n $tag ]] || tag=$(servers_tag)

    # shellcheck disable=SC2034  # the rp_* results are this library's API
    rp_found=no rp_rows='' rp_matches=0 rp_server='' rp_node=''
    rp_online=unknown rp_last_seen='' rp_transport='' rp_user=$user rp_account=''
    rp_target='' rp_reachable=unknown rp_probe='' rp_identity_user=''
    rp_identity_source='' rp_identity_port='' rp_self_ip='' rp_cause=''

    otter_status_load || {
        rp_cause="this machine's tailnet is not readable (tailscaled is not running, or tailscale is not installed)"
        return 2
    }

    local rows chosen
    rows=$(resolve_rows "$name" "$tag") || {
        rp_cause="no tailnet member matches the server tag or name"
        return 2
    }
    rp_found=yes
    # shellcheck disable=SC2034  # rp_rows is this library's documented result
    rp_rows=$rows
    rp_matches=$(printf '%s\n' "$rows" | grep -c . || true)

    local online pref
    # A recorded preference is part of the one resolution: ssh, doctor and
    # otter-status must not disagree about which server this machine uses. It
    # only applies when no name was asked for (a tag still filters the
    # candidates), and a preferred server that is offline is reported offline
    # rather than silently skipped.
    chosen=''
    if [[ -z $name ]]; then
        pref=$(preferred_server || true)
        if [[ -n $pref ]]; then
            chosen=$(printf '%s\n' "$rows" | awk -F'\t' -v p="$pref" '$1 == p || $2 == p { print; exit }')
            if [[ -n $chosen && $(row_field "$chosen" 3) != true ]]; then
                rp_online=no
                rp_server=$(row_field "$chosen" 1)
                rp_node=$(row_field "$chosen" 2)
                rp_last_seen=$(row_field "$chosen" 6)
                rp_cause="the preferred server ${rp_server:-$rp_node} is offline${rp_last_seen:+ (last seen $rp_last_seen)}"
                return 1
            fi
            [[ -n $chosen ]] && rp_online=yes
        fi
    fi
    if [[ -z $chosen ]]; then
        online=$(printf '%s\n' "$rows" | online_rows || true)
        if [[ -n $online ]]; then
            chosen=$(printf '%s\n' "$online" | head -n1)
            rp_online=yes
        else
            chosen=$(printf '%s\n' "$rows" | head -n1)
            rp_online=no
            rp_server=$(row_field "$chosen" 1)
            rp_node=$(row_field "$chosen" 2)
            rp_last_seen=$(row_field "$chosen" 6)
            rp_cause="the tailnet reports ${rp_server:-$rp_node} offline${rp_last_seen:+ (last seen $rp_last_seen)}"
            return 1
        fi
    fi

    rp_server=$(row_field "$chosen" 1)
    rp_node=$(row_field "$chosen" 2)
    rp_server=${rp_server:-$rp_node}
    case $want_transport in
        auto)
            # The transport a session uses: Tailscale's own SSH when the peer
            # advertises it, OpenSSH otherwise.
            if [[ $(row_field "$chosen" 4) == true ]]; then
                rp_transport=tailscale
            else
                rp_transport=openssh
            fi
            ;;
        tailscale | openssh) rp_transport=$want_transport ;;
        *) otter_die "resolve: --transport must be auto, openssh or tailscale" ;;
    esac
    # The account the chosen transport dials: root over Tailscale SSH (the
    # raft's ssh rule), this machine's own user over OpenSSH unless --user.
    if [[ $rp_transport == tailscale ]]; then
        rp_account=$(ssh_account "$user")
    else
        rp_account=${user:-$(id -un 2>/dev/null || printf '?')}
    fi
    if [[ $rp_transport == tailscale ]]; then
        rp_target="$rp_account@$rp_server"
    else
        rp_target=$rp_server
    fi

    rp_self_ip=$(otter_self_field '(.Self.TailscaleIPs // []) | map(select(startswith("100."))) | .[0]' || true)

    ((do_probe)) || return 0

    otter_probe_path "$rp_transport" "$rp_target" "$rp_server" "$rp_user" "$timeout" || true
    rp_transport=$op_transport
    rp_reachable=$op_reachable
    rp_probe=$op_probe
    rp_cause=$op_cause
    rp_identity_user=$op_user
    rp_identity_source=$op_source
    rp_identity_port=$op_port
    [[ $rp_reachable == yes ]] && return 0
    return 1
}

# otter_probe_path TRANSPORT TARGET SERVER [USER] [TIMEOUT]
#
# Dials exactly what a session over TRANSPORT would dial, and asks the far side
# who it thinks it is talking to. A no-op command, never a prompt, always
# bounded. The account and target come from otter_resolve_path, so a probe
# cannot check a different path from the one `ssh` runs (otter#35).
#
# Sets op_transport (openssh after a policy fallback), op_reachable yes|no,
# op_probe, op_cause, op_user, op_source, op_port. Returns 0 when the path
# answers.
otter_probe_path() {
    local transport=$1 target=$2 server=$3 user=${4:-} timeout=${5:-$DEFAULT_CONNECT_TIMEOUT}
    local out rc line
    op_transport=$transport op_reachable=no op_probe='' op_cause=''
    op_user='' op_source='' op_port=''

    # One round trip that answers the question the raft's ACL asks: which
    # account did the far side accept, and from which address did it see the
    # connection come? SSH_CLIENT is set by both OpenSSH and Tailscale SSH.
    local remote='printf "OTTER_USER=%s\n" "$(id -un)"; printf "OTTER_SSH_CLIENT=%s\n" "${SSH_CLIENT:-}"; printf "OTTER_SSH_CONNECTION=%s\n" "${SSH_CONNECTION:-}"'

    if [[ $transport == tailscale ]]; then
        if ! command -v tailscale >/dev/null 2>&1; then
            op_probe='unreachable: tailscale is not installed'
            op_cause='tailscale is not installed, so the tailnet path cannot be dialled'
            return 1
        fi
        # `if cmd` rather than set +e/set -e: a probe must not change the
        # caller's shell options (a leaked `set -e` ends the calling command
        # script the moment this function returns non-zero).
        if out=$(timeout $((timeout + 10)) tailscale ssh "$target" "$remote" 2>&1); then
            rc=0
        else
            rc=$?
        fi
        if ((rc == 0)); then
            op_reachable=yes
            op_probe='reachable, tailscale ssh'
            otter_probe_identity "$out"
            return 0
        fi
        line=${out%%$'\n'*}
        if [[ $out != *policy* && $out != *permit* && $out != *"not support"* ]]; then
            op_probe="unreachable over tailscale ssh: ${line:-exit $rc}"
            op_cause="tailscale ssh to $target failed: ${line:-exit $rc}"
            return 1
        fi
        # A policy refusal is the documented fallback, not a failure: report
        # what OpenSSH found.
        transport=openssh
        target=$server
    fi

    op_transport=$transport
    local -a args=(ssh -o BatchMode=yes -o "ConnectTimeout=$timeout"
        -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR)
    [[ -n $user ]] && args+=(-l "$user")
    args+=("$target" "$remote")
    if out=$(timeout $((timeout + 10)) "${args[@]}" 2>&1); then
        rc=0
    else
        rc=$?
    fi
    line=${out%%$'\n'*}
    if ((rc == 0)); then
        op_reachable=yes
        op_probe='reachable, key authentication'
        otter_probe_identity "$out"
        return 0
    fi
    case $out in
        *"Permission denied"* | *publickey,password*)
            op_reachable=yes
            op_probe='reachable, wants a password (or a key)'
            op_cause='the host answered, but this path has no key: ssh will ask for a password'
            return 0
            ;;
        *"Connection refused"*)
            op_probe='unreachable: sshd refused the connection'
            op_cause="sshd on $server refused the connection"
            return 1
            ;;
    esac
    if ((rc == 124)); then
        op_probe="unreachable: no answer within ${timeout}s"
        op_cause="nothing answered from $server within ${timeout}s"
    else
        op_probe="unreachable: ${line:-no answer}"
        op_cause="${line:-the path did not answer (exit $rc)}"
    fi
    return 1
}

otter_probe_identity() {
    local out=$1 client conn rest
    op_user=$(printf '%s\n' "$out" | sed -n 's/^OTTER_USER=//p' | head -n1)
    client=$(printf '%s\n' "$out" | sed -n 's/^OTTER_SSH_CLIENT=//p' | head -n1)
    conn=$(printf '%s\n' "$out" | sed -n 's/^OTTER_SSH_CONNECTION=//p' | head -n1)
    if [[ -n $client ]]; then
        op_source=${client%% *}
        rest=${client#"$op_source"}
        rest=${rest# }
        op_port=${rest%% *}
    elif [[ -n $conn ]]; then
        op_source=${conn%% *}
        rest=${conn#"$op_source"}
        rest=${rest# }
        op_port=${rest%% *}
    fi
    return 0
}

# The rp_* result as one JSON object, for --json callers.
otter_path_json() {
    local reachable_json=null
    case $rp_reachable in
        yes) reachable_json=true ;;
        no) reachable_json=false ;;
    esac
    jq -n \
        --arg server "$rp_server" \
        --arg node "$rp_node" \
        --arg last_seen "$rp_last_seen" \
        --arg transport "$rp_transport" \
        --arg account "$rp_account" \
        --arg target "$rp_target" \
        --arg probe "$rp_probe" \
        --arg cause "$rp_cause" \
        --arg user "$rp_identity_user" \
        --arg source "$rp_identity_source" \
        --arg port "$rp_identity_port" \
        --arg self "$rp_self_ip" \
        --argjson found "$([[ $rp_found == yes ]] && echo true || echo false)" \
        --argjson online "$([[ $rp_online == yes ]] && echo true || echo false)" \
        --argjson matches "${rp_matches:-0}" \
        --argjson reachable "$reachable_json" \
        '{
            found: $found,
            matches: $matches,
            server: (if $server == "" then null else $server end),
            node: (if $node == "" then null else $node end),
            online: $online,
            last_seen: (if $last_seen == "" then null else $last_seen end),
            transport: (if $transport == "" then null else $transport end),
            account: (if $account == "" then null else $account end),
            target: (if $target == "" then null else $target end),
            reachable: $reachable,
            probe: (if $probe == "" then null else $probe end),
            cause: (if $cause == "" then null else $cause end),
            identity: {
                user: (if $user == "" then null else $user end),
                source: (if $source == "" then null else $source end),
                source_port: (if $port == "" then null else $port end),
                self_tailnet_ip: (if $self == "" then null else $self end),
                own_node: (($source != "") and ($self != "") and ($source == $self))
            }
        }'
}
