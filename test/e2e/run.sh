#!/usr/bin/env bash
# run.sh drives the tj e2e test against the shared gateway inside a rootless
# podman rig. It builds tj, builds and starts the rig, connects with --dns
# none, proves the session runs on the QUIC transport with the helper port
# bound to the tailnet address only, proves TCP, UDP, and ICMP echo reach the
# VPC over IPv4 and IPv6, proves traceroute in the UDP and the ICMP mode,
# checks the one-session lock, disconnects, and confirms the remote is clean.
# It then proves the DNS modes: --dns all against the discovered resolver,
# and --dns split against a temporary manifest it places on the gateway. It
# saves the manifest the gateway had before the first write and puts it back
# after the check, because a deployed gateway gets its manifest from
# userdata. It then proves the protocol set: a session without icmp
# gets no echo reply, and a session with tcp only refuses --dns all. It then
# blocks the QUIC port range inside the rig and proves the fallback to the
# SSH transport, and that --transport quic fails without a session. With
# TJ_TEST_DERP_REF set it also connects once to a DERP-relayed remote on the
# QUIC transport. With TJ_TEST_TRACE_TARGET set it routes that address
# through a session and proves a Time Exceeded from a hop on the way. It
# ends with the echo socket line of tj doctor.
#
# On the ssh transport it checks the lane count in the Transport line and the
# helper process count on the remote, for the full protocol set, for the
# tcp-only set, and for the dns-enabled fallback session, and it checks that
# the remote cache directory stays empty while a session is up.
#
# It never runs tj connect on the host: the host holds its own session and the
# one-session rule forbids a second. The rig reaches the tailnet through the
# host's tailscaled socket.
#
# Real gateway values live in target.env (git-ignored) or TJ_TEST_* in the
# environment. Committed files use placeholders only.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"

if [ -f "$DIR/target.env" ]; then
	set -a
	# shellcheck disable=SC1091
	. "$DIR/target.env"
	set +a
fi

: "${TJ_TEST_REF:?set TJ_TEST_REF (the connect reference, a hostname or tag) in target.env or the environment}"
: "${TJ_TEST_REMOTE:?set TJ_TEST_REMOTE (the gateway tailnet IPv4) in target.env or the environment}"
: "${TJ_TEST_RESOLVER:?set TJ_TEST_RESOLVER (the VPC resolver IPv4) in target.env or the environment}"
: "${TJ_TEST_SEARCH_DOMAIN:?set TJ_TEST_SEARCH_DOMAIN (a private DNS domain the VPC resolver answers, for the split DNS check) in target.env or the environment}"
TJ_TEST_USER="${TJ_TEST_USER:-root}"
TJ_TEST_DNS_NAME="${TJ_TEST_DNS_NAME:-amazon.com}"
QUIC_PORTS="${TJ_TEST_QUIC_PORTS:-7443-7452}"
QUIC_PORT_RE='74(4[3-9]|5[0-2])'

TSGW_SOCK="/var/run/tailscale/tailscaled.sock"
IMAGE="tj-e2e:latest"
CONTAINER="tj-e2e-$$"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -o BatchMode=yes)

pass=0
fail=0
gateway_manifest_written=0
gateway_manifest_saved=0
gateway_manifest_existed=0
gateway_etc_tj_existed=0
gateway_manifest_copy="$(mktemp)"

log() { printf '\n=== %s ===\n' "$*"; }
ok() { printf 'PASS: %s\n' "$*"; pass=$((pass + 1)); }
bad() { printf 'FAIL: %s\n' "$*"; fail=$((fail + 1)); }

rig() { podman exec "$CONTAINER" "$@"; }

# shellcheck disable=SC2029 # ssh runs the arguments of the caller as the remote command
gateway_ssh() { ssh "${SSH_OPTS[@]}" "root@${TJ_TEST_REMOTE}" "$@"; }

# status_transport prints the Transport line of tj status without the label.
status_transport() {
	rig tj status | grep -E '^Transport:' | sed -E 's/^Transport:[[:space:]]+//'
}

# remote_quic_listeners prints the UDP listeners of the remote in the QUIC
# port range, one per line, as "address:port".
remote_quic_listeners() {
	ssh "${SSH_OPTS[@]}" "root@$1" 'ss -Hlun' 2>/dev/null | awk '{print $4}' | grep -E ":${QUIC_PORT_RE}\$" || true
}

# remote_helper_count prints the number of tj-helper processes on a remote.
# The anchor keeps the tailscaled ssh incubator, whose command line quotes
# the exec command, and the ssh command's own shell from matching.
remote_helper_count() {
	ssh "${SSH_OPTS[@]}" "root@$1" "pgrep -fc '^/[^ ]*/tj-helper\.'" 2>/dev/null || true
}

# remote_cache_listing prints the remote's tj cache directory. Empty output
# means clean.
remote_cache_listing() {
	ssh "${SSH_OPTS[@]}" "root@$1" 'ls -A "$HOME/.cache/tj" 2>/dev/null' || true
}

# connect_seconds runs tj connect with the given arguments and prints the
# wall time in seconds with one decimal.
connect_seconds() {
	local start end
	start="$(date +%s%N)"
	rig tj -v connect "$@" >&2
	end="$(date +%s%N)"
	awk -v s="$start" -v e="$end" 'BEGIN { printf "%.1f", (e - s) / 1e9 }'
}

