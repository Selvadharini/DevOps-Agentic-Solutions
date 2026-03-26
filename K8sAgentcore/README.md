# K8s AgentCore — EKS MCP Server on AWS Bedrock AgentCore

This solution packages the open-source `mcp/kubernetes` Docker image with a custom entrypoint that dynamically injects EKS credentials at runtime using IAM Roles, removing the need for static kubeconfig tokens. AWS AgentCore hosts this container as a managed MCP runtime and exposes a streamable HTTP endpoint, which Claude connects to directly for executing cluster operations.

![K8s AgentCore Flow](K8sFlow.png)

---

## Architecture & Flow

```
Claude → Cognito JWT Auth → AgentCore → K8s MCP Container → EKS Cluster
```

1. Claude sends a request → authenticated via Cognito JWT
2. AgentCore routes the request to the K8s MCP container
3. Container calls `aws eks get-token` using the attached IAM execution role
4. EKS validates the IAM role via Access Entry → grants cluster access
5. MCP tool executes the `kubectl` operation → returns result to Claude

---

## Prerequisites

Before starting, ensure you have:

- An active Amazon EKS cluster with `authenticationMode: API` (Access Entries enabled)
- `kubectl`, `helm`, `aws`, and `docker` CLIs installed and configured
- Sufficient IAM permissions to create roles, policies, EKS access entries, and AgentCore runtimes
- An Amazon ECR repository for the custom image
- An AWS Cognito User Pool and App Client for JWT authentication

---

## Setup Steps

### Step 1 — IAM Permissions

**1a. Update the trust policy on your execution role** to allow AgentCore to assume it:

```bash
cat > trust-policy.json << 'EOF'
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {
      "Service": "bedrock-agentcore.amazonaws.com"
    },
    "Action": "sts:AssumeRole"
  }]
}
EOF

aws iam update-assume-role-policy \
  --role-name <EXECUTION_ROLE_NAME> \
  --policy-document file://trust-policy.json
```

**1b. Create and attach the EKS + AgentCore permissions policy:**

```bash
cat > eks-mcp-policy.json << EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "EKSClusterAccess",
      "Effect": "Allow",
      "Action": ["eks:DescribeCluster", "eks:ListClusters"],
      "Resource": "arn:aws:eks:<REGION>:<ACCOUNT_ID>:cluster/<CLUSTER_NAME>"
    },
    {
      "Sid": "STSCallerIdentity",
      "Effect": "Allow",
      "Action": ["sts:GetCallerIdentity"],
      "Resource": "*"
    },
    {
      "Sid": "ECRImagePull",
      "Effect": "Allow",
      "Action": [
        "ecr:GetDownloadUrlForLayer",
        "ecr:BatchGetImage",
        "ecr:GetAuthorizationToken"
      ],
      "Resource": "*"
    },
    {
      "Sid": "GetAgentAccessToken",
      "Effect": "Allow",
      "Action": [
        "bedrock-agentcore:GetWorkloadAccessToken",
        "bedrock-agentcore:GetWorkloadAccessTokenForJWT",
        "bedrock-agentcore:GetWorkloadAccessTokenForUserId"
      ],
      "Resource": [
        "arn:aws:bedrock-agentcore:us-east-1:<ACCOUNT_ID>:workload-identity-directory/default",
        "arn:aws:bedrock-agentcore:us-east-1:<ACCOUNT_ID>:workload-identity-directory/default/workload-identity/*"
      ]
    },
    {
      "Effect": "Allow",
      "Resource": "*",
      "Action": "cloudwatch:PutMetricData",
      "Condition": {
        "StringEquals": {
          "cloudwatch:namespace": "bedrock-agentcore"
        }
      }
    },
    {
      "Effect": "Allow",
      "Action": ["logs:DescribeLogStreams", "logs:CreateLogGroup"],
      "Resource": [
        "arn:aws:logs:us-east-1:<ACCOUNT_ID>:log-group:/aws/bedrock-agentcore/runtimes/*"
      ]
    },
    {
      "Effect": "Allow",
      "Action": ["logs:DescribeLogGroups"],
      "Resource": ["arn:aws:logs:us-east-1:<ACCOUNT_ID>:log-group:*"]
    },
    {
      "Effect": "Allow",
      "Action": ["logs:CreateLogStream", "logs:PutLogEvents"],
      "Resource": [
        "arn:aws:logs:us-east-1:<ACCOUNT_ID>:log-group:/aws/bedrock-agentcore/runtimes/*:log-stream:*"
      ]
    }
  ]
}
EOF

aws iam create-policy \
  --policy-name <IAM_POLICY_NAME> \
  --policy-document file://eks-mcp-policy.json

aws iam attach-role-policy \
  --role-name <EXECUTION_ROLE_NAME> \
  --policy-arn <IAM_POLICY_ARN>
```

