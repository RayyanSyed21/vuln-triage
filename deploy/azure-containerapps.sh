#!/usr/bin/env bash
# CS4: deploy the API-based product to Azure Container Apps. Run in Azure Cloud Shell
# (Bash) from the repo root:  bash deploy/azure-containerapps.sh
# Safe to re-run: existing resources are reused.
set -euo pipefail

RG=vuln-triage-cs4
LOC=eastus
APP=vuln-triage-api
ENV_NAME=vuln-triage-env
SUB=$(az account show --query id -o tsv)
echo "== subscription $(az account show --query name -o tsv)"

# 0. Resource providers a brand-new subscription has not registered yet.
for p in Microsoft.App Microsoft.OperationalInsights Microsoft.ContainerRegistry Microsoft.Consumption; do
  az provider register -n $p --wait
done

# 1. Resource group (everything lives here; delete it after grading to stop all cost).
az group create -n $RG -l $LOC -o none

# 2. Budget alert (deliverable 2b): $5/month, emails at 50/90/100% of actual spend.
EMAIL=${BUDGET_EMAIL:-$(az account show --query user.name -o tsv)}
START=$(date +%Y-%m-01)
az consumption budget create --budget-name cs4-budget --amount 5 --category cost \
  --time-grain monthly --start-date "$START" --end-date 2027-12-31 \
  --resource-group $RG -o none 2>/dev/null \
  && echo "== budget cs4-budget created (add email alerts in the portal: Cost Management > Budgets)" \
  || echo "== budget: create it in the portal (Cost Management > Budgets) if this subscription type does not allow CLI budgets"

# 3. Private container registry; build the image INSIDE Azure from Dockerfile.api.
ACR=$(az acr list -g $RG --query '[0].name' -o tsv)
if [ -z "$ACR" ]; then
  ACR=vulntriage$RANDOM
  az acr create -g $RG -n $ACR --sku Basic --admin-enabled true -o none
fi
echo "== registry $ACR"
# Free-trial subscriptions block ACR Tasks (TasksOperationsNotAllowed). In that case
# build locally and `docker push $ACR.azurecr.io/api:v1`; this step then skips the build.
if az acr repository show -n $ACR --image api:v1 -o none 2>/dev/null; then
  echo "== image api:v1 already in $ACR, skipping build"
else
  az acr build -r $ACR -t api:v1 -f Dockerfile.api . -o none
fi

# 4. Container Apps environment + the app (0.5 vCPU, 1 GiB, scale 0-1, public HTTPS ingress).
az containerapp env show -g $RG -n $ENV_NAME -o none 2>/dev/null \
  || az containerapp env create -g $RG -n $ENV_NAME -l $LOC -o none
if ! az containerapp show -g $RG -n $APP -o none 2>/dev/null; then
  read -rsp "HF token: " T; echo
  az containerapp create -g $RG -n $APP --environment $ENV_NAME \
    --image $ACR.azurecr.io/api:v1 --registry-server $ACR.azurecr.io \
    --target-port 8080 --ingress external \
    --secrets hf-token="$T" --env-vars HF_TOKEN=secretref:hf-token \
    --cpu 0.5 --memory 1.0Gi --min-replicas 0 --max-replicas 1 -o none
  unset T
else
  az containerapp update -g $RG -n $APP --image $ACR.azurecr.io/api:v1 -o none
fi

URL=$(az containerapp show -g $RG -n $APP --query properties.configuration.ingress.fqdn -o tsv)
echo "== Azure Container App URL: https://$URL"
