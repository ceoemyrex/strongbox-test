# Dockerfile
FROM ubuntu:24.04

RUN apt-get update && apt-get install -y \
    bash curl jq openssl argon2 \
    python3 python3-pip \
    netcat-openbsd socat \
    postgresql-client \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY . .
RUN chmod +x bin/strongbox bin/strongbox-verify

EXPOSE 8200
ENTRYPOINT ["bin/strongbox"]