---

### Step 2 — Create EKS Access Entry

Create an Access Entry to grant the execution role access to the EKS cluster:

```bash
aws eks create-access-entry \
  --cluster-name <CLUSTER_NAME> \
  --region <REGION> \
  --principal-arn <EXECUTION_ROLE_ARN> \
  --type STANDARD \
  --username agentcore-mcp
```

Associate cluster-level access policies:

```bash
# View — get, list, watch all resources
aws eks associate-access-policy \
  --cluster-name <CLUSTER_NAME> \
  --region <REGION> \
  --principal-arn <EXECUTION_ROLE_ARN> \
  --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy \
  --access-scope type=cluster

# Edit — create, update, patch, delete workloads
aws eks associate-access-policy \
  --cluster-name <CLUSTER_NAME> \
  --region <REGION> \
  --principal-arn <EXECUTION_ROLE_ARN> \
  --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSEditPolicy \
  --access-scope type=cluster

# Verify associated policies
aws eks list-associated-access-policies \
  --cluster-name <CLUSTER_NAME> \
  --region <REGION> \
  --principal-arn <EXECUTION_ROLE_ARN>
```

---

### Step 3 — Build and Push the Custom Docker Image

The [Dockerfile](Dockerfile) extends `mcp/kubernetes:latest` with the AWS CLI and a custom [entrypoint.sh](entrypoint.sh) that:

- Decodes `KUBECONFIG_CONTENT` from a base64 env var and writes it to `~/.kube/config` at startup
- Verifies AWS CLI and IAM identity (confirms the IAM role is attached)
- Tests cluster connectivity before starting the MCP server

```bash
# Build for the target architecture (adjust platform as needed)
docker build --platform linux/amd64 -t <ECR_REPO_URI>:<IMAGE_TAG> .

# Authenticate to ECR and push
aws ecr get-login-password --region <REGION> \
  | docker login --username AWS --password-stdin <ECR_REPO_URI>

docker push <ECR_REPO_URI>:<IMAGE_TAG>
```

---

### Step 4 — Generate kubeconfig

Generate a kubeconfig that uses `aws eks get-token` as an exec credential plugin. The token is fetched dynamically at runtime using the container's attached IAM role — no static credentials are stored.

```bash
# Fetch cluster CA and endpoint
CA=$(aws eks describe-cluster \
  --name <CLUSTER_NAME> --region <REGION> \
  --query 'cluster.certificateAuthority.data' --output text)

ENDPOINT=$(aws eks describe-cluster \
  --name <CLUSTER_NAME> --region <REGION> \
  --query 'cluster.endpoint' --output text)

cat > kubeconfig-agentcore.yaml << EOF
apiVersion: v1
kind: Config
clusters:
- cluster:
    certificate-authority-data: ${CA}
    server: ${ENDPOINT}
  name: <CLUSTER_NAME>
contexts:
- context:
    cluster: <CLUSTER_NAME>
    user: agentcore-mcp
  name: agentcore-context
current-context: agentcore-context
users:
- name: agentcore-mcp
  user:
    exec:
      apiVersion: client.authentication.k8s.io/v1beta1
      command: aws
      args:
        - --region
        - <REGION>
        - eks
        - get-token
        - --cluster-name
        - <CLUSTER_NAME>
        - --output
        - json
EOF

# Validate locally before using in container
KUBECONFIG=./kubeconfig-agentcore.yaml kubectl get nodes

# Encode for AgentCore environment variable
KUBECONFIG_CONTENT=$(cat kubeconfig-agentcore.yaml | base64 -w 0)
```

