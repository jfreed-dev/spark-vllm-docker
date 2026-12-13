#!/usr/bin/env bash
# Offline tests for local/update-cluster.sh.
#
# Each case builds a throwaway git repo (a bare origin, a "work" clone that
# holds a copy of the script, a fixture .env, recipe and fake build-and-copy.sh)
# and a fixture lab directory, then runs the script under `env -i` with a PATH
# made of fake docker, ssh, sudo, systemctl, curl and sleep commands plus a
# short whitelist of real tools. The fakes keep per-node state in files and log
# every call to $T/calls.log. Nothing here can reach a real docker daemon,
# systemd or another host: the guard below aborts if a real one is on the PATH.
#
# Usage: local/tests/test_update_cluster.sh [case-name ...]

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_SRC="$HERE/../update-cluster.sh"
PINS_SRC="$HERE/../image-pins.txt"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT

PASS=0 FAIL=0
fail() { echo "  FAIL: $*"; FAIL=$((FAIL + 1)); }
ok() { PASS=$((PASS + 1)); }
check() {  # check <description> <command...>
    local d="$1"; shift
    if "$@"; then ok; else fail "$d"; fi
}
has() { grep -qE -e "$1" "$2"; }
hasnt() { ! grep -qE -e "$1" "$2"; }
count() { grep -cE -e "$1" "$2" || true; }

# Image ids: 64 hex characters after "sha256:".
mkid() { printf 'sha256:%s%s' "$1" "$(printf '%*s' $((64 - ${#1})) '' | tr ' ' 0)"; }
OLD=$(mkid aaaa111) NEW=$(mkid bbbb222) OTHER=$(mkid cccc333)
HEAD_NODE=head WORKER=10.0.0.2

# ---------------------------------------------------------------- fakes
make_fakes() {  # make_fakes <bindir> <safedir>
    local bin="$1" safe="$2" t
    mkdir -p "$bin" "$safe"
    for t in bash git python3 sed awk sort uniq cut grep date mkdir mv cp ls rm rmdir cat cmp \
             mktemp dirname basename xargs tr head tail printf env readlink ln touch chmod wc \
             tee id true false test expr; do
        ln -sf "$(command -v "$t")" "$safe/$t" 2>/dev/null || true
    done

    cat > "$bin/docker" <<'EOF'
#!/bin/bash
# Fake docker. State: $FAKE_STATE/<node>/tags/<repo:tag> (image id) and
# containers/<name> ("<true|false> (running) <image id>").
node="${FAKE_NODE:-head}"
S="$FAKE_STATE/$node"
mkdir -p "$S/tags" "$S/containers"
echo "docker[$node] $*" >> "$FAKE_STATE/calls.log"
ref_id() {  # tag or id to id
    local r="$1"
    case "$r" in sha256:*) echo "$r"; return 0 ;; esac
    case "$r" in *:*) ;; *) r="$r:latest" ;; esac
    [ -f "$S/tags/$r" ] && cat "$S/tags/$r"
}
case "$1 $2" in
    "images --format")
        repo="$4"
        for f in "$S/tags/$repo":*; do
            [ -e "$f" ] || continue
            id=$(cat "$f"); t=$(basename "$f"); echo "${t#*:} ${id:7:12}"
        done
        exit 0 ;;
    "image inspect")
        id=$(ref_id "$5") || exit 1
        echo "$id"; exit 0 ;;
    "container inspect")
        c="$S/containers/$5"
        [ -f "$c" ] || exit 1
        cat "$c"; exit 0 ;;
