# RowFrame setup, remote access, and debugging

The **server** is the Mac that runs RowFrame and MySQL. The **client** is the computer you connect from. It can run macOS, Windows, or Linux and only needs a browser and an OpenSSH client. Install the RowFrame build tools on the server.

## Choose the RowFrame folder on the server

Keep the RowFrame checkout (the folder containing `launch-local.sh`) in a directory your macOS account owns. This guide uses `~/Sites/RowFrame` throughout. If your checkout is already elsewhere, keep it there and substitute its actual path every time the examples use `~/Sites/RowFrame`. The folder name `Sites` has no special meaning to RowFrame.

Homebrew and the build tools are installed on the Mac. The launcher builds the project from the checkout and starts RowFrame’s built-in HTTPS server on port 8443.

Replace these placeholders before running a command:

| Placeholder | Where to find the value |
| --- | --- |
| `SERVER_USER` | Run `whoami` in Terminal on the server, signed in as the macOS account you will use for Remote Login. |
| `SERVER_ADDRESS` | On the server, open **System Settings → Network → active connection → Details → TCP/IP** and use the IPv4 address. |
| `MYSQL_ADMIN` | Use a MySQL administrator account configured on the server. The fixture provisioning script specifically prompts for the MySQL `root` password. |

Keep `localhost`, `127.0.0.1`, and `::1` as written. They refer to the computer where a connection starts. The SSH tunnel connects the client's local ports to the matching ports on the server.

## What the database setup does

Opening the sign-in page confirms the web service is running. To run a pivot or save a report with the sample data, you also need a *fixture*, the sample MySQL databases and accounts used by the development app. Run the following scripts from the RowFrame repository root on the server.

