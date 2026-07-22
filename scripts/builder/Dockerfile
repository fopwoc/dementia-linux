FROM debian:13-slim@sha256:020c0d20b9880058cbe785a9db107156c3c75c2ac944a6aa7ab59f2add76a7bd

ARG KERNEL_RELEASE
ARG KERNEL_PACKAGE_VERSION
ARG DEBIAN_SNAPSHOT

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY debian.sources /etc/apt/sources.list.d/debian.sources
RUN sed -i "s/@DEBIAN_SNAPSHOT@/${DEBIAN_SNAPSHOT}/" /etc/apt/sources.list.d/debian.sources \
    && printf 'Acquire::Check-Valid-Until "false";\n' > /etc/apt/apt.conf.d/99snapshot \
    && apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential \
        kmod \
        xorriso \
        "linux-headers-${KERNEL_RELEASE}=${KERNEL_PACKAGE_VERSION}" \
    && rm -rf /var/lib/apt/lists/*

ENV KERNEL_RELEASE=${KERNEL_RELEASE}
COPY entrypoint.sh /usr/local/bin/build-kernel-module
RUN chmod 0755 /usr/local/bin/build-kernel-module

ENTRYPOINT ["/usr/local/bin/build-kernel-module"]
