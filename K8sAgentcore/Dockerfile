FROM mcp/kubernetes:latest

USER root

# Install AWS CLI
RUN apt-get update && apt-get install -y \
    curl \
    unzip \
    ca-certificates \
    && curl "https://awscli.amazonaws.com/awscli-exe-linux-aarch64.zip" \
       -o /tmp/awscliv2.zip \
    && unzip /tmp/awscliv2.zip -d /tmp \
    && /tmp/aws/install \
    && rm -rf /tmp/awscliv2.zip /tmp/aws \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Verify install
RUN aws --version

EXPOSE 8000
ENV ENABLE_UNSAFE_STREAMABLE_HTTP_TRANSPORT=1
ENV PORT=8000
ENV HOST=0.0.0.0

COPY --chmod=755 entrypoint.sh /home/appuser/entrypoint.sh

USER appuser

ENTRYPOINT ["/home/appuser/entrypoint.sh"]