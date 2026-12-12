#!/usr/bin/env bash
# Update the Aria vLLM cluster (aria-vllm-recipe.service) from origin, the
# jfreed-dev fork of eugr/spark-vllm-docker, then restart it and confirm it
# serves. The fork's main is eugr's main plus fork-only commits; its Sync
# upstream workflow merges eugr's changes in.
#
# Steps: fetch and show new commits, fast-forward main, rebuild and copy the
# image when build inputs changed (tagging the serving image :prev, plus a
# dated keep tag, on every node first), optionally re-download the model, dry-run the unit's command, restart
# the unit, and wait for :8001 to answer with the `local` alias. If the new
# version does not come up, it rolls back to the old commit and the :prev image,
# restarts, and exits non-zero. After a successful update, every worker's
# checkout is moved to the same commit.
#
# Tracked in the fork as local/update-cluster.sh; the repo root holds an
# untracked symlink to it (ignored through .git/info/exclude).
#
# Usage: ./update-cluster.sh [--yes] [--check] [--image] [--model] [--timeout SEC]
#   --check     show pending upstream changes and exit
#   --yes       skip the confirmation prompt
#   --image     rebuild and copy the image even if no build inputs changed
#   --model     re-download the model to every node (hf-download.sh -c)
#   --timeout   seconds to wait for the server after a restart (default 1800)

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
IMAGE=$(python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["container"])' "$REPO/recipes/$RECIPE.yaml" 2>/dev/null \
    || sed -n 's/^container:[[:space:]]*//p' "$REPO/recipes/$RECIPE.yaml")
PORT=8001
# Paths whose changes mean the image must be rebuilt.
IMAGE_PATHS_RE='^(docker/|Dockerfile|build-and-copy\.sh|wheels/|fastsafetensors.*\.patch)'

ASSUME_YES=false CHECK_ONLY=false FORCE_IMAGE=false GET_MODEL=false TIMEOUT=1800
while [ $# -gt 0 ]; do
    case "$1" in
        --yes|-y)  ASSUME_YES=true ;;
        --check)   CHECK_ONLY=true ;;
        --image)   FORCE_IMAGE=true ;;
        --model)   GET_MODEL=true ;;
        --timeout) TIMEOUT="${2:?--timeout needs seconds}"; shift ;;
        -h|--help) sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

log() { printf '\n[update-cluster] %s\n' "$*"; }
die() { printf '\n[update-cluster] ERROR: %s\n' "$*" >&2; exit 1; }

cd "$REPO"

# Worker nodes: every CLUSTER_NODES entry except this host's LOCAL_IP.
# shellcheck disable=SC1091
. ./.env
IFS=, read -r -a NODES <<< "${CLUSTER_NODES:?CLUSTER_NODES missing from .env}"
WORKERS=()
for n in "${NODES[@]}"; do [ "$n" = "${LOCAL_IP:-}" ] || WORKERS+=("$n"); done

on_all_nodes() {  # run a command here and on every worker
    "$@"
    for w in "${WORKERS[@]}"; do ssh "$w" "$(printf '%q ' "$@")"; done
}

