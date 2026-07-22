FROM debian:13-slim@sha256:020c0d20b9880058cbe785a9db107156c3c75c2ac944a6aa7ab59f2add76a7bd

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates \
        coreutils \
        curl \
        openssh-client \
        qemu-system-x86 \
        qemu-utils \
        xorriso \
    && rm -rf /var/lib/apt/lists/*

COPY entrypoint.sh /usr/local/bin/dementia-lab
RUN chmod 0755 /usr/local/bin/dementia-lab

WORKDIR /workspace
ENTRYPOINT ["/usr/local/bin/dementia-lab"]
