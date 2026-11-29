<!--
  rf25-verification.md
  RowFrame

  Copyright (c) 2026 Jerry Hale.

  This file is part of RowFrame and is licensed under the GNU Affero
  General Public License, version 3 only. See LICENSE for the full text.

  SPDX-License-Identifier: AGPL-3.0-only
-->

# RF25 dataset discovery verification

This record describes an earlier fixture. See the [local development guide](local-development.md#local-mysql-fixture) for the current sales fixture.

Verified November 28, 2026, from RF24 commit `156ae3a7` with the RF25
checks. The disposable stack ran on macOS 27.2.1 on Apple silicon with
Node.js 26.13.1, MySQL 26.10.0, and HTTPS on loopback for RowFrame and
both fixture issuers.

| Environment | Result |
| --- | --- |
| Safari 27.2 on macOS | Passed desktop automation. Development restricted-role check and Test administrator and analyst workflows. |
| Microsoft Edge 158.0.4370.45 on macOS | Passed headless automation. Development restricted, administrator, and analyst workflows. |
| Microsoft Edge on Windows and Linux | Deferred. The desktop run used a macOS host. |
| Codex in-app browser | Deferred for RF25. The earlier RF08 and RF15 records cover it. |
| Hosted GitHub Actions | Deferred. This checkout has no Git remote. The build and v1 checks ran locally. |

## Coverage

- The desktop checks compare exact grid values and member IDs to MySQL.
  The legacy report preserves both West IDs and the
  `12345678901234567890.05` amount. Adding a line changes West/Direct from
  `0.30` and two rows to `0.35` and three rows. Cancel while MySQL holds a
  table lock clears the result. The next refresh matches the restored
  baseline.
- An analyst runs a discovered table and view before any publication.
  The desktop workflow places a numeric field on an axis, profiles
  a field, selects a member filter, and saves and reopens the report.
  Refresh incorporates a new row with an unsigned 64-bit ID and retains
  the saved selections after a column is added. The administrator then
  publishes a shared definition with a field label override, and the
  analyst runs that definition.
- The API checks save a discovered table report in Test and a filtered
  discovered view report in Development. Refresh matches live SQL in
  both workspaces. A catalog change invalidates an old query and member
  cursor. A removed field prevents refresh until the report is edited,
  and a revoked source disappears from the catalog. The fixture also
  checks cross-workspace report isolation, row restrictions, denied
  fields and measures, and administrator-only publication.
- Direct MySQL comparisons cover detail, both axis totals, and grand
  totals for the new aggregates, weighted ratios, calendar and fiscal
  buckets, and composite joins. Fixtures include NULLs, empty groups,
  mixed currencies, daylight-saving transitions, repeated labels,
  unmatched parents, stale join approvals, and fan-out caught during
  the data read itself.
- The RF08 and RF15 fixture checks pass for HTTPS and both issuers,
  permissions, connection setup, ownership, cancellation, timeout,
  supersession, and stale results. With a 30-second session, the API
  rejects the expired cookie and accepts reauthentication after a
  canceled retry. The service and web builds pass,
  along with 10 Swift core tests and 14 web tests. The v1 check validates
  178 examples and current generated TypeScript. The served contract
  matches the repository file, and the service trace check finds no
  database credentials.

## Repeat the checks

Build RowFrame and configure [local HTTPS](../README.md#launch-over-https-and-sign-in).
Enable Safari Remote Automation for the desktop run. Safari uses the
system trust store. The Edge check uses a temporary headless profile
and pins the fixture certificate's public key. Set `ROWFRAME_EDGE_APP`
if Edge is installed outside `/Applications/Microsoft Edge.app`.

```sh
npm --prefix API ci
MYSQL_BIN=/usr/local/mysql/bin/mysql MYSQLD_BIN=/usr/local/mysql/bin/mysqld \
  bash Database/check-workspace-workflow.sh --browsers
```

Omit `--browsers` for the API and MySQL checks. Use `--browser=safari` or
`--browser=edge` for one desktop run, or `--browser` to keep the fixture
open for manual checks. Set `ROWFRAME_SESSION_LIFETIME_SECONDS=30` to
include the API expiry check. The [RF15 record](rf15-verification.md#repeat-the-checks)
has the manual steps for timed browser expiry and draft recovery.
