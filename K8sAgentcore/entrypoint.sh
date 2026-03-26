#!/bin/sh
set -e

echo "Starting K8s MCP Server..."

# Write kubeconfig from env var
if [ -n "$KUBECONFIG_CONTENT" ]; then
  mkdir -p /home/appuser/.kube
  echo "$KUBECONFIG_CONTENT" | base64 -d > /home/appuser/.kube/config
  chmod 600 /home/appuser/.kube/config
  export KUBECONFIG=/home/appuser/.kube/config
  echo "kubeconfig written successfully"
fi

# Verify aws CLI
echo "AWS CLI version: $(aws --version)"

# Verify AWS identity (confirms IAM role is attached)
echo "AWS identity: $(aws sts get-caller-identity)"

# Verify K8s connectivity
echo "Testing K8s connection..."
kubectl get nodes --request-timeout=10s || echo "WARNING: kubectl test failed"

exec node /usr/local/app/dist/index.js