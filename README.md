# Minecraft Server Setup

This repository holds the setup for a Paper Minecraft server. The server runs in Docker
([itzg/minecraft-server](https://docker-minecraft-server.readthedocs.io/en/latest/)) and has
Geyser/Floodgate, so both Java and Bedrock players can join.

`setup.sh` installs and configures everything on a Debian server.

## Requirements

- Debian trixie (13) or newer. Older releases ship an old `docker-compose` that does
  not provide the `docker compose` command. On those, install Docker from
  <https://docs.docker.com/engine/install/debian/> first.
- Root access.
- Internet access (for apt packages, the Geyser/Floodgate downloads and the Docker image).

## Before you run it

Two site-specific files are not part of the repository (they are listed in
`.gitignore`). Create them from the examples:

```bash
cp minecraft-admins.example minecraft-admins
cp whitelist.json.example whitelist.json
```

1. **Admins (`minecraft-admins`):** put one Linux user name per line. Lines starting
   with `#` are ignored. Any user that does not exist yet is created.
2. **Whitelist (`whitelist.json`):** the players who may join, as
   `{"uuid": ..., "name": ...}` entries. Bedrock players connecting through
   Geyser/Floodgate use their Floodgate UUID and a `.` before the name. The setup
   script copies the file to `/home/minecraft/data/whitelist.json`.
   This file is the source of truth: players added in-game with `/whitelist add` are
   overwritten by the next `./setup.sh --update`, so add them to this file.
3. **Server settings:** check `compose.yml`, especially `TZ` and the ports.
   You don't need to change `UID`/`GID`. The setup script sets them to the IDs of the
   `minecraft` user. No RCON password is configured: the image generates a random one,
   and the RCON port is not published.

## Installation

The script must be run as root from inside the repository, and you must always
choose a mode:

| Command | Use it for |
|---------|------------|
| `./setup.sh --install` | Setting up a new server. Refuses to run if the server is already installed |
| `./setup.sh --update` | Applying changes from this repository to an installed server. Refuses to run if nothing is installed |
| `./setup.sh --help` | Showing the usage help |

Check out the repository as root and run the installation:

```bash
git clone <repository-url> /root/minecraft-server
cd /root/minecraft-server
./setup.sh --install
```

## Updating an installed server

After changes to the repository (`compose.yml`, a script in `bin/`, the `.bashrc`
snippet, ...), pull them on the server and run the update:

```bash
cd /root/minecraft-server
git pull
./setup.sh --update
```

`minecraft-admins` and `whitelist.json` are not in git. Edit them directly in the
checkout on the server, then run `./setup.sh --update`.

The update:

- Installs all files again and reports for each one whether it was `Created`,
  `Updated` or `Unchanged`.
- Copies `whitelist.json` to the server. If it changed and the server is running,
  the whitelist is reloaded right away, with no restart.
- Creates admins that were added to `minecraft-admins` and adds them to `minecraft-admin`.
- Removes users from `minecraft-admin` who are no longer listed and removes the
  `.bashrc` snippet from their accounts. **The accounts themselves are not deleted.**
- Replaces the `.bashrc` snippet of every admin with the current version, so it is
  never added twice.
- Downloads only plugins that are missing. Installed plugins are updated by
  `minecraft update` and the nightly update.
- **Does not restart the server.** If `compose.yml` changed, the script says so.
  Apply the change with `minecraft start` when nobody is playing, because it recreates
  the container.

### What the script does

| Step | Result |
|------|--------|
| Packages | Installs `sudo`, `cron`, `curl`, `zstd`, `jq`. Installs `docker.io` and `docker-compose` if they are missing |
| Server user | Creates the user `minecraft` (home `/home/minecraft`) and adds it to the `docker` group |
| Admin group | Creates the group `minecraft-admin` |
| Admins | Creates every user listed in `minecraft-admins` if needed and adds them to `minecraft-admin` |
| `.bashrc` | Adds `bashrc/bashrc.snippet` to each admin's `~/.bashrc`, which defines the `minecraft` command |
| sudo | Installs `etc/sudoers.d/minecraft` to `/etc/sudoers.d/minecraft` after checking it with `visudo`. Members of `minecraft-admin` can then run the admin script as `minecraft` |
| Login message | Installs `etc/update-motd.d/99-minecraft`, which shows the server status and available commands at login |
| Scripts | Copies `bin/*` to `/home/minecraft/.local/bin/` |
| Compose file | Copies `compose.yml` to `/home/minecraft/compose.yml` and sets `UID`/`GID` to the IDs of the `minecraft` user |
| Whitelist | Copies `whitelist.json` to `/home/minecraft/data/whitelist.json` |
| Directories | Creates `/home/minecraft/backups` and `/home/minecraft/data/plugins` |
| Plugins | Downloads Geyser-Spigot and Floodgate into `data/plugins/`. Skips any that are already installed |
| Cron | Runs `minecraft-nightly-update` every night at 02:00 as `minecraft` |

All files below `/home/<user>` are owned by that user and the group of the same name.

### After the installation

- New admin accounts have **no password**. Set one with `passwd <user>` or add an
  SSH key to `~/.ssh/authorized_keys`.
- Group changes only apply after the next login, so admins must log out and back in.
- Start the server:

  ```bash
  minecraft start
  ```

## Daily use

Admins can use these commands after logging in:

| Command | Description |
|---------|-------------|
| `minecraft start` | Start the server |
| `minecraft stop` | Stop the server |
| `minecraft restart` | Restart the server |
| `minecraft update` | Pull a new Docker image, update the plugins and the Paper version |
| `minecraft backup` | Stop the server, create a backup in `/home/minecraft/backups` (keeps the last 3), start it again |
| `minecraft logs` | Follow the server log |
| `minecraft console` | Attach to the server console (detach with `Ctrl+P`, `Ctrl+Q`) |
| `minecraft status` | Show the container status |
| `minecraft players` | Show the players who are online |
| `minecraft help` | Show help |

### Nightly update

Every night at 02:00, `minecraft-nightly-update` checks for updates. If players are
online, it does nothing. Otherwise it:

1. Checks for a new Docker image.
2. Stops the server.
3. Downloads the latest Geyser-Spigot and Floodgate builds and compares them with the
   installed jars.
4. If anything is new, creates a backup in `/home/minecraft/backups`.
5. Replaces any plugin that changed. The previous version is kept in
   `/home/minecraft/backups/plugins/`.
6. Recreates the container. If there was no new image, the container is recreated
   with `FORCE_REDOWNLOAD` so that Paper downloads a newer build if one exists.

If something fails after the server has been stopped, it is started again
automatically.

Output goes to `/home/minecraft/nightly-update.log`.

## File locations on the server

```
/home/minecraft/
├── compose.yml               # Docker Compose file
├── data/                     # Server data (world, configs, plugins)
│   └── plugins/
├── backups/                  # Backups created by `minecraft backup` / nightly update
│   └── plugins/              # Previous plugin jars replaced by an update
├── nightly-update.log
└── .local/bin/
    ├── minecraft             # Admin script
    └── minecraft-nightly-update
/etc/sudoers.d/minecraft
/etc/update-motd.d/99-minecraft
```
