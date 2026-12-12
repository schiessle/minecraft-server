#!/bin/bash
#
# Minecraft server setup script (Debian).
#
# Run as root from inside the checked out repository:
#
#   ./setup.sh --install    # set up a new server
#   ./setup.sh --update     # apply changes from this repository to an
#                           # already installed server

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

MC_USER="minecraft"
MC_HOME="/home/${MC_USER}"
ADMIN_GROUP="minecraft-admin"
ADMINS_FILE="${SCRIPT_DIR}/minecraft-admins"

BASHRC_MARKER_BEGIN="# >>> minecraft server >>>"
BASHRC_MARKER_END="# <<< minecraft server <<<"

GEYSER_URL="https://download.geysermc.org/v2/projects/geyser/versions/latest/builds/latest/downloads/spigot"
FLOODGATE_URL="https://download.geysermc.org/v2/projects/floodgate/versions/latest/builds/latest/downloads/spigot"

CRON_JOB="0 2 * * * ${MC_HOME}/.local/bin/minecraft-nightly-update >> ${MC_HOME}/nightly-update.log 2>&1"

# ------------------------------------------------------------
# Helpers
# ------------------------------------------------------------

info() { echo -e "\033[36m==>\033[0m $*"; }
note() { echo -e "\033[33m  ->\033[0m $*"; }
die()  { echo -e "\033[31mERROR:\033[0m $*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: $(basename "$0") --install | --update

  --install   Set up a new Minecraft server on this machine.
  --update    Update an already installed server with the current state of
              this repository (admins, compose file, scripts, snippets,
              sudoers, motd, cron job).
  --help      Show this help.

Must be run as root from inside the checked out repository.
EOF
}

# Primary group of a user (by convention equal to the user name).
user_group() {
    id -gn "$1"
}

# install_file <src> <dest> <owner> <group> <mode>
# Installs a file and reports whether it was created, updated or unchanged.
# Sets CHANGED=true if the content of the destination changed.
install_file() {
    local src="$1" dest="$2" owner="$3" group="$4" mode="$5"

    CHANGED=false
    if [ ! -f "${dest}" ]; then
        CHANGED=true
        note "Created ${dest}"
    elif ! cmp -s "${src}" "${dest}"; then
        CHANGED=true
        note "Updated ${dest}"
    else
        note "Unchanged ${dest}"
    fi

    install -o "${owner}" -g "${group}" -m "${mode}" "${src}" "${dest}"
}

# Removes the minecraft snippet from a .bashrc file.
remove_bashrc_snippet() {
    local bashrc="$1"
    if [ -f "${bashrc}" ] && grep -qF "${BASHRC_MARKER_BEGIN}" "${bashrc}"; then
        sed -i "/^${BASHRC_MARKER_BEGIN}\$/,/^${BASHRC_MARKER_END}\$/d" "${bashrc}"
    fi
}

is_installed() {
    id "${MC_USER}" >/dev/null 2>&1 && [ -f "${MC_HOME}/compose.yml" ]
}

# ------------------------------------------------------------
# Arguments
# ------------------------------------------------------------

MODE=""

case "${1:-}" in
    --install) MODE="install" ;;
    --update)  MODE="update" ;;
    --help|-h) usage; exit 0 ;;
    "")        usage; exit 1 ;;
    *)         echo "Unknown option: $1" >&2; echo >&2; usage >&2; exit 1 ;;
esac

[ "$#" -eq 1 ] || { usage >&2; exit 1; }

# ------------------------------------------------------------
# Preconditions
# ------------------------------------------------------------

[ "$(id -u)" -eq 0 ] || die "This script must be run as root."

[ -f /etc/debian_version ] || die "This script is intended for Debian systems."

for f in compose.yml bashrc/bashrc.snippet \
         etc/sudoers.d/minecraft etc/update-motd.d/99-minecraft \
         bin/minecraft bin/minecraft-nightly-update; do
    [ -f "${SCRIPT_DIR}/${f}" ] || die "Missing file in repository: ${f}"
