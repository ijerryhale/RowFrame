# Install RowFrame with MySQL

Use this quickstart for a fresh local MySQL fixture. MySQL supplies the sample
data and stores saved reports.

## Setup options

Add either flag to `bash setup-local.sh mysql`.

| Option | What it does |
| --- | --- |
| `--no-open` | Starts RowFrame and prints the sign-in URL without opening a browser. |
| `--database-only` | Starts only MySQL and writes its connection settings to `.rowframe/launch.env`. |

## Start RowFrame

From your RowFrame checkout, run this in a terminal as your regular user.

```sh
bash setup-local.sh mysql
```

Setup installs Homebrew if needed, installs missing tools, and starts MySQL
and RowFrame. Follow any installer or browser certificate trust prompts. If
macOS opens the Command Line Tools installer, finish it and rerun the command.
For Ubuntu prerequisites before cloning and the Linux verification steps, see
[Fresh Ubuntu setup](docs/local-development.md#fresh-ubuntu-setup).

When setup asks for the **password for your database client**, choose one for
the read-only `rowframe_inspect` account or press Enter to generate it. Setup
prints the connection settings for Sequel Ace and other SQL clients. [Connect a SQL client](docs/local-development.md#connect-a-sql-client)

## Save your first report

1. Choose **Fixture analyst** and continue to RowFrame. If the browser does
   not open, use the [Development sign-in page](https://127.0.0.1:8443/auth/sign-in?workspace=fixture).
2. Open **Order details**. Put **Customer country** on Rows and **Product line**
   on Columns. Add **Sum of line amount** and **Row count** to Values, then
   select **Run**.
3. Name and save the report, then reopen it from **Saved reports**.

Press **Ctrl+C** in the setup terminal to stop RowFrame and MySQL. Run the same
command to restart with your data. [Restart, troubleshooting, and remote access](docs/local-development.md#managed-local-fixtures) ·
[Use an existing MySQL server](docs/local-development.md#local-mysql-fixture)

## Uninstall and start fresh

Stop setup. From the administrator account that ran setup, run
`bash uninstall-local.sh --dry-run` in the checkout to preview the reset.
Run `bash uninstall-local.sh`. Use `y` to delete a listed group or press Enter
to keep it. For a fresh MySQL fixture, delete the managed MySQL group, then rerun
`bash setup-local.sh mysql`. [Uninstall options](docs/local-development.md#uninstall-a-local-installation)
