#!/usr/bin/env bash
# Update the Aria vLLM cluster (aria-vllm-recipe.service) from origin, the
# jfreed-dev fork of eugr/spark-vllm-docker, then restart it and confirm it
# serves. The fork's main is eugr's main plus fork-only commits; its Sync
# upstream workflow merges eugr's changes in.
#
# Steps: fetch and show new commits; when the image is to be rebuilt, record
# the image each node serves before changing anything; fast-forward main;
# tag each node's serving image :prev plus a dated keep tag; rebuild the image,
# check the versions pinned in local/image-pins.txt, then copy it; optionally re-download the model; dry-run the unit's
# command; restart the unit and wait for :8001 to answer with the `local`
# alias, running the expected image. A failure after the fast-forward reverts
# to the old commit and points each node's image tags back at the image it
# served before the run; if the new version does not come up,
# it also restarts on them and exits non-zero. After a successful update,
# every worker's checkout is moved to the same commit. In split mode a worker's
# replica is not restarted unless --restart-replica is given, but from the copy
# on, its $IMAGE tag is the new image, so a restart there picks it up. The run
# ends by comparing each worker's serving image with its $IMAGE tag and
# warning about a replica that still runs the old one. A successful run then prunes each
# node's old keep tags, retaining the newest --keep of them (default 3) and
# never one that a tag, a container or the serving image still uses.
#
# When every changed path is under local/, .github/, tests/ or docs/ (or is a
# top-level *.md file) and no image rebuild is needed, the checkouts move to the
# new commit and nothing restarts.
#
# Before it fetches anything, a run refuses when another run holds the lock,
# when the active or replica lab profile sets LAUNCHER (a lab trial, which
# neither the dry run nor a rollback can bring back), or inside the
# 03:20-04:15 no-restart window (UPDATE_CLUSTER_QUIET; empty disables). --check
# reports these instead. The replica profile is dry-run with the unit's.
#
# Tracked in the fork as local/update-cluster.sh; the repo root holds an
# untracked symlink to it (ignored through .git/info/exclude).
#
# Usage: ./update-cluster.sh [--yes] [--check] [--image] [--model] [--timeout SEC]
#                            [--keep N] [--prune-only] [--restart-replica]
#   --check     show pending upstream changes and exit
#   --yes       skip the confirmation prompt
#   --image     rebuild and copy the image even if no build inputs changed
#   --model     re-download the model to every node (hf-download.sh -c)
#   --timeout   seconds to wait for the server after a restart (default 1800)
#   --keep      keep tags to retain per node when pruning (default 3; 0 disables)
#   --restart-replica  after the head is confirmed, restart each worker's replica
#               unit (REPLICA_UNIT, default aria-vllm-replica) over ssh and check
#               it serves the new image; if it does not, put the old image back,
#               restart it once more and exit 3
#   --prune-only  prune keep tags on every node and exit, before any git fetch;
#               with --check, list what would be removed and remove nothing

set -euo pipefail

REPO="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)"
UNIT=aria-vllm-recipe
LAB="${SPARK_MODEL_LAB:-/home/aria/Repos/spark-model-lab}"
# Recipe and model come from the active lab profile, which is also what the unit
# serves (bin/serve-cluster.sh). The image is the recipe's `container`.
# shellcheck disable=SC2034  # set by the sourced profile, read by serve-cluster.sh
RECIPE_ARGS=() VLLM_ARGS=()
# shellcheck disable=SC1091
. "$LAB/active.env"
: "${RECIPE:?active profile sets no RECIPE}" "${MODEL:?active profile sets no MODEL}"
recipe_image() {
    python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["container"])' "$REPO/recipes/$RECIPE.yaml" 2>/dev/null \
        || sed -n 's/^container:[[:space:]]*//p' "$REPO/recipes/$RECIPE.yaml"
}
# Build flags come from the recipe's build_args, as run-recipe.py passes them
# (the vllm-node-b12x recipes set --exp-b12x). With no flags, build-and-copy.sh
# pulls eugr's prebuilt image instead of building, so a recipe without
# build_args gets --use-wheels: a local runner build from the published vLLM
# wheels. The vllm-node image 7f570da (2026-12-01) was built that way: its
# /workspace/build-metadata.yaml records default settings, and the
# prebuilt-pull path never writes it.
recipe_build_args() {
    python3 -c 'import sys, yaml; print("\n".join(yaml.safe_load(open(sys.argv[1])).get("build_args") or []))' "$REPO/recipes/$RECIPE.yaml"
}
IMAGE=$(recipe_image)
PORT=8001
# Paths whose changes mean the image must be rebuilt.
IMAGE_PATHS_RE='^(docker/|Dockerfile|build-and-copy\.sh|wheels/|fastsafetensors.*\.patch)'

ASSUME_YES=false CHECK_ONLY=false FORCE_IMAGE=false GET_MODEL=false TIMEOUT=1800
KEEP=3 PRUNE_ONLY=false RESTART_REPLICA=false
REPLICA_UNIT="${REPLICA_UNIT:-aria-vllm-replica}"
while [ $# -gt 0 ]; do
    case "$1" in
        --yes|-y)  ASSUME_YES=true ;;
        --check)   CHECK_ONLY=true ;;
        --image)   FORCE_IMAGE=true ;;
        --model)   GET_MODEL=true ;;
        --timeout) TIMEOUT="${2:?--timeout needs seconds}"; shift ;;
        --keep)    KEEP="${2:?--keep needs a count}"; shift ;;
        --prune-only) PRUNE_ONLY=true ;;
        --restart-replica) RESTART_REPLICA=true ;;
        -h|--help) sed -n '2,50p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

