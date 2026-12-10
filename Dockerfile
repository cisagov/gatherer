# Official Docker images are in the form library/<app> while non-official
# images are in the form <user>/<app>.
FROM docker.io/library/python:3.15.2-slim-trixie AS compile-stage

###
# Unprivileged user variables
###
ARG CISA_USER="cisa"
ENV CISA_HOME="/home/${CISA_USER}"
ENV VIRTUAL_ENV="${CISA_HOME}/.venv"

# Versions of the Python packages installed directly
# renovate: datasource=pypi depName=pip
ENV PYTHON_PIP_VERSION=26.3.1
# renovate: datasource=pypi depName=pipenv
ENV PYTHON_PIPENV_VERSION=2026.12.6
# renovate: datasource=pypi depName=setuptools
ENV PYTHON_SETUPTOOLS_VERSION=84.2.1

###
# Install the specified versions of pip and setuptools into the system
# Python environment; install the specified version of pipenv into the system Python
# environment; set up a Python virtual environment (venv); and install the specified
# versions of pip and setuptools into the venv.
#
# Note that we use the --no-cache-dir flag to avoid writing to a local
# cache.  This results in a smaller final image, at the cost of
# slightly longer install times.
###
RUN python3 -m pip install --no-cache-dir --upgrade \
        pip==${PYTHON_PIP_VERSION} \
        setuptools==${PYTHON_SETUPTOOLS_VERSION} \
    && python3 -m pip install --no-cache-dir --upgrade \
        pipenv==${PYTHON_PIPENV_VERSION} \
    # Manually create the virtual environment
    && python3 -m venv ${VIRTUAL_ENV} \
    # Ensure the core Python packages are installed in the virtual environment
    && ${VIRTUAL_ENV}/bin/python3 -m pip install --no-cache-dir --upgrade \
        pip==${PYTHON_PIP_VERSION} \
        setuptools==${PYTHON_SETUPTOOLS_VERSION}

###
# Install the Python dependencies into the virtual environment.
#
# Note that pipenv will install into a virtual environment if the VIRTUAL_ENV
# environment variable is set.
###
WORKDIR /tmp
COPY src/Pipfile src/Pipfile.lock ./
RUN pipenv install --clear --deploy --extra-pip-args="--no-cache-dir" --verbose

# Official Docker images are in the form library/<app> while non-official
# images are in the form <user>/<app>.
FROM docker.io/library/python:3.15.2-slim-trixie AS build-stage

###
# For a list of pre-defined annotation keys and value types see:
# https://github.com/opencontainers/image-spec/blob/master/annotations.md
#
# Note: Additional labels are added by the build workflow.
###
LABEL org.opencontainers.image.authors="vm-dev@gwe.cisa.dhs.gov"
LABEL org.opencontainers.image.vendor="Cybersecurity and Infrastructure Security Agency"

###
# Unprivileged user setup variables
###
ARG CISA_UID=2048
ARG CISA_GID=${CISA_UID}
ARG CISA_USER="cisa"
ENV CISA_GROUP=${CISA_USER}
ENV CISA_HOME="/home/${CISA_USER}"
ENV VIRTUAL_ENV="${CISA_HOME}/.venv"

###
# Create unprivileged user
###
RUN groupadd --system --gid ${CISA_GID} ${CISA_GROUP} \
    && useradd --system --uid ${CISA_UID} --gid ${CISA_GROUP} --comment "${CISA_USER} user" --create-home ${CISA_USER}

###
# Install everything we need
#
# We need redis-tools so we can use redis-cli to communicate with
# redis.  wget is used inside of gather-domains.sh.
###
# renovate: datasource=deb depName=bash
ENV BASH_VERSION=5.2.37-2+b10
# renovate: datasource=deb depName=redis-tools
ENV REDIS_TOOLS_VERSION=5:8.0.2-3+deb13u3
# renovate: datasource=deb depName=wget
ENV WGET_VERSION=1.25.0-2
ENV DEPS="bash=${BASH_VERSION} \
    redis-tools=${REDIS_TOOLS_VERSION} \
    wget=${WGET_VERSION}"
