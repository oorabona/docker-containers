FROM ghcr.io/oorabona/php:latest
USER root
# The base image can be older than the Alpine repository, whose -dev packages need
# the matching version of the libraries already installed.
RUN apk upgrade --no-cache \
    && apk add --no-cache --virtual .build-deps postgresql-dev \
    && docker-php-ext-install pdo_pgsql \
    && apk del --no-network .build-deps \
    && apk add --no-cache libpq
USER nobody
