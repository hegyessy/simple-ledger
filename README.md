# Simple Ledger

An iOS-style web app built with Ze'ev 0.9.0 and SQLite. Each local account starts with zero dollars and no categories. It tracks current balances in US dollars without a transaction log.

## Run locally

Use the installed `zev` launcher with Erlang/OTP 28, rebar3, Git and a C compiler. A fresh dependency download also needs SSH access to `git@github.com:hegyessy/zev.git`.

On a fresh checkout, run these commands from the project root with the server stopped.

```sh
zev build
zev db setup --offline
```

Start the server and open [Simple Ledger](http://127.0.0.1:8080/). Use the exact loopback URL that Zev prints so the origin matches the session settings. Stop the server with Ctrl-C.

```sh
zev server --port 8080 --no-shell
```

## Edit the design

The first build downloads and verifies the standalone Tailwind compiler. With `zev server` running, edit the Tailwind classes in `priv/views/` to preview changes. Start at `home.mustache` for page composition, `ledger/` for sections and rows, and `dialogs/` for modal forms.

Shared colors, gradients, shadows and base styles live in `assets/tailwind.css`. Zev generates `priv/static/built/tailwind.css` automatically.

`src/ledger_live.erl` renders `ledger/body.mustache` and handles ledger forms and previews. Account and password changes use ordinary HTTP forms. Restart Zev after changing dependencies, routes or build settings.

## Use the ledger

1. Choose **Create Account**, enter an email and password, and save the recovery key.
2. Use **Set Balance** to enter the money currently available in Main. This is the only action that changes the total.
3. Tap **+** beside Categories to add a category. Its starting balance comes from Main.
4. **Move Money** transfers an amount between Main and one category. Tap a category to adjust its balance, name or icon, or to delete it. Lowering a category balance sends the difference back to Main. Deleting it sends the entire balance back.
5. Use the account button to change your password or sign out.

For example, start with $100 and assign $25 to Groceries. Main now has $75 and the total is still $100. Transfers and edits use integer cents, reject overdrafts and save both sides in one SQLite transaction. The total is limited to $999,999,999.99. A stale tab must refresh before it can change balances.

## Local storage and recovery

- The database is `data/ledger.sqlite3`. To choose another file, set `ZEV_DATABASE` to the same absolute path for setup and startup. Keep the database private. It contains balances, email addresses, salted password hashes and recovery key digests.
- Email is a local sign-in identifier. The app sends no mail. **Forgot Password?** requires the saved recovery key. Changing or resetting a password issues a replacement key and invalidates other sessions.
- Sessions live in server memory. Restarting Zev signs you out while preserving the SQLite data. This app binds to loopback for local use.
- Run `zev test` for EUnit coverage. The tests use isolated temporary databases.
