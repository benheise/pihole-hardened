# One helper image for the lab's upstream DNS server, list server and clients.
# Same pinned Alpine as the main Dockerfile; Renovate updates both together.
# renovate: datasource=docker depName=docker.io/library/alpine
ARG BASE_IMAGE=docker.io/library/alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
FROM ${BASE_IMAGE}
RUN apk add --no-cache bind-tools curl dnsmasq jq python3
COPY sntp.py /usr/local/bin/sntp.py
