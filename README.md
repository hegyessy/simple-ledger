# Simple Ledger

An iOS-style web app built with Ze'ev 0.15 and SQLite. Track bank balances manually in US dollars and set money aside in shared categories. The app never connects to a bank.

## Run locally

Use the installed `zev` launcher with Erlang/OTP 28, rebar3, Git and a C compiler.

For a fresh checkout or an upgrade, run these commands from the project root with the server stopped. Back up existing data first with `zev db backup data/backup --offline` using a new backup folder.

```sh
zev build
zev db setup --offline
```

When upgrading a single-account ledger, the first visit creates Main with the old unallocated balance plus all category balances. Safe to Spend equals the old Main balance. History starts with opening balances on that visit.

Start the server and open [Simple Ledger](http://127.0.0.1:8080/). Use the exact loopback URL that Zev prints so the origin matches the session settings. Stop the server with Ctrl-C.

```sh
zev server --port 8080 --no-shell
```

## Edit the design

The first build downloads and verifies the standalone Tailwind compiler. With `zev server` running, edit the Tailwind classes in `priv/views/` to preview changes. Start at `home.mustache` for page composition, `ledger/` for sections and rows, and `dialogs/` for modal forms.

Shared colors, gradients, shadows and base styles live in `assets/tailwind.css`. Zev generates `priv/static/built/tailwind.css` automatically.

`src/ledger_view.erl` formats amounts, dates and savings progress. `src/ledger_live.erl` renders `ledger/body.mustache` and handles ledger forms and previews. Account and password changes use ordinary HTTP forms. Restart Zev after changing dependencies, routes or build settings.

## Use the ledger

1. Choose **Create Account**, enter an email and password, and save the recovery key.
2. Open **Main** and tap **Edit** to rename it and enter the full balance shown by your bank. Add other accounts with **+** beside **Main Accounts**.
3. Add a category with **+** beside **Categories**. Its balance is the money set aside. **Safe to Spend** equals the sum of all bank balances minus the sum of all categories.
4. **Move Money** allocates funds to a category or releases them back to Safe to Spend. Bank balances stay unchanged. Negative balances are allowed.
5. Open an account or category to see history and manage schedules. Tap **Edit** to reconcile its balance. Deleting an item removes its history and schedules. Keep at least one account and reassign any scheduled transfers before deleting their source.
6. Use the profile button to change your password or sign out.

### Savings goals

Enter a positive goal amount and an optional date in the category editor. The daily amount is the remaining shortfall divided by the number of days until the target, rounded up to a cent. It never schedules a transfer.

Choose **Stop transfers** to cap the last scheduled transfer at the remaining amount and end all schedules for that category when the goal is met. Lowering the balance later won’t restart them. Choose **Continue transfers** to keep funding the category beyond the goal. Manual transfers can exceed a goal.

### Recurring amounts

A deposit increases a bank balance. A recurring transfer increases a category balance and records the source account for reference. It leaves the bank balance unchanged. Each schedule runs independently.

For every other Friday, choose **Every 2 weeks** and the first Friday. Weekly, monthly and yearly intervals are also available. Short months use the last day and return to the original day when possible. Choosing today posts the first amount immediately.

Opening or refreshing the ledger catches up missed dates using the server’s local calendar. Deposits precede transfers on the same day. Each posting, balance change and schedule advance commits together. Refresh a stale tab before editing. Individual balances are limited to ±$999,999,999.99. A schedule that would exceed the limit pauses until edited.

## Run in a container

The `Dockerfile` builds a Linux release. It works with Docker, or with `container` in place of `docker` on a Mac.

```sh
docker build --tag simple-ledger .
docker volume create ledger-data
SIGNUP_CODE="$(openssl rand -hex 16)"; echo "Invitation code: $SIGNUP_CODE"
docker run --publish 127.0.0.1:8080:8080 --volume ledger-data:/app/data \
  --env APP_ORIGIN=http://127.0.0.1:8080 --env TZ=America/Los_Angeles \
  --env SIGNUP_EMAILS=you@example.com --env SIGNUP_CODE="$SIGNUP_CODE" simple-ledger
```

- The container creates or updates the database, then starts the app. It refuses to start without a disk at `/app/data`, because anything stored elsewhere is lost when the container is replaced.
- It starts as root only to claim a new disk, then runs as the `app` user.
- `TZ` decides when recurring amounts post. Without it, days change at midnight UTC.
- `PORT` chooses the web port. Inside the container the app listens on every address (`BIND_IP=0.0.0.0`). Elsewhere it stays on `127.0.0.1`.
- Use one container per disk. SQLite and the sign-in limits both expect a single running app.

## Invite-only sign-up

Sign-up is open under `zev server` and invite-only everywhere else. A release needs these environment variables. Keep them out of the repository.

- `APP_ORIGIN` is the exact address people open, such as `https://ledger.example.com`. A release won’t start without it.
- `SIGNUP_EMAILS` lists the addresses that may register, separated by commas.
- `SIGNUP_CODE` is a shared invitation code of 16 to 128 plain letters, numbers or symbols, without spaces. Create one with `openssl rand -hex 16` and send it privately. The app never verifies email addresses, so the code is what stops a stranger from claiming a listed one.

If either `SIGNUP_` setting is missing or the code doesn’t fit those limits, nobody can register and the log says why at startup. Restart the app after changing them. Removing an address doesn’t affect an existing account.

## Sign-in limits

Ten wrong passwords for one email within 15 minutes block further sign-in attempts for it until the oldest is 15 minutes old. Unknown emails count the same way. Browsers already signed in keep working, and the recovery key still resets the password. A correct password, a new password or a restart clears the count.

At most two password checks run at once across the app, because each one is slow by design. Extra requests are asked to try again. If the limiter itself restarts, checks already running can briefly overlap with two new ones.

## Local storage and recovery

- The database is `data/ledger.sqlite3`. To choose another file, set `ZEV_DATABASE` to the same absolute path for setup and startup. Keep the database private. It contains balances, schedules, history, email addresses, salted password hashes and recovery key digests.
- Email is a local sign-in identifier. The app sends no mail. **Forgot Password?** requires the saved recovery key. Changing or resetting a password issues a replacement key and invalidates other sessions.
- Sessions live in server memory. Restarting Zev signs you out while preserving the SQLite data. This app binds to loopback for local use.
- Run `zev test` for EUnit coverage. The tests use isolated temporary databases.