esac
case "$1" in
    tag)
        id=$(ref_id "$2") || exit 1
        dst="$3"; case "$dst" in *:*) ;; *) dst="$dst:latest" ;; esac
        echo "$id" > "$S/tags/$dst"; exit 0 ;;
    rmi)
        shift
        for a in "$@"; do case "$a" in -f|--force) echo "FORCE rmi" >> "$FAKE_STATE/calls.log" ;; esac; done
        ref="${!#}"
        if [ -n "${FAKE_RMI_FAIL:-}" ] && [[ "$ref" == *"$FAKE_RMI_FAIL"* ]]; then exit 1; fi
        [ -f "$S/tags/$ref" ] || exit 1
        rm -f "$S/tags/$ref"; exit 0 ;;
    ps)
        for f in "$S/containers/"*; do [ -e "$f" ] && basename "$f"; done; exit 0 ;;
    inspect)
        shift 2
        for n in "$@"; do read -r _ id < "$S/containers/$n"; echo "$id"; done; exit 0 ;;
    run)
        echo "${FAKE_PIN_VERSION:-0.2.3}"; exit 0 ;;
esac
echo "fake docker: unhandled: $*" >&2
exit 99
EOF

    cat > "$bin/ssh" <<'EOF'
#!/bin/bash
# Fake ssh: skip options, take the host, run the command string on the fake node.
while [ $# -gt 0 ]; do
    case "$1" in -n) shift ;; -o) shift 2 ;; *) break ;; esac
done
host="$1"; shift
cmd="$*"
echo "ssh $host $cmd" >> "$FAKE_STATE/calls.log"
case "$cmd" in
    cd\ *) [ -z "${FAKE_CHECKOUT_FAIL:-}" ] && exit 0 || exit 1 ;;
esac
FAKE_NODE="$host" exec bash -c "$cmd"
EOF

    cat > "$bin/sudo" <<'EOF'
#!/bin/bash
echo "sudo[${FAKE_NODE:-head}] $*" >> "$FAKE_STATE/calls.log"
[ "${1:-}" = -n ] && shift
exec "$@"
EOF

    cat > "$bin/systemctl" <<'EOF'
#!/bin/bash
# Fake systemctl. Per node: ts-<unit> counter; a restart bumps it and points the
# unit's container at the image tagged vllm-node:latest on that node.
node="${FAKE_NODE:-head}"
S="$FAKE_STATE/$node"
mkdir -p "$S/tags" "$S/containers"
echo "systemctl[$node] $*" >> "$FAKE_STATE/calls.log"
case "$1" in
    show)
        prop="$3"; unit="${@: -1}"
        case "$prop" in
            ActiveEnterTimestampMonotonic) cat "$S/ts-$unit" 2>/dev/null || echo 100 ;;
            ActiveState) echo active ;;
            SubState) echo running ;;
        esac
        exit 0 ;;
    restart)
        unit="$2"
        [ -z "${FAKE_RESTART_FAIL:-}" ] || [[ "$unit" != *"$FAKE_RESTART_FAIL"* ]] || exit 1
        ts=$(cat "$S/ts-$unit" 2>/dev/null || echo 100); echo $((ts + 1)) > "$S/ts-$unit"
        case "$unit" in
            aria-vllm-recipe) c=vllm_node ;;
            aria-vllm-replica) c=vllm_replica ;;
            *) exit 0 ;;
        esac
        if [ -z "${FAKE_REPLICA_IGNORE_NEW:-}" ] || [ "$c" = vllm_node ]; then
            echo "true $(cat "$S/tags/vllm-node:latest")" > "$S/containers/$c"
        fi
        exit 0 ;;
esac
echo "fake systemctl: unhandled: $*" >&2
exit 99
EOF

    cat > "$bin/curl" <<'EOF'
