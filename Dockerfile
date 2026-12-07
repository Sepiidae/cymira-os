# Cymira OS build + run environment.
# Multi-arch: builds natively on linux/arm64 and linux/amd64.
#   docker buildx build --platform linux/arm64,linux/amd64 -t cymira-os .
# The nucleus produced inside the container matches the container's arch.
FROM alpine:3.23

RUN apk add --no-cache \
        bash make gcc musl-dev linux-headers \
        cpio gzip xz e2fsprogs coreutils findutils file \
        curl ca-certificates socat \
        qemu-system-x86_64 qemu-system-aarch64 qemu-img \
        apk-tools kmod busybox-static zstd xorriso e2fsprogs-extra \
        ukify systemd-efistub sgdisk mtools dosfstools
# mingw-w64 cross-compiles the Windows guest agent (src/cym/cym_win.c).
# Alpine only packages it for x86_64, which is also the only Windows guest
# arch supported so far (docs/WINDOWS.md).
RUN if [ "$(uname -m)" = x86_64 ]; then apk add --no-cache mingw-w64-gcc; fi

WORKDIR /src
COPY . /src

# Build artifacts land in /src/out (mount a volume there to keep them).
ENV CYMIRA_OUT=/src/out
CMD ["make", "all"]