done

# Site-specific files, not part of the git repository (see .gitignore).
for f in minecraft-admins whitelist.json; do
    [ -f "${SCRIPT_DIR}/${f}" ] || die "Missing ${f}.
       Create it from the example and adjust it:  cp ${f}.example ${f}"
done

if [ "${MODE}" = "install" ] && is_installed; then
    die "The Minecraft server is already installed (${MC_HOME}/compose.yml exists).
       Use '$(basename "$0") --update' to update it."
fi

if [ "${MODE}" = "update" ] && ! is_installed; then
    die "No installed Minecraft server found (${MC_HOME}/compose.yml is missing).
       Use '$(basename "$0") --install' to set it up."
fi

info "Running in ${MODE} mode."

# ------------------------------------------------------------
# 1. Required packages
# ------------------------------------------------------------

info "Checking required packages..."

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq sudo cron curl zstd jq ca-certificates >/dev/null

systemctl enable --now cron >/dev/null 2>&1 || true

jq -e 'type == "array"' "${SCRIPT_DIR}/whitelist.json" >/dev/null 2>&1 \
    || die "whitelist.json is not valid (expected a JSON array of {\"uuid\", \"name\"} entries)."

if ! command -v docker >/dev/null 2>&1; then
    note "Docker not found, installing docker.io..."
    apt-get install -y -qq docker.io >/dev/null
fi

if ! docker compose version >/dev/null 2>&1; then
    note "Docker compose plugin not found, installing docker-compose..."
    apt-get install -y -qq docker-compose >/dev/null
fi

systemctl enable --now docker >/dev/null 2>&1 || true

if ! docker compose version >/dev/null 2>&1; then
    die "'docker compose' is still not available after installing docker-compose.
       (Older Debian releases ship docker-compose v1, which has no 'docker compose' plugin.)
       Install Docker following https://docs.docker.com/engine/install/debian/
       and run this script again."
fi

# ------------------------------------------------------------
# 2. Groups and users
# ------------------------------------------------------------

info "Checking group '${ADMIN_GROUP}'..."

if getent group "${ADMIN_GROUP}" >/dev/null; then
    note "Group '${ADMIN_GROUP}' already exists."
else
    groupadd "${ADMIN_GROUP}"
    note "Created group '${ADMIN_GROUP}'."
fi

info "Checking user '${MC_USER}'..."

if id "${MC_USER}" >/dev/null 2>&1; then
    note "User '${MC_USER}' already exists."
else
    useradd --create-home --user-group --shell /bin/bash "${MC_USER}"
    note "Created user '${MC_USER}' (home: ${MC_HOME})."
fi

# The minecraft user needs access to the Docker daemon.
if getent group docker >/dev/null; then
    usermod -aG docker "${MC_USER}"
    note "'${MC_USER}' is member of 'docker'."
fi

MC_UID="$(id -u "${MC_USER}")"
MC_GID="$(id -g "${MC_USER}")"
MC_GROUP="$(user_group "${MC_USER}")"

# ------------------------------------------------------------
# 3. Administrators
# ------------------------------------------------------------

info "Checking administrators from minecraft-admins..."

ADMINS=()
while IFS= read -r line || [ -n "$line" ]; do
    # Strip comments and whitespace, skip empty lines.
    name="${line%%#*}"
    name="$(echo "$name" | tr -d '[:space:]')"
    [ -n "$name" ] && ADMINS+=("$name")
done < "${ADMINS_FILE}"

[ "${#ADMINS[@]}" -gt 0 ] || note "No administrators listed in ${ADMINS_FILE}."

CREATED_ADMINS=()

