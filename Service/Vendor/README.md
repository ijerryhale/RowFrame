# MySQL Swift packages

- MySQLKit 4.10.2 at `b361fb48935c7f6a4204245dd23518693d6afc37`. Its SwiftPM manifest points to the bundled MySQLNIO package. [Upstream MySQLKit](https://github.com/vapor/mysql-kit/tree/b361fb48935c7f6a4204245dd23518693d6afc37)
- MySQLNIO 1.9.3 at `3cd7153792ab259a217507b775c14d9ddba3f79f`. RowFrame requires the TLS capability before sending authentication data and verifies the configured DNS name even when the certificate also contains the connected IP address. The connection deadline covers TCP, TLS, and authentication and closes the socket on timeout. [Upstream MySQLNIO](https://github.com/vapor/mysql-nio/tree/3cd7153792ab259a217507b775c14d9ddba3f79f)
