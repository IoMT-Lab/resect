# Minimum required just version: 1.40.0
set shell := ["bash", "-c"]

export OLLAMA_VER := '0.34.4'
export RENODE_VER := '1.16.1-f47391a4'
export RESECT_VER := '0.3.0'

export HOST_UID := `id -u`
export HOST_GID := `id -g`
export WAYLAND_DISPLAY := env('WAYLAND_DISPLAY', 'wayland-0')
export XDG_RUNTIME_DIR := env('XDG_RUNTIME_DIR', '/run/user/' + HOST_UID)

export ALLOW_BUILD := env('ALLOW_BUILD', '0')
export RESECT_GPU := env('RESECT_GPU', '0')
export OLLAMA_COMPOSE_FILE := if RESECT_GPU == '1' {'compose.ollama.gpu.yml'} else {'compose.ollama.cpu.yml'}

PROJECT_DIR := `pwd`
DOCKER_DIR := PROJECT_DIR + '/docker'
COMPOSE := 'docker compose --project-directory ' + PROJECT_DIR + ' --file ' + DOCKER_DIR + '/compose.yml'

INSTALL_PROFILE := '--profile init'
RUN_PROFILE := '--profile normal'
ALL_PROFILES := INSTALL_PROFILE + ' ' + RUN_PROFILE

alias cli := run_cli
alias gui := run_gui
alias vnc := run_vnc

help:
    @just --list

#===============================================================================
# Setup Recipes
#===============================================================================

[group('Setup')]
[doc('Execute first-time setup tasks, such as downloading models and initializing the database.')]
install:
    {{COMPOSE}} {{ALL_PROFILES}} run --rm ollama-init

[group('Setup')]
[doc('Create the working directory that will be mounted into the container, if it does not exist.')]
@create_workdir:
    mkdir -p workdir

[group('Setup')]
[doc('Pull the pinned versions of all images.')]
pull:
    #!/bin/bash
    set -euo pipefail
    # Deliberately NOT --ignore-pull-failures. It used to hide a missing
    # resect tag: `just pull` reported success, and the failure resurfaced
    # later as the app refusing to start for no stated reason.
    {{COMPOSE}} {{ALL_PROFILES}} pull --policy missing

#===============================================================================
# Teardown Recipes
#===============================================================================

[group('Teardown')]
[doc('Stop all running containers.')]
stop:
    {{COMPOSE}} {{ALL_PROFILES}} stop
    docker ps -q --filter label=com.docker.compose.oneoff=True \
        --filter label=com.docker.compose.project=$(basename {{PROJECT_DIR}}) | xargs -r docker stop

[group('Teardown')]
[doc('Clean all databases and caches.')]
[confirm("Are you sure you want to clean? This will remove any databases and caches.")]
clean:
    {{COMPOSE}} run --rm cache-cleaner

[group('Teardown')]
[doc('Uninstall all containers and volumes, including the one used for model storage.')]
[confirm("Are you sure you want to uninstall? This will remove all containers and volumes.")]
uninstall:
    {{COMPOSE}} {{ALL_PROFILES}} down -v --remove-orphans

#===============================================================================
# Run Recipes
#===============================================================================

[group('Run')]
[doc('Run the CLI version of Resect. Pass `headless` to run detached without a TTY.')]
run_cli headless='': create_workdir print_gpu_status
    #!/bin/bash
    set -euo pipefail
    if [ "{{headless}}" = 'headless' ]; then
        {{COMPOSE}} {{RUN_PROFILE}} run --rm -d -T resect cli
    else
        {{COMPOSE}} {{RUN_PROFILE}} run --rm resect cli
    fi

[group('Run')]
[doc('Attach to the running CLI container, or run a one-off command in it (e.g. `just exec_cli resect-cli --help`).')]
exec_cli *cmd:
    #!/bin/bash
    set -euo pipefail
    if [ -n "{{cmd}}" ]; then
        {{COMPOSE}} {{RUN_PROFILE}} exec -u "$HOST_UID:$HOST_GID" resect {{cmd}}
    else
        {{COMPOSE}} {{RUN_PROFILE}} exec -it resect /entrypoint.sh
    fi
    
[group('Run')]
[doc('Fetch the vendor SDK/doc corpus for a chip (e.g. `just corpus STM32WB05`).')]
corpus chip: create_workdir print_gpu_status
    #!/bin/bash
    set -euo pipefail
    {{COMPOSE}} {{RUN_PROFILE}} run --rm --entrypoint "" resect \
      resect-cli corpus fetch --chip {{chip}} --yes

