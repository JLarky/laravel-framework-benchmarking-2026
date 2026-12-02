FROM rust:1.99.1-bookworm@sha256:e6f2cff35d0f309acf8433b4f05878ed77092602c5065cc81801177da0bb3a9c AS build
WORKDIR /app
COPY laravel-rust/ .
RUN cargo build --release --locked

FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e
WORKDIR /app
COPY --from=build /app/target/release/chirper-laravel-rust /usr/local/bin/chirper
COPY laravel-rust/database database
ENTRYPOINT ["chirper"]
CMD ["serve"]
