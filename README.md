# MessQL

MSSQL CLI client in the spirit of PostgreSQL's psql CLI client

_This code is a mess, apologies. PR's are welcome!_

I'm in the middle of a job change and I love PostgreSQL and `psql`.  
The new job is very MSSQL-heavy and I haven't used MSSQL in about 10 years.  
Back then their CLI was atrocious, surely it's decent now, right? Right?

The official MSSQL CLI is really an embarassment. Microsoft should be ashamed.

So I decided to take a stab at the main features I use from `psql`

### The Name

`MessQL` comes from two main things - the code is something i knocked out between jobs and it is a mess.  
The second thing is that in my head i tend to pronounce "MSSQL" as "MessQL"

## Installing

### Download a release

Download the ZIP for your operating system and CPU from the
[latest release](https://github.com/janoserdelyi/MessQL/releases/latest):

- Windows x64: `MessQL-win-x64.zip`
- Linux x64 or ARM64: `MessQL-linux-x64.zip` or `MessQL-linux-arm64.zip`
- macOS Intel or Apple Silicon: `MessQL-osx-x64.zip` or `MessQL-osx-arm64.zip`

Extract the ZIP and run `MessQL.exe` on Windows or `./MessQL` on Linux or macOS.
These builds include the .NET runtime; you don't need to install .NET or compile
the project. The operating system's native dependencies are still required.

### Build from source

Requires the .NET 10 SDK to build.

Publish a build to a fixed location (re-run this after pulling code changes):

```sh
cd src/
dotnet publish -c Release -o ~/.local/share/messql
```

Then make it runnable from any terminal. Add an alias to your `~/.zshrc` (or `~/.bashrc`):

```sh
alias messql="$HOME/.local/share/messql/MessQL"
```

and run `source ~/.zshrc`, or open a new terminal.

Alternatively, symlink the executable into a directory that is already on your `PATH`. Unlike an alias, this also works from scripts:

```sh
ln -s ~/.local/share/messql/MessQL ~/.local/bin/messql
```

## CLI Options

The `MessQL` binary accepts a few options - arguably the most important being help (`-h`, `--help`, `-?`);

This should result in :

```
Description:
  MSSQL cli in the spirit of psql

Usage:
  MessQL [options]

Options:
  -N, --alias <alias>        connect using an alias from ~/.mssqlpass. -d, -h, -p and -u override its values
  -d, --dbname <dbname>      database name to connect to
  -h, --host <host>          database server host [default: locahost]
  -p, --port <port>          database server port (default: "1433") [default: 1433]
  -u, --username <username>  database user name
  -W, --password             force password prompt (should happen automatically) [default: False]
  --spn <spn>                Kerberos service principal name to use, e.g. MSSQLSvc/host.example.com:1433
  --version                  Show version information
  -?, -h, --help             Show help and usage information
```

`MessQL` will look for `~/.mssqlpass`. For those familiar with PostgereSQL's `.pgpass`, it follows the same format, with an alias added as the first field.
You can have any number of lines in the config with each config formatted as

```
alias:host:port:database:user:password[:spn]
```

A line with no alias leaves the first field empty, so it starts with `:`

```
dev:dev-sql.example.com:1433:appdb:app_user:change-me
:other-sql.example.com:1433:reports:report_user:change-me
```

An empty `user` means integrated (Kerberos) security. An empty `password` means you are prompted for it. Blank lines and `#` comments are ignored. As in `.pgpass`, escape a literal `:` in any field with `\:` and a literal backslash with `\\` (a password of `pa:ss` is written `pa\:ss`). The older 5 field format (no alias) is still read.
[.mssqlpass.example](.mssqlpass.example) is a commented copy you can start from: `cp .mssqlpass.example ~/.mssqlpass && chmod 600 ~/.mssqlpass`

Connect with an alias using `-N` (`-a` is taken by psql's `--echo-all`, so it was avoided):

```
messql -N dev
```

Options you type win over the alias, e.g. `messql -N dev -d otherdb`. The alias's password is only used for the host, port and user it was written for, so overriding `-h`, `-p` or `-u` means it is not sent.

Without an alias, depending on which values you provide to the `MessQL` binary, it will seek to match values in `.mssqlpass` and will use the first matching line's values.

`MessQL` also reads `~/.messqlrc` on startup, in the spirit of psql's `.psqlrc`: one backslash command per line, blank lines and `--` comments ignored. Currently `\pset`, `\timing` and `\set` are supported there. For example, to always display NULL as `∅` and show query timings:

```
\pset null '∅'
\timing on
```

### Kerberos and SPNs

An empty `user` in `~/.mssqlpass` (or no `-u`) means integrated security: you sign in with your Kerberos ticket instead of a password. Most of the time this just works. When it doesn't, the error is usually:

```
The target principal name is incorrect.  Cannot generate SSPI context.
```

#### What an SPN is

A service principal name (SPN) is the name Active Directory knows a service by, so Kerberos can tell which account is running it. For SQL Server it looks like:

```
MSSQLSvc/<fully qualified host name>:<port>
MSSQLSvc/sql01.example.com:1433
```

To connect with Kerberos, the client asks the domain controller for a ticket for that SPN. The ticket only works if the SPN is registered in AD against the account SQL Server runs as. If it isn't registered (or is registered to a different account) there is no ticket, and you get the error above.

#### Why you might need to give one yourself

The client has to work out the SPN from the server name you gave it, and macOS/Linux and Windows do that differently:

- **Windows (SSMS)** uses the name you typed. If Kerberos still fails it quietly falls back to NTLM.
- **macOS/Linux (MessQL)** first canonicalizes the host through DNS: it follows CNAMEs and, for an IP address, does a reverse (PTR) lookup. It builds the SPN from the result. There is no NTLM fallback, Kerberos is all there is.

So a server can work from SSMS and fail from MessQL. Typical cases:

- You connect through a CNAME alias (e.g. `sql-alias` pointing at `real-listener`, an availability group listener). The SPN is registered under the real name, never under the alias.
- The server's IP has more than one PTR record, so the driver picks a name that has no SPN registered.

`--spn` skips the guesswork and tells the driver exactly which SPN to ask for. You only need it when the error above happens. It has no effect with a SQL login (`-u`), which doesn't use Kerberos.

#### How to find the SPN to use

You need the SPN that actually exists in AD, so look it up rather than guessing.

**The quick way:** [scripts/find-spn.sh](scripts/find-spn.sh) does steps 1 to 3 below for you. It is read only, and needs `host`, `ldapsearch` and a Kerberos ticket (`klist`). It prints the SPN and a ready to paste `~/.mssqlpass` line:

```
scripts/find-spn.sh -d mydb -N gms sql-alias.example.com
```

Options: `-p` port (default 1433), `-d` database and `-N` alias (only used to fill in the line), `-D` AD domain and `-S` domain controller (found through DNS by default). The manual steps are below if you want to see what it is doing.

1. **Find what name the server really has.** Check what your alias points at, and what the IP resolves back to:

   ```
   host sql-alias.example.com
   sql-alias.example.com is an alias for real-listener.example.com.
   real-listener.example.com has address 10.1.2.3

   host 10.1.2.3
   3.2.1.10.in-addr.arpa domain name pointer real-listener.example.com.
   3.2.1.10.in-addr.arpa domain name pointer some-other-name.example.com.
   ```

   The names in the `is an alias for` and `pointer` lines are the candidates. More than one pointer line is the second case above.

2. **Ask AD which of them have an SPN registered.** On a Windows machine:

   ```
   setspn -Q MSSQLSvc/real-listener*
   ```

   On the Mac you need a valid ticket (`klist` to check, `kinit you@YOUR.REALM` to get one). Find a domain controller, then search for the SPN with `ldapsearch`:

   ```
   dig +short SRV _ldap._tcp.example.com
   ldapsearch -LLL -Q -Y GSSAPI -H ldap://dc01.example.com -b "DC=example,DC=com" \
     "(servicePrincipalName=MSSQLSvc/real-listener*)" sAMAccountName servicePrincipalName
   ```

   A match lists the account that owns the SPN and its `servicePrincipalName` values, usually both `MSSQLSvc/real-listener.example.com:1433` and `MSSQLSvc/real-listener.example.com`. A name with no match has no SPN, so it can't be used. Your DBA or AD admin can also tell you.

3. **Use the one with the port**, `MSSQLSvc/real-listener.example.com:1433`, the port being the one you connect on.

Then pass it:

```
messql -h sql-alias.example.com -d mydb --spn MSSQLSvc/real-listener.example.com:1433
```

#### Saving it in ~/.mssqlpass

Put the SPN in `~/.mssqlpass` as an optional last field. It contains a `:`, so escape it as `\:`:

```
alias:host:port:database:user:password[:spn]
gms:sql-alias.example.com:1433:mydb:::MSSQLSvc/real-listener.example.com\:1433
```

Then `messql -N gms` just works. `--spn` on the command line wins over the field. The field is only used while `-h` and `-p` are left as the alias has them, since an SPN belongs to one server. The older 5 field format can't carry an SPN.

The lasting fix is for whoever owns AD/DNS to register the missing SPN or remove the stray PTR record, after which `--spn` isn't needed.

### Command history

Queries are saved to disk so up/down arrow history survives restarts, in the same format psql uses (`_HiStOrY_V2_`, one entry per line, multi-line queries stored on a single line and restored as multi-line). Two variables control it, set with `\set` or persisted in `~/.messqlrc`:

- `HISTFILE` where history is saved. defaults to `~/.messql_history`. end it with `-:DBNAME` to keep a separate history per database, e.g. `\set HISTFILE ~/.messql_history-:DBNAME`. setting it to `/dev/null` turns saving off
- `HISTSIZE` how many entries are kept. defaults to `500`. a negative number means no limit

```
\set HISTFILE ~/.messql_history-:DBNAME
\set HISTSIZE 1000
```

`\set` on its own lists the current values. `\set HISTFILE` or `\set HISTSIZE` without a value goes back to the default.

## Implemented features

This is where i would really love some PRs too - in addition to code structuring fun.

The following have been implemented in some form or fashion:

- Writing queries and getting results
- `\q` exit
- `\?` help
- `\x` expanded display
- `\pset null [STRING]` how NULL is displayed for the current session (the only `\pset` option so far)
- `\timing [on|off]` show how long each query took (`Time: 33.566 ms`). no argument toggles
- `\d`, `\d+` basic definitions of tables and views. accepts `name` (assumes `dbo`) or `schema.name`; `*` wildcards (e.g. `\d dbo.*`, `\d dbo.cust*`) describe every matching table and view, system ones included
- `\l`, `\l+`, `\lx` list databases. accepts a name pattern with `*` wildcards (e.g. `\l prod*`). `+` adds size and created date, `x` uses expanded output for that listing
- `\dt` table definitions. handles wildcards
- `\dn` schemas
- `\dv`, `\dvS` list views. accepts `schema` or `schema.name`, handles wildcards. `S` includes system views; giving a pattern (e.g. `\dv information_schema.*`) includes them too, as in psql
- `\df`, `\dfS` list functions and stored procedures. accepts `name` or `schema.name`, handles wildcards. `S` includes system objects
- `\sf name` show the source of a function or stored procedure
- `\sv name` show the definition of a view. accepts `name` or `schema.name`, works for system views like `information_schema.tables`
- `\c [DBNAME]`, `\connect` connect to another database on the same server, with the same host, port and credentials. on failure the previous connection is kept. with no argument shows the connection info. USER, HOST and PORT are not supported yet. with a `:DBNAME` `HISTFILE` the history switches too
- `\conninfo` connection info
- multi-line queries
- up/down arrow query history, saved to `HISTFILE` (see above)
- backspace
- still working on keyboard shortcuts for getting around and in-line editing, like left-right arrows

As you can see, there is **much** to implement though this handles my basic daily driver needs