[group('Run')]
[doc('Run the GUI version of Resect locally.')]
[no-exit-message]
run_gui: create_workdir print_gpu_status
    #!/bin/bash
    set -euo pipefail
    export INTERNAL_ENV_FILE={{DOCKER_DIR}}/gui.env
    {{COMPOSE}} {{RUN_PROFILE}} run  --service-ports --rm resect gui

[group('Run')]
[doc('Run the GUI version of Resect in a VNC session.')]
run_vnc: create_workdir print_gpu_status
    #!/bin/bash
    set -euo pipefail
    {{COMPOSE}} {{RUN_PROFILE}} run --service-ports --rm resect vnc

[group('Run')]
[doc('Print the logs for the Renode container.')]
logs: create_workdir print_gpu_status
    #!/bin/bash
    set -euo pipefail
    {{COMPOSE}} {{RUN_PROFILE}} logs renode

#===============================================================================
# Distribution Recipes
#===============================================================================

[group('Distribution')]
[doc('Export all Docker images making up the compose setup')]
export-images dest: pull
    #!/bin/bash
    set -euo pipefail
    IMAGES=$({{COMPOSE}} {{ALL_PROFILES}} config --images | sort -u | xargs)
    echo "Exporting images to {{dest}}"
    docker save $IMAGES | gzip > "{{dest}}"
    
[group('Distribution')]
[doc('Import Docker images from a gzipped archive.')]
import-images src:
    #!/bin/bash
    set -euo pipefail
    echo "Importing images from {{src}}"
    gunzip -c "{{src}}" | docker load

#===============================================================================
# Private recipes
#===============================================================================

[group('Distribution')]
[doc('Build the resect image from this checkout, tagged RESECT_VER.')]
build:
    #!/bin/bash
    set -euo pipefail
    if [ "$ALLOW_BUILD" != '1' ]; then
        echo "Refusing to build: set ALLOW_BUILD=1 to confirm." >&2
        echo "Building replaces the pulled image for this checkout." >&2
        exit 1
    fi
    BRANCH=$(git -C {{PROJECT_DIR}} rev-parse --abbrev-ref HEAD)
    SHA=$(git -C {{PROJECT_DIR}} rev-parse --short HEAD)
    DIRTY=$(git -C {{PROJECT_DIR}} status --porcelain | head -c1)
    echo "Building resect:$RESECT_VER from $BRANCH @ $SHA${DIRTY:+ (dirty)}"
    if [ -n "$DIRTY" ]; then
        echo "WARNING: working tree is dirty; the image will not match any commit." >&2
    fi
    {{COMPOSE}} build resect

[group('Distribution')]
[doc('Push the resect image to the registry. Builds first; refuses on a dirty tree.')]
publish: build
    #!/bin/bash
    set -euo pipefail
    # A published tag is how everyone else gets the app, and the justfile pins
    # RESECT_VER — so an image built from the wrong commit resolves silently
    # and hands people something that merely looks current. Refuse rather than
    # let that happen quietly.
    if [ -n "$(git -C {{PROJECT_DIR}} status --porcelain)" ]; then
        echo "Refusing to publish a dirty tree: commit or stash first." >&2
        exit 1
    fi
    BRANCH=$(git -C {{PROJECT_DIR}} rev-parse --abbrev-ref HEAD)
    SHA=$(git -C {{PROJECT_DIR}} rev-parse --short HEAD)
    if ! git -C {{PROJECT_DIR}} merge-base --is-ancestor HEAD "origin/$BRANCH" 2>/dev/null; then
        echo "Refusing to publish: HEAD is not pushed to origin/$BRANCH." >&2
        echo "Nobody could reproduce this image from the repository." >&2
        exit 1
    fi
    echo "Publishing resect:$RESECT_VER from $BRANCH @ $SHA"
    read -p "Continue? [y/N] " -n 1 -r; echo
    [[ $REPLY =~ ^[Yy]$ ]] || exit 1
    docker push nexus.medmakers.io/docker/resect:$RESECT_VER

[private]
@print_gpu_status:
    echo "====================================="
    echo "GPU support is {{if RESECT_GPU == '1' {'enabled'} else {'disabled'}}}."
    echo "====================================="
    echo ""