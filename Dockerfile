FROM debian:trixie

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y \
    curl xz-utils ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Install Zig 0.17.1 (auto-detect architecture)
RUN case "$(dpkg --print-architecture)" in \
        amd64) ZIG_ARCH=x86_64 ;; \
        arm64) ZIG_ARCH=aarch64 ;; \
        *) exit 1 ;; \
    esac \
    && curl -fL -o /tmp/zig.tar.xz https://ziglang.org/download/0.17.1/zig-${ZIG_ARCH}-linux-0.17.1.tar.xz \
    && tar -xf /tmp/zig.tar.xz -C /opt \
    && ln -s /opt/zig-${ZIG_ARCH}-linux-0.17.1/zig /usr/local/bin/zig \
    && rm /tmp/zig.tar.xz

WORKDIR /src
COPY build.zig build.zig.zon ./
COPY src/ src/
RUN zig build -Doptimize=fast --prefix /opt/zpayload-install \
    && /opt/zpayload-install/bin/zpayload-dumper --version
