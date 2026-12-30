FROM localhost/dev-base:latest

USER root

ARG BUN_VERSION=1.5.0
ARG BUN_SHA256=24f0230bcb70747cf48920197a22ba4e057d67636381a3a764b6a77f7062f159
ARG PNPM_VERSION=12.30.1

RUN apt-get update \
  && apt-get install -y --no-install-recommends unzip \
  && rm -rf /var/lib/apt/lists/*

# Bun (official linux-aarch64 archive verified by SHA-256)
RUN curl -fsSL -o /tmp/bun.zip \
      "https://github.com/oven-sh/bun/releases/download/bun-v${BUN_VERSION}/bun-linux-aarch64.zip" \
  && echo "${BUN_SHA256}  /tmp/bun.zip" | sha256sum -c - \
  && unzip -q /tmp/bun.zip -d /tmp \
  && install -m 0755 /tmp/bun-linux-aarch64/bun /usr/local/bin/bun \
  && ln -sf /usr/local/bin/bun /usr/local/bin/bunx \
  && rm -rf /tmp/bun.zip /tmp/bun-linux-aarch64

# pnpm (pinned version, install scripts disabled)
RUN npm install -g --ignore-scripts "pnpm@${PNPM_VERSION}" \
  && npm cache clean --force

USER dev
WORKDIR /work

CMD ["sleep", "infinity"]
