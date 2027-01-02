#!/bin/sh
# Checks the container's settings, updates the database, then starts the app.
set -eu

fail() {
    echo "simple_ledger: $1" >&2
    exit 1
}

[ -n "${APP_ORIGIN:-}" ] || fail "Set APP_ORIGIN to the address people open, such as https://ledger.example.com."

# Linux silently uses UTC for an unknown time zone, which moves recurring dates.
[ -z "${TZ:-}" ] || [ -f "/usr/share/zoneinfo/$TZ" ] || fail "TZ is not a known time zone: $TZ"

data="$(dirname "$ZEV_DATABASE")"
[ -d "$data" ] || fail "Attach a disk at $data."
# Anything on the container's own filesystem is lost at the next deploy.
[ "$(stat -c %d "$data")" != "$(stat -c %d /)" ] || fail "No disk is attached at $data, so the ledger would not be kept."

# A new disk belongs to root. Hand it over, then give up root before running the app.
if [ "$(id -u)" = 0 ]; then
    chown app:app "$data"
    exec setpriv --reuid=app --regid=app --init-groups --no-new-privs "$0"
fi
[ -w "$data" ] || fail "The disk at $data is not writable by user $(id -u)."

cd /app
# Runs the packaged code without starting the app. It changes nothing when the schema is current.
boot="$(echo releases/*/start_clean.boot)"
"$(echo erts-*/bin/erl)" -noshell -boot_var ERTS_LIB_DIR lib -boot "${boot%.boot}" -pa lib/*/ebin \
    -eval 'zev_db:cli(simple_ledger, setup, #{}).'

exec bin/simple_ledger foreground