[[ "$KEEP" =~ ^[0-9]+$ ]] || { echo "--keep needs a non-negative integer, got '$KEEP'" >&2; exit 2; }

log() { printf '\n[update-cluster] %s\n' "$*"; }
die() { printf '\n[update-cluster] ERROR: %s\n' "$*" >&2; exit 1; }

# Guards, checked before anything is fetched or changed.
#
# One run at a time. flock is in util-linux on the Sparks; where it is missing
# (macOS test runs) the lock is skipped.
if ! $CHECK_ONLY && command -v flock > /dev/null 2>&1; then
    UPDATE_LOCK="${UPDATE_CLUSTER_LOCK:-/tmp/update-cluster.$(id -u).lock}"
    exec 9> "$UPDATE_LOCK"
    flock -n 9 || die "another update-cluster.sh run holds $UPDATE_LOCK; wait for it to finish"
fi
# A lab trial profile sets LAUNCHER (its own start script) instead of a recipe
# run-recipe.sh can start, so the dry run below proves nothing for it and a
# rollback restarts into the same trial. Refuse until production is swapped
# back to a recipe profile.
profile_launcher() {  # profile_launcher <profile file>: its LAUNCHER, if any
    # shellcheck disable=SC2016  # expanded by the child bash
    bash -c 'LAUNCHER="" RECIPE_ARGS=() VLLM_ARGS=(); . "$1" > /dev/null 2>&1; printf "%s" "${LAUNCHER:-}"' _ "$1"
}
GUARD_PROBLEMS=()
[ -z "${LAUNCHER:-}" ] || GUARD_PROBLEMS+=("the active profile sets LAUNCHER=$LAUNCHER (a lab trial); swap production back to a recipe profile first")
if [ -n "${REPLICA_PROFILE:-}" ] && [ -f "$LAB/profiles/$REPLICA_PROFILE.env" ]; then
    REPLICA_LAUNCHER=$(profile_launcher "$LAB/profiles/$REPLICA_PROFILE.env")
    [ -z "$REPLICA_LAUNCHER" ] || GUARD_PROBLEMS+=("replica profile $REPLICA_PROFILE sets LAUNCHER=$REPLICA_LAUNCHER (a lab trial)")