#!/bin/bash
url="${@: -1}"
host="${url#http://}"; host="${host%%:*}"
[ "$host" = localhost ] && host=head
echo "curl $host" >> "$FAKE_STATE/calls.log"
[ ! -e "$FAKE_STATE/down-$host" ] || exit 22
echo '{"data":[{"id":"local"}]}'
EOF

    printf '#!/bin/bash\nexit 0\n' > "$bin/sleep"
    chmod +x "$bin"/*

    # Guard: every command that could touch the real system must be a fake.
    for t in docker ssh sudo systemctl curl sleep; do
        [ "$(PATH="$bin:$safe" command -v "$t")" = "$bin/$t" ] || { echo "guard: $t is not the fake" >&2; exit 1; }
    done
}

# ------------------------------------------------------------- fixtures
FAKEBIN="$ROOT/fakebin" SAFEBIN="$ROOT/safebin"
make_fakes "$FAKEBIN" "$SAFEBIN"

new_env() {  # new_env <name>: fresh repo, lab and fake state in $T
    T="$ROOT/$1"; rm -rf "$T"; mkdir -p "$T"
    export_state="$T/state"; mkdir -p "$export_state"
    git init -q --bare -b main "$T/origin.git"
    git clone -q "$T/origin.git" "$T/work" 2> /dev/null
    (
        cd "$T/work" || exit 1
        git config user.email t@example.invalid; git config user.name test
        git checkout -q -b main
        mkdir -p local recipes mods docs tests
        cp "$SCRIPT_SRC" local/update-cluster.sh
        cp "$PINS_SRC" local/image-pins.txt
        printf 'container: vllm-node\nbuild_args:\n  - --exp-b12x\n' > recipes/test.yaml
        echo '# fixture' > mods/m.py
        echo '# fixture' > Dockerfile
        echo x > README.md
        cat > build-and-copy.sh <<'BC'
#!/bin/bash
# Fixture build-and-copy.sh: the build run tags a new image on the head, the
# --no-build -c run tags it on the workers. Neither touches a real daemon.
echo "build-and-copy $*" >> "$FAKE_STATE/calls.log"
[ "${FAKE_BUILD_FAIL:-}" = 1 ] && [[ " $* " != *" --no-build "* ]] && exit 1
if [[ " $* " == *" --no-build "* ]]; then
    [[ " $* " == *" -c "* ]] || exit 1
    mkdir -p "$FAKE_STATE/10.0.0.2/tags"
    cp "$FAKE_STATE/head/tags/vllm-node:latest" "$FAKE_STATE/10.0.0.2/tags/vllm-node:latest"
else
    [[ " $* " != *" -c "* ]] || exit 1
    echo "$FAKE_NEW_ID" > "$FAKE_STATE/head/tags/vllm-node:latest"
fi
BC
        printf '#!/bin/bash\nexit 0\n' > hf-download.sh
        chmod +x build-and-copy.sh hf-download.sh local/update-cluster.sh
        printf 'CLUSTER_NODES="10.0.0.1,10.0.0.2"\nLOCAL_IP=10.0.0.1\n' > .env
        echo .env >> .git/info/exclude
        git add -A && git commit -qm init && git push -q origin main
    )
    # Lab fixture: active profile, replica profile (container vllm_replica), lab CLI.
    mkdir -p "$T/lab/bin" "$T/lab/profiles"
    printf 'RECIPE=test\nMODEL=m/m\nREPLICA_PROFILE=replica\nRECIPE_ARGS=()\n' > "$T/lab/active.env"
    printf 'RECIPE_ARGS=(--name vllm_replica)\n' > "$T/lab/profiles/replica.env"
    printf '#!/bin/bash\nexit 0\n' > "$T/lab/bin/serve-cluster.sh"
    printf '#!/bin/bash\necho "lab $*" >> "$FAKE_STATE/calls.log"\n[ "$1 $2" = "silence begin" ] && echo SIL1\nexit 0\n' > "$T/lab/lab"
    chmod +x "$T/lab/bin/serve-cluster.sh" "$T/lab/lab"
    # Both nodes serve $OLD under vllm-node:latest and :prev.
    local n
    for n in head "$WORKER"; do
        mkdir -p "$export_state/$n/tags" "$export_state/$n/containers"
        echo "$OLD" > "$export_state/$n/tags/vllm-node:latest"
        echo "$OLD" > "$export_state/$n/tags/vllm-node:prev"
    done
    echo "true $OLD" > "$export_state/head/containers/vllm_node"
    echo "true $OLD" > "$export_state/$WORKER/containers/vllm_replica"
}

push_commit() {  # push_commit <file> [content]: a new commit on origin/main (work stays behind)
    git clone -q "$T/origin.git" "$T/dev-$$-$RANDOM" 2> /dev/null
    local d; d=$(ls -dt "$T"/dev-* | head -1)
    (
        cd "$d" || exit 1
        git config user.email t@example.invalid; git config user.name test
        mkdir -p "$(dirname "$1")"; echo "${2:-change $RANDOM}" > "$1"
        git add -A && git commit -qm "change $1" && git push -q origin main
    )
}

tag_set() {  # tag_set <node> <tag> <id>
    echo "$3" > "$export_state/$1/tags/vllm-node:$2"
}

run_uc() {  # run_uc <args...>: run the script under env -i; sets RC, output in $T/out
    RC=0
    : > "$export_state/calls.log"
    env -i PATH="$FAKEBIN:$SAFEBIN" HOME="$T" \
        FAKE_STATE="$export_state" FAKE_NEW_ID="$NEW" SPARK_MODEL_LAB="$T/lab" \
        FAKE_PIN_VERSION="${FAKE_PIN_VERSION:-0.2.3}" FAKE_REPLICA_IGNORE_NEW="${FAKE_REPLICA_IGNORE_NEW:-}" \
        FAKE_RMI_FAIL="${FAKE_RMI_FAIL:-}" FAKE_BUILD_FAIL="${FAKE_BUILD_FAIL:-}" \
        FAKE_RESTART_FAIL="${FAKE_RESTART_FAIL:-}" \
        bash "$T/work/local/update-cluster.sh" "$@" > "$T/out" 2>&1 || RC=$?
    CALLS="$export_state/calls.log"
}

# --------------------------------------------------------------- cases
seed_keeps() {  # seven keep tags per node, ids chosen to exercise each protection
    local n
    for n in head "$WORKER"; do
        tag_set "$n" keep-20261201-1111111 "$(mkid dead001)"
        tag_set "$n" keep-20261202-2222222 "$OLD"                 # same image as :prev
        tag_set "$n" keep-20261203-3333333 "$(mkid dead003)"      # used by an exited container
        tag_set "$n" keep-20261204-4444444 "$(mkid dead004)"      # the serving image
        tag_set "$n" keep-20261205-5555555 "$(mkid dead005)"
        tag_set "$n" keep-20261206-6666666 "$(mkid dead006)"
        tag_set "$n" keep-20261207-7777777 "$(mkid dead007)"
        tag_set "$n" good-20261101-9999999 "$(mkid dead009)"      # never touched
        echo "false $(mkid dead003)" > "$export_state/$n/containers/old_run"
    done
    echo "true $(mkid dead004)" > "$export_state/head/containers/vllm_node"
    echo "true $(mkid dead004)" > "$export_state/$WORKER/containers/vllm_replica"
}

case_prune_retains_and_skips_protected() {
    new_env prune; seed_keeps
    run_uc --prune-only --keep 3 --yes
    check "exit 0" test "$RC" -eq 0
    local n
    for n in head "$WORKER"; do
        check "$n: oldest unprotected tag removed" test ! -e "$export_state/$n/tags/vllm-node:keep-20261201-1111111"
        check "$n: tag sharing :prev's image kept" test -e "$export_state/$n/tags/vllm-node:keep-20261202-2222222"
        check "$n: tag used by a container kept" test -e "$export_state/$n/tags/vllm-node:keep-20261203-3333333"
        check "$n: serving image tag kept" test -e "$export_state/$n/tags/vllm-node:keep-20261204-4444444"
        check "$n: newest three kept" test -e "$export_state/$n/tags/vllm-node:keep-20261207-7777777" -a -e "$export_state/$n/tags/vllm-node:keep-20261205-5555555"
        check "$n: good-* tag kept" test -e "$export_state/$n/tags/vllm-node:good-20261101-9999999"
        check "$n: latest and prev kept" test -e "$export_state/$n/tags/vllm-node:latest" -a -e "$export_state/$n/tags/vllm-node:prev"
    done
    check "one rmi per node" test "$(count 'docker\[.*\] rmi ' "$CALLS")" -eq 2
    check "rmi by tag name, never forced" hasnt 'FORCE|rmi (-f|sha256)' "$CALLS"
    check "ran on the worker over ssh" has 'ssh 10.0.0.2 .*docker.*images' "$CALLS"
    check "no git fetch work (exits before it)" hasnt 'new commits|up to date' "$T/out"
    # A failing rmi is a warning, not an error.
    new_env prune-fail; seed_keeps
    FAKE_RMI_FAIL=keep-20261201 run_uc --prune-only --keep 3 --yes
    check "failed rmi still exits 0" test "$RC" -eq 0
    check "failed rmi warns" has 'WARNING: could not remove' "$T/out"
    # --keep 0 disables.
    new_env prune-zero; seed_keeps
    run_uc --prune-only --keep 0 --yes
    check "keep 0 removes nothing" test "$(count ' rmi ' "$CALLS")" -eq 0
}

case_prune_only_check_removes_nothing() {
    new_env prunecheck; seed_keeps
    run_uc --prune-only --check --keep 3
    check "exit 0" test "$RC" -eq 0
    check "no rmi" test "$(count ' rmi ' "$CALLS")" -eq 0
    check "reports what would go" has 'would remove vllm-node:keep-20261201-1111111' "$T/out"
    check "reports it for the worker too" has '10.0.0.2: would remove vllm-node:keep-20261201' "$T/out"
    check "tag still there" test -e "$export_state/head/tags/vllm-node:keep-20261201-1111111"
}

case_replica_report() {
    new_env report
    push_commit mods/m.py "runtime change"
    run_uc --yes
    check "exit 0" test "$RC" -eq 0
    check "head restarted" has 'systemctl\[head\] restart aria-vllm-recipe' "$CALLS"
    check "match reported OK" has '10.0.0.2: vllm_replica runs the current vllm-node' "$T/out"
    check "worker checkout moved" has 'ssh 10.0.0.2 cd ' "$CALLS"
    check "replica not restarted" hasnt 'restart aria-vllm-replica' "$CALLS"

    new_env report-mismatch
    tag_set "$WORKER" latest "$OTHER"   # the worker's image tag moved on, its container did not
    push_commit mods/m.py "runtime change"
    run_uc --yes
    check "exit 0" test "$RC" -eq 0
    check "mismatch warns with the restart command" has 'WARNING: 10.0.0.2: vllm_replica runs .*restart it with: ssh 10.0.0.2 sudo systemctl restart aria-vllm-replica' "$T/out"
    check "no restart without the flag" hasnt 'restart aria-vllm-replica' "$CALLS"
}

case_restart_replica_success() {
    new_env restart-ok
    push_commit Dockerfile "new image inputs"
    run_uc --yes --restart-replica
    check "exit 0" test "$RC" -eq 0
    check "pins checked" has 'pin ok: instanttensor==0.2.3' "$T/out"
    check "build run has no copy flag" has 'build-and-copy -t vllm-node:latest --exp-b12x$' "$CALLS"
    check "copy run is --no-build -c" has 'build-and-copy -t vllm-node:latest --no-build -c$' "$CALLS"
    check "replica restarted on the worker" has 'systemctl\[10.0.0.2\] restart aria-vllm-replica' "$CALLS"
    check "restart used sudo -n" has 'sudo\[10.0.0.2\] -n systemctl restart aria-vllm-replica' "$CALLS"
    check "expected image confirmed" has '10.0.0.2: vllm_replica runs the expected image' "$T/out"
    check "head restart came first" test "$(grep -nE 'restart aria-vllm-recipe' "$CALLS" | head -1 | cut -d: -f1)" -lt "$(grep -nE 'restart aria-vllm-replica' "$CALLS" | head -1 | cut -d: -f1)"
    check "replica runs the new image" has "true $NEW" "$export_state/$WORKER/containers/vllm_replica"
    check "keep tag for the old image created" test -e "$export_state/$WORKER/tags/vllm-node:keep-$(date +%Y%m%d)-aaaa111"
}

case_restart_replica_failure_rolls_back() {
    new_env restart-fail
    push_commit Dockerfile "new image inputs"
    FAKE_REPLICA_IGNORE_NEW=1 run_uc --yes --restart-replica
    check "exit 3" test "$RC" -eq 3
    check "says the replica is on the old image" has 'replica on 10.0.0.2 is on the old image' "$T/out"
    check "worker image tag put back" test "$(cat "$export_state/$WORKER/tags/vllm-node:latest")" = "$OLD"
    check "replica restarted twice" test "$(count 'systemctl\[10.0.0.2\] restart aria-vllm-replica' "$CALLS")" -eq 2
    check "head stays on the new image" has "true $NEW" "$export_state/head/containers/vllm_node"
    check "silence ended" has 'lab silence end' "$CALLS"
}

case_pin_mismatch_reverts_before_copy() {
    new_env pin
    local before; before=$(git -C "$T/work" rev-parse HEAD)
    push_commit Dockerfile "new image inputs"
    FAKE_PIN_VERSION=0.3.0 run_uc --yes
    check "exit non-zero" test "$RC" -ne 0
    check "tells how to accept the version" has 'edit local/image-pins.txt' "$T/out"
    check "built" has 'build-and-copy -t vllm-node:latest --exp-b12x$' "$CALLS"
    check "nothing copied" hasnt '--no-build' "$CALLS"
    check "no unit restarted" hasnt 'restart ' "$CALLS"
    check "checkout reverted" test "$(git -C "$T/work" rev-parse HEAD)" = "$before"
    check "head image tag points back at the serving image" test "$(cat "$export_state/head/tags/vllm-node:latest")" = "$OLD"
    check "worker never received the image" test "$(cat "$export_state/$WORKER/tags/vllm-node:latest")" = "$OLD"
}

case_local_only_change_skips_restart() {
    new_env local-only
    push_commit tests/foo.sh "t"
    push_commit docs/x.md "d"
    push_commit NOTES.md "n"
    push_commit local/image-pins.txt "instanttensor==0.2.4"
    run_uc --yes
    check "exit 0" test "$RC" -eq 0
    check "says no restart" has 'no restart' "$T/out"
    check "no unit restarted" hasnt 'restart ' "$CALLS"
    check "no build" hasnt 'build-and-copy' "$CALLS"
    check "head moved to origin/main" test "$(git -C "$T/work" rev-parse HEAD)" = "$(git -C "$T/origin.git" rev-parse main)"
    check "worker checkout moved" has 'ssh 10.0.0.2 cd .*git reset --quiet --keep' "$CALLS"

    new_env local-image-flag
    push_commit tests/foo.sh "t"
    run_uc --yes --image
    check "--image still takes the normal path" has 'restart aria-vllm-recipe' "$CALLS"
}

case_runtime_change_restarts() {
    new_env runtime
    push_commit local/image-pins.txt "instanttensor==0.2.4"
    push_commit recipes/other.yaml "container: x"
    run_uc --yes
    check "exit 0" test "$RC" -eq 0
    check "a recipes/ change restarts" has 'systemctl\[head\] restart aria-vllm-recipe' "$CALLS"
}

CASES=(prune_retains_and_skips_protected prune_only_check_removes_nothing replica_report
       restart_replica_success restart_replica_failure_rolls_back pin_mismatch_reverts_before_copy
       local_only_change_skips_restart runtime_change_restarts)
[ $# -eq 0 ] || CASES=("$@")
for c in "${CASES[@]}"; do
    echo "== $c"
    before=$FAIL
    "case_$c"
    if [ "$FAIL" -ne "$before" ]; then
        echo "  --- output of the last run ($T/out)"; sed 's/^/  | /' "$T/out" | tail -n 25
        echo "  --- calls"; sed 's/^/  | /' "$export_state/calls.log" | tail -n 25
        cp -r "$T" "${TMPDIR:-/tmp}/update-cluster-test-$c" 2> /dev/null && echo "  (state kept in ${TMPDIR:-/tmp}/update-cluster-test-$c)"
    fi
done
echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