---

### Step 5 — Create the AgentCore Runtime

AgentCore manages the container lifecycle, validates Cognito JWTs, and routes MCP protocol requests to port 8000.

```bash
KUBECONFIG_CONTENT=$(cat kubeconfig-agentcore.yaml | base64 -w 0)

aws bedrock-agentcore-control create-agent-runtime \
  --region <REGION> \
  --agent-runtime-name <RUNTIME_NAME> \
  --agent-runtime-artifact '{
    "containerConfiguration": {
      "containerUri": "<ECR_REPO_URI>:<IMAGE_TAG>"
    }
  }' \
  --role-arn <EXECUTION_ROLE_ARN> \
  --network-configuration '{"networkMode": "PUBLIC"}' \
  --protocol-configuration '{"serverProtocol": "MCP"}' \
  --environment-variables '{
    "ENABLE_UNSAFE_STREAMABLE_HTTP_TRANSPORT": "1",
    "PORT": "8000",
    "HOST": "0.0.0.0",
    "KUBECONFIG_CONTENT": "<BASE64_KUBECONFIG>",
    "MASK_SECRETS": "true",
    "AWS_REGION": "<REGION>"
  }' \
  --authorizer-configuration '{
    "customJWTAuthorizer": {
      "discoveryUrl": "https://cognito-idp.<REGION>.amazonaws.com/<COGNITO_POOL_ID>/.well-known/openid-configuration",
      "allowedClients": ["<COGNITO_CLIENT_ID>"]
    }
  }'
```

---

### Step 6 — Build the MCP Endpoint URL

**6a. URL-encode the runtime ARN**

The AgentCore API communicates over HTTP, so the ARN must be URL-encoded before embedding it in the endpoint path:

```bash
# Replace AGENT_ARN with the actual runtime ARN
echo "$AGENT_ARN" | sed 's/:/%3A/g; s/\//%2F/g'
```

Example:
```
Input:   arn:aws:bedrock-agentcore:us-east-1:123456789012:runtime/my-k8s-mcp-server
Encoded: arn%3Aaws%3Abedrock-agentcore%3Aus-east-1%3A123456789012%3Aruntime%2Fmy-k8s-mcp-server
```

**6b. Construct the endpoint URL**

```
https://bedrock-agentcore.<REGION>.amazonaws.com/runtimes/<URL_ENCODED_ARN>/invocations?qualifier=DEFAULT
```

---

### Step 7 — Register the MCP Server in Your Local Client

You will need:
- The **MCP Endpoint URL** from Step 6
- A **Bearer token** from your Cognito User Pool App Client

#### VS Code

Open (or create) `.vscode/mcp.json` and add:

```json
{
  "servers": {
    "K8s MCP": {
      "type": "http",
      "url": "<MCP_URL>",
      "headers": {
        "Authorization": "Bearer <ACCESS_TOKEN>",
        "MCP-Session-Id": "<ANY_UNIQUE_STRING>"
      }
    }
  },
  "inputs": []
}
```

#### Claude Code

Open `.claude.json` and add under `mcpServers`:

```json
"mcpServers": {
  "K8s-MCP": {
    "type": "http",
    "url": "<MCP_URL>",
    "headers": {
      "Authorization": "Bearer <ACCESS_TOKEN>",
      "MCP-Session-Id": "<ANY_UNIQUE_STRING>"
    }
  }
}
```

---

### Step 8 — Invoke the MCP

1. Open a new chat session in your MCP-enabled client (VS Code or Claude Code).
2. Verify the MCP server connection — in Claude Code, run `/mcp` to list available servers and their tools.
3. Enter a natural language prompt to interact with your EKS cluster. Requests are routed through the MCP server to `kubectl`.

**Example prompts:**
- "List all pods in the default namespace"
- "Show me deployments with fewer than 2 replicas"
- "Scale the `api` deployment to 3 replicas"