# block_quic_range drops the helper's replies on the input hook, so the
# client's handshake times out the way it does when the tailnet policy has no
# UDP rule. A drop on the output hook would fail the send at once with EPERM
# and skip the timeout path.
block_quic_range() {
	rig nft add table inet tjtest
	rig nft add chain inet tjtest input '{ type filter hook input priority 0; }'
	rig nft add rule inet tjtest input udp sport "${QUIC_PORTS}" drop
}

unblock_quic_range() {
	rig nft delete table inet tjtest >/dev/null 2>&1 || true
}

# query_link prints the resolved link name that answered a resolvectl query,
# so a test can tell a remote answer (link tj0) from a local one.
query_link() {
	rig resolvectl query "$1" 2>/dev/null | grep -oE 'link: [^[:space:]]+' | head -1 | cut -d' ' -f2
}

# tj0_present reports whether resolvectl still lists the tj device, so a
# test can confirm disconnect reverted the DNS configuration.
tj0_present() {
	grep -q '(tj0)' < <(rig resolvectl status 2>/dev/null)
}

# save_gateway_manifest copies the manifest the gateway has before the first
# write, and records whether the file and /etc/tj exist, so a restore leaves
# the gateway as the run found it.
save_gateway_manifest() {
	if [ "$gateway_manifest_saved" -eq 1 ]; then
		return
	fi
	gateway_etc_tj_existed="$(gateway_ssh 'test -d /etc/tj && echo 1 || echo 0')"
	gateway_manifest_existed="$(gateway_ssh 'test -f /etc/tj/manifest.yaml && echo 1 || echo 0')"
	if [ "$gateway_manifest_existed" -eq 1 ]; then
		gateway_ssh 'cat /etc/tj/manifest.yaml' >"$gateway_manifest_copy"
	fi
	gateway_manifest_saved=1
}

write_gateway_manifest() {
	save_gateway_manifest
	gateway_ssh "mkdir -p /etc/tj && cat > /etc/tj/manifest.yaml" <<-MANIFEST
	version: 1
	name: test
	dns:
	  servers: [${TJ_TEST_RESOLVER}]
	  domains: [${TJ_TEST_SEARCH_DOMAIN}]
	MANIFEST
	gateway_manifest_written=1
}

# restore_gateway_manifest writes the saved manifest back over the temporary
# one, or removes what the write created when the gateway had none. A write
# over an existing file keeps its mode, so the restore sets none.
restore_gateway_manifest() {
	if [ "$gateway_manifest_existed" -eq 1 ]; then
		gateway_ssh 'cat > /etc/tj/manifest.yaml' <"$gateway_manifest_copy" \
			|| printf 'the restore of the gateway manifest failed\n' >&2
	elif [ "$gateway_etc_tj_existed" -eq 1 ]; then
		gateway_ssh 'rm -f /etc/tj/manifest.yaml' >/dev/null 2>&1 || true
	else
		gateway_ssh 'rm -rf /etc/tj' >/dev/null 2>&1 || true
	fi
	gateway_manifest_written=0
}

# gateway_manifest_unchanged succeeds when the gateway has the manifest it had
# before the run, byte for byte, or still has none.
gateway_manifest_unchanged() {
	if [ "$gateway_manifest_existed" -eq 1 ]; then
		gateway_ssh 'cat /etc/tj/manifest.yaml' | cmp -s - "$gateway_manifest_copy"
	else
		if gateway_ssh 'test -e /etc/tj/manifest.yaml'; then
			return 1
		fi
	fi
}

cleanup() {
	log "cleanup"
	if [ "$gateway_manifest_written" -eq 1 ]; then
		restore_gateway_manifest
	fi
	rm -f "$gateway_manifest_copy"
	podman rm -f "$CONTAINER" >/dev/null 2>&1 || true
}
trap cleanup EXIT

log "build tj (host arch) with the embedded helpers"
(cd "$ROOT" && task build)

log "probe the gateway VPC endpoints over Tailscale SSH"
GW_V4="$(gateway_ssh \
	"ip -4 -br addr show ens5 | awk '{print \$3}' | head -1 | cut -d/ -f1")"
printf 'gateway VPC IPv4: %s\n' "$GW_V4"
GW_V6="$(gateway_ssh \
	"ip -6 -br addr show ens5 scope global | awk '{print \$3}' | head -1 | cut -d/ -f1" || true)"
if [ -n "$GW_V6" ]; then
	printf 'gateway VPC IPv6: %s\n' "$GW_V6"
else
	printf 'gateway has no VPC IPv6; the IPv6 TCP test is skipped\n'
fi

log "look up the gateway's own private DNS name, for the split DNS check"
GW_PRIVATE_NAME="$(gateway_ssh 'hostname -f')"
printf 'gateway private DNS name: %s\n' "$GW_PRIVATE_NAME"
case "$GW_PRIVATE_NAME" in
*".$TJ_TEST_SEARCH_DOMAIN") ;;
*)
	printf 'the gateway private DNS name %s is not under %s\n' "$GW_PRIVATE_NAME" "$TJ_TEST_SEARCH_DOMAIN"
	exit 1
	;;
