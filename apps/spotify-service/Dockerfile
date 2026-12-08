# --- Build Stage ---
FROM rust:1.100-slim-bookworm@sha256:e7e97f5b70b6b2ddad4aa07a235d2cf56863618ea254483aebf9e93fbac6f3bc AS builder

# rusqlite is built with the bundled SQLite, which needs a C toolchain.
RUN apt-get update && apt-get install -y --no-install-recommends \
    pkg-config \
    libssl-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# Build the dependencies alone first, against a placeholder main.rs, so this
# layer stays cached until Cargo.toml or Cargo.lock changes.
COPY Cargo.toml Cargo.lock ./
RUN mkdir src && echo 'fn main() {}' > src/main.rs && \
    cargo build --release --locked && \
    rm -rf src

# Build the real binary. The touch makes cargo rebuild this crate instead of
# reusing the placeholder build.
COPY src ./src
RUN touch src/main.rs && \
    cargo build --release --locked && \
    cp target/release/spotify-service /usr/local/bin/spotify-service

# --- Final Stage ---
FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

ARG OS_PATCH_DATE=default
RUN : "${OS_PATCH_DATE}" && apt-get update && apt-get upgrade -y && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

RUN groupadd -g 10001 -r appuser && useradd -u 10001 -m -r -g appuser appuser

# The play history lives on a volume so it survives redeploys.
RUN mkdir -p /data && chown appuser:appuser /data
VOLUME /data

COPY --from=builder --chown=appuser:appuser /usr/local/bin/spotify-service /usr/local/bin/spotify-service

USER 10001

EXPOSE 3002
CMD ["spotify-service"]
