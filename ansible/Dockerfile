# Build stage
ARG REMOTE_CR=ghcr.io/oorabona
ARG OS_VERSION
FROM ${REMOTE_CR}/library/ubuntu:${OS_VERSION} as builder

ARG VERSION
ARG UPSTREAM_VERSION
ARG PYASN1_VERSION
ARG PARAMIKO_VERSION
ARG CFFI_VERSION
ARG CRYPTOGRAPHY_VERSION
ARG PYCRYPTODOME_VERSION
ARG PYNACL_VERSION
ENV VIRTUAL_ENV=/opt/ansible-venv

# Validate required build args
RUN : "${VERSION:?required}" "${PYASN1_VERSION:?required}" "${PARAMIKO_VERSION:?required}" "${CFFI_VERSION:?required}" "${CRYPTOGRAPHY_VERSION:?required}" "${PYCRYPTODOME_VERSION:?required}" "${PYNACL_VERSION:?required}"

# Use UPSTREAM_VERSION for pip install if provided (raw version without suffix), fallback to VERSION
RUN --mount=type=cache,target=/root/.cache/pip \
    apt-get update -y \
    && apt-get install -y --no-install-recommends \
        python3 python3-pip python3-venv build-essential \
        python3-dev libffi-dev rustc cargo libsodium-dev libssl-dev \
    && python3 -m venv $VIRTUAL_ENV \
    && . $VIRTUAL_ENV/bin/activate \
    && pip install --upgrade pip setuptools wheel \
    && SODIUM_INSTALL=system pip install pynacl==${PYNACL_VERSION} \
    && INSTALL_VERSION="${UPSTREAM_VERSION:-$VERSION}" \
    && pip install pyasn1==${PYASN1_VERSION} paramiko==${PARAMIKO_VERSION} cffi==${CFFI_VERSION} cryptography==${CRYPTOGRAPHY_VERSION} pycryptodome==${PYCRYPTODOME_VERSION} ansible==${INSTALL_VERSION}

# Runtime stage
ARG REMOTE_CR
ARG OS_VERSION
FROM ${REMOTE_CR}/library/ubuntu:${OS_VERSION}

ARG VERSION

# Validate required build args
RUN : "${VERSION:?required}"

ENV DEBIAN_FRONTEND=noninteractive \
    VIRTUAL_ENV=/opt/ansible-venv \
    PATH="/opt/ansible-venv/bin:$PATH"

# Copy virtual environment from builder
COPY --from=builder $VIRTUAL_ENV $VIRTUAL_ENV

# Install only runtime dependencies
RUN apt-get update -y \
    && apt-get install -y --no-install-recommends \
        python3 inotify-tools dnsutils sudo curl vim \
        openssh-client openssl boxes libsodium23 \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /etc/ansible \
    && echo "localhost ansible_python_interpreter=$VIRTUAL_ENV/bin/python3" > /etc/ansible/hosts

# Create ansible user
RUN useradd -ms /bin/bash -G sudo ansible \
    && echo "ansible ALL=(ALL) NOPASSWD: ALL" >> /etc/sudoers \
    && chown -R ansible:ansible $VIRTUAL_ENV

# Named rather than globbed. This directory also holds test.sh, which the e2e
# harness runs from the host against a running container, and version.sh, which
# the build system runs to discover the upstream release. Neither has a role
# inside the image, and the glob shipped both — putting test code in a published
# image, and making every edit to either one rebuild that image.
COPY --chmod=755 docker-entrypoint.sh addon.sh /

LABEL org.opencontainers.image.title="Ansible" \
      org.opencontainers.image.description="Ansible automation platform with Python venv isolation" \
      org.opencontainers.image.source="https://github.com/oorabona/docker-containers" \
      org.opencontainers.image.vendor="oorabona" \
      org.opencontainers.image.licenses="MIT"

# Apply the distribution's current package updates. OS_UPDATES_DATE is the UTC day the
# build was prepared: a new value makes this step run again instead of being reused from
# the cache. Keep it below the slow steps, since every RUN under an ARG is cached per value.
ARG OS_UPDATES_DATE
RUN apt-get update -o APT::Update::Error-Mode=any \
    && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --with-new-pkgs \
        -o Dpkg::Options::=--force-confold \
    && rm -rf /var/lib/apt/lists/*

USER ansible
WORKDIR /home/ansible/playbook

HEALTHCHECK --interval=30s --timeout=10s --start-period=5s --retries=3 \
    CMD ansible --version || exit 1

ENTRYPOINT ["/docker-entrypoint.sh"]
CMD ["ansible", "--version"]