esac

log "build the rig image"
podman build -t "$IMAGE" -f "$DIR/Containerfile" "$DIR"

log "start the rig"
# --dns-search=. drops the search domains of the host, so a tj session on the
# host does not give the rig's default link the domain of the split DNS check.
podman run -d --name "$CONTAINER" \
	--systemd=always \
	--dns-search=. \
	--device /dev/net/tun \
	--cap-add NET_ADMIN --cap-add NET_RAW --cap-add SYS_ADMIN \
	-v "${TSGW_SOCK}:${TSGW_SOCK}" \
	-v "${ROOT}/bin/tj:/usr/local/bin/tj:ro" \
	"$IMAGE" >/dev/null

log "wait for systemd in the rig"
for _ in $(seq 1 30); do
	if rig systemctl is-system-running >/dev/null 2>&1; then break; fi
	sleep 1
done
rig systemctl is-system-running || true
printf 'rig connected subnets:\n'
rig ip -br addr show || true

log "tj connect ${TJ_TEST_REF} --dns none"
rig tj -v connect "$TJ_TEST_REF" --user "$TJ_TEST_USER" --dns none

log "tj status"
if grep -q "Status:.*up" < <(rig tj status | tee >(cat >&2)); then
	ok "status shows the session up"
else
	bad "status does not show the session up"
fi

log "remote: the cache directory and the helper process count while the quic session is up"
CACHE="$(remote_cache_listing "$TJ_TEST_REMOTE")"
if [ -z "$CACHE" ]; then
	ok "the remote cache directory is empty while the session is up"
else
	bad "the remote cache directory has entries while the session is up: ${CACHE}"
fi
HELPERS="$(remote_helper_count "$TJ_TEST_REMOTE")"
if [ "$HELPERS" -eq 1 ]; then
	ok "the remote has 1 helper process on the quic transport"
else
	bad "the remote has ${HELPERS} helper processes, want 1"
fi

log "session routes: the session table and the rules exist, and main has no tj0 route"
if grep -q 'lookup 117' < <(rig ip rule show) && grep -q 'lookup 117' < <(rig ip -6 rule show); then
	ok "the session rules exist for IPv4 and IPv6"
else
	bad "a session rule is missing"
	rig sh -c 'ip rule show; ip -6 rule show'
fi
if grep -q 'dev tj0' < <(rig ip route show table 117); then
	ok "the session table has the tj0 routes"
else
	bad "the session table has no tj0 route"
fi
if grep -q 'dev tj0' < <(rig ip -4 route show); then
	bad "the main table has a tj0 route"
else
	ok "the main table has no tj0 route"
fi

log "transport: the session runs on quic with a port from ${QUIC_PORTS}"
TRANSPORT="$(status_transport)"
QUIC_PORT="$(printf '%s' "$TRANSPORT" | grep -oE 'port [0-9]+' | awk '{print $2}')"
if grep -qE "^quic \(port ${QUIC_PORT_RE}\)" <<< "$TRANSPORT"; then
	ok "status shows transport ${TRANSPORT}"
else
	bad "status shows transport '${TRANSPORT}', want quic with a port from ${QUIC_PORTS}"
fi
if grep -q "\"transport\":\"quic\"" < <(rig tj status --json); then
	ok "status --json has transport quic"
else
	bad "status --json lacks transport quic"
fi

log "transport: the helper listener is bound to the tailnet address only"
LISTENERS="$(remote_quic_listeners "$TJ_TEST_REMOTE")"
printf 'remote udp listeners in the range:\n%s\n' "${LISTENERS:-<none>}"
if [ -n "$QUIC_PORT" ] && grep -qx "${TJ_TEST_REMOTE}:${QUIC_PORT}" <<< "$LISTENERS"; then
	ok "the remote listens on ${TJ_TEST_REMOTE}:${QUIC_PORT}"
else
	bad "the remote does not listen on ${TJ_TEST_REMOTE}:${QUIC_PORT:-?}"
fi
if grep -qE "^(\*|0\.0\.0\.0|\[::\]):" <<< "$LISTENERS"; then
	bad "a helper listener is bound to the wildcard address"
else
	ok "no helper listener is bound to the wildcard address"
fi

log "reachability: TCP over IPv4 to the VPC resolver ${TJ_TEST_RESOLVER}:53"
if rig nc -z -w 8 "$TJ_TEST_RESOLVER" 53; then
	ok "TCP IPv4 to ${TJ_TEST_RESOLVER}:53"
else
	bad "TCP IPv4 to ${TJ_TEST_RESOLVER}:53"
fi

log "reachability: UDP DNS over IPv4 to ${TJ_TEST_RESOLVER}"
if grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' < <(rig dig +time=5 +tries=2 +short "@${TJ_TEST_RESOLVER}" "$TJ_TEST_DNS_NAME" | tee >(cat >&2)); then
	ok "UDP DNS IPv4 to ${TJ_TEST_RESOLVER} resolved ${TJ_TEST_DNS_NAME}"
else
	bad "UDP DNS IPv4 to ${TJ_TEST_RESOLVER}"
fi

