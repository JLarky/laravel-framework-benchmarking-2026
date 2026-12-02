FROM node:24.23.0-bookworm-slim AS deps
WORKDIR /bench/laravel-ts
COPY laravel-ts/ .
RUN npm ci

FROM oven/bun:1.4.5
WORKDIR /bench/laravel-ts
COPY --from=deps /bench/laravel-ts .
ENTRYPOINT ["bun","app/main.ts"]
CMD ["serve"]
