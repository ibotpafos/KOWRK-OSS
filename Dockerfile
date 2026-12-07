FROM rust:1.95-bookworm AS build
ARG TARGETARCH
WORKDIR /app
COPY Cargo.toml Cargo.lock ./
COPY src ./src
COPY web ./web
# Cargo checks mtimes inside the cache; exported source trees can have old timestamps.
RUN --mount=type=cache,id=kowrk-api-registry,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,id=kowrk-api-target-${TARGETARCH},target=/app/target,sharing=locked \
    find src web -type f -exec touch {} + \
    && cargo build --locked --release \
    && install -D -m 755 target/release/kowrk /out/kowrk

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && install -d -o 65534 -g 65534 /var/lib/kowrk
COPY --from=build /out/kowrk /usr/local/bin/kowrk
USER 65534:65534
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
    CMD ["/usr/local/bin/kowrk", "health"]
ENTRYPOINT ["/usr/local/bin/kowrk"]