if [ -n "$GW_V6" ]; then
	log "reachability: TCP over IPv6 to the VPC endpoint [${GW_V6}]:22"
	if rig nc -6 -z -w 8 "$GW_V6" 22; then
		ok "TCP IPv6 to [${GW_V6}]:22"
	else
		bad "TCP IPv6 to [${GW_V6}]:22"
	fi
fi

# The VPC resolver answers no echo request, measured from the gateway itself
# on 2026-09-12, so the ping targets are the gateway's own VPC addresses.
log "icmp: ping over IPv4 to the gateway's VPC address ${GW_V4} through the session"
if grep -q '3 received' < <(rig ping -4 -n -c 3 -W 3 "$GW_V4" | tee >(cat >&2)); then
	ok "ping IPv4 to ${GW_V4}: 3 of 3 replies"
else
	bad "ping IPv4 to ${GW_V4} lost replies"
fi

if [ -n "$GW_V6" ]; then
	log "icmp: ping over IPv6 to the gateway's VPC address ${GW_V6} through the session"
	if grep -q '3 received' < <(rig ping -6 -n -c 3 -W 3 "$GW_V6" | tee >(cat >&2)); then
		ok "ping IPv6 to ${GW_V6}: 3 of 3 replies"
	else
		bad "ping IPv6 to ${GW_V6} lost replies"
	fi
fi

log "traceroute: udp mode to the gateway's VPC address ${GW_V4}, one hop from the helper"
TRACE="$(rig traceroute -n -q 1 -m 5 -w 3 "$GW_V4" 2>&1 || true)"
printf '%s\n' "$TRACE"
if grep -qE "^ *1 +${GW_V4//./\\.} " <<< "$TRACE"; then
	ok "udp traceroute reached ${GW_V4} at hop 1"
else
	bad "udp traceroute did not reach ${GW_V4} at hop 1"
fi

log "traceroute: icmp mode to the gateway's VPC address ${GW_V4}, one hop from the helper"
TRACE="$(rig traceroute -I -n -q 1 -m 5 -w 3 "$GW_V4" 2>&1 || true)"
printf '%s\n' "$TRACE"
if grep -qE "^ *1 +${GW_V4//./\\.} " <<< "$TRACE"; then
	ok "icmp traceroute reached ${GW_V4} at hop 1"
else
	bad "icmp traceroute did not reach ${GW_V4} at hop 1"
fi

log "one-session lock: a second connect to the active remote reports already up and keeps the unit"
INVOCATION="$(rig systemctl show -p InvocationID tj-session)"
code=0
AGAIN="$(rig tj connect "$TJ_TEST_REF" --user "$TJ_TEST_USER" --dns none 2>&1)" || code=$?
printf '%s\n' "$AGAIN"
if [ "$code" -eq 0 ] && grep -q 'already up' <<< "$AGAIN"; then
	ok "the second connect exited 0 with already up"
else
	bad "the second connect exited ${code}, want 0 with already up"
fi
if [ "$(rig systemctl show -p InvocationID tj-session)" = "$INVOCATION" ]; then
	ok "the session unit kept its invocation"
else
	bad "the second connect restarted the session unit"
fi

if [ -n "${TJ_TEST_DERP_REF:-}" ]; then
	log "one-session lock: a connect to a different remote must refuse"
	if rig tj connect "$TJ_TEST_DERP_REF" --user root --dns none; then
		bad "the connect to a different remote did not refuse"
	else
		code=$?
		if [ "$code" -eq 3 ]; then
			ok "the connect to a different remote refused with exit code 3"
		else
			bad "the connect to a different remote failed with exit ${code}, want 3"
		fi
	fi
fi

log "tj disconnect"
rig tj disconnect
sleep 2
status_after="$(rig tj status)"
printf '%s\n' "$status_after"
if grep -q "no active session" <<< "$status_after"; then
	ok "status shows no session after disconnect"
else
	bad "status still shows a session after disconnect"
fi

log "confirm no file remains on the remote"
# shellcheck disable=SC2016 # the remote shell expands the variables
LEFT="$(gateway_ssh \
	'ls -A "$HOME/.cache/tj" 2>/dev/null; ls -A /run/user/0/tj-helper.* 2>/dev/null' || true)"
if [ -z "$LEFT" ]; then
	ok "no tj file remains on the remote"
else
	bad "files remain on the remote: ${LEFT}"
fi

log "session routes: the rules and the table are gone after disconnect"
if grep -q 'lookup 117' < <(rig ip rule show) || grep -q 'lookup 117' < <(rig ip -6 rule show); then
	bad "a session rule remains after disconnect"
else
	ok "no session rule remains after disconnect"
fi
if [ -z "$(rig ip route show table 117 2>/dev/null)$(rig ip -6 route show table 117 2>/dev/null)" ]; then
	ok "the session table is empty after disconnect"
else
	bad "the session table still has routes after disconnect"
fi

log "confirm no helper listener remains on the remote"
LISTENERS="$(remote_quic_listeners "$TJ_TEST_REMOTE")"
if [ -z "$LISTENERS" ]; then
	ok "no udp listener in ${QUIC_PORTS} remains on the remote"
else
	bad "udp listeners remain on the remote: ${LISTENERS}"
fi

