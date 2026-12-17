#!/bin/bash
# Functional tests of the installed gateway on SLE 15 SP7 (and Leap 15),
# confined by AppArmor (D26): the profiles of the gateway, OPA and the
# servers, Landlock, the servers' tests (fs, exec, gateway-admin,
# restarts, storage, systemd), servers defined with url, their ports and
# proxies and a sign-in, what keeps instances apart and from the
# gateway's socket, profiling, and no AppArmor denials beyond the ones
# the tests provoke. Package mcp-gateway-tests installs it on SLE 15 as
# /usr/libexec/mcp-gateway/tests/run-tests.sh, for openQA and other test
# systems (test/vm/run-tests.sh is the SELinux suite, on the newer
# distributions). The CI job sle15-apparmor runs it in an SP7 container
# on the runner's kernel; on SP7 itself it runs on SP7's kernel (#526).
# Next to it:
#   mcpcall   the test client (test/vm/mcpcall)
#   privsrv   test servers (test/vm/privsrv)
#
# Usage: run-tests.sh --disposable [--results DIR]
#
# It runs as root on a system that is there for testing: it creates users
# (alice, bob), replaces the role data and gateway.yaml, loads AppArmor
# profiles, changes /etc/apparmor.d/local/mcp-server-exec and restarts
# the gateway, and does not undo any of it. --disposable says that this
# is fine.
#   --results DIR  writes results.tap (TAP) and results.xml (JUnit) there
# Every check prints PASS, FAIL or SKIP; the script exits 1 if any failed,
# 2 on wrong usage.
set -u
dir=$(cd "$(dirname "$0")" && pwd)
failed=0
disposable= results=
usage() {
	echo "usage: $0 --disposable [--results DIR]" >&2
	exit 2
}
while [ $# -gt 0 ]; do
	case $1 in
	--disposable) disposable=1 ;;
	--results) results=${2:?}; shift ;;
	*) usage ;;
	esac
	shift
done
if [ -z "$disposable" ]; then
	echo "$0: changes this system for good (users, role data, gateway.yaml, AppArmor profiles);" >&2
	echo "run it on a system that is there for testing, with --disposable" >&2
	exit 2
fi
[ "$(id -u)" = 0 ] || { echo "$0: runs as root" >&2; exit 2; }
# Scratch files of the tests.
mkdir -p /root/aatest
cd /root/aatest || exit 2