fi
# No restarts in the lab's no-swap window around Turnstone's 04:00 job
# (spark-model-lab labkit/swap.py, QUIET_START to QUIET_END). HHMM-HHMM in local
# time; an empty UPDATE_CLUSTER_QUIET turns the check off.
QUIET="${UPDATE_CLUSTER_QUIET-0320-0415}"
NOW_HHMM="${UPDATE_CLUSTER_NOW:-$(date +%H%M)}"
if [ -n "$QUIET" ] && ! $PRUNE_ONLY; then
    q_start=${QUIET%-*} q_end=${QUIET#*-}
    if [ $((10#$NOW_HHMM)) -ge $((10#$q_start)) ] && [ $((10#$NOW_HHMM)) -lt $((10#$q_end)) ]; then
        GUARD_PROBLEMS+=("it is inside the $QUIET no-restart window (Turnstone's 04:00 job); run it after ${q_end:0:2}:${q_end:2:2}")
    fi
fi
if [ ${#GUARD_PROBLEMS[@]} -gt 0 ] && ! $PRUNE_ONLY; then
    if $CHECK_ONLY; then
        for p in "${GUARD_PROBLEMS[@]}"; do log "WARNING: an update would refuse to run now: $p"; done
    else
        for p in "${GUARD_PROBLEMS[@]:1}"; do log "also: $p"; done
        die "refusing to update: ${GUARD_PROBLEMS[0]}"
    fi
fi

cd "$REPO"

# Worker nodes: every CLUSTER_NODES entry except this host's LOCAL_IP.
# shellcheck disable=SC1091
. ./.env
IFS=, read -r -a NODES <<< "${CLUSTER_NODES:?CLUSTER_NODES missing from .env}"
WORKERS=()
for n in "${NODES[@]}"; do [ "$n" = "${LOCAL_IP:-}" ] || WORKERS+=("$n"); done

# -n keeps ssh off the script's stdin, so a piped answer to the confirmation
# prompt (echo y | ./update-cluster.sh) still reaches it.
SSH_OPTS=(-n -o BatchMode=yes -o ConnectTimeout=10)
node_name() { [ "$1" = - ] && echo "this host" || echo "$1"; }
run_on() {  # run_on <node> cmd...: here when node is "-", otherwise over ssh
    local node="$1"; shift
    if [ "$node" = - ]; then "$@"; else ssh "${SSH_OPTS[@]}" "$node" "$(printf '%q ' "$@")"; fi
}

serves_local() {  # serves_local <base url>: /v1/models lists the `local` alias
    curl -sf -m 5 "$1/v1/models" \
        | python3 -c 'import json,sys; sys.exit(0 if "local" in {m["id"] for m in json.load(sys.stdin)["data"]} else 1)' \
        2>/dev/null
}

# vLLM containers a node may run: the split replica's name from the lab's
# replica profile, then the cluster name (head and tp2 worker), which a --name
# in the active profile overrides.
name_arg() {  # name_arg args...: the value after the last --name, if any
    local i out=""
    for ((i = 1; i <= $#; i++)); do
        if [ "${!i}" = --name ]; then local j=$((i + 1)); out="${!j:-}"; fi
    done
    echo "$out"
}
CLUSTER_CONTAINER=$(name_arg "${RECIPE_ARGS[@]}")
CLUSTER_CONTAINER="${CLUSTER_CONTAINER:-${CONTAINER_NAME:-vllm_node}}"
REPLICA_CONTAINER=""
if [ -n "${REPLICA_PROFILE:-}" ] && [ -f "$LAB/profiles/$REPLICA_PROFILE.env" ]; then
    # shellcheck disable=SC1090
    REPLICA_CONTAINER=$(RECIPE_ARGS=(); . "$LAB/profiles/$REPLICA_PROFILE.env"; name_arg "${RECIPE_ARGS[@]}")
fi
SERVING_CONTAINERS=()
[ -z "$REPLICA_CONTAINER" ] || SERVING_CONTAINERS+=("$REPLICA_CONTAINER")
SERVING_CONTAINERS+=("$CLUSTER_CONTAINER")

serving_container() {  # serving_container <node>: prints "<name> <image id>" of its running vLLM container
    # Returns 1 when none runs, and 2 when the node cannot be asked (ssh
    # exits 255), so an unreachable worker is never read as an empty one.
    local c out rc
    for c in "${SERVING_CONTAINERS[@]}"; do
        rc=0
        out=$(run_on "$1" docker container inspect -f '{{.State.Running}} {{.Image}}' "$c" 2>/dev/null) || rc=$?
        [ "$rc" -eq 255 ] && return 2
        # An exited or created container is not serving.
        if [ "$rc" -eq 0 ] && [ "${out%% *}" = true ]; then
            echo "$c ${out#* }"
            return 0
        fi
    done
    return 1
}

wait_healthy() {  # wait_healthy <start>: the SECONDS value when the restart began
    local start="$1" deadline=$((SECONDS + TIMEOUT)) state sub
    log "waiting up to ${TIMEOUT}s for :$PORT to serve 'local'"
    while [ $SECONDS -lt $deadline ]; do
        if serves_local "http://localhost:$PORT"; then
            log "server is up after $((SECONDS - start))s"
            return 0
        fi
        state=$(systemctl show -p ActiveState --value "$UNIT")
        sub=$(systemctl show -p SubState --value "$UNIT")
        if [ "$state" = failed ] || [ "$sub" = auto-restart ]; then
            log "unit is $state/$sub; the server exited during startup"
            return 1
        fi
        sleep 10
    done
    log "timed out"
    return 1
}

active_since() { systemctl show -p ActiveEnterTimestampMonotonic --value "$UNIT"; }
restart_and_wait() {  # restart_and_wait [expected image id]
    local before want="${1:-}" c id start
    before=$(active_since)
    start=$SECONDS
    # Called from `restart_and_wait || ...`, where errexit is off, so every
    # step checks its own status.
    sudo systemctl restart "$UNIT" || { log "systemctl restart $UNIT failed"; return 1; }
    # The unit stops the old container (ExecStopPost and ExecStartPre run
    # launch-cluster.sh stop) before ExecStart, so whatever answers :$PORT
    # from here on is the new container.
    wait_healthy "$start" || return 1
    if [ "$(active_since)" = "$before" ]; then
        log "$UNIT did not restart (ActiveEnterTimestamp unchanged); the old server is still answering"
        return 1
    fi
    if [ -n "$want" ]; then
        if ! read -r c id < <(serving_container -); then
            log "no ${SERVING_CONTAINERS[*]} container here after the restart"
            return 1
        fi
        if [ "$id" != "$want" ]; then
            log "$c runs $id, not the expected $want"
            return 1
        fi
        log "$c runs the expected image $id"
    fi
}

wait_replica() {  # wait_replica <worker>: its :$PORT serves 'local' within $TIMEOUT
    local w="$1" deadline=$((SECONDS + TIMEOUT)) state sub
    while [ $SECONDS -lt $deadline ]; do
        if serves_local "http://$w:$PORT"; then return 0; fi
        state=$(run_on "$w" systemctl show -p ActiveState --value "$REPLICA_UNIT" 2>/dev/null) || state=""
        sub=$(run_on "$w" systemctl show -p SubState --value "$REPLICA_UNIT" 2>/dev/null) || sub=""
        if [ "$state" = failed ] || [ "$sub" = auto-restart ]; then
            log "$REPLICA_UNIT on $w is $state/$sub; the replica exited during startup"
            return 1
        fi
        sleep 10
    done
    log "timed out waiting for $w:$PORT"
    return 1
}

image_fp() {  # image_fp <node> <image id>: content fingerprint, as build-and-copy.sh compares stores
    run_on "$1" docker image inspect "$2" 2>/dev/null | python3 "$REPO/docker/image_identity.py" 2>/dev/null || true
}

restart_replica() {  # restart_replica <worker> <expected image id>
    local w="$1" want="$2" before after out c id
    before=$(run_on "$w" systemctl show -p ActiveEnterTimestampMonotonic --value "$REPLICA_UNIT") || before=""
    log "restarting $REPLICA_UNIT on $w"
    run_on "$w" sudo -n systemctl restart "$REPLICA_UNIT" \
        || { log "systemctl restart $REPLICA_UNIT on $w failed"; return 1; }
    wait_replica "$w" || return 1
    after=$(run_on "$w" systemctl show -p ActiveEnterTimestampMonotonic --value "$REPLICA_UNIT") || after=""
    if [ -z "$after" ] || [ "$after" = "$before" ]; then
        log "$REPLICA_UNIT on $w did not restart (ActiveEnterTimestamp '$before' -> '$after'); the old server is still answering"
        return 1
    fi
    out=$(serving_container "$w") || { log "no ${SERVING_CONTAINERS[*]} container on $w after the restart"; return 1; }
    read -r c id <<< "$out"
    if [ "$id" != "$want" ]; then
        log "$c on $w runs $id, not the expected $want"
        return 1
    fi
    log "$w: $c runs the expected image $id"
}

# Compare each worker's serving image with its own $IMAGE tag (the copy put the
# new image there). With --restart-replica, restart a replica that lags, once
# the head has been confirmed and that worker's checkout has moved.
check_replicas() {
    local w out rc c sid want back head_id
    head_id=$(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null) || head_id=""
    for w in "${WORKERS[@]}"; do
        rc=0; out=$(serving_container "$w") || rc=$?
        if [ "$rc" -eq 2 ]; then log "WARNING: cannot reach $w; its serving image was not checked"; continue; fi
        if [ "$rc" -ne 0 ]; then log "$w runs no vLLM container; nothing to compare"; continue; fi
        read -r c sid <<< "$out"
        want=$(run_on "$w" docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null) || want=""
        if [ -z "$want" ]; then log "WARNING: no $IMAGE image on $w; its serving image was not checked"; continue; fi
        if [ "$sid" = "$want" ]; then
            log "$w: $c runs the current $IMAGE ($sid)"
            # A replica rollback points the worker's tag back at the old image,
            # so the tag and the container agree while both lag the head.
            if [ -n "$head_id" ] && [ "$want" != "$head_id" ]; then
                hfp=$(image_fp - "$head_id") wfp=$(image_fp "$w" "$want")
                if [ -z "$hfp" ] || [ -z "$wfp" ]; then
                    log "WARNING: could not fingerprint $IMAGE on this host or $w; the replica's image content was not compared"
                elif [ "$hfp" != "$wfp" ]; then
                    log "WARNING: $w's $IMAGE ($want) differs from this host's ($head_id) in content; the replica runs an image other than the head's"
                fi
            fi
            continue
        fi
        log "WARNING: $w: $c runs $sid, but $IMAGE there is $want; restart it with: ssh $w sudo systemctl restart $REPLICA_UNIT"
        $RESTART_REPLICA || continue
        if [ -z "$REPLICA_CONTAINER" ] || [ "$c" != "$REPLICA_CONTAINER" ]; then
            log "WARNING: $w serves from $c, not the replica container '${REPLICA_CONTAINER:-none}'; --restart-replica leaves it alone"
            continue
        fi
        if [ "${MOVED[$w]:-}" != true ]; then
            log "WARNING: the $w checkout did not move to the new commit; --restart-replica leaves it alone"
            continue
        fi
        if restart_replica "$w" "$want"; then continue; fi
        # The image the replica ran just before this restart ($sid) is the
        # fallback when no pre-run image was recorded (a run without a rebuild).
        back="${SERVING[$w]:-$sid}"
        log "the replica on $w did not come up on the new image; putting $back back as $IMAGE and restarting it"
        run_on "$w" docker tag "$back" "$IMAGE" || log "WARNING: could not retag $IMAGE on $w"
        run_on "$w" sudo -n systemctl restart "$REPLICA_UNIT" || log "WARNING: second restart of $REPLICA_UNIT on $w failed"
        if wait_replica "$w"; then log "$w serves again on the old image"; else log "WARNING: $w is not serving after the second restart; see: ssh $w journalctl -u $REPLICA_UNIT"; fi
        printf '\n[update-cluster] ERROR: the head is updated to %s, but the replica on %s is on the old image (%s); the new image failed there\n' \
            "$(git rev-parse --short "$NEW_SHA")" "$w" "$back" >&2
        exit 3
    done
}

# Versions the built image must carry (local/image-pins.txt, one pkg==version per
# line, # comments allowed). A mismatch stops the run before the copy, so a
# changed version is accepted on purpose, by editing the file.
check_pins() {
    local file="$REPO/local/image-pins.txt" line pkg want got bad=0
    [ -f "$file" ] || { log "no local/image-pins.txt; skipping the version check"; return 0; }
    while IFS= read -r line; do
        line="${line%%#*}"
        line="${line//[[:space:]]/}"
        [ -n "$line" ] || continue
        pkg="${line%%==*}" want="${line#*==}"
        if [ "$pkg" = "$line" ] || [ -z "$pkg" ] || [ -z "$want" ]; then
            log "pin check failed: malformed line '$line' in local/image-pins.txt (expected pkg==version)"; bad=1; continue
        fi
        # -k: docker run proxies SIGTERM to the container instead of exiting.
        got=$(timeout -k 10 120 docker run --rm --init --entrypoint python3 "$IMAGE:latest" -c "import importlib.metadata as m; print(m.version('$pkg'))" < /dev/null 2>/dev/null) || got=""
        if [ "$got" != "$want" ]; then
            log "pin check failed: $pkg is '${got:-unknown}' in the built image, pinned to $want"
            bad=1
        else
            log "pin ok: $pkg==$got"
        fi
    done < "$file"
    return $bad
}

ASIDE=""
# Fast-forward main to $NEW_SHA. Untracked copies of files the new commit adds
# (recipes restored by hand from the fork, say) would block it; when a copy
# matches the commit, move it aside, and put it back if the update is reverted.
fast_forward() {
    local f
    ASIDE=$(mktemp -d)
    while IFS= read -r f; do
        [ -n "$f" ] && git cat-file -e "$NEW_SHA:$f" 2>/dev/null || continue
        if cmp -s "$f" <(git show "$NEW_SHA:$f"); then
            mkdir -p "$ASIDE/$(dirname "$f")"
            mv -- "$f" "$ASIDE/$f"
            log "moved untracked $f aside (same as in $(git rev-parse --short "$NEW_SHA"))"
        fi
    done < <(git ls-files --others --exclude-standard)
    if ! git merge --ff-only --quiet "$NEW_SHA"; then
        [ -z "$(ls -A "$ASIDE")" ] || cp -a "$ASIDE/." "$REPO/"
        die "fast-forward to $(git rev-parse --short "$NEW_SHA") failed (an untracked file that differs from the commit, or main has diverged from origin/main); nothing was changed"
    fi
}

declare -A MOVED=()
# Workers' checkouts. Their containers read recipes and scripts from them
# (aria-spark2 runs the replica from its own), so move them to the same commit.
# A worker whose checkout has local changes is reported and left alone.
move_worker_checkouts() {
    local w
    for w in "${WORKERS[@]}"; do
        # update-index --refresh first: a stale stat entry made reset --keep
        # refuse with "not uptodate" on aria-spark2 on 2026-12-12.
        if ssh "${SSH_OPTS[@]}" "$w" "cd $(printf '%q' "$REPO") && git fetch --quiet origin && { git update-index -q --refresh || true; } && git reset --quiet --keep $NEW_SHA"; then
            log "$w checkout moved to $(git rev-parse --short "$NEW_SHA")"
            MOVED[$w]=true
        else
            log "WARNING: could not move the $w checkout to $(git rev-parse --short "$NEW_SHA"); update it by hand"
        fi
    done
}

# Keep tags (docker tag <id> $IMAGE:keep-YYYYMMDD-<id7>) accumulate, one per
# node per image update. Retain the newest $KEEP per node and untag the rest,
# except an image that something still uses. Only the tag is removed (plain
# `docker rmi <name:tag>`, never -f and never by ID), so an image that still has
# another tag, or that a container uses, is not deleted. Every failure is a
# warning: pruning never fails a run.
prune_keeps() {  # prune_keeps <node>: node "-" is this host
    local node="$1" label out tags tag created id sid n=0 protected=" " line
    label=$(node_name "$node")
    [ "$KEEP" -gt 0 ] || return 0
    if ! out=$(run_on "$node" docker images --format '{{.Tag}} {{.ID}}' "$IMAGE"); then
        log "WARNING: could not list $IMAGE tags on $label; not pruning there"
        return 0
    fi
    # Newest first by the tag's date (when the image stopped serving), then
    # by the image's Created time as epoch seconds (Created carries mixed UTC
    # offsets, so it is not compared as text), then by tag name.
    tags=""
    while IFS= read -r tag; do
        created=$(run_on "$node" docker image inspect -f '{{.Created}}' "$IMAGE:$tag" 2>/dev/null) || created=""
        epoch=0; [ -z "$created" ] || epoch=$(date -d "$created" +%s 2>/dev/null) || epoch=0
        tags+="${tag:5:8} ${epoch:-0} $tag"$'\n'
    done < <(awk '$1 ~ /^keep-[0-9]{8}-[0-9a-f]{7}$/ {print $1}' <<< "$out" | sort -u)
    tags=$(sort -k1,1r -k2,2nr -k3,3r <<< "$tags" | awk 'NF {print $3}')
    [ -n "$tags" ] || return 0
    # Images that must stay: the tags that serve, the one just built, and
    # whatever any container (running or not) was created from.
    for tag in latest prev; do
        id=$(run_on "$node" docker image inspect -f '{{.Id}}' "$IMAGE:$tag" 2>/dev/null) || id=""
        [ -z "$id" ] || protected+="$id "
    done
    if sid=$(serving_container "$node"); then protected+="${sid#* } "; fi
    [ -z "${NEW_ID:-}" ] || protected+="$NEW_ID "
    if ! out=$(run_on "$node" bash -c 'set -o pipefail; docker ps -aq | xargs -r docker inspect -f "{{.Image}}"'); then
        log "WARNING: could not list the containers on $label; not pruning there"
        return 0
    fi
    while IFS= read -r line; do [ -z "$line" ] || protected+="$line "; done <<< "$out"
    while IFS= read -r tag; do
        n=$((n + 1))
        [ "$n" -gt "$KEEP" ] || continue
        id=$(run_on "$node" docker image inspect -f '{{.Id}}' "$IMAGE:$tag" 2>/dev/null) || id=""
        if [ -z "$id" ]; then
            log "WARNING: could not inspect $IMAGE:$tag on $label; leaving it"
        elif [[ "$protected" == *" $id "* ]]; then
            log "$label: keeping $IMAGE:$tag ($id is in use or is a current tag)"
        elif $CHECK_ONLY; then
            log "$label: would remove $IMAGE:$tag ($id)"
        elif run_on "$node" docker rmi "$IMAGE:$tag" > /dev/null; then
            log "$label: removed $IMAGE:$tag ($id)"
        else
            log "WARNING: could not remove $IMAGE:$tag on $label; run there: docker rmi $IMAGE:$tag"
        fi
    done <<< "$tags"
}
prune_all() { local n; for n in - "${WORKERS[@]}"; do prune_keeps "$n" || true; done; }

if $PRUNE_ONLY; then
    [ "$KEEP" -gt 0 ] || { log "--keep 0 disables pruning"; exit 0; }
    prune_all
    exit 0
fi

# 1. What changed upstream.
[ "$(git rev-parse --abbrev-ref HEAD)" = main ] || die "not on main"
git diff --quiet && git diff --cached --quiet || die "tracked files have local changes; commit or stash them first"
git fetch --quiet origin
OLD_SHA=$(git rev-parse HEAD)
NEW_SHA=$(git rev-parse origin/main)
# --no-renames: with rename detection, a renamed recipe would list only its
# new path, and the recipe check below would miss the old one.
CHANGED=$(git diff --name-only --no-renames "$OLD_SHA" "$NEW_SHA")

if [ "$OLD_SHA" = "$NEW_SHA" ]; then
    log "main is up to date with origin/main ($(git rev-parse --short HEAD))"
else
    log "new commits on origin/main:"
    git --no-pager log --oneline "$OLD_SHA..$NEW_SHA"
    log "files changed:"
    git --no-pager diff --stat "$OLD_SHA" "$NEW_SHA" | tail -n 40
fi

NEED_IMAGE=$FORCE_IMAGE
grep -qE "$IMAGE_PATHS_RE" <<< "$CHANGED" && NEED_IMAGE=true

# The new commits may change the active recipe. A new container name would
# leave the snapshot, :prev and the restart on different images, so stop
# before changing anything. New build_args, including none at all, mean a
# rebuild with them: the checkout still holds the old recipe until the
# fast-forward, so the new flags are kept here.
BUILD_ARGS_CHANGED=false
NEW_BUILD_ARGS_TXT=""
if [ "$OLD_SHA" != "$NEW_SHA" ] && grep -qxF "recipes/$RECIPE.yaml" <<< "$CHANGED"; then
    git cat-file -e "$NEW_SHA:recipes/$RECIPE.yaml" 2>/dev/null \
        || die "the new commits remove recipes/$RECIPE.yaml, which the active profile uses; nothing was changed"
    NEW_IMAGE=$(git show "$NEW_SHA:recipes/$RECIPE.yaml" | python3 -c 'import sys, yaml; print(yaml.safe_load(sys.stdin).get("container", ""))') \
        || die "could not read the new recipes/$RECIPE.yaml; nothing was changed"
    if [ "$NEW_IMAGE" != "$IMAGE" ]; then
        die "the new commits change recipe $RECIPE's container from '$IMAGE' to '${NEW_IMAGE:-none}'; update this image by hand"
    fi
    # Both sides one item per line, as recipe_build_args prints them.
    NEW_BUILD_ARGS_TXT=$(git show "$NEW_SHA:recipes/$RECIPE.yaml" | python3 -c 'import sys, yaml; print("\n".join(yaml.safe_load(sys.stdin).get("build_args") or []))') \
        || die "could not read build_args from the new recipes/$RECIPE.yaml; nothing was changed"
    OLD_BUILD_ARGS_TXT=$(recipe_build_args) || die "could not read build_args from recipes/$RECIPE.yaml"
    if [ "$NEW_BUILD_ARGS_TXT" != "$OLD_BUILD_ARGS_TXT" ]; then
        log "the new commits change recipe $RECIPE's build_args from '${OLD_BUILD_ARGS_TXT//$'\n'/ }' to '${NEW_BUILD_ARGS_TXT//$'\n'/ }'; rebuilding with them"
        BUILD_ARGS_CHANGED=true
        NEED_IMAGE=true
    fi
fi
log "image rebuild: $NEED_IMAGE   model re-download: $GET_MODEL"

NON_RUNTIME_RE='^(local/|\.github/|tests/|docs/|[^/]+\.md$)'
SKIP_RESTART=false
if [ "$OLD_SHA" != "$NEW_SHA" ] && ! $NEED_IMAGE && ! $GET_MODEL \
        && [ -z "$(grep -vE "$NON_RUNTIME_RE" <<< "$CHANGED" || true)" ]; then
    SKIP_RESTART=true
    log "only local/, .github/, tests/, docs/ or top-level *.md files changed: no restart needed, only the checkouts move"
    ! $RESTART_REPLICA || log "WARNING: --restart-replica is ignored, since nothing restarts"
fi

$CHECK_ONLY && exit 0

# Changes that only touch tooling, tests or docs do not alter what the running
# containers load (recipes, mods, Dockerfile inputs and scripts the unit runs
# are all outside these paths), so move the checkouts and leave the server up.
# --image or --model still takes the normal path.
if $SKIP_RESTART; then
    if ! $ASSUME_YES; then
        read -r -p "Move the checkouts to $(git rev-parse --short "$NEW_SHA") without restarting $UNIT? [y/N] " ans || ans=""
        [[ "$ans" == [yY]* ]] || { log "aborted"; exit 1; }
    fi
    fast_forward
    rmdir "$ASIDE" 2> /dev/null || true
    move_worker_checkouts
    log "updated to $(git rev-parse --short HEAD) with no restart"
    exit 0
fi
if [ "$OLD_SHA" = "$NEW_SHA" ] && ! $NEED_IMAGE && ! $GET_MODEL; then
    log "nothing to do"; exit 0
fi

# Before anything changes, record the image each node's vLLM container runs,
# so :prev can point at it. :prev used to be copied from the $IMAGE tag on every
# --image run; on 2026-12-12 a second run copied the unverified new image into
# :prev, and the rollback restored the image that had just failed. A failure
# here leaves the checkout and every image tag untouched.
declare -A SERVING=()
BUILD_ARGS=()
if $NEED_IMAGE; then
    # The image tag must be a bare repository name, since :prev and the keep
    # tags are appended to it. A profile that passes its own -t to the recipe
    # serves a different image from the recipe's `container`, which this script
    # would not rebuild. Checked only here, so --check and recipe-only updates
    # still work under those profiles.
    case "$IMAGE" in
        ""|*:*|*/*) die "recipe $RECIPE's container '$IMAGE' is not a bare local image name; update this image by hand" ;;
    esac
    for a in "${RECIPE_ARGS[@]}"; do
        case "$a" in -t|--tag|-t=*|--tag=*) die "the active profile overrides the image with $a; update this image by hand" ;; esac
    done

    if $BUILD_ARGS_CHANGED; then
        BUILD_ARGS_TXT=$NEW_BUILD_ARGS_TXT
    else
        BUILD_ARGS_TXT=$(recipe_build_args) \
            || die "could not read build_args from recipes/$RECIPE.yaml"
    fi
    [ -z "$BUILD_ARGS_TXT" ] || mapfile -t BUILD_ARGS <<< "$BUILD_ARGS_TXT"
    [ ${#BUILD_ARGS[@]} -gt 0 ] || BUILD_ARGS=(--use-wheels)

    if [ -n "${REPLICA_PROFILE:-}" ] && [ -z "$REPLICA_CONTAINER" ]; then
        die "REPLICA_PROFILE=$REPLICA_PROFILE is set, but $LAB/profiles/$REPLICA_PROFILE.env is missing or has no --name; cannot tell which container serves on the workers"
    fi

    # A container that exists can still be one systemd is restarting on a bad
    # image, so this host's image counts only while :8001 serves `local`.
    serves_local "http://localhost:$PORT" \
        || die "this host's :$PORT does not serve 'local', so its image is not known to be good; get $UNIT serving before updating"
    read -r c id < <(serving_container -) \
        || die "no running ${SERVING_CONTAINERS[*]} container here although :$PORT serves; check what is serving"
    SERVING[-]=$id
    log "this host: $c runs $id"
    for w in "${WORKERS[@]}"; do
        # Without this, an unreachable worker reads as one with no container.
        run_on "$w" true || die "cannot reach $w over ssh; nothing was changed"
        rc=0; out=$(serving_container "$w") || rc=$?
        [ "$rc" -eq 2 ] && die "lost ssh to $w while reading its container; nothing was changed"
        if [ "$rc" -eq 0 ]; then
            read -r c id <<< "$out"
            # A replica serves its own :8001; a cluster worker has no API and
            # rides on the head's check above.
            if [ "$c" != "$CLUSTER_CONTAINER" ] && ! serves_local "http://$w:$PORT"; then
                die "$w runs $c, but its :$PORT does not serve 'local', so its image is not known to be good; nothing was changed"
            fi
            log "$w: $c runs $id"
            SERVING[$w]=$id
        elif run_on "$w" docker image inspect -f '{{.Id}}' "${SERVING[-]}" > /dev/null 2>&1; then
            log "$w runs no vLLM container; its :prev will be this host's serving image"
            SERVING[$w]=${SERVING[-]}
        else
            die "$w runs no vLLM container and lacks this host's serving image ${SERVING[-]}; nothing was changed"
        fi
    done
fi

if ! $ASSUME_YES; then
    read -r -p "Apply and restart $UNIT? :$PORT goes down for the model load. [y/N] " ans || ans=""
    [[ "$ans" == [yY]* ]] || { log "aborted"; exit 1; }
fi

TAGGED_PREV=false
revert() {
    # Nothing here may exit: rollback calls revert from the right of `||`,
    # where errexit applies, and must still go on to restart the head.
    log "reverting to $(git rev-parse --short "$OLD_SHA")"
    git reset --quiet --hard "$OLD_SHA" \
        || log "WARNING: git reset --hard $OLD_SHA failed; the checkout may not be at the old commit"
    if [ -n "$ASIDE" ] && [ -n "$(ls -A "$ASIDE")" ]; then
        if cp -a "$ASIDE/." "$REPO/"; then
            log "restored the untracked files moved aside"
        else
            log "WARNING: could not restore the untracked files moved aside; they are in $ASIDE"
        fi
    fi
    if $TAGGED_PREV; then
        # Point each node's $IMAGE and :prev at the image it served before
        # the run (not at :prev, which the copy may have replaced on a
        # worker, nor at the pre-run $IMAGE tag, which can be a bad image).
        # A failure is reported, never fatal: in split mode a worker's tags
        # have no bearing on the head serving.
        log "pointing $IMAGE and $IMAGE:prev back at each node's serving image"
        local n
        for n in - "${WORKERS[@]}"; do
            if ! { run_on "$n" docker tag "${SERVING[$n]}" "$IMAGE" && run_on "$n" docker tag "${SERVING[$n]}" "$IMAGE:prev"; }; then
                log "WARNING: could not point $IMAGE and $IMAGE:prev back at ${SERVING[$n]} on $(node_name "$n"); run there: docker tag ${SERVING[$n]} $IMAGE; docker tag ${SERVING[$n]} $IMAGE:prev"
            fi
        done
    fi
}

rollback() {
    revert
    if restart_and_wait "${SERVING[-]:-}"; then
        die "update failed; rolled back and the previous version is serving"
    fi
    die "update failed and the rollback did not come up either; see: journalctl -u $UNIT"
}

# 2. Fast-forward.
fast_forward

# 3. Image. The running containers keep the old image, so this runs while
# the current model still serves. Each node's serving image becomes its :prev,
# plus a dated keep tag that later runs never overwrite. From here on, a
# failure reverts the checkout so a rerun does not find "nothing to do".
KEEPS=()
if $NEED_IMAGE; then
    TAGGED=$(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null || true)
    if [ "$TAGGED" != "${SERVING[-]}" ]; then
        log "WARNING: $IMAGE here is ${TAGGED:-missing}, not the serving ${SERVING[-]}; :prev takes the serving image"
    fi
    KEEP_DATE=$(date +%Y%m%d)
    for n in - "${WORKERS[@]}"; do
        id=${SERVING[$n]}
        keep="$IMAGE:keep-$KEEP_DATE-$(cut -c8-14 <<< "$id")"
        log "$(node_name "$n"): tagging $id as $IMAGE:prev and $keep"
        if ! { run_on "$n" docker tag "$id" "$IMAGE:prev" && run_on "$n" docker tag "$id" "$keep"; }; then
            revert
            die "tagging failed on $(node_name "$n"); reverted the checkout, and $IMAGE was not changed"
        fi
        [[ " ${KEEPS[*]} " == *" $keep "* ]] || KEEPS+=("$keep")
    done
    TAGGED_PREV=true
    log "building $IMAGE:latest: build-and-copy.sh ${BUILD_ARGS[*]}"
    # -t with :latest, not the bare name: build-and-copy.sh copies with
    # `docker save "$IMAGE_TAG"`, and a bare name exports every tag, so a
    # worker's :prev and keep tags were replaced with this host's, and every
    # keep image was copied on each run.
    #
    # Build and copy are separate runs. Without -c, build-and-copy.sh resolves
    # no hosts and copies nothing; the second run, with --no-build -c, takes its
    # hosts from .env the same way the combined run did and never reaches the
    # prebuilt-pull path (that needs NO_BUILD=false). This lets the pins be
    # checked while no node has the new image.
    if ! ./build-and-copy.sh -t "$IMAGE:latest" "${BUILD_ARGS[@]}"; then
        revert
        die "build failed; reverted the checkout and $IMAGE to the serving images; nothing was copied"
    fi
    check_pins || { revert; die "the built image does not match local/image-pins.txt; reverted. Nothing was copied or restarted. To accept the new version, edit local/image-pins.txt"; }
    # With no workers, -c finds no hosts and exits 1, which would revert a good build.
    if [ ${#WORKERS[@]} -gt 0 ]; then
        log "copying $IMAGE:latest to the workers"
        if ! ./build-and-copy.sh -t "$IMAGE:latest" --no-build -c; then
            revert
            die "copy failed; reverted the checkout and $IMAGE to the serving images"
        fi
    else
        log "no worker nodes in .env; nothing to copy"
    fi
    NEW_ID=$(docker image inspect -f '{{.Id}}' "$IMAGE") || { revert; die "no $IMAGE image here after the build; reverted"; }
    log "built $IMAGE $NEW_ID"
fi

# 4. Model.
if $GET_MODEL; then
    log "downloading $MODEL to all nodes"
    if ! ./hf-download.sh "$MODEL" -c; then
        revert
        die "model download failed; reverted, and the running server was not touched"
    fi
fi

# 5. Check the unit's command against the new recipe before taking the server down.
log "dry run of the unit's command"
if ! "$LAB/bin/serve-cluster.sh" --dry-run > /dev/null; then
    revert
    die "dry run failed against the new recipe; reverted, and the running server was not touched"
fi
# The replica runs its own profile; check it against the new recipes too, here,
# since the workers' checkouts only move after the head is confirmed.
if [ -n "${REPLICA_PROFILE:-}" ] && [ -f "$LAB/profiles/$REPLICA_PROFILE.env" ]; then
    log "dry run of the replica profile ($REPLICA_PROFILE)"
    if ! LAB_PROFILE="$LAB/profiles/$REPLICA_PROFILE.env" "$LAB/bin/serve-cluster.sh" --dry-run > /dev/null; then
        revert
        die "dry run of replica profile $REPLICA_PROFILE failed against the new recipe; reverted, and no server was touched"
    fi
fi

# 6. Restart and confirm, with Helios' lane and restart alerts silenced for the
# planned outage (lab silence; ended on exit, including after a rollback).
SILENCE=""
REPLICA_MINUTES=0
$RESTART_REPLICA && REPLICA_MINUTES=$(( 2 * TIMEOUT / 60 ))  # a failed restart and its rollback each wait up to TIMEOUT
end_silence() {
    [ -n "$SILENCE" ] || return 0
    # shellcheck disable=SC2086
    "$LAB/lab" silence end $SILENCE --what "update-cluster.sh" || true
    SILENCE=""
}
if [ -x "$LAB/lab" ]; then
    SILENCE=$("$LAB/lab" silence begin --what "update-cluster.sh to $(git rev-parse --short HEAD)" \
        --minutes $(( 2 * TIMEOUT / 60 + 10 + REPLICA_MINUTES ))) || true
    trap end_silence EXIT
fi
log "restarting $UNIT"
restart_and_wait "${NEW_ID:-}" || rollback

log "updated to $(git rev-parse --short HEAD)"

# 7. Workers' checkouts.
move_worker_checkouts

check_replicas

# Once main carries local/update-cluster.sh, the root copy becomes a symlink to it.
if [ -f local/update-cluster.sh ] && [ ! -L update-cluster.sh ]; then
    ln -sfn local/update-cluster.sh update-cluster.sh
    log "update-cluster.sh now links to local/update-cluster.sh"
fi
if $TAGGED_PREV; then
    log "previous images kept as $IMAGE:prev and ${KEEPS[*]}; older keep tags beyond the newest $KEEP are pruned (--keep 0 disables)"
fi
prune_all
exit 0