for admin in "${ADMINS[@]}"; do
    if id "${admin}" >/dev/null 2>&1; then
        note "User '${admin}' already exists."
    else
        useradd --create-home --user-group --shell /bin/bash "${admin}"
        CREATED_ADMINS+=("${admin}")
        note "Created user '${admin}'."
    fi

    usermod -aG "${ADMIN_GROUP}" "${admin}"
    note "'${admin}' is member of '${ADMIN_GROUP}'."

    # .bashrc snippet: remove an old version and append the current one.
    admin_home="$(getent passwd "${admin}" | cut -d: -f6)"
    admin_group="$(user_group "${admin}")"
    bashrc="${admin_home}/.bashrc"

    if [ ! -f "${bashrc}" ]; then
        if [ -f /etc/skel/.bashrc ]; then
            cp /etc/skel/.bashrc "${bashrc}"
        else
            touch "${bashrc}"
        fi
    fi

    bashrc_before="$(md5sum < "${bashrc}")"

    remove_bashrc_snippet "${bashrc}"
    {
        echo "${BASHRC_MARKER_BEGIN}"
        cat "${SCRIPT_DIR}/bashrc/bashrc.snippet"
        echo "${BASHRC_MARKER_END}"
    } >> "${bashrc}"

    chown "${admin}:${admin_group}" "${bashrc}"

    if [ "${bashrc_before}" = "$(md5sum < "${bashrc}")" ]; then
        note "Unchanged ${bashrc}"
    else
        note "Updated ${bashrc}"
    fi
done

# Users that are in the admin group but no longer listed in minecraft-admins
# lose their admin rights. Their accounts are not deleted.
REMOVED_ADMINS=()
IFS=',' read -r -a GROUP_MEMBERS <<< "$(getent group "${ADMIN_GROUP}" | cut -d: -f4)"

for member in "${GROUP_MEMBERS[@]}"; do
    [ -n "${member}" ] || continue

    listed=false
    for admin in "${ADMINS[@]}"; do
        [ "${member}" = "${admin}" ] && listed=true && break
    done

    if [ "${listed}" = false ]; then
        gpasswd -d "${member}" "${ADMIN_GROUP}" >/dev/null
        member_home="$(getent passwd "${member}" | cut -d: -f6)"
        remove_bashrc_snippet "${member_home}/.bashrc"
        REMOVED_ADMINS+=("${member}")
        note "Removed '${member}' from '${ADMIN_GROUP}' (no longer listed)."
    fi
done

# ------------------------------------------------------------
# 4. System files: sudoers and motd
# ------------------------------------------------------------

info "Installing system files..."

visudo -cqf "${SCRIPT_DIR}/etc/sudoers.d/minecraft" || die "Invalid sudoers file: etc/sudoers.d/minecraft"

install_file "${SCRIPT_DIR}/etc/sudoers.d/minecraft" /etc/sudoers.d/minecraft root root 0440

install -d -o root -g root -m 0755 /etc/update-motd.d
install_file "${SCRIPT_DIR}/etc/update-motd.d/99-minecraft" /etc/update-motd.d/99-minecraft root root 0755

# ------------------------------------------------------------
# 5. Files and directories for the minecraft user
# ------------------------------------------------------------

info "Installing files to ${MC_HOME}..."

install -d -o "${MC_USER}" -g "${MC_GROUP}" -m 0755 \
    "${MC_HOME}/.local" \
    "${MC_HOME}/.local/bin" \
    "${MC_HOME}/backups" \
    "${MC_HOME}/data" \
    "${MC_HOME}/data/plugins"

for script in "${SCRIPT_DIR}"/bin/*; do
    install_file "${script}" "${MC_HOME}/.local/bin/$(basename "${script}")" \
        "${MC_USER}" "${MC_GROUP}" 0755
done

# Copy the compose file and make sure the container runs with the
# UID/GID of the minecraft user, so that it can write to ./data.
tmp_compose="$(mktemp)"
sed -E \
    -e "s/^([[:space:]]*UID:[[:space:]]*).*/\1\"${MC_UID}\"/" \
    -e "s/^([[:space:]]*GID:[[:space:]]*).*/\1\"${MC_GID}\"/" \
    "${SCRIPT_DIR}/compose.yml" > "${tmp_compose}"
install_file "${tmp_compose}" "${MC_HOME}/compose.yml" "${MC_USER}" "${MC_GROUP}" 0640
COMPOSE_CHANGED="${CHANGED}"
rm -f "${tmp_compose}"

