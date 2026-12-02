FROM node:24.23.0-bookworm-slim AS deps
WORKDIR /bench/laravel-ts
COPY laravel-ts/ .
RUN npm ci

FROM denoland/deno:2.9.8
WORKDIR /bench/laravel-ts
COPY --from=deps /bench/laravel-ts .
ENTRYPOINT ["deno","run","--no-check","-A","app/main.ts"]
CMD ["serve"]
