ARG REMOTE_CR=ghcr.io/oorabona
ARG VERSION
FROM ${REMOTE_CR}/library/php:${VERSION} AS php

# Composer: install the official phar from its GitHub release (the version
# SSOT upstream-monitor tracks), cross-verified against the per-version
# sha256sum published by getcomposer.org. Two independent channels — a
# tampered artifact on either host fails the check. This previously pulled
# docker.io's library/composer image just to COPY out /usr/bin/composer, but
# that image's tags lag GitHub releases, so a bumped COMPOSER_VERSION broke
# the GHCR base-cache sync (composer 2.10.2 existed upstream but not yet on
# Docker Hub). Self-updates with the arg: both URLs are versioned.
ARG COMPOSER_VERSION
RUN set -eux \
    && apk add --no-cache ca-certificates \
    && wget -qO /usr/bin/composer "https://github.com/composer/composer/releases/download/${COMPOSER_VERSION}/composer.phar" \
    && wget -qO /tmp/composer.sha256sum "https://getcomposer.org/download/${COMPOSER_VERSION}/composer.phar.sha256sum" \
    && printf '%s  /usr/bin/composer\n' "$(cut -d' ' -f1 /tmp/composer.sha256sum)" | sha256sum -c - \
    && chmod +x /usr/bin/composer \
    && rm -f /tmp/composer.sha256sum \
    && composer --version

ARG APCU_VERSION

# Validate required build args
RUN : "${APCU_VERSION:?required}"

RUN set -ex \
    && apk add --update libzip freetype libpng libjpeg-turbo git shadow fcgi \
    && apk add --update --no-cache --virtual .build-deps \
        $PHPIZE_DEPS \
        icu-dev \
        libzip-dev \
		freetype-dev \
		libjpeg-turbo-dev \
		libpng-dev \
		oniguruma-dev \
	&& docker-php-ext-configure gd --with-freetype --with-jpeg \
# OPcache is NOT in this list on purpose: PHP 8.5 makes it non-optional and the
# official image builds it statically, so asking docker-php-ext-install for it
# exits non-zero — and everything listed after it in the same command is then
# skipped silently. That is what left `zip` out of every published image, and
# stopped the apcu step below from ever running.
#
# Since the version comes from a build arg, "the base image has OPcache" is an
# assumption about an input rather than a fact, so it is asserted explicitly
# further down instead of being trusted.
	&& docker-php-ext-install -j$(nproc) gd mysqli zip \
# mbstring is static in the official images up to 8.5 and absent from 8.6, where
# docker-library/php leaves it to the consumer (docker-library/php#1720). Build
# it only where the base lacks it: loading it twice makes PHP warn at startup.
	&& { php -r 'exit(extension_loaded("mbstring") ? 0 : 1);' \
		|| docker-php-ext-install -j$(nproc) mbstring; } \
# apcu is built from its release tag with phpize instead of `pecl install`:
# the php:8.6 image no longer ships pecl/pear (docker-library/php dropped
# --with-pear), so `pecl` is "not found" there. phpize works on every PHP
# version; the tag (v${APCU_VERSION}) is fetched over TLS from the same
# upstream repo that APCU_VERSION is tracked against.
	&& git clone --quiet --depth 1 --branch "v${APCU_VERSION}" https://github.com/krakjoe/apcu.git /tmp/apcu \
	&& ( cd /tmp/apcu && phpize && ./configure --enable-apcu && make -j"$(nproc)" && make install ) \
	&& docker-php-ext-enable apcu \
# - Detect Runtime Dependencies of the installed extensions. \
# - src: https://github.com/docker-library/wordpress/blob/master/latest/php8.0/fpm-alpine/Dockerfile \
    && out="$(php -r 'exit(0);')"; \
		[ -z "$out" ]; err="$(php -r 'exit(0);' 3>&1 1>&2 2>&3)"; \
		[ -z "$err" ]; extDir="$(php -r 'echo ini_get("extension_dir");')"; \
		[ -d "$extDir" ]; \
		runDeps="$( \
			scanelf --needed --nobanner --format '%n#p' --recursive "$extDir" \
				| tr ',' '\n' | sort -u | awk 'system("[ -e /usr/local/lib/" $1 " ]") == 0 { next } { print "so:" $1 }' \
		)"; \
		# Save Runtime Deps in a virtual deps
		apk add --no-network --virtual .php-extensions-rundeps $runDeps; \
		# Uninstall Everything we Installed (minus the runtime Deps)
		apk del --no-network .build-deps; \
		# check for output like "PHP Warning:  PHP Startup: Unable to load dynamic library 'foo' (tried: ...)
		err="$(php --version 3>&1 1>&2 2>&3)"; 	[ -z "$err" ]; \
		# That stderr check only catches a dynamic extension that failed to LOAD.
		# It says nothing about one that was never there, so assert the set this
		# image promises — including OPcache, which comes from the base image
		# rather than from any step here.
		for ext in gd mbstring mysqli zip apcu "Zend OPcache"; do \
			php -r "exit(extension_loaded(\$argv[1]) ? 0 : 1);" "$ext" \
				|| { echo "missing extension: $ext" >&2; exit 1; }; \
		done \
	&& rm -rf /var/cache/apk/* /tmp/* /var/tmp/* \
	&& rm -f /usr/local/etc/php-fpm.d/*

# PHP Config
# see https://secure.php.net/manual/en/opcache.installation.php
COPY conf/php.ini	$PHP_INI_DIR/conf.d/

# PHP-FPM config
COPY conf/fpm.conf  /usr/local/etc/php-fpm.d/
# Some helper scripts
COPY scripts/* /usr/local/bin/

# Common PHP Frameworks Env Variables
ENV APP_ENV=prod
ENV APP_DEBUG=0
ENV APP_BASE_PATH=/var/www/app/

# A Json Object with remote repository token to clone private Repos with composer
# Reference: https://getcomposer.org/doc/03-cli.md#composer-auth
# Note: This is for build-time use only, not recommended for sensitive data in production
ARG COMPOSER_AUTH=""
ENV COMPOSER_AUTH=${COMPOSER_AUTH}
ENV COMPOSER_CACHE_DIR=/var/www/.composer/

# We do not want the www-data user anymore, we can stick with the default user nobody
RUN deluser --remove-home www-data \
    && mkdir -p ${COMPOSER_CACHE_DIR} /var/log/shared && chown -R nobody:nobody /var/www/ /var/log/shared \
	&& mv "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini" \
	&& chmod +x /usr/local/bin/* \
	&& chown -R nobody:nobody /usr/local/etc/php-fpm.d \
	&& usermod -d /var/www/ nobody

LABEL org.opencontainers.image.title="PHP-FPM" \
      org.opencontainers.image.description="PHP-FPM with Composer, OPcache, and GD extensions" \
      org.opencontainers.image.source="https://github.com/oorabona/docker-containers" \
      org.opencontainers.image.vendor="oorabona" \
      org.opencontainers.image.licenses="MIT"

# Apply the distribution's current package updates. OS_UPDATES_DATE is the UTC day the
# build was prepared: a new value makes this step run again instead of being reused from
# the cache. Keep it below the slow steps, since every RUN under an ARG is cached per value.
ARG OS_UPDATES_DATE
RUN apk upgrade --no-cache

# Validate FPM config (must use the non-root user)
USER nobody
RUN php-fpm -t

HEALTHCHECK CMD ["healthcheck-fpm"]

ENTRYPOINT ["entrypoint-fpm"]

WORKDIR /var/www/

EXPOSE 9000

CMD ["php-fpm"]