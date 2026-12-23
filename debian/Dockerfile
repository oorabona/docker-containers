ARG REMOTE_CR=ghcr.io/oorabona
ARG VERSION
FROM ${REMOTE_CR}/library/debian:${VERSION}
ARG LOCALES=en_US
ARG USER=debian
ARG GROUP=debian
ARG HOME=/home/${USER}
ARG SHELL=/bin/bash

# Install locales and sudo
RUN apt-get update && apt-get install -y locales sudo aptitude ca-certificates && rm -rf /var/lib/apt/lists/*

# An upgrade of the locales package, here or in an image built on this one, keeps only
# the locales listed in /etc/locale.gen.
RUN for l in ${LOCALES}; do \
    localedef -i $l -c -f UTF-8 -A /usr/share/locale/locale.alias ${l}.UTF-8 \
    && echo "${l}.UTF-8 UTF-8" >> /etc/locale.gen || exit 1; \
    done

# Use the first locale as the default
ENV LANG="${LOCALES%% *}.UTF-8"
ENV LANGUAGE="${LOCALES%% *}.UTF-8"
ENV LC_ALL="${LOCALES%% *}.UTF-8"
ENV DEBIAN_FRONTEND=noninteractive

# Check if the shell exists in the image and install it if it doesn't
RUN if [ ! -x ${SHELL} ]; then \
    apt-get update && apt-get install -y $(basename ${SHELL}) && rm -rf /var/lib/apt/lists/*; \
    fi

# Create user without password (security: no hardcoded credentials)
# Login should be done via SSH keys or container exec
RUN groupadd -r ${GROUP} && useradd -r -g ${GROUP} -d ${HOME} -s ${SHELL} ${USER} \
    && mkdir -p ${HOME} && chown ${USER}:${GROUP} ${HOME}

# Add the user to the sudoers (passwordless for container use)
RUN echo "${USER} ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/${USER} \
    && chmod 440 /etc/sudoers.d/${USER}

# Apply the distribution's current package updates. OS_UPDATES_DATE is the UTC day the
# build was prepared: a new value makes this step run again instead of being reused from
# the cache. Keep it below the slow steps, since every RUN under an ARG is cached per value.
ARG OS_UPDATES_DATE
RUN apt-get update -o APT::Update::Error-Mode=any \
    && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --with-new-pkgs \
        -o Dpkg::Options::=--force-confold \
    && rm -rf /var/lib/apt/lists/*

LABEL org.opencontainers.image.title="Debian" \
      org.opencontainers.image.description="Base Debian image with locales, sudo, and non-root user" \
      org.opencontainers.image.source="https://github.com/oorabona/docker-containers" \
      org.opencontainers.image.vendor="oorabona" \
      org.opencontainers.image.licenses="MIT"

# Add healthcheck to verify system is ready
HEALTHCHECK --interval=30s --timeout=10s --start-period=5s --retries=3 \
    CMD whoami || exit 1

# Set the user and workdir
USER ${USER}
WORKDIR ${HOME}
