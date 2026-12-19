# Magertron(TM) Envoy: Chainguard's envoy image, pinned to 1.38.9.
# 2026-11-03: the free Wolfi repo stops at envoy 1.38.1 (graded F:
# CVE-2026-111497 critical, CVE-2026-111943 high, both fixed in 1.38.9-r1).
# This image is one of magertron.com's Chainguard Catalog Select images; it is
# 14 tracked apk packages, so scanners see all of it.
# ⚠ Pulling it needs `docker login cgr.dev` with the magertron.com pull token.
# ⚠ Stay on 1.38 (same xDS as before) until a regression run on a newer minor.
#   1.38 end of life: 2027-04-23.
# Rebuilt with OS updates at every release (2026-12-08). The image has no apk:
# Chainguard republishes the same 1.38.9 tag with newer packages, so a rebuild
# with --pull --no-cache picks them up. r1 had 4 MEDIUM + 2 LOW glibc CVEs
# (2.44-r13); r2 is on the current base. r3 (2026-12-19): glibc 2.44-r32 ->
# 2.44-r38 (CVE-2026-136270 HIGH, CVE-2026-146838 MEDIUM). Always under a new -rN tag:
#   docker build --pull --no-cache -t curtismager20/mcp-envoy:1.38.9-rN images/envoy
FROM cgr.dev/magertron.com/envoy:1.38.9
# 65532 = the user envoyproxy/envoy distroless runs as (also this image's default).
USER 65532
# Chainguard's default entrypoint is an init script; start Envoy directly, as before.
ENTRYPOINT ["/usr/bin/envoy"]
