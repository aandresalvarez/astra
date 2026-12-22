FROM alpine:3.20 AS development
ARG GREETING=none
RUN echo "$GREETING" > /greeting

FROM alpine:3.20
RUN echo deployment > /greeting