log "tj connect ${TJ_TEST_REF} --dns all (servers from the manifest, or the discovered resolver when it names none)"
rig tj -v connect "$TJ_TEST_REF" --user "$TJ_TEST_USER" --dns all

log "resolvectl status tj0: all mode routes every query with the default route on"
STATUS_ALL="$(rig resolvectl status tj0)"
printf '%s\n' "$STATUS_ALL"
if grep -q "DNS Domain: ~\." <<< "$STATUS_ALL" && grep -q "Default Route: yes" <<< "$STATUS_ALL"; then
	ok "tj0 has the ~. domain and the default route on"
else
	bad "tj0 does not show the all-mode domain and default route"
fi

log "a public name resolves through the remote resolver over the tunnel"
LINK="$(query_link "$TJ_TEST_DNS_NAME")"
printf 'resolved %s via link %s\n' "$TJ_TEST_DNS_NAME" "$LINK"
if [ "$LINK" = "tj0" ]; then
	ok "${TJ_TEST_DNS_NAME} resolved via tj0"
else
	bad "${TJ_TEST_DNS_NAME} resolved via ${LINK:-<none>}, want tj0"
fi

log "tj disconnect"
rig tj disconnect
sleep 2
if tj0_present; then
	bad "tj0 still present in resolvectl status after disconnect"
else
	ok "tj0 is gone from resolvectl status after disconnect"
fi

log "write a temporary manifest on the gateway for the split DNS check"
write_gateway_manifest
gateway_ssh 'cat /etc/tj/manifest.yaml'

log "tj connect ${TJ_TEST_REF} --dns split"
rig tj -v connect "$TJ_TEST_REF" --user "$TJ_TEST_USER" --dns split

log "resolvectl status tj0: split mode routes only the manifest domain, default route off"
STATUS_SPLIT="$(rig resolvectl status tj0)"
printf '%s\n' "$STATUS_SPLIT"
if grep -q "DNS Domain: ~${TJ_TEST_SEARCH_DOMAIN}" <<< "$STATUS_SPLIT" \
	&& ! grep -q '~\.' <<< "$STATUS_SPLIT" \
	&& grep -q "Default Route: no" <<< "$STATUS_SPLIT"; then
	ok "tj0 has only the ~${TJ_TEST_SEARCH_DOMAIN} domain and the default route off"
else
	bad "tj0 does not show exactly the split-mode domain with the default route off"
fi

log "a private name under ${TJ_TEST_SEARCH_DOMAIN} resolves through the remote"
PRIVATE_LINK="$(query_link "$GW_PRIVATE_NAME")"
printf 'resolved %s via link %s\n' "$GW_PRIVATE_NAME" "$PRIVATE_LINK"
if [ "$PRIVATE_LINK" = "tj0" ]; then
	ok "${GW_PRIVATE_NAME} resolved via tj0"
else
	bad "${GW_PRIVATE_NAME} resolved via ${PRIVATE_LINK:-<none>}, want tj0"
fi

log "a public name still resolves through the rig's own resolver, not the remote"
PUBLIC_LINK="$(query_link "$TJ_TEST_DNS_NAME")"
printf 'resolved %s via link %s\n' "$TJ_TEST_DNS_NAME" "$PUBLIC_LINK"
if [ -n "$PUBLIC_LINK" ] && [ "$PUBLIC_LINK" != "tj0" ]; then
	ok "${TJ_TEST_DNS_NAME} resolved via ${PUBLIC_LINK}, not tj0"
else
	bad "${TJ_TEST_DNS_NAME} resolved via ${PUBLIC_LINK:-<none>}, want a link other than tj0"
fi

log "tj disconnect"
rig tj disconnect
sleep 2
if tj0_present; then
	bad "tj0 still present in resolvectl status after disconnect"
else
	ok "tj0 is gone from resolvectl status after disconnect"
fi

log "put the manifest of the gateway back"
restore_gateway_manifest

log "protocols: tj connect --protocols tcp,udp gets no echo reply, and TCP and DNS still work"
rig tj -v connect "$TJ_TEST_REF" --user "$TJ_TEST_USER" --dns none --protocols tcp,udp
if grep -qE '^Protocols:[[:space:]]+tcp,udp$' < <(rig tj status); then
	ok "status shows protocols tcp,udp"
else
	bad "status does not show protocols tcp,udp"
	rig tj status
fi
if rig ping -4 -n -c 2 -W 2 "$GW_V4" >/dev/null 2>&1; then
	bad "ping got a reply with icmp disabled"
else
	ok "ping gets no reply with icmp disabled"
fi
if rig nc -z -w 8 "$TJ_TEST_RESOLVER" 53; then
	ok "TCP IPv4 to ${TJ_TEST_RESOLVER}:53 with icmp disabled"
else
	bad "TCP IPv4 to ${TJ_TEST_RESOLVER}:53 with icmp disabled"
fi
if grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' < <(rig dig +time=5 +tries=2 +short "@${TJ_TEST_RESOLVER}" "$TJ_TEST_DNS_NAME"); then
	ok "UDP DNS IPv4 to ${TJ_TEST_RESOLVER} with icmp disabled"
else
	bad "UDP DNS IPv4 to ${TJ_TEST_RESOLVER} with icmp disabled"
