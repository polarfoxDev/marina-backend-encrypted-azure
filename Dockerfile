ARG ALPINE_VERSION=3.25

# Build stage: install the Azure CLI into a virtual environment.
# All of its dependencies ship musllinux wheels, so no compiler toolchain is needed.
FROM alpine:${ALPINE_VERSION} AS build

ARG AZURE_CLI_VERSION=2.94.1

RUN apk add --no-cache python3

RUN python3 -m venv /opt/venv \
    && /opt/venv/bin/pip install --no-cache-dir --upgrade pip \
    && /opt/venv/bin/pip install --no-cache-dir --only-binary=:all: "azure-cli==${AZURE_CLI_VERSION}"

# Runtime stage
FROM alpine:${ALPINE_VERSION}

# coreutils: GNU date (busybox date can't do relative dates like "-7 days")
RUN apk add --no-cache \
    bash \
    coreutils \
    gpg \
    gpg-agent \
    jq \
    python3 \
    tar

COPY --from=build /opt/venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH" \
    AZURE_CORE_COLLECT_TELEMETRY=0 \
    AZURE_CORE_ONLY_SHOW_ERRORS=1

COPY backup.sh /backup.sh
RUN chmod +x /backup.sh

# Marina starts the container with /backup.sh as its command
ENTRYPOINT ["/backup.sh"]
