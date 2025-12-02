#!/bin/bash

# Deployment script for MS Teams Transcript Retriever
# This script deploys all required infrastructure on Google Cloud

set -e  # Exit on any error

PROJECT_ID="aicoe-prod-agentspace"
REGION="europe-west1"
SERVICE_ACCOUNT="264446834710-compute@developer.gserviceaccount.com"
PUBSUB_SERVICE_ACCOUNT="service-264446834710@gcp-sa-pubsub.iam.gserviceaccount.com"
TOPIC_NAME="transcript-notifications"
GATEWAY_ID="ms-teams-webhook-gateway"
API_ID="ms-teams-config"

echo "=========================================="
echo "MS Teams Transcript Retriever - Deployment"
echo "=========================================="
echo "Project: $PROJECT_ID"
echo "Region: $REGION"
echo ""

# Load environment variables
if [ -f .env ]; then
    echo "Loading environment variables from .env file..."
    set -a  # Automatically export all variables
    source .env
    set +a  # Stop automatically exporting
else
    echo "Warning: .env file not found. Make sure MS credentials are set."
fi

echo ""
echo "Starting deployment..."
echo ""

# Step 1: Create Pub/Sub topic
echo "[1/8] Creating Pub/Sub topic..."
gcloud pubsub topics create $TOPIC_NAME --project=$PROJECT_ID 2>/dev/null || echo "  (Topic already exists)"

# Step 2: Verify credentials
echo ""
echo "[2/6] Verifying credentials from .env..."
if [ -z "$CLIENT_ID" ] || [ -z "$CLIENT_SECRET" ] || [ -z "$TENANT_ID" ]; then
    echo "  ❌ ERROR: Missing credentials"
    echo "  Required: CLIENT_ID, CLIENT_SECRET, TENANT_ID"
    exit 1
fi
echo "  ✓ Credentials verified"

# Display configuration
echo "  Configuration:"
echo "    - MAX_ATTENDEES: ${MAX_ATTENDEES:-100}"
echo "    - ALLOWED_ORGANIZERS: ${ALLOWED_ORGANIZERS:-Not set (all organizers allowed)}"

# Step 3: Deploy receiver function
echo ""
echo "[3/6] Deploying transcript-receiver function..."
gcloud functions deploy transcript-receiver \
  --gen2 \
  --runtime=python313 \
  --region=$REGION \
  --source=./receiver \
  --entry-point=main \
  --trigger-http \
  --no-allow-unauthenticated \
  --service-account=$SERVICE_ACCOUNT \
  --set-env-vars=GOOGLE_CLOUD_PROJECT=$PROJECT_ID \
  --timeout=60s \
  --memory=256Mi \
  --max-instances=10 \
  --project=$PROJECT_ID

# Get receiver URL
RECEIVER_URL=$(gcloud functions describe transcript-receiver --region=$REGION --project=$PROJECT_ID --gen2 --format="value(serviceConfig.uri)")
echo "  Receiver URL: $RECEIVER_URL"

# Grant service account permission to create tokens for API Gateway authentication
echo "  - Configuring API Gateway authentication..."
gcloud iam service-accounts add-iam-policy-binding $SERVICE_ACCOUNT \
  --member="serviceAccount:$SERVICE_ACCOUNT" \
  --role="roles/iam.serviceAccountTokenCreator" \
  --project=$PROJECT_ID \
  --quiet 2>/dev/null || echo "    (Already configured)"

gcloud run services add-iam-policy-binding transcript-receiver \
  --member="serviceAccount:$SERVICE_ACCOUNT" \
  --role="roles/run.invoker" \
  --region=$REGION \
  --project=$PROJECT_ID \
  --quiet 2>/dev/null || echo "    (Already configured)"

# Step 4: Deploy processor function  
echo ""
echo "[4/6] Deploying transcript-processor function..."
gcloud functions deploy transcript-processor \
  --gen2 \
  --runtime=python313 \
  --region=$REGION \
  --source=./processor \
  --entry-point=main \
  --trigger-topic=$TOPIC_NAME \
  --service-account=$SERVICE_ACCOUNT \
  --set-env-vars=GOOGLE_CLOUD_PROJECT=$PROJECT_ID,GOOGLE_CLOUD_LOCATION=us-central1,MODEL_FOR_SUMMARIZATION=gemini-2.5-flash,MAX_ATTENDEES=${MAX_ATTENDEES:-100},CLIENT_ID=$CLIENT_ID,CLIENT_SECRET=$CLIENT_SECRET,TENANT_ID=$TENANT_ID,ALLOWED_ORGANIZERS=$ALLOWED_ORGANIZERS \
  --timeout=540s \
  --memory=512Mi \
  --max-instances=10 \
  --project=$PROJECT_ID

