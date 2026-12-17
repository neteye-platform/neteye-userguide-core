# This dockerfile builds a lightweight container which expose the Userguide
# The container is unprivileged and use unprivileged ports (8080)
# to be compliant with OpenShift (and security) best practices
#
# You can build and run the container with following command:
# `docker build -t test_ug --build-arg UG_VERSION_TO_BUILD=4.51 -f Dockerfile --no-cache --progress=plain .`
# By default https://api.neteye.cloud/config/v1/versions.json is downloaded.
# To use a local copy instead, put it in the root of this project and add `--build-arg VERSIONS_FILE_PATH=versions.json`.
#
# Docker image can be run with
#  docker run --rm -it --name test -p8080:8080 test_ug

ARG UG_HOME="/tmp/ug"
ARG UG_VERSION_TO_BUILD
ARG VERSIONS_FILE_PATH
ARG FEATURE_TO_BUILD
ARG BUILD_NUMBER
ARG IGNORE_WARNINGS
ARG DEPS_GRAPH_URL="https://neteye-userguide-deps-graph.apps.rdopenshift.si.wp.lan"


# Use a build container to compile in order to have all required tools
# but do not bring them in the final image to reduce space usage
FROM python:3.15.2-alpine3.23@sha256:32f06114a111c2467804d06194c5584f16804a78cfaf427fb1fcbb0b3391d0f1 AS ug_builder
ARG UG_HOME
ARG UG_VERSION_TO_BUILD
ARG VERSIONS_FILE_PATH
ARG FEATURE_TO_BUILD
ARG BUILD_NUMBER
ARG IGNORE_WARNINGS
ARG DEPS_GRAPH_URL

# hadolint ignore=DL3018
RUN apk add --no-cache curl grep jq

COPY ./ $UG_HOME

# Generate about.html file, which is an hidden file used for check
RUN $UG_HOME/src/scripts/create_about_file.sh $UG_HOME $UG_VERSION_TO_BUILD $BUILD_NUMBER

# Get from internal endpoint only the to be built version dependencies graph images of NetEye parallel procedures
# hadolint ignore=DL4006
RUN mkdir -p /tmp/deps-graph-images/ && \
    curl -sk "${DEPS_GRAPH_URL%/}/" | grep -oP "href=\"\K${UG_VERSION_TO_BUILD}-dependencies-[^\"]+\.svg" | xargs -I {} curl -sk "${DEPS_GRAPH_URL%/}/"\{\} -o /tmp/deps-graph-images/{} && \
    # Make available the dependencies graph images in the sphinx source and remove version from filename
    for f in /tmp/deps-graph-images/*; do \
    filename="$(basename "$f")"; \
    mv "$f" "$UG_HOME/sphinx/source/img/${filename#"$UG_VERSION_TO_BUILD-"}"; \
    done

# Compile NetEye Userguide
RUN $UG_HOME/src/scripts/build_neteye_userguide.sh $UG_HOME $UG_VERSION_TO_BUILD $FEATURE_TO_BUILD $IGNORE_WARNINGS


ENV VERSIONS_JSON=${VERSIONS_FILE_PATH:-"https://api.neteye.cloud/config/v1/versions.json"}
# this is actually a URL and ADD must be used
# hadolint ignore=DL3020
ADD "$VERSIONS_JSON" "$UG_HOME/versions.json"

# Create NginX rules for current and next version
COPY conf/nginx/conf.d/  /tmp/nginx/conf.d/
RUN $UG_HOME/src/scripts/create_nginx_rules.sh "$UG_HOME/versions.json"

###############################################################################
# Use the previous docker image as cache to retrieve non-rebuilt stages
# Is initially created using Dockerfile.migration (which converts legacy centos7 image to unprivileged image)
# and then this image is periodically updated in order to cache unchanged UG versions.
# hadolint ignore=DL3007
FROM ghcr.io/witglobal/neteye-userguide-prod:latest AS previous_ug

################################################################################
# Archive old versions of the Userguide
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS ug_version_archiver
ARG UG_HOME
ARG UG_VERSION_TO_BUILD
ARG ARCHIVE_LAST_N_MINOR=12

COPY --from=previous_ug /usr/share/nginx/all /usr/share/nginx/all
# Also drop the doctrees cache that older images still ship
RUN rm -rf /usr/share/nginx/all/$UG_VERSION_TO_BUILD/* /usr/share/nginx/all/*/.doctrees
# We copy the archived versions from the previous image to not have to rebuild them
COPY --from=previous_ug /usr/share/nginx/html/archived /usr/share/nginx/html/archived
COPY --from=ug_builder $UG_HOME/sphinx/build/html/ /usr/share/nginx/all/$UG_VERSION_TO_BUILD/