fi
rig tj disconnect
sleep 2

log "protocols: --protocols tcp refuses --dns all, and comes up with --dns none"
REFUSED="$(rig tj connect "$TJ_TEST_REF" --user "$TJ_TEST_USER" --dns all --protocols tcp 2>&1 || true)"
printf '%s\n' "$REFUSED"
if grep -q 'no udp' <<< "$REFUSED"; then
	ok "connect --protocols tcp --dns all refused and named the udp conflict"
else
	bad "connect --protocols tcp --dns all did not name the udp conflict"
fi
if grep -q "no active session" < <(rig tj status); then
	ok "no session after the refused connect"
else
	bad "a session exists after the refused connect"
	rig tj disconnect
	sleep 2
fi
rig tj -v connect "$TJ_TEST_REF" --user "$TJ_TEST_USER" --dns none --protocols tcp
if grep -qE '^Protocols:[[:space:]]+tcp$' < <(rig tj status); then
	ok "status shows protocols tcp"
else
	bad "status does not show protocols tcp"
fi
if rig nc -z -w 8 "$TJ_TEST_RESOLVER" 53; then
	ok "TCP IPv4 to ${TJ_TEST_RESOLVER}:53 with tcp only"
else
	bad "TCP IPv4 to ${TJ_TEST_RESOLVER}:53 with tcp only"
fi
if rig dig +time=2 +tries=1 +short "@${TJ_TEST_RESOLVER}" "$TJ_TEST_DNS_NAME" >/dev/null 2>&1; then
	bad "UDP DNS got an answer with udp disabled"
else
	ok "UDP DNS gets no answer with udp disabled"
fi
rig tj disconnect
sleep 2

