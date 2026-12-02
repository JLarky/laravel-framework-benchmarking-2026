FROM node:24.23.0-bookworm-slim AS deps
WORKDIR /bench/laravel-ts
COPY laravel-ts/ .
RUN npm ci

FROM node:24.23.0-bookworm-slim
WORKDIR /bench/laravel-ts
COPY --from=deps /bench/laravel-ts .
ENTRYPOINT ["node","app/main.ts"]
CMD ["serve"]
