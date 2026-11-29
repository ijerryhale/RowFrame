<!--
  rf08-verification.md
  RowFrame

  Copyright (c) 2026 Jerry Hale.

  This file is part of RowFrame and is licensed under the GNU Affero
  General Public License, version 3 only. See LICENSE for the full text.

  SPDX-License-Identifier: AGPL-3.0-only
-->

# RF08 milestone verification

This record describes an earlier fixture. See the [local development guide](local-development.md#local-mysql-fixture) for the current sales fixture.

Run recorded on November 27, 2026, against RF07 commit `06deee2`. The local
stack used macOS 27.2.1 on Apple silicon, Node.js 24.22.3, MySQL 26.10.0, and
the development identity provider. RowFrame and the provider served trusted
HTTPS on `127.0.0.1:8443` and `127.0.0.1:8444`.

## Browser and CI status

| Environment | Status |
| --- | --- |
| Codex in-app browser on macOS | Passed sign-in, dataset selection, Run, Save, reload, reopen, Refresh, and Cancel against live MySQL. |
| Safari 27.2 on macOS 27.2.1 | Passed sign-in, dataset selection, Run, Save, reload, reopen, Refresh, and Cancel against live MySQL. |
| Microsoft Edge 158.0.4370.45 on macOS 27.2.1 | Passed sign-in, dataset selection, Run, Save, reload, reopen, Refresh, and Cancel against live MySQL using Edge WebDriver. |
| Microsoft Edge Stable on Windows | Deferred for this verification round. |
| Microsoft Edge Stable on Linux | Deferred for this verification round. |
| Hosted GitHub Actions | Pending. This checkout had no Git remote. |

The desktop targets follow the vendors’ Stable channels.
[Safari release notes](https://developer.apple.com/documentation/safari-release-notes/)
[Edge Stable release notes](https://learn.microsoft.com/en-us/deployedge/microsoft-edge-relnote-stable-channel)

The November 27 Edge run used the matching Apple silicon WebDriver and a
temporary browser profile with normal TLS certificate verification. The initial,
reopened, and refreshed grids each matched all four MySQL groups. Cancel cleared
the result area while the fixture query was blocked. The test report and
temporary fixture row were removed, and a final SQL check confirmed the original
totals. [Microsoft Edge WebDriver](https://developer.microsoft.com/en-us/microsoft-edge/tools/webdriver)

The November 27 Safari run used the installed desktop browser over trusted
local HTTPS. Its initial, reopened, and refreshed grids matched all four MySQL
groups, including the exact West/Direct member ID. Cancel cleared the grid while
the fixture was locked. After the lock was released and the temporary row was
removed, Refresh returned the original totals. The temporary report was removed.

## Browser and SQL results

The browser used **Region** on Rows, **Channel** on Columns, and **Sum of line
amount** followed by **Row count** in Values. **Labels and IDs** exposed the
exact member IDs across save and reopen. Both browser grids matched the SQL
output below. Intersections without matching rows appeared as missing cells.

```sql
SELECT region_id, channel_id, SUM(line_amount), COUNT(*)
FROM rowframe_fixture.approved_order_lines
GROUP BY region_id, channel_id
ORDER BY region_id, channel_id;
```

| Region | Region ID | Channel | Channel ID | Initial amount | Initial count | Refreshed amount | Refreshed count |
| --- | --- | --- | --- | ---: | ---: | ---: | ---: |
| West | `9007199254740993` | Direct | `12` | `0.30` | `2` | `0.35` | `3` |
| West | `9007199254740993` | Partner | `13` | `12345678901234567890.05` | `1` | `12345678901234567890.05` | `1` |
| West | `9007199254740994` | Partner | `13` | `1.25` | `1` | `1.25` | `1` |
| East | `9007199254740995` | Direct | `12` | `2.50` | `1` | `2.50` | `1` |

West/Direct started with `0.10 + 0.20 = 0.30`. Adding one row with `0.05`
produced `0.35` and a count of three. Removing the test row restored all
four initial SQL groups. A browser Cancel left the result area empty, and a
subsequent refresh showed the restored baseline. The local browser report is named
**RF08 milestone verification**.

## Automated checks on the same stack

- The v1 API check validated 85 examples and confirmed the generated
  TypeScript matched the contract. The schema served over HTTPS matched the
  checked-in file. Core and web tests passed with eight tests each, and the
  web and service builds passed.
- The fixture TLS check verified TLS 1.3, rejected an unrelated CA, and
  confirmed both database account boundaries.
- The sign-in and saved-report API checks passed, including CSRF, report
  ownership, current dataset access, and refresh after a fixture change.
- The pivot API test matched all four groups to SQL. Cancelling a blocked
  pivot stopped MySQL work within 44 ms of submission while the lock remained
  held. The cancellation and supersession checks saw no late result. The
  two-second metadata-lock timeout and a subsequent successful run also passed.

## Repeat on each desktop browser

Start the [local HTTPS stack](../README.md#launch-over-https-and-sign-in) with
the [MySQL fixture](../README.md#local-mysql-fixture) provisioned. Use a browser
that trusts the development certificate. When testing from another machine
with existing SSH access to the fixture host, forward both loopback ports
to preserve the HTTPS and OpenID Connect origins.

```sh
ssh -N -L 127.0.0.1:8443:127.0.0.1:8443 -L 127.0.0.1:8444:127.0.0.1:8444 fixture-host
```

On the fixture host, run the checks from the repository root. Set
`MYSQL_BIN` to the client executable if it is outside your PATH. Use the
trusted development CA or self-signed certificate in `NODE_EXTRA_CA_CERTS`.

```sh
export ROWFRAME_MYSQL_TEST_ADMIN_CNF=/absolute/private/admin.cnf
export NODE_EXTRA_CA_CERTS=.tls/localhost.pem
npm --prefix API run check
bash Database/check-local.sh
node Identity/check-sign-in.mjs
node Database/check-pivots.mjs
node Database/check-reports.mjs
bash Database/check-browser-refresh.sh
```

1. Open `https://127.0.0.1:8443/` and sign in as **Fixture analyst**.
2. Choose **Order lines**. Add **Region** to Rows, **Channel** to Columns, and
   **Sum of line amount** then **Row count** to Values. Under **Display options**,
   set **Member labels** to **Labels and IDs**.
3. Click **Run** and compare the entire grid with the initial SQL output.
4. Name and save the report. Reload the page, reopen it from **Saved reports**,
   and confirm it restores the placements, measure order, and display setting.
5. Press Enter at the terminal prompt to insert the temporary row. Click
   **Refresh saved report** and compare all four groups with the refreshed SQL
   output. Check that the West/Direct member still reads `9007199254740993`.
6. Press Enter at the second prompt to clean up. Record the OS version, browser
   version, and result. Run the fixture browser check with one browser at a time.
