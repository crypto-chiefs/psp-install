#!/usr/bin/env bash
# Offline installer checks. Optional args: White Label checkout and legacy ref.
# With the checkout, validate both Compose definitions with Docker Compose.
set -euo pipefail
cd "$(dirname "$0")/.."
installer=scripts/install.sh
bash -n "$installer"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

# Only load the installer helpers and the .env writer. Never run setup, git
# clone, license checks, DNS changes, or any command that starts a container.
sed '/^# --- platform detection /,$d' "$installer" > "$tmp/setup.inc"
sed -n '/^# --- \.env /,/^# --- build and start /p' "$installer" > "$tmp/write.inc"
cat > "$tmp/run" <<'EOF'
set -euo pipefail
cd "$WL_DIR"
source setup.inc
BOOTSTRAP_DOMAIN=bootstrap.example.com
CF_TUNNEL_TOKEN=fixture
NGROK_DOMAIN=""
NGROK_AUTHTOKEN=""
case "$1" in
    fallback) have() { return 1; } ;;
    duplicate) rand_hex() { printf '%064d\n' 1; } ;;
    broken) rand_hex() { return 1; } ;;
esac
old_umask="$(umask)"
source write.inc
[[ "$(umask)" == "$old_umask" ]]
if [[ "$1" != existing ]]; then
    [[ -z "${WL_PGDATA_VOLUME:-}${WL_PGDATA_EXTERNAL:-}" ]]
    [[ -z "${POSTGRES_PASSWORD:-}${WL_OWNER_PASSWORD:-}${WL_APP_PASSWORD:-}${FORMANCE_DB_PASSWORD:-}" ]]
fi
EOF
# Synthetic, correctly shaped SSH public field.
pub="AAAAC3NzaC1lZDI1NTE5AAAAI$(printf '%043d' 0 | tr 0 A)"
hosts='gateway.example.com, other.example.com'
generate() {
    env -i PATH="$PATH" HOME="$tmp" WL_DIR="$tmp" WL_MODE="$1" \
        WL_LICENSE_KEY=fixture CF_HOSTNAME=psp.example.com \
        WL_VENDOR_PUBKEY="$3" CRYPTOCHIEF_ALLOWED_HOSTS="$4" \
        WL_PGDATA_VOLUME=ignored WL_PGDATA_EXTERNAL=true \
        POSTGRES_PASSWORD=ignored WL_OWNER_PASSWORD=ignored WL_APP_PASSWORD=ignored \
        FORMANCE_DB_PASSWORD=ignored bash "$tmp/run" "$2" > /dev/null
}
reject() {
    if generate "$@" 2>/dev/null; then
        echo "Expected the installer to reject the input" >&2
        exit 1
    fi
    [[ ! -f "$tmp/.env" ]]
}

for stack in legacy split; do
    if [[ -n "${1:-}" ]]; then
        for file in docker-compose.yml docker-compose.cloudflare.yml; do
            if [[ "$stack" == legacy ]]; then
                git -C "$1" show "${2:-v1.53.2}:$file" > "$tmp/$file"
            else
                cp "$1/$file" "$tmp/$file"
            fi
        done
    elif [[ "$stack" == legacy ]]; then
        echo "      POSTGRES_PASSWORD: required" > "$tmp/docker-compose.yml"
    else
        echo "      WL_OWNER_PASSWORD: required" > "$tmp/docker-compose.yml"
    fi
    if [[ -z "${1:-}" ]]; then
        cp "$tmp/docker-compose.yml" "$tmp/docker-compose.cloudflare.yml"
    fi
    for mode in local server cloudflare; do
        method=normal
        [[ "$mode" != local ]] || method=fallback
        generate "$mode" "$method" "$pub" "$hosts"
        file="$tmp/.env"
        grep -Fxq "WL_VENDOR_PUBKEY=$pub" "$file"
        grep -Fxq "CRYPTOCHIEF_ALLOWED_HOSTS=$hosts" "$file"
        expected=1
        [[ "$stack" == legacy ]] || expected=4
        awk -F= -v expected="$expected" '
            /^(POSTGRES|WL_OWNER|WL_APP|FORMANCE_DB)_PASSWORD=/ {
                if (NF != 2 || length($2) != 64 || $2 ~ /[^0-9a-f]/ || names[$1]++ || seen[$2]++) exit 1
                count++
            }
            END { if (count != expected || !names["POSTGRES_PASSWORD"]) exit 1 }
        ' "$file"
        case "$mode" in
            local) grep -Fxq APP_ENV=development "$file" ;;
            server) grep -Fxq WL_WIZARD_BIND=127.0.0.1 "$file" ;;
            cloudflare) grep -Fxq COMPOSE_FILE=docker-compose.cloudflare.yml "$file" ;;
        esac
        if [[ -n "${1:-}" ]]; then
            (cd "$tmp"; unset COMPOSE_FILE POSTGRES_PASSWORD WL_OWNER_PASSWORD WL_APP_PASSWORD FORMANCE_DB_PASSWORD WL_PGDATA_VOLUME WL_PGDATA_EXTERNAL
                docker compose config --quiet)
        fi
        cp "$file" "$tmp/saved"
        generate "$mode" existing "" "" 2>/dev/null
        cmp -s "$file" "$tmp/saved"
        rm "$file"
        echo "ok $stack $mode"
    done
done
reject local normal wrong ""
reject server normal "$pub" $'bad\nname'
reject server broken "$pub" ""
reject server duplicate "$pub" ""
rm "$tmp/docker-compose.cloudflare.yml"
reject cloudflare normal "$pub" ""
generate local normal "" "" 2>/dev/null
grep -Fxq WL_VENDOR_PUBKEY= "$tmp/.env"
echo 'ok input checks, generator failures, existing installations and optional updater key'
