# Magertron postgres: official postgres:17-alpine minus gosu, non-root.
# gosu (an old Go binary) carried 25 HIGH/CRITICAL CVEs and drove the Artifact Hub
# grade to F. It is only used to drop root; we never start as root, so it goes.
#
# Rebuilt with OS updates at every release (2026-12-08). r1 (17.12, alpine 3.24.4)
# scanned 13 HIGH, every one an Alpine package with a fix (busybox, openssl,
# libxml2): the apk upgrade layer below came from the build cache, so it was as
# old as the first build. Always build with --pull --no-cache, under a new -rN tag:
#   docker build --pull --no-cache -t curtismager20/mcp-postgres:17.12-alpine-nogosu-rN images/postgres
# Pinned to 17.12 so the tag says what is inside; move both together.
FROM postgres:17.12-alpine3.24
# Pull every Alpine security fix newer than the upstream image.
RUN apk upgrade --no-cache
RUN rm -f /usr/local/bin/gosu /sbin/su-exec /usr/local/bin/su-exec
# 70 = postgres in the ALPINE image (999 is the Debian image). Existing data
# directories created by the stock image are already owned by 70.
USER 70
