# runix

A single bash script that deploys and manages **.NET, Node.js and static frontend** apps on a Linux server that has **no internet**.
Apps run as systemd services, and **nginx or Caddy** sits in front as reverse proxy and web server.
It needs bash, systemd, tar and coreutils. Some features need more: `.zip` packages need `unzip` or `python3`, domains need nginx or Caddy, and port checks need `ss`.

## Contents
- [Supported Linux distributions](#supported-linux-distributions)
- [Install](#install)
- [1. Install runtimes](#1-install-runtimes-only-once-from-files-you-carry-over)
- [2. Make a package](#2-make-a-package-on-your-build-machine)
- [3. Deploy](#3-deploy)
- [nginx, domains and static sites](#nginx-domains-and-static-sites)
- [Caddy instead of nginx](#caddy-instead-of-nginx)
- [Security sandbox and writable folders](#security-sandbox-and-writable-folders)
- [Resource limits](#resource-limits)
- [Disk safety](#disk-safety)
- [History and locking](#history-and-locking)
- [Day-to-day commands](#day-to-day-commands)
- [Updating and uninstalling runix](#updating-and-uninstalling-runix)
- [Layout](#layout)

## Supported Linux distributions

runix works on any Linux that uses **systemd** and has **bash 4.2+**. The distros below are tested automatically on every change by [GitHub Actions](.github/workflows/distros.yml), which runs `tests/run.sh` inside each distro's official container image:

| Family | Tested versions | Install deps |
|---|---|---|
| Ubuntu | 22.04, 24.04 | `apt install unzip xz-utils` |
| Debian | 12, 13 | `apt install unzip xz-utils` |
| Oracle Linux | 8, 9, 10 | `dnf install unzip` |
| Rocky / AlmaLinux | 8, 9 (Alma 10) | `dnf install unzip` |
| CentOS Stream | 9 | `dnf install unzip` |
| Fedora | latest | `dnf install unzip` |
| Amazon Linux | 2023 | `dnf install unzip tar` |
| openSUSE | Leap 15.6, Tumbleweed | `zypper install unzip` |
| Arch Linux | latest | `pacman -S unzip` |

`runix doctor` shows what is missing on your server and prints the right install command for your distro.

**Not supported:**
- Alpine Linux, because it uses OpenRC instead of systemd.
- Amazon Linux 2, CentOS 7 and Debian 11. All three are past end of life. Amazon Linux 2 and CentOS 7 also have a glibc too old for Node.js 18+.

On systemd versions older than 232, runix still works, but services get a lighter sandbox (`ProtectSystem=full`).

### What runix handles for you on each family

**RHEL, Oracle Linux, Rocky, Alma, Fedora, CentOS Stream, Amazon Linux 2023**
- **sudo:** on these distros `sudo` doesn't search `/usr/local/bin`. `runix self-install` therefore also links `/usr/bin/runix`, so `sudo runix ...` works.
- **SELinux** (enforcing on RHEL and its clones, permissive on Amazon Linux 2023):
  - For nginx proxying apps, runix turns on `httpd_can_network_connect`. Without it nginx returns 502 errors.
  - Static sites are labelled `httpd_sys_content_t` (with `semanage` if it's installed, otherwise `chcon`).
  - Files copied from your home folder are given the correct label.
- **firewalld** is on by default. runix doesn't change your firewall, but it tells you the exact `firewall-cmd` command to open the ports an app or site needs. On Ubuntu, it does the same for `ufw` when ufw is enabled.

**Arch Linux**
- Arch's default `nginx.conf` doesn't load `conf.d/`. runix detects this and tells you the `include` line to add.

**All distros**
- **systemd version:** runix reads it and only writes service settings it understands. Running `runix refresh` after a distro upgrade switches on the newer sandbox settings.
- **Node.js:** official Node 18+ builds need glibc 2.28 or newer. If a Node version can't run on the server, `runix runtime install` warns you.

## Install

```bash
git clone https://github.com/monirujjaman-dev/runix.git     # or copy the 'runix' file over
cd runix && sudo ./runix self-install                        # → /usr/local/bin/runix
runix doctor                                                 # checks the server
sudo runix disk --journal-max 1G                             # recommended: logs can never fill the disk
```

Run `runix` with no arguments to open an interactive menu. Run `runix help` to see every command.

## 1. Install runtimes (only once, from files you carry over)

Download these on a machine that has internet, then copy them to the server:

| Runtime | File to download | Where |
|---|---|---|
| ASP.NET Core web API | `aspnetcore-runtime-X.Y.Z-linux-x64.tar.gz` (includes the base runtime) | dotnet.microsoft.com → Download → "Binaries" |
| .NET console / worker | `dotnet-runtime-X.Y.Z-linux-x64.tar.gz` | same page |
| Node.js | `node-vX.Y.Z-linux-x64.tar.xz` | nodejs.org/dist/vX.Y.Z/ |
| Static sites / domains | nothing, only **nginx** or **Caddy** (install its `.deb`/`.rpm` offline) | |

Use `arm64` instead of `x64` on ARM servers.

```bash
sudo runix runtime install aspnetcore-runtime-8.0.11-linux-x64.tar.gz
sudo runix runtime install node-v20.18.0-linux-x64.tar.xz
sudo runix runtime install node-v22.11.0-linux-x64.tar.xz   # several Node versions can live side by side
sudo runix runtime use node 22                               # change the default
runix runtime list
runix runtime check                                          # looks for missing libicu / libssl
```

.NET needs **libicu**. If the server doesn't have it, either install the `.deb`/`.rpm` offline, or run:
`runix env <app> set DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1`

## 2. Make a package (on your build machine)

**.NET**
```bash
dotnet publish -c Release -o publish                                       # framework-dependent
dotnet publish -c Release -r linux-x64 --self-contained -o publish         # or: no runtime needed on server
cd publish && zip -r ../myapi.zip . && cd ..                               # zip or tar.gz, either works
```

**Node.js:** offline servers can't run `npm install`, so **include `node_modules`**.
Build on the same OS and CPU type as the server, because native modules are compiled for one platform.
```bash
npm ci && npm run build && npm prune --omit=dev
tar -czf api.tar.gz package.json node_modules dist
```

**Static frontend** (React, Vue, Angular, Vite…): package only the build output.
```bash
npm run build
tar -czf web.tar.gz -C dist .          # or zip the dist/ folder; runix detects it from index.html
```

## 3. Deploy

```bash
sudo runix deploy myapi ./myapi.zip --port 5000 \
     --env 'ConnectionStrings__Default=Host=localhost;Database=app;Username=app;Password=...'
sudo runix deploy web ./web.tar.gz          # static site (no port, no service)
```

`deploy` does the following:
1. **Takes a lock** for the app, so two deploys can't run at once.
2. **Checks the port.** It refuses if another runix app or another program already uses it. Pass `--force` to override.
3. **Checks disk space.** It refuses if unpacking would leave less than 500 MB free.
4. Unpacks into `/opt/apps/<name>/releases/<timestamp>` and works out the type:
   - `*.runtimeconfig.json` → dotnet
   - `package.json` → node
   - `index.html` → static
5. Checks that the right .NET runtime is installed.
6. Writes a **sandboxed** systemd service and switches `current` to the new release.
7. Restarts the app and watches startup for 5 seconds (`--wait N`), plus `--health-url` if you give one.
8. **If the new release fails, it rolls back automatically** and marks that release `.failed`.
9. **Records** who deployed what, and the result, in the history log. It keeps the last 5 releases (`--keep N`).

Running the same command again with a new package updates the app, and all earlier settings are kept.

## nginx, domains and static sites

Point a domain, or the server's IP address, at an app:

```bash
sudo runix nginx web   --domain app.example.com                    # static site on /
sudo runix nginx myapi --domain app.example.com --path /api/       # API on /api/ of the same domain
sudo runix nginx admin --domain 192.168.1.20                       # no DNS? use the server IP
sudo runix nginx web   --domain app.example.com --ssl-cert /etc/ssl/app.crt --ssl-key /etc/ssl/app.key
sudo runix nginx myapi --off                                       # remove from nginx
runix nginx                                                        # what is served where
```

Here is what `runix nginx` does:
- Apps that share a domain go into one file, `/etc/nginx/conf.d/runix-<domain>.conf`. runix tests it with `nginx -t` and reloads nginx. **If the test fails, the old config is restored** and nothing changes.
- When an app is behind nginx, runix **moves it to listen on `127.0.0.1` only**. The port is then closed to the network, and nginx is the only way in.
- **.NET apps** get `ASPNETCORE_FORWARDEDHEADERS_ENABLED=true`, so they see the real client IP and `https`.
- **Proxied apps** get WebSocket and SignalR support.
- **Static sites** get SPA routing (unknown URLs serve `index.html`), long cache headers for assets, and no-cache for `index.html`.
- **Uploads** are limited with `--max-body 50m` (the default).
- **Static sites have their own logs:** `runix logs web` shows the nginx access log, and `runix logs web --errors` shows its error log.

Without nginx you can still choose the listen address yourself: `--bind 127.0.0.1` (or `--local`), `--public` (0.0.0.0), or a specific IP.
**Node apps** must listen on `process.env.HOST` and `process.env.PORT` for this to work.

## Caddy instead of nginx

`runix caddy` takes the same options as `runix nginx`. Use whichever web server you prefer.

```bash
sudo runix caddy web   --domain app.example.com                     # plain HTTP (the offline default)
sudo runix caddy myapi --domain app.example.com --path /api/
sudo runix caddy web   --domain app.example.com --tls internal      # HTTPS from Caddy's own CA, works offline
sudo runix caddy web   --domain app.example.com --ssl-cert /etc/ssl/app.crt --ssl-key /etc/ssl/app.key
sudo runix caddy web   --domain app.example.com --tls auto          # Let's Encrypt — only if the server is online
sudo runix caddy myapi --off
runix proxy                                                         # every site, and which server serves it
```

How it works with Caddy:
- Each domain gets its own file, `/etc/caddy/runix/runix-<domain>.caddy`. runix adds a single `import /etc/caddy/runix/*.caddy` line to your `/etc/caddy/Caddyfile` and keeps a backup. The rest of your Caddyfile is left alone.
- Every change is checked with `caddy validate` before Caddy reloads. **If the check fails, the old config is restored** and nothing changes.
- **HTTPS:** Caddy normally fetches certificates from Let's Encrypt, which fails on an offline server. So runix uses plain HTTP unless you choose another option:
  - `--tls internal`: Caddy's own certificate authority. Browsers warn until you install Caddy's root certificate (`/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt`) on client machines.
  - `--ssl-cert` / `--ssl-key`: your own certificate files.
  - `--tls auto`: Let's Encrypt, only on servers that are online.
- An app added to a domain that already has HTTPS uses the same HTTPS settings.
- As with nginx, the app is moved to listen on `127.0.0.1` only. It gets forwarded headers and WebSockets automatically. Static sites get SPA routing and cache headers.
- `runix logs <static-site>` shows Caddy's JSON access log for the site. `--errors` shows only 4xx/5xx requests.
- **One domain uses one web server.** You can't put `/api/` on Caddy and `/` on nginx for the same domain.
- To move an app from one server to the other, run the other command, e.g. `runix caddy myapi --domain ...`. runix removes it from the old server.
- If both nginx and Caddy are running, runix warns you, because both want ports 80 and 443.

## Security sandbox and writable folders

Every service gets systemd hardening by default:
- `ProtectSystem=strict`: the whole OS is read-only for the app.
- `NoNewPrivileges` and `PrivateTmp`.
- Kernel, clock and cgroup protection.
- `UMask=0027`.
- It runs as its own system user.

The app can **only write to `/opt/apps/<name>/data`**, which is also its `HOME` and `$APP_DATA_DIR`.

If the app writes inside its own folder, list those folders with `--writable`.
They are moved into `data/` and linked into each release, so they become writable **and survive new releases**. This matters because uploads would otherwise disappear on the next deploy.

```bash
sudo runix deploy myapi ./myapi.zip --writable logs,wwwroot/uploads
sudo runix config myapi --writable App_Data --restart
sudo runix config legacy --no-harden --restart          # turn the sandbox off for one app if it breaks
```

## Resource limits

```bash
sudo runix deploy myapi ./myapi.zip --memory 512M --cpu 50%     # 100% = one full CPU core
sudo runix config myapi --memory 1G --cpu none --restart
runix status myapi                                               # shows current memory use / limit
```

`--memory` sets `MemoryMax`. If the app goes over it, systemd kills and restarts that app, and the rest of the server keeps running.
.NET follows the limit on its own. For Node, runix also sets `--max-old-space-size` to 75% of the limit.

## Disk safety

```bash
runix disk                         # free space, journal size, size of each app's releases and data
sudo runix disk --journal-max 1G   # cap all systemd logs (writes /etc/systemd/journald.conf.d/runix.conf)
sudo runix cleanup --keep 2        # delete old and failed releases of all apps
```

`deploy` and `runtime install` refuse to start if the disk would drop below 500 MB free. Change the reserve with `RUNIX_MIN_FREE_MB`, or pass `--force`.

## History and locking

```bash
runix history              # last 100 operations
runix history myapi -n 20
```
```
2026-12-08T10:15:02+0600 user=monir app=myapi action=deploy result=ok pkg=myapi.zip sha256=c06eb0039a1e0551 release=20261208-101500
2026-12-08T11:02:40+0600 user=monir app=myapi action=deploy result=rolled-back pkg=myapi.zip sha256=93e45a3d0233f656 release=20261208-110238 to=20261208-101500
```

The history log is `/var/log/runix/history.log`. It records deploy, rollback, config, nginx, start/stop/restart, remove, cleanup and runtime install, along with the real user (from `sudo`) and the package checksum.
Each app has a lock, so a second `deploy`, `rollback`, `config` or `remove` on the same app is refused while one is running.

## Day-to-day commands

```bash
runix list                              # state, listen address, URL, release of every app
runix status myapi
sudo runix restart myapi                # also: start / stop / enable / disable, or "all"
runix logs myapi -f                     # follow live logs (journald)
runix logs myapi --since "1 hour ago"
runix logs myapi --errors -n 50         # lines that look like errors/exceptions
runix logs myapi --grep "order 1234"
runix logs myapi --files                # the app's own log files
sudo runix env myapi set Jwt__Key=xyz --restart
runix env myapi                         # secrets are masked; --show reveals them
sudo runix config myapi --port 5001 --restart
runix releases myapi
sudo runix rollback myapi               # previous good release (or: rollback myapi 20261207-101500)
sudo runix remove myapi                 # remove service, keep files
sudo runix remove myapi --purge --yes   # remove everything (files, env vars, user, nginx entry)
sudo runix create legacy --dir /srv/legacy-app                  # service for an app already on disk
sudo runix create docs --dir /srv/docs-html                     # static folder already on disk
```

> `runix update` updates **runix itself**. To update an **app**, deploy its new package: `runix deploy myapi ./myapi-v2.zip`.

## Updating and uninstalling runix

**Update (works offline).** Bring the new version on a USB stick or with scp, in any of these forms: the `runix` file, a `git clone` folder, or GitHub's **Code → Download ZIP** (`runix-main.zip`).

```bash
sudo runix update ./runix-main.zip      # or: ./runix   or: ./runix-repo-folder/
sudo runix update --rollback            # undo: go back to the previous version
```

`update` does the following:
- Checks the new file before installing: it must be a valid runix script with no syntax errors.
- Refuses to install an older version unless you pass `--force`.
- Saves the current version in `/etc/runix/backup/` (the last 3 are kept).
- Runs `runix refresh`, which regenerates every app's service file and nginx site with the new version. **Apps are not restarted.** The new settings apply at the next restart, and refresh lists which apps changed. Add `--restart` to `runix refresh` to restart them right away, or pass `--no-refresh` to `update` to skip it.

On a machine with internet, the latest version is also available here:
`curl -fLo runix https://raw.githubusercontent.com/monirujjaman-dev/runix/main/runix`

**Uninstall**

```bash
sudo runix uninstall                     # removes only the runix command; apps keep running as normal services
sudo runix uninstall --purge             # removes runix AND everything it created (asks you to type 'purge')
sudo runix uninstall --purge --keep-runtimes
```

`--purge` first lists exactly what will be deleted:
- every app's service, files and system user
- runix nginx and Caddy sites, plus the `import` line in the Caddyfile
- runtimes (unless `--keep-runtimes`)
- `/etc/runix` and the history log
- the journal cap

It never touches nginx or Caddy themselves, your databases, or files outside these paths.

## Layout

```
/opt/apps/<name>/releases/<timestamp>/   unpacked releases (<timestamp>.failed = failed to start)
/opt/apps/<name>/current  -> releases/…  what runs / is served
/opt/apps/<name>/shared/                 files copied into EVERY new release (appsettings.Production.json, .env …)
/opt/apps/<name>/data/                   the only writable place; HOME; --writable folders live here
/etc/runix/apps/<name>.conf              app settings
/etc/runix/apps/<name>.env               environment variables (chmod 600)
/etc/nginx/conf.d/runix-<domain>.conf    generated nginx sites
/etc/caddy/runix/runix-<domain>.caddy    generated Caddy sites (imported from /etc/caddy/Caddyfile)
/var/log/runix/history.log               operation history
/etc/runix/backup/                       previous runix versions (for update --rollback)
/opt/runtimes/{dotnet,node}/             runtimes
```

Paths can be changed with these environment variables: `RUNIX_APPS_ROOT`, `RUNIX_RUNTIME_ROOT`, `RUNIX_NGINX_DIR`, `RUNIX_CADDYFILE`, `RUNIX_CADDY_DIR`, `RUNIX_LOG_DIR`, `RUNIX_KEEP_RELEASES` and `RUNIX_MIN_FREE_MB`.
