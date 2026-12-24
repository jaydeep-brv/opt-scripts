
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

# Install basic utilities and dependencies
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    wget \
    git \
    jq \
    unzip \
    zip \
    file \
    python3 \
    python3-pip \
    bash \
    procps \
    iproute2 \
    dnsutils \
    && rm -rf /var/lib/apt/lists/*

# Install Microsoft repository
RUN wget -q https://packages.microsoft.com/config/ubuntu/24.04/packages-microsoft-prod.deb \
    -O /tmp/packages-microsoft-prod.deb \
    && dpkg -i /tmp/packages-microsoft-prod.deb \
    && rm /tmp/packages-microsoft-prod.deb

# Install PowerShell
RUN apt-get update \
    && apt-get install -y --no-install-recommends powershell \
    && rm -rf /var/lib/apt/lists/*

# Create non-root sandbox user

ARG USER_ID=1000
ARG GROUP_ID=1000

RUN set -eux; \
    if getent group ${GROUP_ID} >/dev/null; then \
        GROUP_NAME=$(getent group ${GROUP_ID} | cut -d: -f1); \
    else \
        groupadd -g ${GROUP_ID} sandbox; \
        GROUP_NAME=sandbox; \
    fi; \
    if getent passwd ${USER_ID} >/dev/null; then \
        useradd -m -o -u ${USER_ID} -g ${GROUP_NAME} -s /bin/bash sandbox; \
    else \
        useradd -m -u ${USER_ID} -g ${GROUP_NAME} -s /bin/bash sandbox; \
    fi; \
    mkdir -p /home/sendbox; \
    chown sandbox:${GROUP_NAME} /home/sendbox

ENV HOME=/tmp
ENV USER=sandbox

USER sandbox

WORKDIR /home/sendbox

CMD ["pwsh", "-NoLogo"]