# Get processor URL
PROCESSOR_URL=$(gcloud functions describe transcript-processor --region=$REGION --project=$PROJECT_ID --gen2 --format="value(serviceConfig.uri)")
echo "  Processor URL: $PROCESSOR_URL"

# Step 5: Configure Pub/Sub authentication
echo ""
echo "[5/6] Configuring Pub/Sub authentication..."
echo "  - Granting run.invoker to Pub/Sub service account"
gcloud run services add-iam-policy-binding transcript-processor \
  --member="serviceAccount:$PUBSUB_SERVICE_ACCOUNT" \
  --role="roles/run.invoker" \
  --region=$REGION \
  --project=$PROJECT_ID \
  --quiet

echo "  - Granting run.invoker to compute service account"
gcloud run services add-iam-policy-binding transcript-processor \
  --member="serviceAccount:$SERVICE_ACCOUNT" \
  --role="roles/run.invoker" \
  --region=$REGION \
  --project=$PROJECT_ID \
  --quiet

# Step 6: Deploy API Gateway
echo ""
echo "[6/6] Deploying API Gateway..."

# Update the API Gateway config file with the actual receiver URL
sed "s|address: https://.*\.a\.run\.app|address: $RECEIVER_URL|g" api-gateway-config.yaml > /tmp/api-gateway-config-temp.yaml
sed -i "s|jwt_audience: https://.*\.a\.run\.app|jwt_audience: $RECEIVER_URL|g" /tmp/api-gateway-config-temp.yaml

# Create API
echo "  - Creating API: $API_ID"
gcloud api-gateway apis create $API_ID --project=$PROJECT_ID 2>/dev/null || echo "    (API already exists)"

# Create API config
CONFIG_ID="$API_ID-$(date +%Y%m%d-%H%M%S)"
echo "  - Creating API config: $CONFIG_ID"
gcloud api-gateway api-configs create $CONFIG_ID \
  --api=$API_ID \
  --openapi-spec=/tmp/api-gateway-config-temp.yaml \
  --backend-auth-service-account=$SERVICE_ACCOUNT \
  --project=$PROJECT_ID

# Create or update gateway
echo "  - Creating/updating gateway: $GATEWAY_ID"
gcloud api-gateway gateways create $GATEWAY_ID \
  --api=$API_ID \
  --api-config=$CONFIG_ID \
  --location=$REGION \
  --project=$PROJECT_ID 2>/dev/null || \
gcloud api-gateway gateways update $GATEWAY_ID \
  --api=$API_ID \
  --api-config=$CONFIG_ID \
  --location=$REGION \
  --project=$PROJECT_ID

# Get gateway URL
GATEWAY_URL=$(gcloud api-gateway gateways describe $GATEWAY_ID --location=$REGION --project=$PROJECT_ID --format="value(defaultHostname)")
GATEWAY_FULL_URL="https://$GATEWAY_URL"

# Clean up temp file
rm /tmp/api-gateway-config-temp.yaml

# Summary
echo ""
echo "Deployment Summary"
echo "=========================================="
echo "✓ Pub/Sub topic created: $TOPIC_NAME"
echo "✓ Environment variables configured"
echo "✓ IAM permissions granted"
echo "✓ Receiver function deployed: $RECEIVER_URL"
echo "✓ Processor function deployed: $PROCESSOR_URL"
echo "✓ Pub/Sub authentication configured"
echo "✓ API Gateway deployed"
echo ""
echo "API Gateway URL: $GATEWAY_FULL_URL"
echo ""
echo "Next Steps:"
echo "1. Update NOTIFICATION_URL in .env file:"
echo "   NOTIFICATION_URL=$GATEWAY_FULL_URL"
echo ""
echo "2. Register Microsoft Graph webhook subscriptions:"
echo "   python subscribe.py"
echo ""
echo "3. Test the webhook:"
echo "   curl -X POST $GATEWAY_FULL_URL -H \"Content-Type: application/json\" -d '{\"value\":[{\"subscriptionId\":\"test\",\"resource\":\"test\",\"changeType\":\"updated\"}]}'"
echo ""
echo "Deployment completed successfully!"
echo "=========================================="
