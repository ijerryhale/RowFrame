<!--
  rf15-verification.md
  RowFrame

  Copyright (c) 2026 Jerry Hale.

  This file is part of RowFrame and is licensed under the GNU Affero
  General Public License, version 3 only. See LICENSE for the full text.

  SPDX-License-Identifier: AGPL-3.0-only
-->

# RF15 workspace workflow verification

This record describes an earlier fixture. See the [local development guide](local-development.md#local-mysql-fixture) for the current sales fixture.

Verified on November 27, 2026, from RF14 commit `bbc79de1` with the RF15
checks. The local stack used macOS 27.2.1 on Apple silicon, Node.js 26.13.1,
MySQL 26.10.0, and trusted HTTPS on loopback for RowFrame and both development
OIDC issuers. The browser fixture used a 75-second session lifetime.

| Browser environment | Result |
| --- | --- |
| Codex in-app browser on macOS | Passed Run, save, reload, reopen, refresh after a live data change, and Cancel while MySQL held a table lock. Passed expiry with a canceled first sign-in attempt, same-account draft recovery, workspace switching, and account replacement from a second tab. Both analyst roles returned the expected rows. Failed Test and Save attempts preserved the active Test profile. |
| Safari 27.2 on macOS 27.2.1 | Passed Test administrator sign-in, untrusted CA rejection, corrected test, save, and profile reload. After the session expired, reauthentication recovered the draft and the next pivot returned the sole East row from the saved profile. |
| Microsoft Edge 158.0.4370.45 on macOS | Deferred. The browser control surface was unavailable. |
| Microsoft Edge on Windows and Linux | Deferred for this verification round. |
| Hosted GitHub Actions | Deferred. This checkout has no Git remote. The local run passed the commands that check the v1 schema and generated types in CI. |

## SQL and API evidence

- The RF08 browser grid matched all four SQL detail groups after Run and
  saved-report refresh. Inserting a `0.05` row changed West/Direct from
  `0.30` and two rows to `0.35` and three rows. The other three groups kept
  their values, including the exact amount `12345678901234567890.05`.
  Removing the temporary row restored the original SQL totals.
- The RF15 SQL check activated a Development profile through the administrator
  API and reloaded it in a new session. Its view excludes the seeded
  `0.10` West/Direct row. The broad analyst's baseline therefore returned
  `0.20` and one row for West/Direct. Direct MySQL comparisons covered
  detail, row totals, column totals, and the grand total on Run and
  saved-report refresh. The restricted analyst matched SQL for both West IDs
  and the totals allowed by that role. After a new `0.05` line, both saved
  reports refreshed against the changed SQL results. Live row-scope changes
  invalidated completed results and member cursors.
- The live suites passed report ownership and workspace isolation,
  administrator and CSRF checks, TLS and network-policy rejection, and
  failed-save recovery. MySQL work stopped within 31 ms of starting the
  blocked pivot in the API cancellation check. The trace check found no
  database credentials. A second run with a 15-second session verified
  expiry, rejection of the old cookie, and reauthentication retry.
- The API check validated 112 examples and current generated TypeScript.
  The schema served over HTTPS matched the repository file. The service
  and web builds passed, along with 8 Swift core and 11 web tests.

## Repeat the checks

Build RowFrame and set up [local HTTPS](../README.md#launch-over-https-and-sign-in).
Use the paths to MySQL Community Server and its client if they are outside
your PATH. With a CA-signed development certificate, set `NODE_EXTRA_CA_CERTS`
to that CA. The runner uses the existing HTTPS certificate, starts MySQL on a
separate loopback port, and removes its temporary database, profiles, and
credentials on exit.

```sh
npm --prefix API run check
MYSQL_BIN=/usr/local/mysql/bin/mysql MYSQLD_BIN=/usr/local/mysql/bin/mysqld \
  bash Database/check-workspace-workflow.sh
```

To keep the fixture running for desktop testing, add `--browser`. Set
`ROWFRAME_SESSION_LIFETIME_SECONDS=75` for expiry testing. The runner prints
the MySQL environment variables for use in another terminal.

1. Sign in to Development as **Fixture analyst**. Follow the
   [RF08 browser steps](rf08-verification.md#repeat-on-each-desktop-browser)
   to run, save, reopen, and refresh the report using
   `bash Database/check-browser-refresh.sh`.
2. Hold the fixture table lock from a second terminal. When it prints
   `Locked`, refresh the saved report and select **Cancel** promptly.
   Confirm that the result grid clears and stays clear after the lock ends.

   ```sh
   "$MYSQL_BIN" --defaults-file="$ROWFRAME_MYSQL_TEST_ADMIN_CNF" \
     --batch --skip-column-names --unbuffered --execute="LOCK TABLES rowframe_fixture.order_lines WRITE; SELECT 'Locked'; DO SLEEP(30); UNLOCK TABLES;"
   ```

3. Edit the report name without saving. After the session expires, try
   **Run**, cancel the first sign-in, and retry as the same analyst in
   Development. Confirm that the draft returns and the result area is empty.
   Run again, then switch to Test as the same analyst. The prior draft,
   results, and report listing should clear. To check an account change
   separately, create a draft in Test and complete a Test administrator
   sign-in from another tab. Reload the original tab and confirm the
   analyst's draft and results are gone.
4. In Test, open **Connection setup** as **Fixture Test administrator**.
   Enter `localhost` and `rowframe_fixture_test`, and add that schema to
   **Approved schemas**. Select `rf13-untrusted` and confirm that
   **Test connection** and **Save connection** display the certificate
   error. Select `rf13-trusted`, test and save, reload, and run Region by
   Row count. The view returns East with a count of one. A subsequent failed
   save should leave the working profile active.
5. Sign in to Development as **Fixture restricted analyst**. Run Region by
   Row count and verify the two distinct West IDs. The available fields,
   measures, and saved reports should reflect that account's grants.
   Record each browser and OS version and mark deferred runs.