wait_healthy() {
    local deadline=$((SECONDS + TIMEOUT)) state
    log "waiting up to ${TIMEOUT}s for :$PORT to serve 'local'"
    while [ $SECONDS -lt $deadline ]; do
        if curl -sf -m 5 "http://localhost:$PORT/v1/models" \
            | python3 -c 'import json,sys; sys.exit(0 if "local" in {m["id"] for m in json.load(sys.stdin)["data"]} else 1)' \
            2>/dev/null; then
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

restart_and_wait() {
    start=$SECONDS
    sudo systemctl restart "$UNIT"
    wait_healthy
}

# 1. What changed upstream.
[ "$(git rev-parse --abbrev-ref HEAD)" = main ] || die "not on main"
git diff --quiet && git diff --cached --quiet || die "tracked files have local changes; commit or stash them first"
git fetch --quiet origin
OLD_SHA=$(git rev-parse HEAD)
NEW_SHA=$(git rev-parse origin/main)
CHANGED=$(git diff --name-only "$OLD_SHA" "$NEW_SHA")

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
log "image rebuild: $NEED_IMAGE   model re-download: $GET_MODEL"

$CHECK_ONLY && exit 0
if [ "$OLD_SHA" = "$NEW_SHA" ] && ! $NEED_IMAGE && ! $GET_MODEL; then
    log "nothing to do"; exit 0
fi

if ! $ASSUME_YES; then
    read -r -p "Apply and restart $UNIT? :$PORT goes down for the model load. [y/N] " ans
    [[ "$ans" == [yY]* ]] || { log "aborted"; exit 1; }
fi

# 2. Fast-forward. Untracked copies of files the new commit adds (recipes
# restored by hand from the fork, say) would block it; when a copy matches the
# commit, move it aside, and put it back if the update is reverted.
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

# 3. Image. The running containers keep the old image, so this runs while
# the current model still serves.
#
# :prev comes from the image the serving container runs, not from the $IMAGE
# tag. On 2026-12-12 a second --image run copied the unverified new image from
# $IMAGE into :prev, so the rollback restored the image that had just failed.
# A dated keep tag is left as well, and later runs never overwrite it.
TAGGED_PREV=false
KEEP=""
if $NEED_IMAGE; then
    SERVING_CONTAINER="${CONTAINER_NAME:-vllm_node}"
    SERVING=$(docker inspect -f '{{.Image}}' "$SERVING_CONTAINER" 2>/dev/null) \
        || die "no $SERVING_CONTAINER container here, so the serving image is unknown; start $UNIT first, or tag $IMAGE:prev by hand"
    TAGGED=$(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null || true)
    if [ "$TAGGED" != "$SERVING" ]; then
        log "WARNING: $IMAGE is ${TAGGED:-missing}, but $SERVING_CONTAINER runs $SERVING; :prev takes the serving image"
    fi
    KEEP="$IMAGE:keep-$(date +%Y%m%d)-$(cut -c8-14 <<< "$SERVING")"
    log "checking that every node has the serving image $SERVING"
    on_all_nodes docker image inspect -f '{{.Id}}' "$SERVING" > /dev/null
    log "tagging the serving image as $IMAGE:prev and $KEEP on all nodes"
    on_all_nodes docker tag "$SERVING" "$IMAGE:prev"
    on_all_nodes docker tag "$SERVING" "$KEEP"
    TAGGED_PREV=true
    # The default build, the same kind as the serving vllm-node image (torch
    # 2.14.0). --exp-b12x without local-build flags pulls eugr's prebuilt B12X
    # image instead (the 2026-11-02 build, torch 2.13.0), whose InstantTensor
    # lacks _determine_buffer_size, so the recipe's --load-format instanttensor
    # fails at startup.
    log "building and copying $IMAGE"
    ./build-and-copy.sh -t "$IMAGE" -c
fi

# 4. Model.
if $GET_MODEL; then
    log "downloading $MODEL to all nodes"
    ./hf-download.sh "$MODEL" -c
fi

revert() {
    log "reverting to $(git rev-parse --short "$OLD_SHA")"
    git reset --quiet --hard "$OLD_SHA"
    if [ -n "$(ls -A "$ASIDE")" ]; then
        cp -a "$ASIDE/." "$REPO/"
        log "restored the untracked files moved aside"
    fi
    if $TAGGED_PREV; then
        on_all_nodes docker tag "$IMAGE:prev" "$IMAGE"
    fi
}

rollback() {
    revert
    if restart_and_wait; then
        die "update failed; rolled back and the previous version is serving"
    fi
    die "update failed and the rollback did not come up either; see: journalctl -u $UNIT"
}

# 5. Check the unit's command against the new recipe before taking the server down.
log "dry run of the unit's command"
if ! "$LAB/bin/serve-cluster.sh" --dry-run > /dev/null; then
    revert
    die "dry run failed against the new recipe; reverted, and the running server was not touched"
fi

# 6. Restart and confirm, with Helios' lane and restart alerts silenced for the
# planned outage (lab silence; ended on exit, including after a rollback).
SILENCE=""
end_silence() {
    [ -n "$SILENCE" ] || return 0
    # shellcheck disable=SC2086
    "$LAB/lab" silence end $SILENCE --what "update-cluster.sh" || true
    SILENCE=""
}
if [ -x "$LAB/lab" ]; then
    SILENCE=$("$LAB/lab" silence begin --what "update-cluster.sh to $(git rev-parse --short HEAD)" \
        --minutes $(( 2 * TIMEOUT / 60 + 10 ))) || true
    trap end_silence EXIT
fi
log "restarting $UNIT"
restart_and_wait || rollback

log "updated to $(git rev-parse --short HEAD)"

# 7. Workers' checkouts. Their containers read recipes and scripts from them
# (aria-spark2 runs the replica from its own), so move them to the same commit.
# A worker whose checkout has local changes is reported and left alone.
for w in "${WORKERS[@]}"; do
    if ssh "$w" "cd $(printf '%q' "$REPO") && git fetch --quiet origin && git reset --quiet --keep $NEW_SHA"; then
        log "$w checkout moved to $(git rev-parse --short "$NEW_SHA")"
    else
        log "WARNING: could not move the $w checkout to $(git rev-parse --short "$NEW_SHA"); update it by hand"
    fi
done

# Once main carries local/update-cluster.sh, the root copy becomes a symlink to it.
if [ -f local/update-cluster.sh ] && [ ! -L update-cluster.sh ]; then
    ln -sfn local/update-cluster.sh update-cluster.sh
    log "update-cluster.sh now links to local/update-cluster.sh"
fi
$TAGGED_PREV && log "old image kept as $IMAGE:prev and $KEEP on all nodes; remove them with: docker rmi $IMAGE:prev $KEEP (on each node)"
exit 0
