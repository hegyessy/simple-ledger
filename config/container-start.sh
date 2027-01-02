#!/bin/sh
# Checks the container's settings, updates the database, then starts the app.
set -eu
# Keep the ledger private when its folder is shared with the host.
umask 077

fail() {
    echo "simple_ledger: $1" >&2
    exit 1
}

[ -n "${APP_ORIGIN:-}" ] || fail "Set APP_ORIGIN to the address people open, such as https://ledger.example.com."

# Linux silently uses UTC for an unknown time zone, which moves recurring dates.
[ -z "${TZ:-}" ] || [ "$(head -c 4 "/usr/share/zoneinfo/$TZ" 2>/dev/null)" = TZif ] || fail "TZ is not a known time zone: $TZ"

# Follow links, so the checks below cover the file SQLite really writes.
ZEV_DATABASE="$(realpath -m "$ZEV_DATABASE")"
export ZEV_DATABASE
data="$(dirname "$ZEV_DATABASE")"
[ -d "$data" ] || fail "Attach a disk at $data."
# Anything in memory or on the container's own filesystem is lost at the next deploy.
mount="$(findmnt --noheadings --raw --output TARGET,FSTYPE --target "$data" | tail -n 1)"
case "$mount" in
    "" | "/ "* | *" tmpfs" | *" ramfs") fail "No disk is attached at $data, so the ledger would not be kept." ;;
esac

# A new disk belongs to root and is empty. Hand it over, but leave a folder already in use alone.
# Then give up root before running the app.
if [ "$(id -u)" = 0 ]; then
    # Shared folders can refuse this and still be writable. The check below decides.
    if [ "$(stat -c %u "$data")" = 0 ] && [ -z "$(find "$data" -mindepth 1 -maxdepth 1 ! -name lost+found)" ]; then
        chown app:app "$data" 2>/dev/null || true
    fi
    exec setpriv --reuid=app --regid=app --init-groups --no-new-privs "$0"
fi
{ [ -w "$data" ] && [ -x "$data" ]; } || fail "The disk at $data is not writable by user $(id -u). Give that user ownership of it."
# Creating the file here lets it be made private before anything is written to it.
[ -e "$ZEV_DATABASE" ] || : > "$ZEV_DATABASE"
# A ledger copied in from elsewhere can belong to another user, or be readable by everyone.
for file in "$ZEV_DATABASE" "$ZEV_DATABASE-wal" "$ZEV_DATABASE-shm" "$ZEV_DATABASE-journal"; do
    [ -e "$file" ] || continue
    [ -f "$file" ] || fail "$file is not a file. Set ZEV_DATABASE to the ledger's file name."
    chmod 600 "$file" 2>/dev/null ||
        fail "User $(id -u) must own $file. As root, run: chown $(id -u):$(id -g) $file"
done

cd /app
# Runs the packaged code without starting the app. It changes nothing when the schema is current.
boot="$(echo releases/*/start_clean.boot)"
"$(echo erts-*/bin/erl)" -noshell -boot_var ERTS_LIB_DIR lib -boot "${boot%.boot}" -pa lib/*/ebin \
    -eval 'zev_db:cli(simple_ledger, setup, #{}).'

exec bin/simple_ledger foreground
