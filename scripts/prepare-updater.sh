#!/usr/bin/env bash
# Run from the installation directory on the Docker host.
# Only provision the public release key and refresh the existing updater.
set -euo pipefail
umask 077
readonly key='AAAAC3NzaC1lZDI1NTE5AAAAIMcNgV2t+z41klmjR2nfnGcFpmLuQNwx3KjzUP23iUON'
readonly fingerprint='SHA256:Fk1ohkWqz0c5Hajl84GEQhyLQ+eSDaoA6ewc8PWO99M'

die() { printf 'Updater preparation stopped. %s\n' "$1" >&2; exit 1; }
[[ $# == 0 && -d .git && -f VERSION && -f .env && ! -L .env && ! -L .update ]] ||
    die "Run this script from the platform installation directory."
version=$(cat VERSION)
case "$version" in
    1.53.2|1.53.3) ;;
    *) die "Only versions 1.53.2 and 1.53.3 need this preparation." ;;
esac
actual=$(printf 'ssh-ed25519 %s\n' "$key" | ssh-keygen -lf - -E sha256 | awk '{print $2}') ||
    die "Install the OpenSSH client to check the release key."
[[ "$actual" == "$fingerprint" ]] || die "Release key fingerprint mismatch."

# Share the update job's lock. Never clear an existing lock, even if stale.
mkdir -p .update
mkdir .update/lock 2>/dev/null || die "The updater is locked. Wait for the current update to finish."
tmp=
cleanup() {
    if [[ -n "$tmp" ]]; then rm -f -- "$tmp"; fi
    rmdir .update/lock
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Read only unambiguous installer settings. Never execute or print .env.
setting() {
    awk -v name="$1" '
        $0 ~ "^[[:space:]]*(export[[:space:]]+)?" name "[[:space:]]*=" {
            if (++count > 1 || index($0, name "=") != 1) exit 1
            sub(/\r$/, "")
            print substr($0, length(name)+2)
        }
    ' .env || die "Check the format and uniqueness of $1 in .env."
}
configured=$(setting WL_VENDOR_PUBKEY)
[[ -z "$configured" || "$configured" == "$key" ]] || die "A different release key is configured."
channel=$(setting WL_CHANNEL)
[[ "${channel:-main}" == main ]] || die "Only the main channel is supported."
compose=$(setting COMPOSE_FILE)
compose=${compose:-docker-compose.yml}
case "$compose" in
    docker-compose.yml|docker-compose.cloudflare.yml) ;;
    *) die "Unsupported COMPOSE_FILE." ;;
esac
[[ -f "$compose" && ! -L "$compose" ]] || die "Check the Compose file in the installation directory."
repo=$(pwd -P)
directory=$(setting WL_REPO_DIR)
[[ "${directory:-/opt/psp-crypto}" == "$repo" ]] || die "WL_REPO_DIR does not match this installation."

# Compose must use the host's installation settings, including its project
# name. Ignore shell overrides and suppress diagnostics that could print them.
engine() { env -i PATH="$PATH" HOME="$HOME" docker "$@" 2>/dev/null; }
dc() { engine compose --project-directory "$repo" --env-file .env -f "$compose" "$@"; }
check_idle() {
    [[ ! -e .update/pg153-lock && ! -e .update/pg153 ]] || die "Check the pending database operation first."
    if [[ -e .update/status.json ]]; then
        [[ -f .update/status.json && ! -L .update/status.json ]] || die "Check the updater status file."
        grep -Eq '"state"[[:space:]]*:[[:space:]]*"(done|idle|failed)"' .update/status.json ||
            die "Wait for the current update to finish."
    fi
    local job
    job=$(engine ps -aq --filter 'name=^/wl-updater-job$') || die "Cannot query Docker."
    [[ -z "$job" ]] || die "Wait for the current update job to finish."
}
check_updater() {
    local live
    cid=$(dc ps -q updater) || die "Cannot find this Compose project."
    [[ "$cid" =~ ^[a-f0-9]{64}$ ]] || die "Expected exactly one running updater."
    live=$(engine inspect -f '{{.State.Running}} {{.Image}} {{index .Config.Labels "com.docker.compose.service"}}' "$cid") ||
        die "Cannot inspect the updater."
    [[ "$live" == "true $image updater" ]] || die "The running updater and the local image must match."
    # Compare inside the running container. Never dump its environment.
    runtime=$(engine exec "$cid" sh -ec '
        [ "$REPO_DIR" = "$1" ] && [ "$WL_CHANNEL" = main ] &&
            [ "$(cat "$REPO_DIR/VERSION")" = "$2" ] || exit 1
        case "${WL_VENDOR_PUBKEY:-}" in
            "") echo missing ;;
            "$3") echo ready ;;
            *) exit 1 ;;
        esac
    ' sh "$repo" "$version" "$key") || die "Check the running updater directory, channel, version and release key."
    [[ "$runtime" == ready || "$runtime" == missing ]] || die "Cannot confirm the release key."
}

check_idle
image=$(engine image inspect -f '{{.Id}}' whitelabel-updater) || die "Missing local updater image."
[[ "$image" =~ ^sha256:[a-f0-9]{64}$ ]] || die "Cannot identify the local updater image."
check_updater
if [[ -z "$configured" ]]; then
    # Write beside .env to make the replacement atomic and retain ownership.
    tmp=$(mktemp ./.env.updater.XXXXXXXX)
    cp -p .env "$tmp"
    chmod 600 "$tmp"
    if grep -q '^WL_VENDOR_PUBKEY=' .env; then
        sed "s|^WL_VENDOR_PUBKEY=.*|WL_VENDOR_PUBKEY=$key|" .env > "$tmp"
    else
        printf '\nWL_VENDOR_PUBKEY=%s\n' "$key" >> "$tmp"
    fi
    check_idle
    mv -f -- "$tmp" .env
    tmp=
fi
if [[ "$runtime" == missing ]]; then
    check_idle
    old=$cid
    dc up -d --no-build --pull never --no-deps --force-recreate updater >/dev/null ||
        die "The key is saved. Check the updater service before retrying."
    check_updater
    [[ "$cid" != "$old" && "$runtime" == ready ]] || die "The new updater did not load the release key."
fi
printf 'Updater ready. Verified release key %s. Open Configuration -> Updates in the admin panel.\n' "$fingerprint"