| When | Script | What it does |
| --- | --- | --- |
| Set up sample data | `bash Database/provision-local.sh` | Prompts for the MySQL **root** password, seeds `rowframe_fixture`, applies migrations to `rowframe_reports`, and sets up the app accounts below. |
| Prepare encrypted database connections | `bash Database/make-local-tls.sh .mysql/tls` | Generates MySQL certificate files. Follow the [fixture instructions](docs/local-development.md#local-mysql-fixture) to configure MySQL to use them. Browser HTTPS has its own certificate. |
| Verify the installation | `bash Database/check-local.sh` | Uses the built service and MySQL client to verify query results, certificate checks, and account permissions. |
| Check a browser refresh manually | `bash Database/check-browser-refresh.sh` | Uses a private MySQL administrator options file and temporarily adds a test line so you can compare the browser totals before and after Refresh. |

RowFrame uses **rowframe_query** to read approved views and **rowframe_report_store** to read and write saved reports. Provisioning generates their passwords in `.mysql/query-password` and `.mysql/report-password` and reuses existing files. If you moved the directory, the files and the accounts on the target MySQL server must agree. Provisioning uses `CREATE USER IF NOT EXISTS`, so rerunning it leaves an existing account’s password in place. The separate administrator account used to check your MySQL installation is optional for the app.

For everyday use, start RowFrame with `bash launch-local.sh`. For development testing, `bash Database/check-workspace-workflow.sh` creates a disposable test environment. The individual `Database/check-*.mjs` files cover features such as pivots, permissions, and saved reports. Use the workflow to supply their test data and services. `bash Database/check-release.sh` runs the release checks, including report migrations by default.

### Can I run a script again?

| Script | What happens on a second run |
| --- | --- |
| `launch-local.sh` | Press **Ctrl+C** in the first launcher's Terminal, then run it again. A second copy needs the same three ports and will stop if they're occupied. |
| `Database/provision-local.sh` | Fills in missing seed rows, replaces the two approved views, reapplies grants, and checks for pending report schema changes. Existing seed keys and saved reports are preserved. Keep the password files in `.mysql` paired with the database accounts. Regenerating the files alone can cause an access-denied error. |
| `Database/make-local-tls.sh` | Stops if any of its three output files already exist. Reuse the current files for normal restarts. A new output directory creates a different CA and certificate pair. |
| `Database/check-local.sh` | Reruns the verification against the current fixture and account grants. Changes to the fixture can affect the expected totals. |
| `Database/check-browser-refresh.sh` | Finish the first run through its cleanup prompt before repeating. Each run adds a five-cent order line and removes it on normal exit. A force-quit or power loss can leave that line in the fixture. |
| `Database/check-workspace-workflow.sh` | Starts a fresh disposable fixture each time. Let the previous run finish and free the required ports first. |
| `Database/check-release.sh` | Rebuilds or rechecks release prerequisites and runs the selected disposable workflows. Run one at a time with the required ports free. |
| `Service/package-release.sh` | Requires a new destination directory for each package. An existing destination causes the script to stop. |

## 1. Configure the Mac running RowFrame

### Install the build tools

Open **Terminal** using Spotlight. Run the commands in each block in order and wait for each command to finish.

1. Check for Apple's developer tools with `xcode-select -p`. If it reports that the tools are missing, run `xcode-select --install`, follow the dialog, and wait for installation to finish.
2. Run `swift --version`. RowFrame calls for **Swift 6.2 or later**. If Swift is missing or older, follow the [Swift macOS installation instructions](https://www.swift.org/install/macos/) to install or update a compatible toolchain. Then rerun the version check.
3. Run `brew --version`. If Homebrew is missing, follow the [official Homebrew installation instructions](https://docs.brew.sh/Installation). Follow the installer's **Next steps** to add Homebrew to your shell, open a fresh Terminal window, and run `brew --version` again.
4. If Node.js or npm is missing, or Node.js is older than version 24, install Node.js using Homebrew. The [Homebrew Node formula](https://formulae.brew.sh/formula/node) includes npm.

```bash
brew install node
node --version
npm --version
```

The separate `vapor` command is optional. RowFrame declares the Vapor framework in [Service/Package.swift](Service/Package.swift), and Swift Package Manager fetches and builds it as part of the first Swift build. The launcher also uses `npm ci` to install missing JavaScript project dependencies. Plan on internet access for the first build.

If `node` or `npm` is missing from your shell, the launcher stops with `Required command missing: node` or `Required command missing: npm` before it starts the app. Install Node.js as above and rerun the launcher. If you already installed it, run `command -v node` and `command -v npm` in the same Terminal window. If either prints nothing, check Homebrew's shell setup. The launcher also checks for the `swift`, `openssl`, and `curl` commands.

Open the checkout and confirm the folder and branch:

```bash
cd ~/Sites/RowFrame
pwd
git status --short --branch
```

Use the checkout's actual path if you put it somewhere else. See the [RowFrame README](README.md#local-development) for the full prerequisites.

### Check MySQL

If this is a fresh Mac without MySQL, install and start it with `brew install mysql` and `brew services start mysql`. If MySQL is already installed, check its status with `brew services list`. Use your configured MySQL administrative account in the following commands. The `-p` option prompts for its MySQL password.

```bash
mysql --no-defaults -u MYSQL_ADMIN -p \
  -e 'SELECT VERSION(), CURRENT_USER(), @@port, @@datadir; SHOW GRANTS; SHOW DATABASES;'

mysql --no-defaults --protocol=TCP -h 127.0.0.1 -P 3306 -u MYSQL_ADMIN -p \
  -e 'SELECT CURRENT_USER();'
```

The first command checks the local socket, assigned grants, and available databases. The second checks TCP. If MySQL cannot connect, check that its service is running. If MySQL reports access denied, check the account name, password, and grants for the connection host.

A new instance may have only the four system schemas. Follow the [local MySQL fixture guide](docs/local-development.md#local-mysql-fixture) to create the datasets and saved-report store and configure their TLS. The provisioning script prompts for the MySQL root password and creates dedicated loopback accounts for the app. You can check browser access and sign-in before provisioning, then test live pivots and saved reports afterward.

#### Configure TLS for Homebrew MySQL

Use the MySQL certificate files from the fixture setup. If you already have `.mysql/tls`, use the existing files. Add or update these settings under `[mysqld]` in `$(brew --prefix)/etc/my.cnf`, substituting the absolute path to your checkout. The MySQL service account needs read access to all three files. Keep the private key restricted to that account.

```ini
[mysqld]
ssl-ca = "/absolute/path/to/RowFrame/.mysql/tls/ca.pem"
ssl-cert = "/absolute/path/to/RowFrame/.mysql/tls/server-cert.pem"
ssl-key = "/absolute/path/to/RowFrame/.mysql/tls/server-key.pem"
```

Run `brew services restart mysql` to apply the settings. This briefly interrupts connections. From the checkout, run `bash Database/check-local.sh` to verify a provisioned fixture, including TLS and the runtime accounts' grants.

An ordinary TCP login can succeed while MySQL still presents its auto-generated certificate. RowFrame verifies the server identity against `.mysql/tls/ca.pem`. If you can sign in as Dev Admin but **Choose a saved report** shows “The report store could not complete the request,” check for a certificate verification error with the fixture check above.

### Set up RowFrame HTTPS and start the app

Install and trust a local development CA with mkcert. These commands belong in the server's Terminal so macOS can prompt for an administrator password.

```bash
brew install mkcert
mkcert -install
cd ~/Sites/RowFrame
```

On a fresh checkout, with both default certificate files absent, the launcher generates the HTTPS pair automatically. If you copied the checkout from another Mac and the copied certificate's signing CA is unavailable, Safari may report an untrusted certificate or Chromium may report `net::ERR_CERT_AUTHORITY_INVALID`. Stop any existing launcher, then preserve the old files and generate a replacement pair:

```bash
(
  set -e
  umask 077
  mkdir -p .tls
  backup_dir=$(mktemp -d "$HOME/rowframe-tls-backup.XXXXXX")
  for file in localhost.pem localhost-key.pem; do
    if [ -f ".tls/$file" ]; then
      cp ".tls/$file" "$backup_dir/"
    fi
  done
  mkcert -cert-file .tls/localhost.pem -key-file .tls/localhost-key.pem \
    localhost 127.0.0.1 ::1
  openssl verify -CAfile "$(mkcert -CAROOT)/rootCA.pem" .tls/localhost.pem
  printf 'Previous certificate files are in %s\n' "$backup_dir"
)
```

From the checkout, run `bash launch-local.sh --no-open` and leave that Terminal window open. Once it prints the workspace chooser URL, open [RowFrame on the server](https://127.0.0.1:8443/). Seeing the workspace chooser confirms the app is ready for the client connection. Ports 8444 and 8445 serve the Development and Test sign-in providers.

## 2. Connect from another computer

### Enable Remote Login on the server

1. Open **System Settings → General → Sharing**.
2. Turn on **Remote Login** and click its info button.
3. Choose **Only these users** and add your server account if needed.
4. Run `whoami` on the server to find the short account name. Use this account name wherever a command shows `SERVER_USER`.

### Check for an SSH client

- **macOS** · Open Terminal and run `ssh -V`.
- **Windows** · Open PowerShell and run `ssh -V`. If the command is missing, search Settings for **Optional features**, add **OpenSSH Client**, then reopen PowerShell. [Microsoft's OpenSSH installation guide](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_install_firstuse)
- **Linux** · Open a terminal and run `ssh -V`. If the command is missing, install the OpenSSH client from your distribution's package manager. On Ubuntu or Debian, run `sudo apt install openssh-client`.

### Open the SSH tunnel

Run this single line on the client. Replace `SERVER_USER` and `SERVER_ADDRESS` with the server's account name and current LAN address.

```text
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:8443:127.0.0.1:8443 -L 127.0.0.1:8444:127.0.0.1:8444 -L 127.0.0.1:8445:127.0.0.1:8445 SERVER_USER@SERVER_ADDRESS
```

On the first connection, SSH may ask you to verify the host key. For an ED25519 prompt, compare the fingerprint with the output of `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the server before accepting. Enter the Mac account password when prompted. The terminal shows no characters while you type. Once connected, the command sits quietly. Leave that window open.

### Trust the RowFrame certificate on the client

If the browser reports an untrusted certificate, run `mkcert -CAROOT` on the server to find its CA directory. Copy only the public `rootCA.pem` from that directory to the client's Downloads folder using a trusted method. Keep `rootCA-key.pem` and the server private keys on the server.

**macOS** · Run this in Terminal:

```bash
sudo security add-trusted-cert -d -r trustRoot -p ssl \
  -k /Library/Keychains/System.keychain "$HOME/Downloads/rootCA.pem"
```

**Windows** · Run this in PowerShell to import the CA for your Windows account. Then reopen Edge and try again. [Microsoft's certutil reference](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/certutil)

```powershell
certutil -user -addstore Root "$HOME\Downloads\rootCA.pem"
```

**Linux** · In Firefox, open **Settings → Privacy & Security → Certificates → View Certificates → Authorities → Import**, select `rootCA.pem`, and allow it to identify websites. If your browser uses the system trust store, on Ubuntu or Debian you can install the CA there with the commands below. Use your distribution's procedure on other systems. Some packaged browsers use their own trust settings. [Ubuntu's root CA guide](https://ubuntu.com/server/docs/how-to/security/install-a-root-ca-certificate-in-the-trust-store/) · [Mozilla's CA guidance](https://support.mozilla.org/en-US/kb/setting-certificate-authorities-firefox)

```bash
sudo cp "$HOME/Downloads/rootCA.pem" /usr/local/share/ca-certificates/rowframe-local.crt
sudo update-ca-certificates
```

### Open RowFrame in the client browser

Visit [https://127.0.0.1:8443/](https://127.0.0.1:8443/). Choose **Fixture workspace — Development**, select **Fixture analyst**, and click **Continue to RowFrame**.

### Troubleshoot remote access

| Symptom | What to check |
| --- | --- |
| SSH says `Connection refused` on port 22 | Confirm Remote Login is on and the IP is correct. On macOS run `nc -vz -G 5 SERVER_ADDRESS 22`, on Linux run `nc -vz -w 5 SERVER_ADDRESS 22`, or on Windows run `Test-NetConnection SERVER_ADDRESS -Port 22` in PowerShell. |
| SSH rejects the login | Confirm the server short username, account password, and Remote Login allowed-user list. |
| SSH sits quietly after the password | Leave it running and open RowFrame in your browser. |
| SSH says `Address already in use` | Check for another tunnel or local RowFrame process on the client. Use `lsof -nP -iTCP -sTCP:LISTEN` to locate the process. |
| The browser cannot connect, or SSH reports a channel connection refusal | Try the server RowFrame URL first and check the server launcher's output. Confirm the client tunnel is still running. |
| The browser opens RowFrame but sign-in fails | Check that all three ports are forwarded. Try `https://127.0.0.1:8444/.well-known/openid-configuration` for Development or port 8445 for Test. |
| Sign-in works but live pivots or saved reports fail | Check MySQL setup and the fixture's CA and password files. Follow the [local MySQL fixture guide](docs/local-development.md#local-mysql-fixture). |

Press **Ctrl+C** in the client terminal to close the tunnel. Press **Ctrl+C** in the server Terminal running the launcher to stop RowFrame and its sign-in services.

## 3. Debug a browser request in Xcode

Run Xcode on the servering RowFrame. The browser can run on that same Mac or on another computer through the SSH tunnel. Install the full [Xcode app](https://developer.apple.com/xcode/) if you have only Apple's command-line tools.

### Attach to the running service

1. In Terminal, go to the RowFrame repository root and run the launcher. It builds the Swift service in Debug mode and starts it with the local HTTPS and sign-in settings. Leave this Terminal window open. [Local development guide](docs/local-development.md#launch-over-https-and-sign-in)

   ```bash
   cd ~/Sites/RowFrame
   bash launch-local.sh --no-open
   ```

2. Open [Service/Package.swift](Service/Package.swift) in Xcode. Once the launcher prints the workspace chooser URL, choose **Debug → Attach to Process** and select **RowFrameService**. If the process is missing, check the launcher output first. [Apple's guide to attaching the debugger](https://developer.apple.com/documentation/xcode/diagnosing-and-resolving-bugs-in-your-running-app)
3. Open [PivotRoutes.swift](Service/Sources/RowFrameService/Pivots/PivotRoutes.swift) and click the gutter beside the first executable line inside `start(_ request: Request)` to set a breakpoint. Open [RowFrame in Safari](https://127.0.0.1:8443/), sign in, and click **Run** on a configured pivot. Use a working MySQL fixture for this example.
4. When Xcode pauses, inspect the variables and call stack. Safari may wait for a response while the service is paused. Click **Continue** in Xcode to let the request finish.

### Debug service startup

Use this path if the service exits before you can attach or if you need to stop at a breakpoint during startup.

1. Run the launcher once to prepare the web build, identity dependencies, and development HTTPS files. If the service fails before startup completes, use the Terminal output to check how far preparation got. Stop any running launcher with **Ctrl+C** before starting the Xcode copy so port 8443 is available.
2. In Xcode, select the **RowFrameService** scheme and choose **Product → Scheme → Edit Scheme**. Under **Run**, use the **Debug** build configuration and enable **Debug executable**. In **Arguments**, add `serve`, `--env`, and `development` as three separate launch arguments. In **Options**, set the custom working directory to the RowFrame repository root, using the path printed by `pwd` when you run it in the checkout. [Apple's guide to customizing schemes](https://developer.apple.com/documentation/xcode/customizing-the-build-schemes-for-a-project)
3. If you also need browser sign-in, run the fixture identity provider in a separate Terminal on the same Mac. It reads the development certificate, key, and client secret from `.tls` by default.

   ```bash
   cd ~/Sites/RowFrame
   node Identity/provider.mjs
   ```

4. For a certificate generated by mkcert, run `mkcert -CAROOT` in Terminal. In the Xcode scheme's **Run → Arguments → Environment Variables** section, set `ROWFRAME_OIDC_TRUST_FILE` to the full path of `rootCA.pem` in that directory. If you use a custom certificate, supply its matching CA and carry over any custom TLS or identity file paths you use with the launcher.
5. Set your startup breakpoint and choose **Product → Run**. Check the Xcode console for startup errors. If sign-in is part of the test, leave the identity provider running while you reproduce the issue in Safari.

| Symptom | What to check |
| --- | --- |
| Xcode cannot find the running service | Wait for the launcher to print its ready URL. If it exits first, debug startup using the scheme. |
| The breakpoint does not fire | Check that Xcode is attached to the service handling the Safari request and that the action actually reaches the route. |
| Xcode reports a port is in use | Stop the earlier service or launcher before running the scheme. |
| The Xcode build starts but the web page or sign-in fails | Check the working directory, `Web/dist`, the provider Terminal, and `ROWFRAME_OIDC_TRUST_FILE`. |
