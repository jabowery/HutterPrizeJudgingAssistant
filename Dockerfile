ARG QUALIFICATION_OS=ubuntu-22.04
ARG QUALIFICATION_OS_IMAGE=ubuntu:22.04@sha256:58b87898e82351c6cf9cf5b9f3c20257bb9e2dcf33af051e12ce532d7f94e3fe
FROM ${QUALIFICATION_OS_IMAGE} AS launcher-build

ARG DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
    && apt-get install --yes --no-install-recommends gcc libc6-dev \
    && rm -rf /var/lib/apt/lists/*
COPY docker/exec-once.c /src/exec-once.c
COPY docker/mincore-residency.c /src/mincore-residency.c
RUN gcc -static -O2 -Wall -Wextra -Werror /src/exec-once.c -o /exec-once \
    && gcc -O2 -Wall -Wextra -Werror \
         /src/mincore-residency.c -o /mincore-residency

FROM ${QUALIFICATION_OS_IMAGE}

ARG QUALIFICATION_OS
ARG QUALIFICATION_OS_IMAGE
LABEL org.hutterprize.qualification-os="$QUALIFICATION_OS" \
      org.hutterprize.qualification-os-image="$QUALIFICATION_OS_IMAGE"

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install --yes --no-install-recommends \
         ca-certificates curl fio libarchive-tools time util-linux \
    && rm -rf /var/lib/apt/lists/*

COPY docker/init-work /usr/local/bin/init-work
COPY docker/run-archive /usr/local/bin/run-archive
COPY docker/verify-output /usr/local/bin/verify-output
COPY docker/clean-work /usr/local/bin/clean-work
COPY docker/init-compression /usr/local/bin/init-compression
COPY docker/run-compressor /usr/local/bin/run-compressor
COPY docker/prepare-entry /usr/local/bin/prepare-entry
COPY docker/validate-executable /usr/local/bin/validate-executable
COPY docker/runtime-report /usr/local/lib/hutter-runtime-report
COPY lib/entrant-progress.sh /usr/local/lib/entrant-progress.sh
COPY --from=launcher-build /exec-once /usr/local/bin/exec-once
COPY --from=launcher-build /mincore-residency /usr/local/bin/mincore-residency

ADD Geekbench-5.5.1-Linux.tar.gz /opt/geekbench/
ADD UPX-5.1.1-amd64_linux.tar.xz /opt/upx/

RUN chmod 0555 \
      /usr/local/bin/init-work \
      /usr/local/bin/run-archive \
      /usr/local/bin/verify-output \
      /usr/local/bin/clean-work \
      /usr/local/bin/init-compression \
      /usr/local/bin/run-compressor \
      /usr/local/bin/prepare-entry \
      /usr/local/bin/validate-executable \
      /usr/local/lib/hutter-runtime-report \
      /usr/local/bin/exec-once \
      /usr/local/bin/mincore-residency \
      /opt/upx/upx-5.1.1-amd64_linux/upx \
      /opt/geekbench/Geekbench-5.5.1-Linux/geekbench5 \
      /opt/geekbench/Geekbench-5.5.1-Linux/geekbench_x86_64 \
    && groupadd --gid 65532 contestant \
    && useradd --key UID_MAX=65532 \
         --no-create-home --home-dir /nonexistent \
         --no-user-group --gid 65532 --uid 65532 contestant \
    && mkdir -p /reference /submission /work \
    && chmod 0555 /reference /submission \
    && mkdir -p \
         /opt/contestant-root/bin \
         /opt/contestant-root/lib/x86_64-linux-gnu \
         /opt/contestant-root/lib64 \
         /opt/contestant-root/dev \
         /opt/contestant-root/usr/lib/x86_64-linux-gnu \
         /opt/contestant-root/work \
    && cp /usr/local/bin/exec-once /opt/contestant-root/bin/exec-once \
    && cp -L --parents \
         /bin/dash \
         /lib64/ld-linux-x86-64.so.2 \
         /lib/x86_64-linux-gnu/libc.so.6 \
         /lib/x86_64-linux-gnu/libm.so.6 \
         /lib/x86_64-linux-gnu/libpthread.so.0 \
         /lib/x86_64-linux-gnu/libdl.so.2 \
         /lib/x86_64-linux-gnu/librt.so.1 \
         /lib/x86_64-linux-gnu/libgcc_s.so.1 \
         /usr/lib/x86_64-linux-gnu/libstdc++.so.6 \
         --target-directory=/opt/contestant-root \
    && ln -s dash /opt/contestant-root/bin/sh \
    && ln -s work/run/tmp /opt/contestant-root/tmp \
    && touch /opt/contestant-root/dev/null \
    && chmod 0555 /opt/contestant-root /opt/contestant-root/work \
    && rm -rf /tmp \
    && ln -s /work/run/tmp /tmp

WORKDIR /work

LABEL org.hutterprize.output-verifier="discovery-v1"
LABEL org.hutterprize.runtime-decisions="notice-v1"
CMD ["/usr/local/bin/run-archive"]
