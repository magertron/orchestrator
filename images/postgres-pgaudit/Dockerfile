# Magertron postgres WITH pgaudit (2026-12-16): images/postgres/Dockerfile plus the
# pgaudit extension, for data reach "observed" (docs: Data Reach user guide).
#
# Used only when postgresql.pgaudit.enabled is true: the chart then switches the
# platform Postgres to postgresql.pgaudit.image. With the flag off nothing uses
# this image, and the chart renders exactly as before.
#
# Why built from source: the official postgres:17-alpine image compiles Postgres
# into /usr/local, so Alpine's own packages (built against Alpine's postgresql17)
# don't fit it, and Wolfi only ships pgaudit for Postgres 18 and 19. pgaudit's
# major follows Postgres's: 17.x is the line for Postgres 17; 17.2 is its newest.
#
# Build (local; push only as part of a release, under a new -rN tag):
#   docker build --pull --no-cache \
#     -t curtismager20/mcp-postgres:17.12-alpine-nogosu-pgaudit17.2-r2 images/postgres-pgaudit
# Move PG_TAG with images/postgres/Dockerfile, and PGAUDIT_* with the Postgres major.

ARG PG_TAG=17.12-alpine3.24

FROM postgres:${PG_TAG} AS pgaudit
ARG PGAUDIT_VERSION=17.2
ARG PGAUDIT_SHA256=5b83027452b3fed5cc5c6fb7db3ec902526cccc813fb629db43cdc57bea37b14
# The server headers include openssl/ssl.h and gssapi/gssapi.h (the image was
# built --with-ssl --with-gssapi), so the build stage needs their headers too.
RUN apk add --no-cache --virtual .build build-base openssl-dev krb5-dev
WORKDIR /src
RUN wget -q -O pgaudit.tar.gz "https://github.com/pgaudit/pgaudit/archive/refs/tags/${PGAUDIT_VERSION}.tar.gz" \
 && echo "${PGAUDIT_SHA256}  pgaudit.tar.gz" | sha256sum -c - \
 && tar xzf pgaudit.tar.gz --strip-components=1
# with_llvm=no: no JIT bitcode (the image's Postgres was built --with-llvm, which
# would otherwise need clang here). pgaudit has nothing worth JIT-compiling.
RUN make USE_PGXS=1 with_llvm=no \
 && make USE_PGXS=1 with_llvm=no install DESTDIR=/out

FROM postgres:${PG_TAG}
# Same as images/postgres/Dockerfile: every Alpine fix, no gosu, non-root.
RUN apk upgrade --no-cache
RUN rm -f /usr/local/bin/gosu /sbin/su-exec /usr/local/bin/su-exec
# Only pgaudit's library and its extension files: no compiler, no source.
COPY --from=pgaudit /out/usr/local/ /usr/local/
USER 70
