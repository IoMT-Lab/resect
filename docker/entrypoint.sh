#!/bin/bash
set -e

# Default to 1000 if variables are not passed
USER_ID=${HOST_UID:-1000}
GROUP_ID=${HOST_GID:-1000}

# Define a name for the group and user inside the container
CONTAINER_USER="appuser"
CONTAINER_GROUP="appgroup"

# Dynamically create the group if the GID doesn't exist yet
if ! getent group "$GROUP_ID" >/dev/null; then
    groupadd -g "$GROUP_ID" "$CONTAINER_GROUP"
else
    CONTAINER_GROUP=$(getent group "$GROUP_ID" | cut -d: -f1)
fi

# Dynamically create the user if the UID doesn't exist yet
if ! getent passwd "$USER_ID" >/dev/null; then
    useradd -s /bin/bash -u "$USER_ID" -g "$GROUP_ID" -m "$CONTAINER_USER"
else
    CONTAINER_USER=$(getent passwd "$USER_ID" | cut -d: -f1)
fi

# Ensure your app directory or home path is owned by the resolved user
export HOME=$(getent passwd "$USER_ID" | cut -d: -f6)

# Create a symlink at $HOME/.config pointing to /static_home
mkdir -p /static_home
ln -snf /static_home "$HOME/.config"

# Managed tool installs (Ghidra + its Temurin JRE) land in
# $HOME/.local/share/resect. Containers are run with --rm, so without this
# symlink every run would re-download ~1GB. Point it at the persistent volume.
mkdir -p /static_home/share-resect "$HOME/.local/share"
ln -snf /static_home/share-resect "$HOME/.local/share/resect"

# GhidraInstaller writes GHIDRA_DIR back into resect.config once it has
# installed. The baked /resect.config lives in the image layer and dies with
# the container, so keep the live config on the volume and seed it once.
if [ ! -f /static_home/resect.config ] && [ -f /resect.config ]; then
    cp /resect.config /static_home/resect.config
fi
export RESECT_CONFIG=/static_home/resect.config

chown -R "$USER_ID":"$GROUP_ID" "$HOME"
chown -R "$USER_ID":"$GROUP_ID" /static_home

# Default to 'cli' if no mode argument is provided
MODE=${1:-cli}

# Validate mode argument
case "$MODE" in
    cli)
        # Hand off execution to your app as the non-root user
        echo "Starting container as user: $CONTAINER_USER (UID: $USER_ID, GID: $GROUP_ID)"
        echo "Resect CLI available as 'resect-cli'"
        if [ -t 0 ]; then
            exec gosu "$CONTAINER_USER" "/bin/bash"
        else
            echo "No TTY detected; keeping container alive. Use 'docker exec -it' to attach."
            exec gosu "$CONTAINER_USER" tail -f /dev/null
        fi
        ;;
    gui)
        echo "Starting container as user: $CONTAINER_USER (UID: $USER_ID, GID: $GROUP_ID)"
        exec gosu "$CONTAINER_USER" "resect"
        ;;
    vnc)
        echo "Creating virtual display and starting VNC server..."
        rm -f /tmp/.X99-lock
        Xvfb :99 -screen 0 1920x1080x24 -ac >/tmp/xvfb.log 2>&1 &
        sleep 1
        x11vnc -display :99 -forever -nopw -shared -rfbport 5900 >/tmp/x11vnc.log 2>&1 &
        sleep 1
        export DISPLAY=:99
        echo "Starting container as user: $CONTAINER_USER (UID: $USER_ID, GID: $GROUP_ID)"

        echo "VNC server available on port 5900"
        exec gosu "$CONTAINER_USER" "resect"
        ;;
    *)
        # Anything else is a command to run as the user. Without this, callers
        # had to pass --entrypoint "" to run e.g. resect-cli with arguments,
        # which skipped this script entirely — and with it the persistent
        # symlinks and RESECT_CONFIG set up above, so managed Ghidra/JRE
        # installs landed in a throwaway layer and were re-downloaded each run.
        exec gosu "$CONTAINER_USER" "$@"
        ;;
esac