# Whitelist: whitelist.json in this repository is the source of truth.
# Changes made in-game (/whitelist add) are overwritten on update.
install_file "${SCRIPT_DIR}/whitelist.json" "${MC_HOME}/data/whitelist.json" \
    "${MC_USER}" "${MC_GROUP}" 0644

if [ "${CHANGED}" = true ] && \
   docker inspect -f '{{.State.Running}}' minecraft 2>/dev/null | grep -q true; then
    if docker exec minecraft rcon-cli whitelist reload >/dev/null 2>&1; then
        note "Reloaded whitelist on the running server."
    else
        note "Could not reload the whitelist. It is applied at the next server start."
    fi
fi

# ------------------------------------------------------------
# 6. Plugins: Geyser and Floodgate
#
# Only missing plugins are downloaded. Updating installed plugins
# is done by 'minecraft update' and the nightly update.
# ------------------------------------------------------------

install_plugin() {
    local name="$1"
    local url="$2"
    local target="$3"
    local tmp

    if [ -s "${target}" ]; then
        note "${name} already installed (updated by 'minecraft update' / nightly update)."
        return 0
    fi

    tmp="$(mktemp)"
    if ! curl --fail --location --silent --show-error "${url}" -o "${tmp}" || [ ! -s "${tmp}" ]; then
        rm -f "${tmp}"
        die "Download of ${name} failed."
    fi

    install -o "${MC_USER}" -g "${MC_GROUP}" -m 0644 "${tmp}" "${target}"
    rm -f "${tmp}"
    note "Installed ${name} to ${target}."
}

info "Checking plugins..."

# File names must match the ones used by bin/minecraft (update command).
install_plugin "Geyser-Spigot" "${GEYSER_URL}"    "${MC_HOME}/data/plugins/Geyser-Spigot.jar"
install_plugin "Floodgate"     "${FLOODGATE_URL}" "${MC_HOME}/data/plugins/floodgate-spigot.jar"

# ------------------------------------------------------------
# 7. Nightly cron job
# ------------------------------------------------------------

info "Installing nightly update cron job for '${MC_USER}'..."

current_cron="$(crontab -u "${MC_USER}" -l 2>/dev/null || true)"
{
    echo "${current_cron}" | grep -vF "minecraft-nightly-update" | sed '/^$/d' || true
    echo "${CRON_JOB}"
} | crontab -u "${MC_USER}" -

note "${CRON_JOB}"

# ------------------------------------------------------------
# Done
# ------------------------------------------------------------

echo
info "$([ "${MODE}" = "install" ] && echo "Installation" || echo "Update") completed."
echo

if [ "${#CREATED_ADMINS[@]}" -gt 0 ]; then
    echo "The following users were created without a password:"
    for admin in "${CREATED_ADMINS[@]}"; do
        echo "  - ${admin}    (set one with: passwd ${admin}, or add an SSH key)"
    done
    echo
fi

if [ "${#REMOVED_ADMINS[@]}" -gt 0 ]; then
    echo "The following users are no longer Minecraft admins (accounts were kept):"
    for member in "${REMOVED_ADMINS[@]}"; do
        echo "  - ${member}"
    done
    echo
fi

if [ "${#CREATED_ADMINS[@]}" -gt 0 ] || [ "${#REMOVED_ADMINS[@]}" -gt 0 ]; then
    echo "Group memberships take effect at the next login of the users."
    echo
fi

if [ "${MODE}" = "install" ]; then
    echo "Start the server with:"
    echo "  sudo -u ${MC_USER} ${MC_HOME}/.local/bin/minecraft start"
    echo "or, as an administrator after re-login:"
    echo "  minecraft start"
elif [ "${COMPOSE_CHANGED}" = true ]; then
    echo "compose.yml has changed. The running server still uses the old configuration."
    echo "Apply the changes (recreates the container, players will be disconnected) with:"
    echo "  minecraft start"
fi