# The results, for TAP and JUnit: one line per check (section, status,
# description, seconds since the check before).
current_section=start
last_check=$SECONDS
results_list=()
last_result=
record() {
	last_result=$1
	results_list+=("$current_section"$'\t'"$1"$'\t'"$2"$'\t'"$((SECONDS - last_check))")
	last_check=$SECONDS
}
pass() { echo "PASS: $*"; record pass "$*"; }
fail() { echo "FAIL: $*"; failed=1; record fail "$*"; fail_context; }
skip() { echo "SKIP: $*"; record skip "$*"; }
# fail_context: what the gateway and systemd logged about it and its
# instances in the seconds before a failure, and the AppArmor denials.
fail_context() {
	journalctl --since -20s --no-pager -o short-precise 2>/dev/null |
		grep -E 'mcp' | grep -E 'level=(ERROR|WARN)|[Ff]ailed|status=[0-9]|code=exited' |
		tail -15 | sed 's/^/    | /'
	denials | tail -5 | sed -E 's/^.*apparmor=/apparmor=/; s/^/    | /'
}
# on_fail <command...>: runs it, for diagnostics, when the check before
# failed.
on_fail() { [ "$last_result" != fail ] || "$@" 2>&1 | sed 's/^/  > /'; }
# cred_diag <unit pattern>: how systemd set up the credentials of a
# unit matching the pattern, and what its instance sees of them.
cred_diag() {
	local unit pid server
	unit=$(systemctl list-units --type=service --all --plain --no-legend "$1" | awk 'NR==1{print $1}')
	echo "unit ${unit:-none}: $(systemctl show -p LoadCredential -p ActiveState -p Result "${unit:-none}" | tr '\n' ' ')"
	journalctl -q --no-pager -u "$1" -o cat | tail -8
	# What the gateway said about the server, before "failed recently".
	local server=${1#mcp-}
	server=${server%-\*}
	journalctl -q --no-pager -u mcp-gateway.service -o cat --since "@$since" |
		grep -F "server=$server " | grep -v 'failed recently' | head -8 | cut -c1-400
	pid=$(systemctl show -p MainPID --value "${unit:-none}")
	[ -n "$pid" ] && [ "$pid" != 0 ] && nsenter -t "$pid" -m ls -la /run/credentials/ 2>&1
	grep ' /run/credentials' /proc/self/mountinfo | head -5
	ls -la /run/credentials/ 2>&1 | head -10
	systemctl --version | head -1
}
check() { # check <description> <command...>
	local desc=$1
	shift
	if "$@"; then pass "$desc"; else fail "$desc"; fi
}
section() {
	printf '\n=== %s\n' "$*"
	current_section=$*
}
eventually() { # eventually <seconds> <command...>
	local deadline=$((SECONDS + $1))
	shift
	until "$@"; do
		[ "$SECONDS" -ge "$deadline" ] && return 1
		sleep 0.2
	done
}
die() {
	echo "FATAL: $*"
	exit 1
}

# --- helpers ---------------------------------------------------------------

# The AppArmor label of a process: "profile (mode)", or "unconfined".
label() { cat "/proc/$1/attr/apparmor/current" 2>/dev/null || cat "/proc/$1/attr/current" 2>/dev/null; }
# confined <pid> <profile>: the process runs in <profile>, enforcing.
confined() { [ -n "$1" ] && [ "$1" != 0 ] && [ "$(label "$1")" = "$2 (enforce)" ]; }
proc_user() { ps -o user= -p "$1" 2>/dev/null | tr -d ' '; }
mainpid() { systemctl show -p MainPID --value "$1" 2>/dev/null; }
# unit_pid <pattern> [user]: the main pid of a running unit matching
# <pattern>, of [user] if given.
unit_pid() {
	local unit pid
	for unit in $(systemctl list-units --type=service --state=running --plain --no-legend "$1" | awk '{print $1}'); do
		pid=$(mainpid "$unit")
		[ "$pid" != 0 ] || continue
		if [ -z "${2:-}" ] || [ "$(proc_user "$pid")" = "$2" ]; then
			echo "$pid"
			return
		fi
	done
}
pid_unit() { ps -o unit= -p "$1" 2>/dev/null | tr -d ' '; }
caps() { sed -n 's/^CapEff:[[:space:]]*//p' "/proc/$1/status" 2>/dev/null; }
no_new_privs() { grep -q '^NoNewPrivs:[[:space:]]*1' "/proc/$1/status"; }

# stool <user> <server> <tool> <args>: a tool call; sets $out and $rc (0
# success, 1 request error, 2 tool error).
stool() {
	out=$(runuser -u "$1" -- /usr/local/bin/mcpcall --server "$2" --method tools/call \
		--params "{\"name\":\"$3\",\"arguments\":$4}" 2>&1)
	rc=$?
	echo "  [$1 $2/$3] rc=$rc ${out:0:300}"
}
tool() { stool "$1" fs "$2" "$3"; }
succeeded_with() { [ "$rc" = 0 ] && grep -qF -- "$1" <<<"$out"; }
# A refusal by the gateway or the server, not a failure to reach it.
failed_without() { [ "$rc" != 0 ] && ! grep -qF -- "$1" <<<"$out" && ! grep -qE "dial unix|backend unavailable" <<<"$out"; }
tool_error_with() { [ "$rc" = 2 ] && grep -qiF -- "$1" <<<"$out"; }
# control <user> <method> <path> [body]: the control API as <user>.
control() {
	runuser -u "$1" -- curl -s --unix-socket /run/mcp-gateway/control.sock -X "$2" \
		${4:+--data-binary "$4"} "http://gw$3"
}
# stool_approved <user> <server> <tool> <args>: stool, approved (once) by
# <user> through the control API while it waits.
stool_approved() {
	local id res=/root/aatest/stool.out
	stool "$@" >"$res" &
	local pid=$!
	for _ in $(seq 30); do
		id=$(control "$1" GET /v1/approvals | jq -r '.[0].id // empty')
		[ -n "$id" ] && break
		sleep 1
	done
	echo "  approval: ${id:-none}"
	[ -n "$id" ] && control "$1" POST "/v1/approvals/$id" '{"decision":"approve","scope":"once"}' >/dev/null
	wait "$pid"
	cat "$res"
	out=$(cat "$res")
	rc=0
	grep -q ' rc=0 ' "$res" || rc=1
}
wait_socket() { eventually 60 test -S /run/mcp-gateway/mcp.sock; }
restart_gateway() {
	systemctl restart mcp-gateway.service
	wait_socket
}
# role_data <jq filter>: changes the role data (JSON, which is YAML too).
role_data() {
	jq "$1" /etc/mcp-gateway/policy/rbac/data.yaml >/root/aatest/data.json &&
		cat /root/aatest/data.json >/etc/mcp-gateway/policy/rbac/data.yaml
}

# The kernel's AppArmor records since the tests started: the kernel log
# (dmesg, the journal) and, with auditd, the audit log, where the kernel
# then sends them.
since= dmesg_from=0
denials_all() {
	local line ts
	dmesg 2>/dev/null | tail -n +"$((dmesg_from + 1))"
	[ -n "$since" ] || return 0
	journalctl -k -o cat --since "@$since" --no-pager 2>/dev/null
	if [ -r /var/log/audit/audit.log ]; then
		while IFS= read -r line; do
			ts=${line#*msg=audit(}
			ts=${ts%%.*}
			[[ $ts =~ ^[0-9]+$ ]] && [ "$ts" -ge "$since" ] && printf '%s\n' "$line"
		done < <(grep -h 'apparmor=' /var/log/audit/audit.log* 2>/dev/null)
	fi
}
denials() { denials_all | grep 'apparmor="DENIED"' | grep -E 'profile="mcp-'; }
# For the checks that run them in bash -c.
export -f denials denials_all
# The denials the tests provoke: a server's reads of the gateway's
# socket and state, of /run/credentials and of transient unit files
# (Isolation); exec's command before it has its rules, and in the bare
# child profile exec apparmor writes without -learn, its name lookups
# (Commands). (The kernel logs operation before profile, and profile
# before name.)
expected_denial='profile="mcp-server-generic".* name="/(run/mcp-gateway|var/lib/mcp-gateway|run/systemd/transient|run/credentials)/|operation="exec".*profile="mcp-server-exec".* name="/usr/bin/id"|profile="mcp-server-exec//id"'
# A denial, normalized: one line per distinct one.
distinct() { sed -E 's/^.*(apparmor="DENIED")/\1/; s/ (pid|fsuid|ouid|requested_mask|denied_mask|class)=[^ ]*//g; s/ comm="[^"]*"//' | sort | uniq -c | sort -rn; }
no_unexpected_denials() { ! denials | grep -vE "$expected_denial" | grep -q .; }

# --- tests -------------------------------------------------------------------

section "System"
grep PRETTY_NAME /etc/os-release
uname -r
in_container=
systemd-detect-virt -cq 2>/dev/null && in_container=1
echo "  ${in_container:+in a container: }$(systemd-detect-virt 2>/dev/null)"
# systemd mounts no securityfs in a container; the gateway reads the
# loaded profiles there.
mountpoint -q /sys/kernel/security || mount -t securityfs securityfs /sys/kernel/security
echo "  LSMs: $(cat /sys/kernel/security/lsm)"
check "the kernel has AppArmor enabled" grep -qx Y /sys/module/apparmor/parameters/enabled
check "AppArmor is in the LSM list" grep -qw apparmor /sys/kernel/security/lsm
check "Landlock is in the LSM list" grep -qw landlock /sys/kernel/security/lsm
check "SELinux is not enabled" bash -c '! grep -qw selinux /sys/kernel/security/lsm || [ "$(cat /sys/fs/selinux/enforce 2>/dev/null)" != 1 ]'

section "Install"
for p in mcp-gateway mcp-gateway-apparmor mcp-gateway-fs-server mcp-gateway-exec-server mcp-gateway-restarts-server \
	mcp-gateway-storage-server mcp-gateway-tools mcp-gateway-tests jq curl apparmor-parser; do
	rpm -q "$p" >/dev/null 2>&1 || die "package $p is not installed"
done
# SLE 15 has no package of OPA: a release binary.
command -v opa >/dev/null || die "opa is not installed (/usr/bin/opa, a release binary from openpolicyagent.org)"
echo "  $(rpm -q mcp-gateway mcp-gateway-tests | tr '\n' ' ')opa $(opa version 2>/dev/null | sed -n 's/^Version: //p')"
systemctl stop mcp-gateway.service mcp-opa.service 2>/dev/null || true
install -m 0755 "$dir/mcpcall" /usr/local/bin/mcpcall
install -D -m 0755 "$dir/privsrv" /usr/libexec/mcpgw-privtest
# Records and denials count from here.
since=$(date +%s)
dmesg_from=$(dmesg 2>/dev/null | wc -l)
export since dmesg_from
echo "  auditd: $(systemctl is-active auditd 2>/dev/null)"
check "/usr/libexec/mcp-gateway/mcp-landlock is installed" test -x /usr/libexec/mcp-gateway/mcp-landlock
echo "  $(/usr/libexec/mcp-gateway/mcp-landlock -version 2>&1)"
check "the kernel's Landlock has an ABI" bash -c '/usr/libexec/mcp-gateway/mcp-landlock -version | grep -qE "ABI [1-9]"'
# The package's %post loads its profiles where apparmor.service runs;
# loaded again here (a container has no apparmor.service).
for f in /etc/apparmor.d/mcp-*; do
	p=${f##*/}
	apparmor_parser -r -W "$f" 2>/root/aatest/parser.err || sed 's/^/  /' /root/aatest/parser.err
	check "profile $p is loaded, enforcing" grep -qx "$p (enforce)" /sys/kernel/security/apparmor/profiles
done
# What the administrator had configured (on a system used before), moved
# to /root/aatest/saved-etc: the tests' own definitions, commands,
# drop-ins and role data replace it, and another definition of the same
# command or server would keep a server from starting.
saved=
for d in exec.d servers.d gateway.d policy/rbac; do
	for f in /etc/mcp-gateway/$d/*; do
		[ -e "$f" ] || [ -L "$f" ] || continue
		mkdir -p "/root/aatest/saved-etc/$d" && mv "$f" "/root/aatest/saved-etc/$d/" && saved+=" $d/${f##*/}"
	done
done
# exec's local rules as the package ships them (a copy beside the tests):
# rules written on an earlier run, or by hand, would let commands run
# that the tests expect refused, or lack those of the shipped commands.
aa_local=/etc/apparmor.d/local/mcp-server-exec
if ! cmp -s "$aa_local" "$dir/apparmor-local-mcp-server-exec"; then
	mkdir -p /root/aatest/saved-etc && cp "$aa_local" /root/aatest/saved-etc/local-mcp-server-exec 2>/dev/null
	install -m 0644 "$dir/apparmor-local-mcp-server-exec" "$aa_local"
	saved+=" apparmor.d/local/mcp-server-exec (now as shipped)"
	# Loaded above with the old rules: again with the shipped ones.
	apparmor_parser -r -W /etc/apparmor.d/mcp-server-exec
fi
[ -n "$saved" ] && echo "  moved to /root/aatest/saved-etc:$saved"
if [[ $saved == *policy/rbac/data.* ]]; then
	skip "the package installs no role data in /etc (the system had role data before the tests)"
else
	check "the package installs no role data in /etc" bash -c '! ls /etc/mcp-gateway/policy/rbac/data.* >/dev/null 2>&1'
fi

section "Users and policy"
for u in alice bob; do
	id "$u" >/dev/null 2>&1 || useradd -m "$u"
	usermod -aG mcp-users "$u"
	runuser -u "$u" -- sh -c "umask 077; echo '$u secret' > /home/$u/secret.txt"
done
mkdir -p /etc/mcp-gateway/policy/rbac
cat >/etc/mcp-gateway/policy/rbac/data.yaml <<'EOF'
{
  "roles": {"tester": {"permissions": [
    {"server": "fs", "tool": "read_*"},
    {"server": "fs", "tool": "list_*"},
    {"server": "fs", "tool": "write_file", "args": {"path": "^${home}/"}},
    {"server": "fs", "tool": "delete_*", "effect": "deny"}
  ]},
  "commands": {"permissions": [{"server": "exec", "tool": "*"}]}},
  "bindings": {"users": {"alice": ["tester", "gateway-admin", "commands"], "bob": ["tester"]}, "groups": {}},
  "approvers": {"default": ["self"]}
}
EOF
install -m 0644 /usr/share/mcp-gateway/exec/examples.yaml /etc/mcp-gateway/exec.d/examples.yaml
# who has no rules in local/mcp-server-exec (section Commands).
cat >/etc/mcp-gateway/exec.d/aatest.yaml <<'CMDS'
version: 1
commands:
  who:
    description: The caller's identity
    argv: [/usr/bin/id]
    read_only: true
CMDS
check "mcp-server-exec --check accepts the commands" /usr/libexec/mcp-servers/mcp-server-exec --check
# Users approve their own requests over the control socket, without a
# terminal for polkit to ask their password in.
mkdir -p /etc/mcp-gateway/gateway.d
printf 'approvals:\n  self_needs_password: false\n' >/etc/mcp-gateway/gateway.d/10-aatest-no-own-password.yaml
check "the role data is valid" mcp-gateway --check-policy-data

section "Start"
systemctl enable --now mcp-gateway.service
check "the gateway's socket is up" wait_socket
gw_pid=$(mainpid mcp-gateway.service)
opa_pid=$(mainpid mcp-opa.service)
echo "  gateway: $(label "$gw_pid"); opa: $(label "$opa_pid")"
check "the gateway runs in profile mcp-gateway" confined "$gw_pid" mcp-gateway
check "OPA runs in profile mcp-opa" confined "$opa_pid" mcp-opa
check "the gateway runs as mcp-gateway" test "$(proc_user "$gw_pid")" = mcp-gateway
# Started at boot, perhaps before the profiles were loaded: restarted.
systemctl restart mcp-policy-render.service
renderer() { confined "$(mainpid mcp-policy-render.service)" mcp-policy-render; }
check "the renderer runs in profile mcp-policy-render" eventually 10 renderer
check "and renders the role data" eventually 10 grep -q tester /run/mcp-opa/rbac/data.yaml
check "mcp.sock belongs to group mcp-users" test "$(stat -c %G /run/mcp-gateway/mcp.sock)" = mcp-users
check "the gateway confines its servers with AppArmor" \
	eventually 10 bash -c 'journalctl -b -u mcp-gateway.service | grep -q "security_module=apparmor"'
check "the gateway does not miss its profiles" \
	bash -c '! journalctl -b -u mcp-gateway.service | grep -q "install mcp-gateway-apparmor"'
check "systemd saw the gateway ready (Type=notify)" systemctl is-active --quiet mcp-gateway.service

# Whether systemd gives this host's units credentials (LoadCredential=):
# the servers with credentials, those defined with url with a header and
# sign-ins need them. SP7 does; the CI's SP7 container on the runner
# does not, and its checks are skipped there, saying so.
creds_why=$(systemd-run --wait -q --pipe -p LoadCredential=probe:/etc/os-release \
	sh -c 'test -s "$CREDENTIALS_DIRECTORY/probe" && echo ok || ls -la "${CREDENTIALS_DIRECTORY:-/run/credentials}" 2>&1 | head -3' 2>&1)
creds_ok=
[ "$creds_why" = ok ] && creds_ok=1
if [ -n "$creds_ok" ]; then echo "  credentials of units: delivered"; else echo "  credentials of units: not delivered: $creds_why"; fi

section "polkit"
as_gateway_user_fails() { ! runuser -u mcp-gateway -- "$@" >/dev/null 2>&1; }
check "the gateway user may start instance units (mcp-<server>-<id>.service)" \
	runuser -u mcp-gateway -- systemd-run --quiet --wait --unit=mcp-aatest-0123456789abcdef.service /bin/true
# (Other transient units too: systemd 254 names no unit to polkit for
# a transient one, so 50-mcp-gateway-sle15.rules cannot tell them apart.
# Existing units it names, and the gateway may not stop them.)
for u in mcp-opa.service mcp-policy-render.service mcp-gateway.service; do
	check "... nor stop $u" as_gateway_user_fails systemctl --no-ask-password stop "$u"
done
check "mcp-opa.service still runs" systemctl is-active -q mcp-opa.service

section "Files"
tool alice read_file '{"path":"/home/alice/secret.txt"}'
check "alice reads her own file" succeeded_with "alice secret"
tool bob read_file '{"path":"/home/bob/secret.txt"}'
check "bob reads his own file" succeeded_with "bob secret"
tool alice read_file '{"path":"/home/bob/secret.txt"}'
check "alice cannot read bob's file" failed_without "bob secret"
a_pid=$(unit_pid 'mcp-fs-*' alice)
b_pid=$(unit_pid 'mcp-fs-*' bob)
echo "  alice: $(label "${a_pid:-1}"), caps $(caps "${a_pid:-1}"); bob: $(label "${b_pid:-1}")"
check "alice's instance runs as alice, in profile mcp-server-fs" confined "${a_pid:-}" mcp-server-fs
check "bob's instance runs as bob, in profile mcp-server-fs" confined "${b_pid:-}" mcp-server-fs
check "the instance has no capabilities" test "$(caps "${a_pid:-1}")" = 0000000000000000
check "the instance has no_new_privs" no_new_privs "${a_pid:-1}"
# Landlock: a file in bob's home that alice's account may read (world-
# readable) is still out of her instance's reach; AppArmor, which has no
# categories, does not tell the two instances apart.
chmod 755 /home/bob
runuser -u bob -- sh -c "echo 'bob public' > /home/bob/public.txt; chmod 644 /home/bob/public.txt"
check "alice's account can read bob's public file" runuser -u alice -- cat /home/bob/public.txt
tool alice read_file '{"path":"/home/bob/public.txt"}'
check "landlock: alice's fs instance cannot read bob's public file" failed_without "bob public"
check "landlock: the fs instance restricts itself" \
	bash -c 'journalctl -q --no-pager -u "mcp-fs-*" -o cat | grep -q "mcp-server-fs: serving /home/alice; Landlock ABI"'
ll_rules='{"write":["/home/alice"]}'
check "landlock: under the fs ruleset alice reads her own file" \
	runuser -u alice -- /usr/libexec/mcp-gateway/mcp-landlock -rules "$ll_rules" -- cat /home/alice/secret.txt
check "landlock: ... and the kernel refuses bob's public file" \
	bash -c "runuser -u alice -- /usr/libexec/mcp-gateway/mcp-landlock -rules '$ll_rules' -- cat /home/bob/public.txt 2>&1 | grep -q 'Permission denied'"
tool alice delete_file '{"path":"/home/alice/secret.txt"}'
check "delete is denied by policy" tool_error_with "denied by policy"
check "the file was not deleted" test -f /home/alice/secret.txt
tool alice write_file '{"path":"/home/alice/note.txt","content":"written by the agent"}'
check "alice writes a file in her home" test "$rc" = 0
check "the file belongs to alice" test "$(stat -c %U /home/alice/note.txt 2>/dev/null)" = alice
ln -sfn /etc /home/alice/etclink
tool alice read_text_file '{"path":"/home/alice/etclink/os-release"}'
check "a symbolic link out of the home directory is refused" tool_error_with "outside the allowed directories"
rm -f /home/alice/etclink
[ -n "$a_pid" ] && systemctl stop "$(pid_unit "$a_pid")"
new_read() { tool alice read_file '{"path":"/home/alice/note.txt"}' >/dev/null && succeeded_with "written by the agent"; }
check "a new instance of alice reads the file" eventually 30 new_read

section "Commands"
# exec: the server with no_new_privs, each command stacked on its child
# profile (Pix -> &mcp-server-exec//<command>, #557); a command without
# rules in local/mcp-server-exec does not run.
stool alice exec system_info '{}'
check "exec: system_info runs uname in its child profile" succeeded_with "Linux"
stool alice exec os_release '{}'
check "exec: os_release reads /etc/os-release through both profiles" succeeded_with "SUSE"
stool alice exec uptime '{}'
check "exec: uptime" succeeded_with "load average"
stool alice exec disk_usage '{}'
check "exec: disk_usage" succeeded_with "Filesystem"
stool alice exec package_version '{"package":"mcp-gateway"}'
# The runner's kernel refuses rpm's stacked transition (EPERM, with no
# record): checked on SP7's own kernel, reported in a container.
if [ -z "$in_container" ]; then
	check "exec: package_version (rpm in its child profile)" succeeded_with "mcp-gateway-$(rpm -q --qf '%{VERSION}' mcp-gateway)"
else
	skip "exec: package_version (rpm in its child profile; in a container, on another kernel: ${out:0:120})"
fi
on_fail bash -c 'denials_all | grep -E "rpm|nnp|no new privs" | tail -8; journalctl -q --no-pager -u "mcp-exec-*" -o cat | tail -5'
e_pid=$(unit_pid 'mcp-exec-*' alice)
echo "  exec: $(label "${e_pid:-1}")"
check "exec: alice's instance runs in profile mcp-server-exec" confined "${e_pid:-}" mcp-server-exec
check "exec: ... with no_new_privs" no_new_privs "${e_pid:-1}"
check "exec: no shipped command was refused its exec" \
	bash -c '! denials | grep "operation=\"exec\"" | grep "mcp-server-exec" | grep -qv "name=\"/usr/bin/id\""'
stool alice exec who '{}'
check "exec: who, without rules, does not run" bash -c '[ "$1" != 0 ] && ! grep -q "uid=" <<<"$2"' _ "$rc" "$out"
# Without auditd the kernel's records are printk's, rate-limited: a
# container on the CI runner may not see this one.
if [ -z "$in_container" ]; then
	check "exec: the kernel refused its exec" eventually 10 bash -c 'denials | grep "operation=\"exec\"" | grep -q "name=\"/usr/bin/id\""'
else
	skip "exec: the kernel's record of the refused exec (in a container without auditd, rate-limited)"
fi
mcp-gateway-admin doctor --no-start --server exec --json >/root/aatest/doctor-exec.json 2>/dev/null
check "doctor: warns about who, which has no rules" \
	jq -e '[.[] | select(.id == "exec-profiles")][0] | .status == "warn" and (.details[0] == "who (/usr/bin/id)")' /root/aatest/doctor-exec.json
mcp-gateway-admin exec apparmor >/root/aatest/execaa.txt 2>&1
check "exec apparmor prints who's rules" grep -q '/usr/bin/id Pix -> &mcp-server-exec//id,' /root/aatest/execaa.txt
check "exec apparmor -write writes them and reloads the profile" mcp-gateway-admin exec apparmor -write
check "a second run finds them up to date" bash -c 'mcp-gateway-admin exec apparmor | grep -q "up to date"'
mcp-gateway-admin doctor --no-start --server exec --json >/root/aatest/doctor-exec.json 2>/dev/null
check "doctor: every command has its rules" jq -e '[.[] | select(.id == "exec-profiles")][0].status == "ok"' /root/aatest/doctor-exec.json
# The running instance keeps the profile it started with: a new one.
[ -n "$e_pid" ] && systemctl stop "$(pid_unit "$e_pid")"
who_runs() { stool alice exec who '{}' >/dev/null && succeeded_with "uid="; }
check "exec: who runs under the written rules" eventually 30 who_runs
# -learn runs a shell command once in a temporary profile in complain
# mode and writes what it used.
cat >/etc/mcp-gateway/exec.d/learn.yaml <<'YAML'
version: 1
commands:
  load:
    description: The load average
    argv: [/usr/bin/sh, -c, "read l </proc/loadavg; echo load $l"]
    read_only: true
YAML
mcp-gateway-admin exec apparmor -learn -write >/root/aatest/learn.txt 2>&1
rc=$?
sed 's/^/  /' /root/aatest/learn.txt | head -20
check "exec apparmor -learn -write completes" test "$rc" = 0
check "its temporary profile is removed" bash -c '! grep -q "^mcp-exec-learn-" /sys/kernel/security/apparmor/profiles'
check "the shell command has its rules, stacked" \
	grep -q '/usr/bin/sh Pix -> &mcp-server-exec//sh,' /etc/apparmor.d/local/mcp-server-exec
stool bob exec system_info '{}'
check "exec: not for bob, who holds no role for it" failed_without "Linux"

section "gateway-admin"
stool alice gateway-admin doctor '{}'
check "gateway-admin: doctor" succeeded_with "configuration: "
check "gateway-admin: doctor reads the configuration" bash -c '! grep -q "configuration: open .*permission denied" <<<"$1"' _ "$out"
stool alice gateway-admin check_config '{}'
check "gateway-admin: check_config" succeeded_with "role data: /etc/mcp-gateway/policy/rbac/data.yaml valid"
stool_approved alice gateway-admin explain_decision '{"user":"bob","server":"fs","name":"delete_file"}'
check "gateway-admin: explain_decision runs OPA on the policy files" succeeded_with "bob tools.call fs/delete_file: deny"
adm_pid=$(unit_pid 'mcp-gateway-admin-*' root)
echo "  gateway-admin: $(label "${adm_pid:-1}"), caps $(caps "${adm_pid:-1}")"
check "gateway-admin: an instance runs as root, in profile mcp-server-admin" confined "${adm_pid:-}" mcp-server-admin
check "gateway-admin: ... without capabilities" test "$(caps "${adm_pid:-1}")" = 0000000000000000
check "gateway-admin: the kernel refused it nothing" bash -c '! denials | grep -q "profile=\"mcp-server-admin\""'
stool bob gateway-admin doctor '{}'
check "gateway-admin: not for bob, who holds no role for it" failed_without "configuration: "

section "Isolation"
# A server of no profile of its own (mcp-server-generic) with a
# credential: the test server, whose read_file reads what its instance
# may. AppArmor keeps it from the gateway's socket and state and from
# other units' files; Landlock, which has no per-user categories either,
# from the trees its ruleset does not name (isoltree). (Without Landlock
# here: the kernel asks it first, and AppArmor would not see, nor log,
# the reads it refuses.)
echo s3cr3t | install -m 0600 /dev/stdin /etc/mcp-gateway/credentials/probe
cat >/etc/mcp-gateway/servers.d/isol.yaml <<'END'
name: isol
command: ["/usr/libexec/mcpgw-privtest"]
credentials: [probe]
END
mkdir -p /opt/aatest/a /opt/aatest/b
echo 'tree a' >/opt/aatest/a/f.txt
echo 'tree b' >/opt/aatest/b/f.txt
chmod -R a+rX /opt/aatest
cat >/etc/mcp-gateway/servers.d/isoltree.yaml <<'END'
name: isoltree
command: ["/usr/libexec/mcpgw-privtest"]
landlock:
  read: ["/opt/aatest/a"]
END
role_data '.roles.tester.permissions += [{"server": "isol", "tool": "*"}, {"server": "isoltree", "tool": "read_file"}]'
check "the gateway accepts the definitions" mcp-gateway --check --policy-data=
systemctl reload mcp-gateway.service
isol_up() { stool alice isol read_credential '{"name":"probe"}' >/dev/null && succeeded_with "credential: s3cr3t"; }
isol_started() { stool alice isol list_credentials '{}' >/dev/null && [ "$rc" != 1 ]; }
if [ -n "$creds_ok" ]; then
	check "a server reads its secret from \$CREDENTIALS_DIRECTORY" eventually 40 isol_up
else
	skip "a server reads its secret from \$CREDENTIALS_DIRECTORY (systemd gives this host's units no credentials)"
	eventually 40 isol_started
fi
on_fail stool alice isol read_credential '{"name":"probe"}'
on_fail cred_diag 'mcp-isol-*'
i_pid=$(unit_pid 'mcp-isol-*' alice)
echo "  isol: $(label "${i_pid:-1}")"
check "the instance runs in profile mcp-server-generic" confined "${i_pid:-}" mcp-server-generic
check "... as alice, with no_new_privs" bash -c '[ "$(ps -o user= -p "$1" | tr -d " ")" = alice ] && grep -q "^NoNewPrivs:[[:space:]]*1" "/proc/$1/status"' _ "${i_pid:-1}"
# /run/credentials itself is not in the profile: no listing of the
# other units' credentials at all.
stool alice isol list_credentials '{}'
check "it cannot list other units' credentials" bash -c '[ "$1" != 0 ] || ! grep -qE "units: [^ ]+ [^ ]" <<<"$2"' _ "$rc" "$out"
transient=$(ls /run/systemd/transient/mcp-*.service 2>/dev/null | head -1)
stool alice isol read_file "{\"path\":\"${transient:-/run/systemd/transient/none}\"}"
check "it cannot read transient unit files" bash -c '[ "$1" != 0 ] || [ -z "$2" ]' _ "$rc" "$transient"
stool alice isol read_file '{"path":"/run/mcp-gateway/mcp.sock"}'
check "the gateway's socket is refused (AppArmor)" tool_error_with "permission denied"
stool alice isol read_file '{"path":"/var/lib/mcp-gateway"}'
check "the gateway's state is refused (AppArmor)" tool_error_with "permission denied"
# (Without auditd, printk's records are rate-limited: not in a container.)
if [ -z "$in_container" ]; then
	check "the kernel logs the denial" eventually 10 bash -c 'denials | grep "profile=\"mcp-server-generic\"" | grep -q "name=\"/run/mcp-gateway/mcp.sock\""'
else
	skip "the kernel's record of the denial (in a container without auditd, rate-limited)"
fi
# A connection to the socket, which alice (group mcp-users) may make
# without a profile.
sock() { systemd-run --wait --pipe -q -p User=alice "$@" /usr/bin/curl -s -m 5 -o /dev/null --unix-socket /run/mcp-gateway/mcp.sock http://gateway/; echo $?; }
check "without a profile alice connects to the gateway's socket" test "$(sock)" != 7
# In a server's profile she gets nothing from it: a kernel with AppArmor's
# af_unix mediation refuses the connect (curl: 7); SP7's does not, and
# the gateway closes the connection at once (curl: 52, an empty reply,
# or 56, reset before it sent its request), logging it (#601).
sock_since=$(date +%s)
sock_rc=$(sock -p AppArmorProfile=mcp-server-generic)
echo "  curl in mcp-server-generic: exit $sock_rc"
check "in profile mcp-server-generic she gets no answer" bash -c '[ "$1" = 7 ] || [ "$1" = 52 ] || [ "$1" = 56 ]' _ "$sock_rc"
if [ "$sock_rc" != 7 ]; then
	refused_logged() { journalctl -u mcp-gateway.service --since "@$sock_since" -o cat | grep 'local client refused' | grep -q 'mcp-server-generic'; }
	check "the gateway refused her connection, and logged it (no af_unix mediation)" eventually 10 refused_logged
fi
stool alice isoltree read_file '{"path":"/opt/aatest/a/f.txt"}'
check "landlock: an instance reads the tree its ruleset names" succeeded_with "tree a"
stool alice isoltree read_file '{"path":"/opt/aatest/b/f.txt"}'
check "landlock: ... not another tree its profile allows, world-readable" bash -c '[ "$1" != 0 ] && ! grep -q "tree b" <<<"$2"' _ "$rc" "$out"
check "landlock: alice's account reads that tree" runuser -u alice -- cat /opt/aatest/b/f.txt
check "landlock: the instance started through mcp-landlock" \
	bash -c "journalctl -q --no-pager -u 'mcp-isoltree-*' -o cat | grep -q 'mcp-landlock: Landlock ABI'"
rm -f /etc/mcp-gateway/servers.d/isol.yaml /etc/mcp-gateway/servers.d/isoltree.yaml

section "Pending restarts"
pr_lib=/usr/lib64/aatest-restarts
mkdir -p "$pr_lib"
pr_src=$(ls /usr/lib64/libz.so.1 /lib64/libz.so.1 2>/dev/null | head -1)
cp "$pr_src" "$pr_lib/libaatest-a.so.1"
cp "$pr_src" "$pr_lib/libaatest-b.so.1"
for x in a b; do
	systemd-run --quiet --unit="aatest-restart-$x" -E "LD_PRELOAD=$pr_lib/libaatest-$x.so.1" /usr/bin/sleep infinity
done
pr_a=$(mainpid aatest-restart-a.service)
pr_b=$(mainpid aatest-restart-b.service)
pr_loaded() { grep -q "$pr_lib/libaatest-a.so.1" "/proc/$pr_a/maps" && grep -q "$pr_lib/libaatest-b.so.1" "/proc/$pr_b/maps"; }
check "pending restarts: the test services use their libraries" eventually 20 pr_loaded
cp "$pr_src" "$pr_lib/.libaatest-a.new" && mv -f "$pr_lib/.libaatest-a.new" "$pr_lib/libaatest-a.so.1"
ln -sf /usr/share/mcp-gateway/profiles/restarts.yaml /etc/mcp-gateway/servers.d/restarts.yaml
role_data '.bindings.users.alice += ["restarts-reader"]'
check "pending restarts: the definition and the role are accepted" mcp-gateway --check
systemctl reload mcp-gateway.service
pr_listed() { stool alice restarts pending_restarts '{}' >/dev/null && succeeded_with "aatest-restart-a.service"; }
check "pending restarts: the service using the replaced library is listed" eventually 40 pr_listed
check "pending restarts: ... not the one whose library is unchanged" bash -c '! grep -qF "aatest-restart-b.service" <<<"$1"' _ "$out"
check "pending restarts: the running kernel is reported" succeeded_with "Running kernel: $(uname -r)"
check "pending restarts: every process's map is read" bash -c '! grep -qF "could not be read" <<<"$1"' _ "$out"
r_pid=$(unit_pid 'mcp-restarts-*')
echo "  restarts: $(label "${r_pid:-1}") user $(proc_user "${r_pid:-1}") caps $(caps "${r_pid:-1}")"
check "pending restarts: the instance runs in profile mcp-server-restarts" confined "${r_pid:-}" mcp-server-restarts
check "pending restarts: ... as a throwaway account, not root" bash -c '[ -n "$1" ] && [ "$(ps -o user= -p "$1" | tr -d " ")" != root ]' _ "${r_pid:-}"
check "pending restarts: ... with CAP_SYS_PTRACE only" test "$(caps "${r_pid:-1}")" = 0000000000080000
check "pending restarts: the kernel refused it nothing" bash -c '! denials | grep -q "profile=\"mcp-server-restarts\""'
stool bob restarts pending_restarts '{}'
check "pending restarts: not for bob, who holds no role for it" failed_without "Running kernel"
rm -f /etc/mcp-gateway/servers.d/restarts.yaml
systemctl stop aatest-restart-a.service aatest-restart-b.service
rm -rf "$pr_lib"

section "Storage health"
ln -sf /usr/share/mcp-gateway/profiles/storage.yaml /etc/mcp-gateway/servers.d/storage.yaml
role_data '.bindings.users.alice += ["storage-reader"]'
check "storage: the definition and the role are accepted" mcp-gateway --check
systemctl reload mcp-gateway.service
st_text() { jq -r '.content[0].text // empty' <<<"$out" 2>/dev/null; }
st_listed() { stool alice storage storage_devices '{}' >/dev/null && [ "$rc" = 0 ]; }
check "storage: storage_devices answers" eventually 40 st_listed
st_devices=$(st_text)
grep -v '^loop' <<<"$st_devices" | head -10 | sed 's/^/  /'
s_pid=$(unit_pid 'mcp-storage-*')
s_unit=$(pid_unit "${s_pid:-1}")
echo "  storage: $(label "${s_pid:-1}") user $(proc_user "${s_pid:-1}") caps $(caps "${s_pid:-1}")"
check "storage: the instance runs in profile mcp-server-storage" confined "${s_pid:-}" mcp-server-storage
check "storage: ... as a throwaway account, not root" bash -c '[ -n "$1" ] && [ "$(ps -o user= -p "$1" | tr -d " ")" != root ]' _ "${s_pid:-}"
# CAP_DAC_READ_SEARCH (2), CAP_SYS_RAWIO (17), CAP_SYS_ADMIN (21).
check "storage: ... with its three capabilities only" test "$(caps "${s_pid:-1}")" = 0000000000220004
check "storage: ... and read-only access to the named devices only" bash -c 'grep -qx "DevicePolicy=closed" <<<"$1" && grep -q "block-sd r" <<<"$1" && grep -q "block-blkext r" <<<"$1"' _ \
	"$(systemctl show -p DevicePolicy -p DeviceAllow "${s_unit:-none}")"
st_dev=$(sed -nE 's/^((nvme[0-9]+n[0-9]+)|(sd[a-z]+)): .*/\1/p' <<<"$st_devices" | head -1)
if [ -n "$st_dev" ] && [ -z "$in_container" ]; then
	stool alice storage device_health "{\"device\":\"$st_dev\"}"
	check "storage: device_health reads $st_dev" succeeded_with "$st_dev ("
else
	skip "storage: device_health (no NVMe namespace or SCSI disk${in_container:+; in a container})"
fi
st_refused() {
	stool alice storage device_health "{\"device\":\"$1\"}"
	grep -q '"isError":true' <<<"$out" && grep -qF -- "$2" <<<"$out"
}
check "storage: device_health refuses a device that is not there" st_refused nvme9n9 "not on this host"
check "storage: device_health refuses a path" st_refused /dev/sda "not an NVMe namespace"
if findmnt -n -t btrfs / >/dev/null; then
	stool alice storage btrfs_device_stats '{}'
	check "storage: btrfs_device_stats reports the root file system" bash -c 'grep -qE "^/ devid [0-9]+ " <<<"$1"' _ "$(st_text)"
	stool alice storage btrfs_scrub_status '{}'
	check "storage: btrfs_scrub_status answers" test "$rc" = 0
else
	skip "storage: btrfs (the root file system is not btrfs)"
fi
check "storage: the kernel refused it nothing" bash -c '! denials | grep -q "profile=\"mcp-server-storage\""'
stool bob storage storage_devices '{}'
st_first=$(grep -v '^loop' <<<"$st_devices" | head -1 | cut -d: -f1)
check "storage: not for bob, who holds no role for it" failed_without "${st_first:-(no device)}:"
rm -f /etc/mcp-gateway/servers.d/storage.yaml
systemctl reload mcp-gateway.service

section "systemd"
# The setup mcp-gateway-profile-systemd with systemd-mcp: the journal
# (mcp-sysmgmt in systemd-journal), units (polkit's rule for it), in its
# profile.
if rpm -q mcp-gateway-profile-systemd >/dev/null 2>&1 && [ -x /usr/bin/systemd-mcp ]; then
	check "the setup created mcp-sysmgmt in systemd-journal" bash -c 'id -nG mcp-sysmgmt | grep -qw systemd-journal'
	cat >/etc/systemd/system/aatest.service <<'END'
[Unit]
Description=mcp-gateway AppArmor test unit
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/true
END
	systemctl daemon-reload
	role_data '.bindings.users.alice += ["systemd-operator"]'
	systemctl reload mcp-gateway.service
	sd_log() { stool alice systemd list_log '{"unit":["mcp-gateway.service"],"exact_unit":true,"count":50,"pattern":"configuration valid"}' >/dev/null && succeeded_with "configuration valid"; }
	check "systemd: list_log reads the system journal" eventually 40 sd_log
	sd_pid=$(unit_pid 'mcp-systemd-*')
	echo "  systemd: $(label "${sd_pid:-1}") user $(proc_user "${sd_pid:-1}")"
	check "systemd: the instance runs in profile mcp-server-systemd" confined "${sd_pid:-}" mcp-server-systemd
	check "systemd: ... as mcp-sysmgmt" test "$(proc_user "${sd_pid:-1}")" = mcp-sysmgmt
	stool_approved alice systemd change_unit_state '{"name":"aatest.service","action":"start","timeout":30}'
	check "systemd: change_unit_state after an approval (polkit)" test "$rc" = 0
	check "systemd: the unit was started" eventually 10 systemctl is-active --quiet aatest.service
	stool alice systemd list_loaded_units '{"state":"active","patterns":["aatest*"]}'
	check "systemd: list_loaded_units" succeeded_with "aatest.service"
	check "systemd: the kernel refused it nothing" bash -c '! denials | grep -q "profile=\"mcp-server-systemd\""'
	systemctl stop aatest.service
else
	skip "systemd (mcp-gateway-profile-systemd or systemd-mcp not installed)"
fi

if [ -z "$creds_ok" ]; then
	section "MCP server over HTTP"
	skip "servers defined with url, their ports and proxies, and a sign-in (systemd gives this host's units no credentials, which they need)"
else
section "MCP server over HTTP"
# A server defined with url: each instance is mcp-http-connector in
# profile mcp-server-http, which reaches only the server's address and
# sends the credential as a header. On a host with AppArmor the gateway
# allows ports 80 and 443 and those of servers.http_ports.
/usr/libexec/mcpgw-privtest -http 127.0.0.1:8008 &
http_pid=$!
echo aatest-token | install -m 0600 /dev/stdin /etc/mcp-gateway/credentials/httptoken
role_data '.roles.tester.permissions += [{"server": "httpecho", "tool": "whoami"}]'
cat >/etc/mcp-gateway/servers.d/httpecho.yaml <<'END'
name: httpecho
url: http://127.0.0.1:8008/mcp
credentials: [httptoken]
headers:
  Authorization: "Bearer ${CREDENTIAL:httptoken}"
END
mcp-gateway --check --policy-data= >/root/aatest/port-check.txt 2>&1
check "port 8008 is refused" grep -q 'server httpecho: url: port 8008 is not allowed on this host' /root/aatest/port-check.txt
printf 'servers:\n  http_ports: [8008, 8444]\n' >/etc/mcp-gateway/gateway.d/20-aatest-ports.yaml
check "... until servers.http_ports lists it" mcp-gateway --check --policy-data=
restart_gateway
http_works() { stool alice httpecho whoami '{}' >/dev/null && grep -qF "authorization: Bearer aatest-token" <<<"$out"; }
check "a call reaches the server over HTTP, with the credential as a header" eventually 40 http_works
on_fail cred_diag 'mcp-httpecho-*'
h_pid=$(unit_pid 'mcp-httpecho-*')
h_unit=$(pid_unit "${h_pid:-1}")
echo "  ${h_unit:-no unit}: $(label "${h_pid:-1}")"
systemctl show -p IPAddressAllow -p IPAddressDeny "${h_unit:-none}" 2>/dev/null | sed 's/^/  /'
check "the instance runs in profile mcp-server-http" confined "${h_pid:-}" mcp-server-http
check "the instance may reach the server's address" bash -c "systemctl show -p IPAddressAllow --value '${h_unit:-none}' | grep -q 127.0.0.1"
check "the instance may reach no other address" bash -c "systemctl show -p IPAddressDeny --value '${h_unit:-none}' | grep -qE 'any|0\.0\.0\.0/0'"
check "the credential is not on the instance's command line" bash -c '! tr "\0" " " <"/proc/$1/cmdline" | grep -q aatest-token' _ "${h_pid:-1}"
check "landlock: the connector restricts itself" \
	bash -c "journalctl -q --no-pager -u '${h_unit:-none}' -o cat | grep -q 'msg=restricted landlock=\"Landlock ABI'"
check "the kernel refused the connector nothing" bash -c '! denials | grep -q "profile=\"mcp-server-http\""'
rm -f /etc/mcp-gateway/servers.d/httpecho.yaml
kill "$http_pid" 2>/dev/null
wait "$http_pid" 2>/dev/null

section "MCP server over HTTPS through a proxy"
# The connector tunnels through the proxy (127.0.0.2, a proxy port)
# to the server (mcp.vmtest, 127.0.0.3:8444, a port of servers.http_ports),
# verifies its certificate and may reach the proxy's address only. A
# proxy on another port is refused.
grep -q 'mcp\.vmtest' /etc/hosts || echo '127.0.0.3 mcp.vmtest' >>/etc/hosts
# A certificate of an earlier run would be trusted in place of the one the
# server makes now.
rm -f /root/aatest/server.pem /root/aatest/proxy.log
/usr/libexec/mcpgw-privtest -https 127.0.0.3:8444 /root/aatest/server.pem &
https_pid=$!
# A proxy port nothing listens on yet: a host's own proxy (squid on
# 3128) would answer in the test proxy's place.
pport=
for p in 3128 3401 4827 8080 8118 8123 10001 10002 10003; do
	if ! ss -Hltn "sport = :$p" | grep -q .; then
		pport=$p
		break
	fi
done
echo "  proxy port: ${pport:-none free}"
/usr/libexec/mcpgw-privtest -proxy "127.0.0.2:${pport:-3128}" 2>/root/aatest/proxy.log &
proxy_pid=$!
eventually 10 test -s /root/aatest/server.pem
listening() { curl -sk -m 2 -o /dev/null "$1"; [ $? != 7 ]; }
check "the test server and proxy listen" eventually 10 bash -c "$(declare -f listening); listening https://127.0.0.3:8444/ && listening http://127.0.0.2:${pport:-3128}/"
# Theirs, not another program's on the same port: they are still running.
check "... the test's own (they did not fail to bind)" kill -0 "$https_pid" "$proxy_pid"
install -m 0644 /root/aatest/server.pem /etc/pki/trust/anchors/mcp-aatest.pem && update-ca-certificates
# The credential the test proxy takes (privsrv -proxy).
printf %s vmtest:proxypass | base64 | install -m 0600 /dev/stdin /etc/mcp-gateway/credentials/proxyauth
role_data '.roles.tester.permissions += [{"server": "httpsproxied", "tool": "whoami"}]'
proxied() { # proxied <proxy port>
	cat >/etc/mcp-gateway/servers.d/httpsproxied.yaml <<END
name: httpsproxied
url: https://mcp.vmtest:8444/mcp
proxy: http://127.0.0.2:$1
credentials: [httptoken, proxyauth]
headers:
  Authorization: "Bearer \${CREDENTIAL:httptoken}"
proxy_headers:
  Proxy-Authorization: "Basic \${CREDENTIAL:proxyauth}"
END
}
proxied 9999
mcp-gateway --check --policy-data= >/root/aatest/port-check.txt 2>&1
check "a proxy on port 9999 is refused" grep -q 'server httpsproxied: proxy: port 9999 is not allowed on this host' /root/aatest/port-check.txt
proxied "${pport:-3128}"
check "a proxy on port ${pport:-3128} (a proxy port) is accepted" mcp-gateway --check --policy-data=
rm -f /etc/mcp-gateway/gateway.d/20-aatest-ports.yaml
mcp-gateway --check --policy-data= >/root/aatest/port-check.txt 2>&1
check "the server's port 8444 is refused without servers.http_ports" grep -q 'server httpsproxied: url: port 8444 is not allowed on this host' /root/aatest/port-check.txt
printf 'servers:\n  http_ports: [8444]\n' >/etc/mcp-gateway/gateway.d/20-aatest-ports.yaml
restart_gateway
proxy_works() { stool alice httpsproxied whoami '{}' >/dev/null && grep -qF "authorization: Bearer aatest-token; proxy-authorization: (none)" <<<"$out"; }
check "a call reaches the server through the proxy, over TLS" eventually 40 proxy_works
on_fail bash -c 'echo "call: ${1:0:600}"; echo "proxy log:"; tail -5 /root/aatest/proxy.log' _ "$out"
on_fail cred_diag 'mcp-httpsproxied-*'
check "the connector tunnelled through the proxy" grep -qF "CONNECT mcp.vmtest:8444" /root/aatest/proxy.log
p_pid=$(unit_pid 'mcp-httpsproxied-*')
p_allow=$(systemctl show -p IPAddressAllow --value "$(pid_unit "${p_pid:-1}")" 2>/dev/null)
echo "  $(label "${p_pid:-1}"); IPAddressAllow=$p_allow"
check "the instance runs in profile mcp-server-http" confined "${p_pid:-}" mcp-server-http
check "the instance may reach the proxy's address" grep -qF 127.0.0.2 <<<"$p_allow"
check "the instance may not reach the server's address" bash -c '! grep -qF 127.0.0.3 <<<"$1"' _ "$p_allow"
rm -f /etc/mcp-gateway/servers.d/httpsproxied.yaml /etc/mcp-gateway/credentials/httptoken \
	/etc/mcp-gateway/credentials/proxyauth /etc/pki/trust/anchors/mcp-aatest.pem
update-ca-certificates
kill "$https_pid" "$proxy_pid" 2>/dev/null
wait "$https_pid" "$proxy_pid" 2>/dev/null

section "Signing in to a server for each user"
# A server with sign_in: alice signs in at its authorization server
# (auth.vmtest, 127.0.0.4:443; the fake signs in the account its login
# parameter names at once), sent back to the gateway's callback on its
# HTTPS listener; the gateway keeps the tokens, the instance gets the
# access token, and the helper's requests run in profile mcp-server-oauth.
if command -v openssl >/dev/null; then
	si_since=$(date +%s)
	grep -q 'auth\.vmtest' /etc/hosts || echo '127.0.0.4 auth.vmtest' >>/etc/hosts
	rm -f /root/aatest/auth.pem
	/usr/libexec/mcpgw-privtest -oauth 127.0.0.4:443 /root/aatest/auth.pem &
	oauth_pid=$!
	eventually 10 test -s /root/aatest/auth.pem
	install -m 0644 /root/aatest/auth.pem /etc/pki/trust/anchors/mcp-aatest-auth.pem && update-ca-certificates
	install -d -m 0750 -g mcp-gateway /etc/mcp-gateway/tls
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=gw.vmtest \
		-addext subjectAltName=DNS:gw.vmtest -keyout /etc/mcp-gateway/tls/key.pem -out /etc/mcp-gateway/tls/cert.pem 2>/dev/null
	chgrp mcp-gateway /etc/mcp-gateway/tls/key.pem && chmod 0640 /etc/mcp-gateway/tls/key.pem
	{
		printf 'http:\n  listen: 127.0.0.1:9443\n  cert_file: /etc/mcp-gateway/tls/cert.pem\n  key_file: /etc/mcp-gateway/tls/key.pem\n'
		printf '  issuer: https://idp.vmtest\n  audience: https://gw.vmtest:9443/mcp\n'
	} >/etc/mcp-gateway/gateway.d/30-aatest-listener.yaml
	role_data '.roles.tester.permissions += [{"server": "tickets", "tool": "whoami"}]'
	cat >/etc/mcp-gateway/servers.d/tickets.yaml <<'END'
name: tickets
url: https://auth.vmtest/mcp
sign_in: {}
END
	check "the gateway accepts a definition with sign_in" mcp-gateway --check --policy-data=
	restart_gateway
	tickets() { runuser -u alice -- /usr/local/bin/mcpcall --server tickets --method "$1" --params "$2" 2>&1; }
	si_offers() { out=$(tickets tools/list '{}') && grep -q '"sign_in"' <<<"$out" && ! grep -q '"whoami"' <<<"$out"; }
	check "before signing in, the server offers only sign_in" eventually 30 si_offers
	tickets tools/call '{"name":"whoami","arguments":{}}' >/root/aatest/si-call.out
	start=$(grep -o 'https://gw\.vmtest:9443/oauth/start/[A-Za-z0-9_-]*' /root/aatest/si-call.out | head -1)
	check "the call answers at once with a sign-in link to the gateway" test -n "$start"
on_fail head -c 800 /root/aatest/si-call.out
on_fail cred_diag 'mcp-tickets-*'
	link=$(control alice GET /v1/sign-ins | jq -r '.pending[0].url // empty')
	auth=$(curl -s --noproxy '*' -o /dev/null -w '%{redirect_url}' --cacert /etc/mcp-gateway/tls/cert.pem \
		--resolve gw.vmtest:9443:127.0.0.1 "$start")
	check "the link leads to the authorization server" test -n "$auth" -a "$auth" = "$link"
	back=$(curl -s --noproxy '*' -o /dev/null -w '%{redirect_url}' "$auth&login=alice")
	cb=$(curl -s --noproxy '*' -o /root/aatest/si-callback.html -w '%{http_code}' --cacert /etc/mcp-gateway/tls/cert.pem \
		--resolve gw.vmtest:9443:127.0.0.1 "$back")
	check "the callback signs alice in" bash -c '[ "$1" = 200 ] && grep -q "signed in to tickets for alice" /root/aatest/si-callback.html' _ "$cb"
	tickets tools/call '{"name":"whoami","arguments":{}}' >/root/aatest/si-call.out
	check "the next call works, as alice's account at the server" grep -qF "signed in as alice" /root/aatest/si-call.out
	check "the sign-in's requests ran in helper units" bash -c "journalctl --since @$si_since -o short | grep -q 'mcp-tickets-sign-in-'"
	check "the token store holds no token in the clear" bash -c "! grep -qE 'access_token|refresh_token' /var/lib/mcp-gateway/tokens/tokens.json"
	t_pid=$(unit_pid 'mcp-tickets-*')
	echo "  tickets: $(label "${t_pid:-1}")"
	check "the instance runs in profile mcp-server-http" confined "${t_pid:-}" mcp-server-http
	check "the kernel refused the helper nothing" bash -c '! denials | grep -q "profile=\"mcp-server-oauth\""'
	si_out=$(control alice DELETE /v1/sign-ins/tickets)
	check "alice signs out" grep -q '"signed_out":1' <<<"$si_out"
	rm -f /etc/mcp-gateway/servers.d/tickets.yaml /etc/mcp-gateway/gateway.d/30-aatest-listener.yaml /etc/pki/trust/anchors/mcp-aatest-auth.pem
	update-ca-certificates
	restart_gateway
	kill "$oauth_pid" 2>/dev/null
	wait "$oauth_pid" 2>/dev/null
else
	skip "signing in (openssl not installed)"
fi
fi

section "Profiling a new server"
# A copy of the file server under another name, which has no profile of
# its own. The run uses a temporary profile in complain mode, removes it,
# and drafts a profile and a definition; with them, installed, the server
# runs enforcing without denials (--verify). What the draft holds depends
# on the kernel's records reaching the journal or the audit log, which
# in a container they may not.
install -m 0755 /usr/libexec/mcp-servers/mcp-server-fs /usr/libexec/mcpgw-fsprof
mkdir -p /srv/fsprof && echo hello >/srv/fsprof/hello.txt
cat >/etc/mcp-gateway/servers.d/fsprof.yaml <<'YAML'
name: fsprof
command: ["/usr/libexec/mcpgw-fsprof", "--root", "/srv/fsprof"]
run_as: dynamic
YAML
rm -rf /root/aatest/fsprof
# Real arguments: the sample ones (/) are outside its root, refused
# before it reads anything.
cat >/root/aatest/fsprof-calls.json <<'JSON'
{"read_text_file": {"path": "/srv/fsprof/hello.txt"}, "list_directory": {"path": "/srv/fsprof"}}
JSON
mcp-gateway-admin profile --server fsprof --out /root/aatest/fsprof --calls /root/aatest/fsprof-calls.json >/root/aatest/fsprof.txt 2>&1
rc=$?
sed 's/^/  /' /root/aatest/fsprof.txt | head -40
check "profile: the run completes" test "$rc" = 0
check "profile: it ran in a temporary profile in complain mode" \
	grep -q 'AppArmor mcp-server-fsprof, new profile, complain mode (profiling, in mcp-server-prof-fsprof)' /root/aatest/fsprof.txt
check "profile: the temporary profile is removed" bash -c '! grep -q "^mcp-server-prof-fsprof " /sys/kernel/security/apparmor/profiles'
check "profile: the drafted profile compiles" \
	apparmor_parser --quiet --skip-kernel-load --skip-cache /root/aatest/fsprof/mcp-server-fsprof
check "profile: the drafted definition names it" grep -q 'apparmor: mcp-server-fsprof' /root/aatest/fsprof/fsprof.yaml
if [ -z "$in_container" ]; then
	check "profile: the draft has the server's reads" grep -q '/srv/fsprof' /root/aatest/fsprof/mcp-server-fsprof
	install -m 0644 /root/aatest/fsprof/mcp-server-fsprof /etc/apparmor.d/ && apparmor_parser -r /etc/apparmor.d/mcp-server-fsprof
	cp /root/aatest/fsprof/fsprof.yaml /etc/mcp-gateway/servers.d/fsprof.yaml
	check "profile: the drafted definition is valid" mcp-gateway --check --policy-data=
	restart_gateway
	mcp-gateway-admin profile --server fsprof --verify >/root/aatest/fsprof-verify.txt 2>&1
	rc=$?
	sed 's/^/  /' /root/aatest/fsprof-verify.txt | head -30
	check "profile: with the drafted profile the server runs enforcing without denials" \
		bash -c '[ "$1" = 0 ] && grep -A1 "^AppArmor denials" /root/aatest/fsprof-verify.txt | grep -q "^  none"' _ "$rc"
	# The drafted profile is the tests' own: its denials do not count.
	expected_denial="$expected_denial|profile=\"mcp-server-fsprof\""
else
	skip "profile: the draft's rules and --verify (in a container, the kernel's records may not reach it)"
fi
rm -f /etc/mcp-gateway/servers.d/fsprof.yaml

section "Self-check"
mcp-gateway-admin doctor --json >/root/aatest/doctor.json 2>/root/aatest/doctor.err
jq -r '.[] | "  \(.status) \(.id) \(.subject // "") \(.summary // "" | .[0:120])"' /root/aatest/doctor.json | grep -v '^  ok ' | head -30
status_of() { jq -r --arg id "$1" '[.[] | select(.id == $id and (.subject // "") == "") | .status] | join(",")' /root/aatest/doctor.json; }
check "doctor: the profiles are loaded and enforcing" test "$(status_of apparmor-profiles)" = ok
check "doctor: no SELinux checks" jq -e '[.[] | select(.id | startswith("selinux"))] | length == 0' /root/aatest/doctor.json
# (Its denials since boot include earlier runs': the section below counts
# this run's.)
check "doctor: nothing fails (but AppArmor denials)" jq -e '[.[] | select(.status == "fail" and .id != "apparmor-denials")] | length == 0' /root/aatest/doctor.json

section "AppArmor denials"
denials | distinct | head -40 | sed 's/^/  /'
check "no AppArmor denials of the gateway, OPA or the servers but those provoked" no_unexpected_denials

section "Logs"
journalctl -u mcp-gateway.service -u mcp-opa.service --no-pager -o short-precise | tail -40

section "Result"
# write_results <dir>: the checks as TAP (results.tap) and JUnit
# (results.xml, a test suite per section), for openQA's parse_extra_log.
xml() { sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g' <<<"$1"; }
write_results() {
	local r sec st desc secs n=0 last= tests fails skips cases=
	mkdir -p "$1" || return
	{
		echo "1..${#results_list[@]}"
		for r in "${results_list[@]}"; do
			IFS=$'\t' read -r sec st desc secs <<<"$r"
			n=$((n + 1))
			desc=${desc//#/\\#}
			case $st in
			pass) echo "ok $n - $sec: $desc" ;;
			skip) echo "ok $n - $sec: $desc # SKIP" ;;
			*) echo "not ok $n - $sec: $desc" ;;
			esac
		done
	} >"$1/results.tap"
	{
		echo '<?xml version="1.0" encoding="UTF-8"?>'
		printf '<testsuites name="mcp-gateway" tests="%d">\n' "${#results_list[@]}"
		for r in "${results_list[@]}" ""; do
			IFS=$'\t' read -r sec st desc secs <<<"$r"
			if [ "$sec" != "$last" ] && [ -n "$last" ]; then
				tests=$(printf '%s\n' "${results_list[@]}" | awk -F'\t' -v s="$last" '$1 == s' | wc -l)
				fails=$(printf '%s\n' "${results_list[@]}" | awk -F'\t' -v s="$last" '$1 == s && $2 == "fail"' | wc -l)
				skips=$(printf '%s\n' "${results_list[@]}" | awk -F'\t' -v s="$last" '$1 == s && $2 == "skip"' | wc -l)
				printf '  <testsuite name="%s" tests="%d" failures="%d" errors="0" skipped="%d">\n' \
					"$(xml "$last")" "$tests" "$fails" "$skips"
				printf '%s' "$cases"
				echo '  </testsuite>'
			fi
			[ -z "$r" ] && break
			[ "$sec" != "$last" ] && cases=
			last=$sec
			cases+=$(printf '    <testcase classname="mcp-gateway.%s" name="%s" time="%s">' "$(xml "$sec")" "$(xml "$desc")" "$secs")
			case $st in
			fail) cases+='<failure message="failed"/>' ;;
			skip) cases+='<skipped/>' ;;
			esac
			cases+=$'</testcase>\n'
		done
		echo '</testsuites>'
	} >"$1/results.xml"
	echo "  results: $1/results.tap, $1/results.xml"
}
[ -n "$results" ] && write_results "$results"
n_fail=$(printf '%s\n' "${results_list[@]}" | awk -F'\t' '$2 == "fail"' | wc -l)
n_skip=$(printf '%s\n' "${results_list[@]}" | awk -F'\t' '$2 == "skip"' | wc -l)
echo "  ${#results_list[@]} checks: $n_fail failed, $n_skip skipped"
if [ "$failed" = 0 ]; then echo "all checks passed"; else echo "some checks FAILED"; fi
exit "$failed"
