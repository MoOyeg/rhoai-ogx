ARG OPENSHIFT_VERSION=4.22

FROM registry.access.redhat.com/ubi9/ubi:latest

# Install required system packages
RUN dnf install -y \
    python3 \
    python3-pip \
    git \
    wget \
    tar \
    jq \
    && dnf clean all

# Install Ansible and the Python libraries the kubernetes.core collection needs
# (kubernetes client for k8s/k8s_info modules; jsonpatch for strategic patches).
# boto3 is only used by hack/aws-compact-gpu to probe AWS before an IPI install.
RUN pip3 install --no-cache-dir \
    'ansible>=2.15' \
    'kubernetes>=27.2.0' \
    jsonpatch \
    jinja2 \
    pyyaml \
    boto3

# Install the required Ansible collections
COPY requirements.yml /tmp/requirements.yml
RUN ansible-galaxy collection install -r /tmp/requirements.yml

# Install the OpenShift CLI (oc) — used for cluster scans, jsonpath queries, and `oc debug`.
ARG OPENSHIFT_VERSION
RUN wget -q https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable-${OPENSHIFT_VERSION}/openshift-client-linux.tar.gz && \
    tar -xzf openshift-client-linux.tar.gz -C /usr/local/bin/ oc kubectl && \
    rm -f openshift-client-linux.tar.gz && \
    chmod +x /usr/local/bin/oc /usr/local/bin/kubectl

# Workspace with write permissions (playbooks/roles are bind-mounted here at runtime)
RUN mkdir -p /workspace && chmod 777 /workspace
WORKDIR /workspace

# Default entrypoint mirrors the regional-dr-example pattern.
ENTRYPOINT ["ansible-playbook"]
CMD ["--version"]
