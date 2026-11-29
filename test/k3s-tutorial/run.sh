#!/bin/bash
# The tutorial of docs/user-guide/18-k3s-podman.md, run as written: its
# marked code blocks (extract.py) in order, as root on this host, with
# checks after the steps that show something:
#   - Keycloak answers on the host's port with the realm's issuer;
#   - the gateway's doctor fails nothing, and both identity providers
#     and the approval page pass;
#   - the agent's ServiceAccount token reaches echo through the gateway,
#     which lists its tool and returns its answer, and audits the agent;
#   - a token for another audience gets 401;
#   - the call to echo-stdio waits in a pod of its own until alice,
#     signed in at Keycloak through the console as a browser does,
#     approves it on the approval page; then it returns, and the sign-in
#     and the approval are audited.
# Step 10's browser is the one thing done here instead of the tutorial:
# check_approval signs in and decides with curl. The host's address
# 192.0.2.10 becomes this host's; the name k3s-host.example.com stays.
#
# Needs root, cgroup v2, Podman, curl, openssl, python3. KEEP=1 keeps the
# pod and the working directory. Leaves the host's modules-load.d and
# sysctl.d files of step 1 in place.
set -euo pipefail
cd "$(dirname "$0")/../.."
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }

work=$(mktemp -d /tmp/k3s-tutorial.XXXXXX)
export HOME=$work
export CI_OUT=$work/out
mkdir -p "$CI_OUT"
HOST_IP=$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit }}')
[ -n "$HOST_IP" ] || { echo "no address for this host" >&2; exit 1; }
NAME=k3s-host.example.com
export KUBECONFIG=$HOME/.kube/config