if [ -n "${TJ_TEST_TRACE_TARGET:-}" ]; then
	log "traceroute: time exceeded from a hop on the way to ${TJ_TEST_TRACE_TARGET}, routed through the session"
	rig tj -v connect "$TJ_TEST_REF" --user "$TJ_TEST_USER" --dns none --network "${TJ_TEST_TRACE_TARGET}/32"
	TRACE="$(rig traceroute -n -q 1 -m 12 -w 3 "$TJ_TEST_TRACE_TARGET" 2>&1 || true)"
	printf '%s\n' "$TRACE"
	HOPS="$(printf '%s\n' "$TRACE" | grep -E '^ *[0-9]+ +[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ ' | grep -vc " ${TJ_TEST_TRACE_TARGET//./\\.} " || true)"
	if [ "${HOPS:-0}" -ge 1 ]; then
		ok "udp traceroute got a time exceeded from ${HOPS} hop(s) on the way"
	else
		bad "udp traceroute got no time exceeded on the way to ${TJ_TEST_TRACE_TARGET}"
	fi
	TRACE="$(rig traceroute -I -n -q 1 -m 12 -w 3 "$TJ_TEST_TRACE_TARGET" 2>&1 || true)"
	printf '%s\n' "$TRACE"
	HOPS="$(printf '%s\n' "$TRACE" | grep -E '^ *[0-9]+ +[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ ' | grep -vc " ${TJ_TEST_TRACE_TARGET//./\\.} " || true)"
	if [ "${HOPS:-0}" -ge 1 ]; then
		ok "icmp traceroute got a time exceeded from ${HOPS} hop(s) on the way"
	else
		bad "icmp traceroute got no time exceeded on the way to ${TJ_TEST_TRACE_TARGET}"
	fi
	rig tj disconnect
	sleep 2
fi

log "lanes: --protocols tcp --dns none --transport ssh gives a single helper lane"
rig tj -v connect "$TJ_TEST_REF" --user "$TJ_TEST_USER" --dns none --protocols tcp --transport ssh
TRANSPORT="$(status_transport)"
if grep -qE '^ssh, lanes tcp$' <<< "$TRANSPORT"; then
	ok "status shows transport ${TRANSPORT}"
else
	bad "status shows transport '${TRANSPORT}', want ssh with lanes tcp"
fi
HELPERS="$(remote_helper_count "$TJ_TEST_REMOTE")"
if [ "$HELPERS" -eq 1 ]; then
	ok "the remote has 1 helper process for the tcp-only lane"
else
	bad "the remote has ${HELPERS} helper processes, want 1"
fi
rig tj disconnect
sleep 2
HELPERS="$(remote_helper_count "$TJ_TEST_REMOTE")"
if [ "$HELPERS" -eq 0 ]; then
	ok "no helper process remains on the remote after the tcp-only lane disconnects"
else
	bad "${HELPERS} helper processes remain on the remote after the tcp-only lane disconnects"
fi

log "fallback: measure two connects on the ssh transport, the smaller one is the baseline"
SSH_SECONDS=""
for run in 1 2; do
	seconds="$(connect_seconds "$TJ_TEST_REF" --user "$TJ_TEST_USER" --dns none --transport ssh)"
	printf 'connect --transport ssh run %s took %s s\n' "$run" "$seconds"
	if [ "$run" -eq 1 ]; then
		TRANSPORT="$(status_transport)"
		if grep -qE '^ssh, lanes tcp,udp,icmp$' <<< "$TRANSPORT"; then
			ok "status shows transport ${TRANSPORT}"
		else
			bad "status shows transport '${TRANSPORT}', want ssh with lanes tcp,udp,icmp"
		fi
		HELPERS="$(remote_helper_count "$TJ_TEST_REMOTE")"
		if [ "$HELPERS" -eq 3 ]; then
			ok "the remote has 3 helper processes on the ssh transport"
		else
			bad "the remote has ${HELPERS} helper processes, want 3"
		fi
		CACHE="$(remote_cache_listing "$TJ_TEST_REMOTE")"
		if [ -z "$CACHE" ]; then
			ok "the remote cache directory is empty while the ssh session is up"
		else
			bad "the remote cache directory has entries while the ssh session is up: ${CACHE}"
		fi
	fi
	rig tj disconnect
	sleep 2
	if [ -z "$SSH_SECONDS" ] || awk -v a="$seconds" -v b="$SSH_SECONDS" 'BEGIN { exit !(a < b) }'; then
		SSH_SECONDS="$seconds"
	fi
done

log "fallback: block udp ${QUIC_PORTS} inside the rig, then connect with the auto transport"
block_quic_range
rig nft list table inet tjtest
write_gateway_manifest
FALLBACK_SECONDS="$(connect_seconds "$TJ_TEST_REF" --user "$TJ_TEST_USER" --dns split)"
printf 'connect with the range blocked took %s s, the ssh baseline took %s s\n' "$FALLBACK_SECONDS" "$SSH_SECONDS"
# The extra time is the 5 s handshake budget plus the run-to-run variance of
# a connect, measured at 1.3 s between two ssh-transport runs, so the bound
# is 8 s.
if awk -v f="$FALLBACK_SECONDS" -v s="$SSH_SECONDS" 'BEGIN { exit !(f - s <= 8.0) }'; then
	ok "the fallback came up within 8 s of the ssh baseline"
else
	bad "the fallback took ${FALLBACK_SECONDS} s against a ${SSH_SECONDS} s baseline, want at most 8 s extra"
fi
TRANSPORT="$(status_transport)"
if grep -qE '^ssh \(fallback: .*\), lanes tcp,udp,icmp,dns$' <<< "$TRANSPORT"; then
	ok "status shows transport ${TRANSPORT}"
else
	bad "status shows transport '${TRANSPORT}', want ssh with a fallback reason and lanes tcp,udp,icmp,dns"
fi
if grep -q '"lanes":"tcp,udp,icmp,dns"' < <(rig tj status --json); then
	ok "status --json has lanes tcp,udp,icmp,dns"
else
	bad "status --json lacks lanes tcp,udp,icmp,dns"
fi
HELPERS="$(remote_helper_count "$TJ_TEST_REMOTE")"
if [ "$HELPERS" -eq 4 ]; then
	ok "the remote has 4 helper processes on the fallback session"
else
	bad "the remote has ${HELPERS} helper processes, want 4"
fi
CACHE="$(remote_cache_listing "$TJ_TEST_REMOTE")"
if [ -z "$CACHE" ]; then
	ok "the remote cache directory is empty while the fallback session is up"
else
	bad "the remote cache directory has entries while the fallback session is up: ${CACHE}"
fi
journal="$(rig journalctl -u tj-session --no-pager 2>/dev/null || true)"
if grep -q "quic transport unavailable" <<< "$journal" && grep -q "udp:${QUIC_PORTS}" <<< "$journal"; then
	ok "the journal has the fallback warning with the policy rule udp:${QUIC_PORTS}"
else
	bad "the journal lacks the fallback warning with the policy rule"
	printf '%s\n' "$journal" | tail -n 20
fi

log "fallback: TCP and UDP DNS still reach the VPC on the ssh transport"
if rig nc -z -w 8 "$TJ_TEST_RESOLVER" 53; then
	ok "TCP IPv4 to ${TJ_TEST_RESOLVER}:53 on the ssh transport"
else
	bad "TCP IPv4 to ${TJ_TEST_RESOLVER}:53 on the ssh transport"
fi
if grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' < <(rig dig +time=5 +tries=2 +short "@${TJ_TEST_RESOLVER}" "$TJ_TEST_DNS_NAME"); then
	ok "UDP DNS IPv4 to ${TJ_TEST_RESOLVER} on the ssh transport"
else
	bad "UDP DNS IPv4 to ${TJ_TEST_RESOLVER} on the ssh transport"
fi

log "fallback: the private name resolves via tj0, and the gateway answers ping, on the ssh transport"
PRIVATE_LINK="$(query_link "$GW_PRIVATE_NAME")"
printf 'resolved %s via link %s\n' "$GW_PRIVATE_NAME" "$PRIVATE_LINK"
if [ "$PRIVATE_LINK" = "tj0" ]; then
	ok "${GW_PRIVATE_NAME} resolved via tj0 on the fallback session"
else
	bad "${GW_PRIVATE_NAME} resolved via ${PRIVATE_LINK:-<none>}, want tj0"
fi
if grep -q '3 received' < <(rig ping -4 -n -c 3 -W 3 "$GW_V4" | tee >(cat >&2)); then
	ok "ping IPv4 to ${GW_V4} on the fallback session: 3 of 3 replies"
else
	bad "ping IPv4 to ${GW_V4} on the fallback session lost replies"
fi

rig tj disconnect
sleep 2
restore_gateway_manifest
HELPERS="$(remote_helper_count "$TJ_TEST_REMOTE")"
if [ "$HELPERS" -eq 0 ]; then
	ok "no helper process remains on the remote after the fallback session"
else
	bad "${HELPERS} helper processes remain on the remote after the fallback session"
fi
# shellcheck disable=SC2016 # the remote shell expands the variables
LEFT="$(gateway_ssh \
	'ls -A "$HOME/.cache/tj" 2>/dev/null; ls -A /run/user/0/tj-helper.* 2>/dev/null' || true)"
if [ -z "$LEFT" ]; then
	ok "no file remains on the remote after the fallback session"
else
	bad "files remain on the remote after the fallback session: ${LEFT}"
fi
LISTENERS="$(remote_quic_listeners "$TJ_TEST_REMOTE")"
if [ -z "$LISTENERS" ]; then
	ok "no udp listener in ${QUIC_PORTS} remains on the remote after the fallback session"
else
	bad "udp listeners remain on the remote after the fallback session: ${LISTENERS}"
fi

log "fallback: with the range blocked, --transport quic must fail without a session"
if rig tj connect "$TJ_TEST_REF" --user "$TJ_TEST_USER" --dns none --transport quic; then
	bad "connect --transport quic succeeded with the range blocked"
	rig tj disconnect
else
	code=$?
	if [ "$code" -ne 0 ] && [ "$code" -ne 3 ]; then
		ok "connect --transport quic failed with exit ${code}"
	else
		bad "connect --transport quic exited ${code}, want non-zero and not 3"
	fi
fi
sleep 2
status_after="$(rig tj status)"
if grep -q "no active session" <<< "$status_after"; then
	ok "no session remains after the failed --transport quic connect"
else
	bad "a session remains after the failed --transport quic connect: ${status_after}"
fi
unblock_quic_range

if [ -n "${TJ_TEST_DERP_REF:-}" ]; then
	log "relayed remote: tj connect ${TJ_TEST_DERP_REF} --dns none over DERP"
	rig tj -v connect "$TJ_TEST_DERP_REF" --user root --dns none
	TRANSPORT="$(status_transport)"
	if grep -qE "^quic \(port ${QUIC_PORT_RE}\)" <<< "$TRANSPORT"; then
		ok "relayed remote: status shows transport ${TRANSPORT}"
	else
		bad "relayed remote: status shows transport '${TRANSPORT}', want quic"
	fi
	if rig nc -z -w 8 "$TJ_TEST_DERP_RESOLVER" 53; then
		ok "relayed remote: TCP IPv4 to ${TJ_TEST_DERP_RESOLVER}:53"
	else
		bad "relayed remote: TCP IPv4 to ${TJ_TEST_DERP_RESOLVER}:53"
	fi
	if grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' < <(rig dig +time=5 +tries=2 +short "@${TJ_TEST_DERP_RESOLVER}" "$TJ_TEST_DNS_NAME"); then
		ok "relayed remote: UDP DNS IPv4 to ${TJ_TEST_DERP_RESOLVER}"
	else
		bad "relayed remote: UDP DNS IPv4 to ${TJ_TEST_DERP_RESOLVER}"
	fi
	rig tj disconnect
	sleep 2
	DERP_LEFT="$(ssh "${SSH_OPTS[@]}" "root@${TJ_TEST_DERP_REMOTE}" \
		'ls -A "$HOME/.cache/tj" 2>/dev/null; ls -A /run/user/0/tj-helper.* 2>/dev/null' || true)"
	DERP_LISTENERS="$(remote_quic_listeners "$TJ_TEST_DERP_REMOTE")"
	if [ -z "$DERP_LEFT" ] && [ -z "$DERP_LISTENERS" ]; then
		ok "relayed remote: no file and no listener remains"
	else
		bad "relayed remote: not clean: files '${DERP_LEFT}' listeners '${DERP_LISTENERS}'"
	fi
fi

log "tj doctor reports the echo socket of the gateway"
DOCTOR="$(rig tj doctor "$TJ_TEST_REF" --user "$TJ_TEST_USER" 2>/dev/null || true)"
printf '%s\n' "$DOCTOR"
if grep -qE 'raw socket|ping socket' < <(grep -E 'icmp echo socket' <<< "$DOCTOR"); then
	ok "doctor shows the echo socket of the gateway"
else
	bad "doctor does not show an echo socket for the gateway"
fi

log "confirm the gateway is clean and has the manifest it had before the run"
# shellcheck disable=SC2016 # the remote shell expands the variables
GW_LEFT="$(gateway_ssh \
	'ls -A "$HOME/.cache/tj" 2>/dev/null; ls -A /run/user/0/tj-helper.* 2>/dev/null' || true)"
if [ -z "$GW_LEFT" ] && gateway_manifest_unchanged; then
	ok "the gateway has no tj file, and its manifest is the one it had before the run"
else
	bad "the gateway is not clean: files '${GW_LEFT}', or its manifest differs from the one before the run"
fi

log "result: ${pass} passed, ${fail} failed"
[ "$fail" -eq 0 ]
