# Install RowFrame with PostgreSQL

Use this quickstart for a fresh local PostgreSQL 19 fixture. PostgreSQL
supplies the sample data and stores saved reports.

## Setup options

Add either flag to `bash setup-local.sh postgres`.

| Option | What it does |
| --- | --- |
| `--no-open` | Starts RowFrame and prints the sign-in URL without opening a browser. |
| `--database-only` | Starts only PostgreSQL and writes its connection settings to `.rowframe/launch.env`. |

## Start RowFrame

From your RowFrame checkout, run this in a terminal as your regular user.

```sh
bash setup-local.sh postgres
```

Setup installs Homebrew if needed, installs missing tools, and starts PostgreSQL
and RowFrame. Follow any installer or browser certificate trust prompts. If
macOS opens the Command Line Tools installer, finish it and rerun the command.
For Ubuntu prerequisites before cloning and the Linux verification steps, see
[Fresh Ubuntu setup](docs/local-development.md#fresh-ubuntu-setup).

When setup asks for the **password for your database client**, choose one for
the read-only `rowframe_inspect` account or press Enter to generate it. Setup
prints the connection settings for your SQL client. [Connect a SQL client](docs/local-development.md#connect-a-sql-client)

## Connect the Test workspace

Choose **Fixture Test administrator** and continue to RowFrame. Setup selects
the local PostgreSQL connection for Test on the first run. Open **Connection
setup** to confirm that **Active reporting engine** shows **PostgreSQL**, then
return to reports. Setup keeps an existing saved connection. If Test has a
different saved connection, restore the sample connection using the local
development steps. [Test sign-in page](https://127.0.0.1:8443/auth/sign-in?workspace=fixture-test) ·
[Restore the PostgreSQL connection](docs/local-development.md#restore-the-managed-postgresql-connection)

## Save your first report

1. Open **PostgreSQL order details**. Put **Customer** on Rows and **Sales
   channel** on Columns. Add **Sum of line amount** and **Row count** to Values.
2. Select **Run**. With no filters, the grand totals are **734.35** and **5**.
3. Name and save the report, then reopen it from **Saved reports**.

Press **Ctrl+C** in the setup terminal to stop RowFrame and PostgreSQL. Run the
same command to restart with your data and saved connection. [Restart, troubleshooting, and remote access](docs/local-development.md#managed-local-fixtures) ·
[Use a MySQL report store](docs/local-development.md#use-postgresql-with-a-mysql-report-store)

## Uninstall and start fresh

Stop setup. From the administrator account that ran setup, run
`bash uninstall-local.sh --dry-run` in the checkout to preview the reset.
Run `bash uninstall-local.sh`. Use `y` to delete a listed group or press Enter
to keep it. For a fresh PostgreSQL fixture, delete the managed PostgreSQL group,
then rerun `bash setup-local.sh postgres`. [Uninstall options](docs/local-development.md#uninstall-a-local-installation)