CI_CUR=
# The job's own output: a step that fails exits with its output still
# redirected to its file (extract.py), which the report must not go to.
exec 3>&1 4>&2
# Which command failed, wherever its output went (-E: in functions too).
set -E
trap 'echo "FAIL: line $LINENO: $BASH_COMMAND" >&4' ERR
cleanup() {
	status=$?
	set +e
	exec 1>&3 2>&4
	if [ "$status" != 0 ]; then
		echo "--- FAILED in step ${CI_CUR:-before the first} (exit status $status)" >&2
		[ -n "$CI_CUR" ] && [ -f "$CI_OUT/$CI_CUR.out" ] && tail -40 "$CI_OUT/$CI_CUR.out" >&2
		if [ -x /usr/local/bin/kubectl ] && [ -f "$KUBECONFIG" ]; then
			echo "--- pods" >&2
			kubectl get pods -A -o wide >&2
			for c in gateway policy-render opa; do
				echo "--- mcp-gateway, $c" >&2
				kubectl -n mcp-gateway logs deploy/mcp-gateway -c "$c" --tail=60 >&2
			done
			echo "--- keycloak" >&2
			kubectl -n keycloak logs deploy/keycloak --tail=40 >&2
			echo "--- events" >&2
			kubectl get events -A --sort-by=.lastTimestamp | tail -30 >&2
		fi
		echo "--- k3s" >&2
		podman logs --tail=40 k3s-server >&2
		for f in "$CI_OUT"/*.out; do echo "--- $f" >&2; tail -20 "$f" >&2; done
	fi
	if [ "${KEEP:-}" != 1 ]; then
		podman pod rm -f k3s >/dev/null 2>&1
		podman volume rm -f k3s-data >/dev/null 2>&1
		podman network rm k3s >/dev/null 2>&1
		rm -rf "$work"
	else
		echo "kept: the pod k3s and $work"
	fi
	exit "$status"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok: $*"; }
out() { cat "$CI_OUT/$1.out"; }

# The generated script calls these.
ci_step() { CI_CUR=$2; echo "=== step $1: $2 ($3)"; }
ci_after() { if declare -F "check_${1//-/_}" >/dev/null; then "check_${1//-/_}"; fi; }

check_keycloak() {
	out keycloak | grep -q "\"issuer\":\"https://$NAME:9444/realms/mcp\"" || fail "Keycloak's issuer: $(out keycloak)"
	pass "Keycloak answers on the host's port 9444 with the realm's issuer"
}

check_doctor() {
	local doc
	doc=$(kubectl -n mcp-gateway exec deploy/mcp-gateway -c gateway -- \
		mcp-gateway-admin doctor --config /etc/mcp-gateway/config/gateway.yaml --json)
	python3 - "$doc" <<-'EOF' || fail "doctor: $doc"
		import json, sys
		rs = json.loads(sys.argv[1])
		bad = [r for r in rs if r["status"] == "fail"]
		idp = [r for r in rs if r["id"] == "identity-provider" and r["status"] == "ok"]
		page = [r for r in rs if r["id"] == "approval-page" and r["status"] == "ok"]
		if bad or len(idp) < 2 or not page:
		    sys.exit(f"failed {bad}, identity providers ok {len(idp)}, approval page ok {len(page)}")
	EOF
	pass "the doctor: nothing fails; both identity providers and the approval page pass"
}

check_first_call() {
	local o
	o=$(out first-call)
	grep -q '"serverInfo"' <<<"$o" || fail "initialize: $o"
	grep -q '"name":"echo"' <<<"$o" || fail "tools/list: $o"
	grep -q '"text":"echo: hello (call 1)"' <<<"$o" || fail "tools/call: $o"
	pass "the agent's token: initialize, tools/list and tools/call through the gateway"
}

check_audit() {
	out audit | grep -q '"effect":"allow"' || fail "audit: $(out audit)"
	pass "the gateway audits the agent's calls"
}

check_refused() {
	[ "$(out refused | tr -d '[:space:]')" = 401 ] || fail "a token for another audience: $(out refused)"
	pass "a token for another audience: 401"
}

# The browser of step 10: alice signs in at Keycloak through the console
# and approves the waiting call.
check_approval() {
	local jar=$work/browser.jar page id csrf action decided
	local b=(curl -sS --cacert "$HOME/mcp/ca.pem" --resolve "$NAME:9443:$HOST_IP" --resolve "$NAME:9444:$HOST_IP"
		-b "$jar" -c "$jar")

	# The call waits for a decision, with its instance's pod running.
	for _ in $(seq 120); do
		kubectl -n mcp-instances get pods --no-headers 2>/dev/null | grep ' Running ' >/dev/null && break
		# shellcheck disable=SC2154 # set by the generated script
		kill -0 "$CI_BG_approval" 2>/dev/null || fail "the call to echo-stdio ended without a decision: $(out approval)"
		sleep 2
	done
	kubectl -n mcp-instances get pods --no-headers | grep ' Running ' >/dev/null || fail "no instance pod for echo-stdio"
	pass "echo-stdio runs in a pod of its own while the call waits"

	# The console sends the browser to Keycloak's login form.
	page=$("${b[@]}" -L "https://$NAME:9443/console/")
	action=$(tr '\n' ' ' <<<"$page" | grep -o 'action="[^"]*login-actions/authenticate[^"]*"' | head -1 |
		sed 's/^action="//; s/"$//; s/&amp;/\&/g')
	[ -n "$action" ] || fail "no Keycloak login form: ${page:0:400}"
	# alice signs in; Keycloak sends the browser back to the gateway.
	page=$("${b[@]}" -L --data-urlencode username=alice --data-urlencode password=demo-alice "$action")
	grep -q 'Sign out' <<<"$page" || fail "not signed in: ${page:0:400}"
	pass "alice signs in at Keycloak through the console"

	# The approval waits on the page; decide it.
	for _ in $(seq 30); do
		page=$("${b[@]}" "https://$NAME:9443/approvals/")
		id=$(grep -o 'href="/approvals/a-[^"]*"' <<<"$page" | head -1 | sed 's/^href="\/approvals\///; s/"$//')
		[ -n "$id" ] && break
		sleep 2
	done
	[ -n "$id" ] || fail "no approval on the page: ${page:0:600}"
	page=$("${b[@]}" "https://$NAME:9443/approvals/$id")
	grep -q 'echo-stdio' <<<"$page" || fail "the approval is not echo-stdio's: ${page:0:600}"
	csrf=$(grep -o 'name="csrf" value="[^"]*"' <<<"$page" | head -1 | sed 's/.*value="//; s/"$//')
	# The page answers a decision with 303 to its inbox, which says what was done.
	decided=$("${b[@]}" -L -H "Origin: https://$NAME:9443" --data-urlencode decision=approve \
		--data-urlencode scope=once --data-urlencode "csrf=$csrf" "https://$NAME:9443/approvals/$id")
	grep -q "Done: approved $id" <<<"$decided" || fail "approve: ${decided:0:600}"
	pass "alice approves the call on the approval page"

	# The call returns with the server's answer.
	wait "$CI_BG_approval" || fail "the call to echo-stdio: $(out approval)"
	grep -q '"text":"echo: approved by alice' "$CI_OUT/approval.out" || fail "the approved call: $(out approval)"
	pass "the approved call returns echo-stdio's answer"
}

check_approved() {
	out approved | grep -q '"event":"mcp-approver-sign-in"' || fail "no sign-in record: $(out approved)"
	out approved | grep -q '"event":"mcp-approval"' || fail "no approval record: $(out approved)"
	pass "the sign-in and the approval are audited"
}

python3 test/k3s-tutorial/extract.py docs/user-guide/18-k3s-podman.md |
	sed "s/192\.0\.2\.10/$HOST_IP/g" >"$work/tutorial.sh"
echo "--- the tutorial at $HOST_IP, in $work"
# shellcheck disable=SC1091
source "$work/tutorial.sh"
CI_CUR=
echo "--- the tutorial works"