RUN apt update --quiet --quiet \
    && apt install --quiet --quiet --yes \
    --no-install-recommends --no-install-suggests \
    $DEPS \
    && apt --quiet --quiet clean \
    && rm --recursive --force /var/lib/apt/lists/*

###
# Install domain-scan
#
# The SHELL command is used to ensure that if any command in a pipeline
# fails then the image build fails. Source:
# https://docs.docker.com/develop/develop-images/dockerfile_best-practices/#using-pipes
###
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# domain-scan is fetched at a pinned commit and the downloaded tarball is
# verified against a recorded checksum before extraction so that image
# builds are reproducible.  To bump the pin, update DOMAIN_SCAN_REF to the
# new commit SHA and recalculate DOMAIN_SCAN_SHA256 to match:
#   wget --output-document - https://github.com/cisagov/domain-scan/tarball/<ref> | sha256sum
# Renovate proposes updates to DOMAIN_SCAN_REF as the upstream branch moves
# (see .github/renovate.json5), but DOMAIN_SCAN_SHA256 must be updated by
# hand in the same change.
ARG DOMAIN_SCAN_REF=13d7e7c12a546213247f7b7a13e3241f0a9dba3f
ARG DOMAIN_SCAN_SHA256=c1f4b7ef393496f9e842ee68b2928b2c2b3ce9dfe3b0e9d6ea9f4c0212f5f088
RUN mkdir ${CISA_HOME}/domain-scan \
    && wget --relative --output-document /tmp/domain-scan.tar.gz \
        https://github.com/cisagov/domain-scan/tarball/${DOMAIN_SCAN_REF} \
    && echo "${DOMAIN_SCAN_SHA256}  /tmp/domain-scan.tar.gz" | sha256sum --check - \
    && tar --extract --gzip --file /tmp/domain-scan.tar.gz \
        --strip-components 1 --directory ${CISA_HOME}/domain-scan/ \
    && rm /tmp/domain-scan.tar.gz

# Copy in the Python virtual environment created in compile-stage, symlink the
# Python binary in the venv to the system-wide Python, and add the venv to the PATH.
#
# Note that we symlink the Python binary in the venv to the system-wide Python so that
# any calls to `python3` will use our virtual environment. We are using short flags
# because the ln binary in Alpine Linux does not support long flags. The -f instructs
# ln to remove the existing file and the -s instructs ln to create a symbolic link.
###
COPY --from=compile-stage --chown=${CISA_USER}:${CISA_GROUP} ${VIRTUAL_ENV} ${VIRTUAL_ENV}
RUN ln --force --symbolic "$(command -v python3)" "${VIRTUAL_ENV}"/bin/python3
ENV PATH="${VIRTUAL_ENV}/bin:$PATH"

###
# Setup working directory and entrypoint
#
# Put this just before we change users because the copy (and every
# step after it) will always be rerun by docker, but we need to be
# root for the chown command.
###
COPY --chown=${CISA_USER}:${CISA_GROUP} src ${CISA_HOME}

###
# Prepare to run
#
# Pre-create ${CISA_HOME}/shared with the correct ownership so that the
# entrypoint can create files there without running as root.  Note that
# when a host directory is bind mounted over ${CISA_HOME}/shared it masks
# this directory, so the host directory must itself be writable by UID
# ${CISA_UID} as described in the README.
###
RUN mkdir --parents ${CISA_HOME}/shared \
    && chown ${CISA_USER}:${CISA_GROUP} ${CISA_HOME}/shared
WORKDIR ${CISA_HOME}
USER ${CISA_USER}:${CISA_GROUP}
ENTRYPOINT ["./gather-domains.sh"]
