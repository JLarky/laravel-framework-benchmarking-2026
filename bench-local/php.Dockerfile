FROM dunglas/frankenphp:1-php8.5-bookworm@sha256:584ba154d93a5fa5d4e24fdd5ded41cfe2f103d577802787fb71c197d582851d
RUN install-php-extensions pdo_mysql pcntl
RUN printf 'memory_limit=3G\n' > /usr/local/etc/php/conf.d/99-bench-memory-limit.ini
RUN apt-get update && apt-get install -y --no-install-recommends unzip && rm -rf /var/lib/apt/lists/*
COPY --from=composer:2@sha256:5b2137f112f939a92788ceb5e55f54859d9dbf467a44037cf7760bdda949f365 /usr/bin/composer /usr/local/bin/composer
WORKDIR /app
COPY laravel-php/ .
RUN composer install --no-dev --prefer-dist --optimize-autoloader --no-interaction
COPY bench-local/php-entrypoint.sh /usr/local/bin/bench-artisan
ENTRYPOINT ["bench-artisan"]
CMD ["octane:frankenphp","--host=0.0.0.0","--port=8000","--workers=4"]