# Now we have all the versions in /usr/share/nginx/all. We want to zip every
# version older than the last $ARCHIVE_LAST_N_MINOR minor versions and store it
# in /usr/share/nginx/html, the other ones we can create a symlink to the
# /usr/share/nginx/all/

# hadolint ignore=DL3018
RUN apk add --no-cache jq zip
COPY ./src/scripts/archive_ug_version.sh $UG_HOME/src/scripts/archive_ug_versions.sh
COPY --from=ug_builder "$UG_HOME/versions.json"  "$UG_HOME/versions.json"

RUN $UG_HOME/src/scripts/archive_ug_versions.sh

################################################################################
# PR builds only (--target ug_pr): previous_ug + the rebuilt version on top,
# so the push uploads only the new layer instead of the whole ~3 GB image.
# Never promote it: layers would pile up on every release.

# Archived zips are kept from previous_ug
FROM ug_version_archiver AS ug_html_without_archived
RUN rm -rf /usr/share/nginx/html/archived

FROM previous_ug AS ug_pr
ARG UG_HOME
ARG UG_VERSION_TO_BUILD

USER 0
RUN find /usr/share/nginx/html -mindepth 1 -maxdepth 1 ! -name archived -exec rm -rf {} + && \
    rm -rf "/usr/share/nginx/all/${UG_VERSION_TO_BUILD}"

COPY --from=ug_builder --chown=nginx:nginx /tmp/nginx/ /etc/nginx/
COPY --from=ug_html_without_archived --chown=nginx:nginx --chmod=644 /usr/share/nginx/html /usr/share/nginx/html
COPY --from=ug_builder --chown=nginx:nginx --chmod=644 $UG_HOME/versions.json  /usr/share/nginx/html/versions.json
COPY --from=ug_builder --chown=nginx:nginx --chmod=755 $UG_HOME/sphinx/build/html/ /usr/share/nginx/all/$UG_VERSION_TO_BUILD/
COPY --chown=nginx:nginx --chmod=644 static/img/ /usr/share/nginx/html/static/img/
COPY --chown=nginx:nginx --chmod=644 sphinx/source/.well-known/ /usr/share/nginx/html/.well-known/

USER 101

EXPOSE 8080

################################################################################
# Create a minimal and unprivileged docker in order to make it compatible with
# OpenShift beast practices out-of-the-box.
# This step is required to periodically update the nginx base image
FROM quay.io/nginx/nginx-unprivileged:1.31.11-alpine-slim@sha256:9a8911e851d2d43483d4972312b9b46da6f05afb5ac5d28e77ddcf0710d829dc
ARG UG_HOME
ARG UG_VERSION_TO_BUILD

COPY --from=ug_builder --chown=nginx:nginx /tmp/nginx/ /etc/nginx/
COPY --from=ug_version_archiver --chown=nginx:nginx --chmod=644 /usr/share/nginx/html /usr/share/nginx/html
# Use the just built version.json file instead of the one from the previous image
COPY --from=ug_builder --chown=nginx:nginx --chmod=644 $UG_HOME/versions.json  /usr/share/nginx/html/versions.json
RUN chmod 755 /usr/share/nginx/html/archived
COPY --from=ug_version_archiver --chown=nginx:nginx --chmod=755 /usr/share/nginx/all /usr/share/nginx/all
# Version-independent static assets (e.g. logos), accessible at /static/img/
COPY --chown=nginx:nginx --chmod=644 static/img/ /usr/share/nginx/html/static/img/
# Version-independent .well-known files (e.g. security.txt), accessible only at /.well-known/
COPY --chown=nginx:nginx --chmod=644 sphinx/source/.well-known/ /usr/share/nginx/html/.well-known/

USER 101

EXPOSE 8080
