FROM alpine:3.20 AS development
ARG GREETING
ARG FOLDER
RUN echo "development $GREETING $FOLDER" > /stage-marker
RUN adduser -D dev
COPY requirements.txt /requirements.txt

FROM alpine:3.20 AS production
RUN echo production > /stage-marker
