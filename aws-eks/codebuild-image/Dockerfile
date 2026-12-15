# Deployment image for the Coder Community Edition CodeBuild job
# (aws-eks/coder-ce-cloudformation.yaml runs aws-eks/coder-ce-deploy.sh in it).
#
# Every tool is pinned and checksum-verified, so deployments never download
# unpinned binaries at run time. When bumping a version, update its checksum
# from the upstream release.
FROM public.ecr.aws/amazonlinux/amazonlinux:2023@sha256:9de81335e303741c2ec502a073ab4a4f8c81f0fca8c9e69331c60f93960d9072

# https://github.com/aws/aws-cli/tags (verified with the AWS CLI PGP key)
ARG AWSCLI_VERSION=2.44.0
# https://dl.k8s.io/release/stable-1.37.txt
ARG KUBECTL_VERSION=1.37.4
ARG KUBECTL_SHA256=dbb78632a3ce9f64c5dbe98bf4200d3063ef67f806745cdf95caf0e1497f4ca8
# https://github.com/eksctl-io/eksctl/releases
ARG EKSCTL_VERSION=0.234.0
ARG EKSCTL_SHA256=d79a3fb8f60031685b685718d4fcf7ca11cc55f1eb35e441c95a8f4c57c8dae2
# https://github.com/helm/helm/releases
ARG HELM_VERSION=3.22.2
ARG HELM_SHA256=ceb5ab7ba9f8e973a79c23fe68b5932dbf4f943cb2de0679aaf54e68794a9ffd

# The AL2023 minimal image ships curl-minimal, which conflicts with the full
# curl package. Swap it out first, then install everything.
RUN dnf swap -y curl-minimal curl \
    && dnf install -y git gnupg2 gzip jq tar unzip \
    && dnf clean all

# AWS CLI v2, signature-checked against the AWS CLI release key
# (https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html).
ARG AWSCLI_KEY_FINGERPRINT=FB5DB77FD5C118B80511ADA8A6310ACC4672475C
COPY awscli-public-key.asc /tmp/awscli-public-key.asc
RUN cd /tmp \
    && curl -fsSLo awscliv2.zip "https://awscli.amazonaws.com/awscli-exe-linux-x86_64-${AWSCLI_VERSION}.zip" \
    && curl -fsSLo awscliv2.sig "https://awscli.amazonaws.com/awscli-exe-linux-x86_64-${AWSCLI_VERSION}.zip.sig" \
    && gpg --batch --import awscli-public-key.asc \
    && gpg --batch --with-colons --fingerprint | grep -q "^fpr:::::::::${AWSCLI_KEY_FINGERPRINT}:" \
    && gpg --batch --verify awscliv2.sig awscliv2.zip \
    && unzip -q awscliv2.zip \
    && ./aws/install \
    && rm -rf /tmp/aws /tmp/awscliv2.* /tmp/awscli-public-key.asc /root/.gnupg

RUN curl -fsSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/amd64/kubectl" \
    && echo "${KUBECTL_SHA256}  /usr/local/bin/kubectl" | sha256sum -c - \
    && chmod +x /usr/local/bin/kubectl

RUN cd /tmp \
    && curl -fsSLo eksctl.tar.gz "https://github.com/eksctl-io/eksctl/releases/download/v${EKSCTL_VERSION}/eksctl_Linux_amd64.tar.gz" \
    && echo "${EKSCTL_SHA256}  eksctl.tar.gz" | sha256sum -c - \
    && tar -xzf eksctl.tar.gz -C /usr/local/bin eksctl \
    && rm eksctl.tar.gz

RUN cd /tmp \
    && curl -fsSLo helm.tar.gz "https://get.helm.sh/helm-v${HELM_VERSION}-linux-amd64.tar.gz" \
    && echo "${HELM_SHA256}  helm.tar.gz" | sha256sum -c - \
    && tar -xzf helm.tar.gz linux-amd64/helm \
    && mv linux-amd64/helm /usr/local/bin/helm \
    && rm -rf helm.tar.gz linux-amd64

RUN echo "=== Installed versions ===" \
    && aws --version \
    && kubectl version --client \
    && eksctl version \
    && helm version --short \
    && jq --version \
    && git --version
