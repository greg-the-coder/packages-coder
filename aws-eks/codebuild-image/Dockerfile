# Deployment image for the Coder Community Edition CodeBuild job
# (aws-eks/coder-ce-cloudformation.yaml runs aws-eks/coder-ce-deploy.sh in it),
# and a general-purpose image for Coder deployment automation on AWS.
#
# Each image is built for one Coder version (CODER_VERSION, also the image
# tag). It includes that version's Coder CLI and the Terraform version that
# release installs for its provisioners.
#
# Every tool is pinned and signature- or checksum-verified, so deployments
# never download unverified binaries at run time. When bumping a version,
# update its checksum from the upstream release.
FROM public.ecr.aws/amazonlinux/amazonlinux:2023@sha256:9de81335e303741c2ec502a073ab4a4f8c81f0fca8c9e69331c60f93960d9072

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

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
# Coder version without the leading "v", for example 2.39.6 (required).
ARG CODER_VERSION

# The AL2023 minimal image ships curl-minimal and gnupg2-minimal, which
# conflict with the full packages. gnupg2-minimal has no gpg-agent, so
# `gpg --import` fails. Swap both out first, then install everything.
RUN dnf swap -y curl-minimal curl \
    && dnf swap -y gnupg2-minimal gnupg2 \
    && dnf install -y gawk git gzip jq sed tar unzip \
    && dnf clean all \
    && gpg --version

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

# Signature checks require a VALIDSIG status line whose primary key
# fingerprint is the expected one: gpg exits 0 for signatures made by revoked
# keys, so its exit code alone is not enough.

# Coder CLI from the GitHub release, checked against the release's checksum
# file, which is signed with the current Coder release key
# (https://coder.com/docs/admin/security/verify-releases). Releases signed only
# with the key revoked on 2026-12-14 (.asc without .v2) are rejected.
ARG CODER_KEY_FINGERPRINT=0F685EFE0AE5A8182A473DD86E3A8E5613707520
COPY coder-release-key.asc /tmp/coder-release-key.asc
RUN { [[ "${CODER_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "CODER_VERSION must be set to a version such as 2.39.6"; exit 1; }; } \
    && cd /tmp \
    && base="https://github.com/coder/coder/releases/download/v${CODER_VERSION}" \
    && sums="coder_${CODER_VERSION}_checksums.txt" \
    && tarball="coder_${CODER_VERSION}_linux_amd64.tar.gz" \
    && curl -fsSLO "${base}/${sums}" \
    && curl -fsSLO "${base}/${sums}.v2.asc" \
    && curl -fsSLO "${base}/${tarball}" \
    && gpg --batch --import coder-release-key.asc \
    && gpg --batch --status-fd 1 --verify "${sums}.v2.asc" "${sums}" \
        | awk -v fpr="${CODER_KEY_FINGERPRINT}" '$1 == "[GNUPG:]" && $2 == "VALIDSIG" && $NF == fpr { ok = 1 } END { exit !ok }' \
    && grep -E "  ${tarball}\$" "${sums}" | sha256sum -c - \
    && tar -xzf "${tarball}" -C /usr/local/bin ./coder \
    && rm -rf /tmp/coder_* /tmp/coder-release-key.asc /root/.gnupg

# Terraform: the TerraformVersion that this Coder release installs for its
# provisioners (provisioner/terraform/install.go), checked against
# HashiCorp's signed SHA256SUMS (https://www.hashicorp.com/security).
ARG HASHICORP_KEY_FINGERPRINT=C874011F0AB405110D02105534365D9472D7468F
COPY hashicorp-public-key.asc /tmp/hashicorp-public-key.asc
RUN cd /tmp \
    && tf_version="$(curl -fsSL "https://raw.githubusercontent.com/coder/coder/v${CODER_VERSION}/provisioner/terraform/install.go" \
        | sed -nE 's/^[[:space:]]*TerraformVersion = version\.Must\(version\.NewVersion\("([0-9]+\.[0-9]+\.[0-9]+)"\)\)$/\1/p')" \
    && { [ -n "${tf_version}" ] || { echo "Could not read TerraformVersion for Coder v${CODER_VERSION}"; exit 1; }; } \
    && base="https://releases.hashicorp.com/terraform/${tf_version}" \
    && sums="terraform_${tf_version}_SHA256SUMS" \
    && zip="terraform_${tf_version}_linux_amd64.zip" \
    && curl -fsSLO "${base}/${sums}" \
    && curl -fsSLO "${base}/${sums}.sig" \
    && curl -fsSLO "${base}/${zip}" \
    && gpg --batch --import hashicorp-public-key.asc \
    && gpg --batch --status-fd 1 --verify "${sums}.sig" "${sums}" \
        | awk -v fpr="${HASHICORP_KEY_FINGERPRINT}" '$1 == "[GNUPG:]" && $2 == "VALIDSIG" && $NF == fpr { ok = 1 } END { exit !ok }' \
    && grep -E "  ${zip}\$" "${sums}" | sha256sum -c - \
    && unzip -q "${zip}" terraform -d /usr/local/bin \
    && rm -rf /tmp/terraform_* /tmp/hashicorp-public-key.asc /root/.gnupg

LABEL org.opencontainers.image.title="coder-codebuild" \
      org.opencontainers.image.description="AWS CLI, kubectl, eksctl, Helm, Coder CLI and Terraform for Coder deployment automation" \
      org.opencontainers.image.source="https://github.com/coder/packages" \
      org.opencontainers.image.version="${CODER_VERSION}"

RUN echo "=== Installed versions ===" \
    && aws --version \
    && kubectl version --client \
    && eksctl version \
    && helm version --short \
    && coder version \
    && terraform version \
    && jq --version \
    && git --version
