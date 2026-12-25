# syntax=docker/dockerfile:1
# Production image for Kamal. Build: kamal build (or docker build .)
ARG RUBY_VERSION=3.3
FROM ruby:${RUBY_VERSION}-slim AS base
WORKDIR /app
ENV APP_ENV=production \
    BUNDLE_DEPLOYMENT=1 \
    BUNDLE_WITHOUT=test \
    BUNDLE_PATH=/usr/local/bundle

# --- build: compile native gems (puma, sqlite3 if no prebuilt one fits) ---
FROM base AS build
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y build-essential pkg-config && \
    rm -rf /var/lib/apt/lists/*
COPY Gemfile Gemfile.lock ./
RUN bundle install && rm -rf "${BUNDLE_PATH}"/ruby/*/cache
COPY . .

# --- runtime: no compilers, non-root, data on a volume at /data ---
FROM base
RUN groupadd --system --gid 1000 app && \
    useradd --system --uid 1000 --gid app --home-dir /app --shell /bin/bash app && \
    mkdir -p /data && chown app:app /data
COPY --from=build "${BUNDLE_PATH}" "${BUNDLE_PATH}"
COPY --from=build --chown=app:app /app /app
USER app
ENV SHELF_DB=/data/shelf.sqlite3 \
    PORT=3000
EXPOSE 3000
CMD ["bundle", "exec", "puma", "-C", "config/puma.rb"]
