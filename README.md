# runix

A single bash script that deploys and manages .NET and Node.js apps as **systemd services** on a Linux server that has **no internet**.
It needs bash, systemd, tar and coreutils. For `.zip` packages it also needs `unzip` or `python3`.

## Install

```bash
sudo bash runix self-install       # copies itself to /usr/local/bin/runix
runix doctor                        # checks the server
```

Run `runix` with no arguments to open an interactive menu. Run `runix help` to see every command.

## 1. Install runtimes (only once, from files you carry over)

Download these on a machine that has internet, then copy them to the server:

| Runtime | File to download | Where |
|---|---|---|
| ASP.NET Core web API | `aspnetcore-runtime-X.Y.Z-linux-x64.tar.gz` (includes the base runtime) | dotnet.microsoft.com → Download → "Binaries" |
| .NET console / worker | `dotnet-runtime-X.Y.Z-linux-x64.tar.gz` | same page |
| Node.js | `node-vX.Y.Z-linux-x64.tar.xz` | nodejs.org/dist/vX.Y.Z/ |

Use `arm64` instead of `x64` on ARM servers.

```bash
sudo runix runtime install aspnetcore-runtime-8.0.11-linux-x64.tar.gz
sudo runix runtime install node-v20.18.0-linux-x64.tar.xz
sudo runix runtime install node-v22.11.0-linux-x64.tar.xz   # several Node versions can live side by side
sudo runix runtime use node 22                               # change the default
runix runtime list
runix runtime check                                          # looks for missing libicu / libssl
```

.NET installs to `/opt/runtimes/dotnet`, and several versions can be installed side by side. Node installs to `/opt/runtimes/node/vX.Y.Z`.
.NET needs **libicu**. If the server doesn't have it, either install the `.deb`/`.rpm` offline, or run:
`runix env <app> set DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1`

## 2. Make a package (on your build machine)

**.NET**
```bash
dotnet publish -c Release -o publish            # framework-dependent (needs runtime on server)
# or self-contained (no runtime needed on server):
dotnet publish -c Release -r linux-x64 --self-contained -o publish
tar -czf myapi.tar.gz -C publish .
```

**Node.js:** offline servers can't run `npm install`, so **include `node_modules`**.
Build on the same OS and CPU type as the server, because native modules such as bcrypt and sharp are compiled for one platform.
```bash
npm ci && npm run build && npm prune --omit=dev
tar -czf web.tar.gz package.json node_modules dist     # whatever your app needs
```

## 3. Deploy

```bash
sudo runix deploy myapi ./myapi.tar.gz --port 5000 \
     --env 'ConnectionStrings__Default=Host=localhost;Database=app;Username=app;Password=...'
sudo runix deploy web ./web.tar.gz --port 3000 --runtime 20 --health-url http://localhost:3000/health
```

`deploy` does the following:
- Unpacks the package into a new release: `/opt/apps/<name>/releases/<timestamp>`.
- Works out the app type and start file. For .NET this comes from `*.runtimeconfig.json`. For Node it comes from `package.json` `main`, or else `server.js`, `index.js` or `dist/main.js`.
- Checks that the right .NET runtime is installed before anything is switched.
- Creates a system user named after the app, writes `/etc/systemd/system/<name>.service`, enables it, switches `current` and restarts.
- Watches startup for 5 seconds (`--wait N`), plus `--health-url` if you give one. **If the new release fails, it rolls back automatically** and marks that release `.failed`.
- Keeps the last 5 releases (`--keep N`).

Running the same command again with a new package updates the app, and the earlier settings are kept.
If detection fails, use `--entry MyApi.dll` (or `--entry server.js`), or run any command with `--exec 'npm start'`.

## Day-to-day commands

```bash
runix list                              # all apps: state, boot, port, release
runix status myapi
sudo runix restart myapi                # also: start / stop / enable / disable, or "all"
runix logs myapi -f                     # follow live logs (journald)
runix logs myapi --since "1 hour ago"
runix logs myapi --errors -n 50         # lines that look like errors/exceptions
runix logs myapi --grep "order 1234"
runix logs myapi --files                # app's own log files (logs/ folder, e.g. Serilog)
sudo runix env myapi set Jwt__Key=xyz --restart
runix env myapi                         # secrets are masked; --show reveals them
sudo runix config myapi --port 5001 --restart
runix releases myapi
sudo runix rollback myapi               # previous good release (or: rollback myapi 20261207-101500)
sudo runix remove myapi                 # remove service, keep files
sudo runix remove myapi --purge --yes   # remove everything (files, env vars, user)
sudo runix create legacy --dir /srv/legacy-app            # service for an app already on disk
sudo runix create sync --exec "/usr/bin/python3 sync.py" --dir /srv/sync
```

The `start`, `stop`, `restart`, `status` and `logs` commands also work on services that runix didn't create, such as `nginx`.

## Layout

```
/opt/apps/<name>/releases/<timestamp>/   unpacked releases
/opt/apps/<name>/current  -> releases/…  what the service runs
/opt/apps/<name>/shared/                 files copied into EVERY new release (appsettings.Production.json, .env …)
/opt/apps/<name>/data/                   persistent writable dir; also HOME and $APP_DATA_DIR
/etc/runix/apps/<name>.conf          app settings
/etc/runix/apps/<name>.env           environment variables (chmod 600)
/opt/runtimes/{dotnet,node}/             runtimes
```

Ports 5000 and 3000 set `ASPNETCORE_URLS` (dotnet) or `PORT` (node). Anything in the `.env` file overrides those defaults.
Default paths can be changed with `RUNIX_APPS_ROOT`, `RUNIX_RUNTIME_ROOT`, `RUNIX_KEEP_RELEASES` and similar variables.
