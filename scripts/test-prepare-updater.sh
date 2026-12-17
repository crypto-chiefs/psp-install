#!/usr/bin/env bash
# Offline tests. Only a synthetic installation and a mock Docker CLI are used.
set -euo pipefail
cd "$(dirname "$0")/.."
helper="$PWD/scripts/prepare-updater.sh"
bash -n "$helper"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cd -P "$tmp"
mkdir bin
export PATH="$PWD/bin:$PATH"
cat > bin/docker <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
echo fixture-secret >&2
echo "$1" >> calls
image=sha256:$(printf '%064d' 3)
cid=$(printf '%064d' 1)
if [[ -e recreated ]]; then cid=$(printf '%064d' 2); fi
case "$1" in
    ps)
        [[ "$*" == 'ps -aq --filter name=^/wl-updater-job$' ]]
        if [[ -e job ]]; then echo 001; fi ;;
    image)
        [[ "$*" == "image inspect -f {{.Id}} whitelabel-updater" ]]
        echo "$image" ;;
    compose)
        [[ "$2" == --project-directory && "$3" == "$PWD" && "$4" == --env-file &&
            "$5" == .env && "$6" == -f && "$7" == "$(cat expected-file)" ]]
        shift 7
        if [[ "$*" == 'ps -q updater' ]]; then
            echo "$cid"
            if [[ -e duplicate ]]; then echo "$cid"; fi
        else
            [[ "$*" == 'up -d --no-build --pull never --no-deps --force-recreate updater' ]]
            [[ -d .update/lock ]]
            echo 'up' >> restarts
            [[ ! -f fail-up ]]
            touch recreated
            if [[ ! -f ignore-key ]]; then
                sed -n 's/^WL_VENDOR_PUBKEY=//p' .env > runtime
            fi
        fi ;;
    inspect)
        [[ "$4" == "$cid" ]]
        if [[ -e wrong-image ]]; then image=other; fi
        echo "true $image updater" ;;
    exec)
        [[ "$2" == "$cid" ]]
        shift 2
        export REPO_DIR="$PWD" WL_CHANNEL=main WL_VENDOR_PUBKEY="$(cat runtime)"
        if [[ -e bad-channel ]]; then WL_CHANNEL=other; fi
        exec "$@" ;;
    *) exit 1 ;;
esac
MOCK
chmod +x bin/docker
[[ "$(command -v docker)" == "$PWD/bin/docker" ]]
fixture() {
    cd "$tmp"
    local dir
    dir=$(mktemp -d ./instance.XXXXXXXX)
    cd -P "$dir"
    mkdir .git .update
    echo "$1" > VERSION
    echo "$2" > expected-file
    touch "$2" runtime
    printf 'WL_REPO_DIR=%s\nWL_CHANNEL=main\nFIXTURE=fixture-secret\n' "$PWD" > .env
    if [[ "$2" != docker-compose.yml ]]; then echo "COMPOSE_FILE=$2" >> .env; fi
}
run() {
    local code=0
    bash "$helper" > output 2>&1 || code=$?
    if grep -q 'fixture-secret' output; then echo 'Unexpected disclosure' >&2; exit 1; fi
    if [[ "$1" == pass ]]; then
        [[ "$code" == 0 ]] || { cat output >&2; exit 1; }
    else
        [[ "$code" != 0 ]] || { echo 'Expected rejection' >&2; exit 1; }
    fi
}
for version in 1.53.2 1.53.3; do
    for file in docker-compose.yml docker-compose.cloudflare.yml; do
        fixture "$version" "$file"
        if [[ "$version" == 1.53.3 ]]; then echo WL_VENDOR_PUBKEY= >> .env; fi
        run pass
        [[ "$(cat restarts)" == up && ! -e .update/lock ]]
        grep -Fxq FIXTURE=fixture-secret .env
        [[ "$(grep -c '^WL_VENDOR_PUBKEY=' .env)" == 1 ]]
        key=$(cat runtime)
        [[ -n "$key" ]]
        grep -Fxq "WL_VENDOR_PUBKEY=$key" .env
        printf 'ssh-ed25519 %s\n' "$key" | ssh-keygen -lf - -E sha256 |
            grep -Fq 'SHA256:Fk1ohkWqz0c5Hajl84GEQhyLQ+eSDaoA6ewc8PWO99M'
        cp .env saved
        run pass
        cmp -s saved .env
        [[ "$(cat restarts)" == up ]]
        echo "ok $version $file"
    done
done
for flag in key key-runtime duplicate-key wrong-file wrong-channel wrong-version lock status pg job wrong-image duplicate bad-channel; do
    fixture 1.53.2 docker-compose.yml
    case "$flag" in
        key) echo WL_VENDOR_PUBKEY=other >> .env ;;
        key-runtime) echo other > runtime ;;
        duplicate-key) printf 'WL_VENDOR_PUBKEY=\nexport WL_VENDOR_PUBKEY=\n' >> .env ;;
        wrong-file) echo COMPOSE_FILE=other.yml >> .env ;;
        wrong-channel) sed 's/=main$/=other/' .env > alt && mv alt .env ;;
        wrong-version) echo 1.53.4 > VERSION ;;
        lock) mkdir .update/lock ;;
        status) echo '{"state":"running"}' > .update/status.json ;;
        pg) mkdir .update/pg153-lock ;;
        *) touch "$flag" ;;
    esac
    cp .env saved
    run fail
    cmp -s saved .env
    [[ ! -f restarts ]]
    if [[ "$flag" == lock ]]; then [[ -d .update/lock ]]; else [[ ! -d .update/lock ]]; fi
done
fixture 1.53.2 docker-compose.yml
echo "WL_VENDOR_PUBKEY=$key" >> .env
run pass
[[ "$(cat runtime)" == "$key" ]]
for flag in fail-up ignore-key; do
    fixture 1.53.3 docker-compose.cloudflare.yml
    touch "$flag"
    run fail
    [[ ! -d .update/lock ]]
done
echo 'ok conflicts, locks, idempotence, stopped jobs and runtime verification'
