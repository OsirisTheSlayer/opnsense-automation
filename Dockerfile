# ---- build stage ----
FROM rust:1-bookworm AS builder
WORKDIR /usr/src/app

# Cache dependencies: build with a dummy main first
COPY Cargo.toml Cargo.lock ./
RUN mkdir src && echo "fn main() {}" > src/main.rs \
    && cargo build --release \
    && rm -rf src

# Build the real application
COPY src ./src
RUN touch src/main.rs && cargo build --release

# ---- runtime stage ----
FROM debian:bookworm-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --no-create-home appuser

COPY --from=builder /usr/src/app/target/release/dhcp-web /usr/local/bin/dhcp-web

USER appuser
EXPOSE 3000
CMD ["dhcp-web"]