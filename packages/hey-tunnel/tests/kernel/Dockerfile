FROM rust:1.96-bookworm AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY src ./src
COPY vendor ./vendor
RUN cargo build --locked --release --bin hey-tunnel

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends wireguard-tools iproute2 iptables curl ca-certificates && rm -rf /var/lib/apt/lists/*
COPY --from=build /src/target/release/hey-tunnel /usr/local/bin/hey-tunnel
COPY target/kernel-backend /usr/local/bin/backend
