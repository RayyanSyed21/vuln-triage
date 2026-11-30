#!/usr/bin/env bash
# CS4 deliverable 5: one-time setup so GitHub Actions can deploy to Cloud Run
# without any stored key (Workload Identity Federation). Run once in Google Cloud Shell.
set -euo pipefail

PROJECT=vuln-triage-cs4
PN=$(gcloud projects describe $PROJECT --format='value(projectNumber)')
GH_REPO=RayyanSyed21/vuln-triage
SA=github-deployer@$PROJECT.iam.gserviceaccount.com
gcloud config set project $PROJECT

gcloud services enable iamcredentials.googleapis.com sts.googleapis.com

# 1. A service account that GitHub will act as, with only what deploying needs.
gcloud iam service-accounts describe $SA >/dev/null 2>&1 \
  || gcloud iam service-accounts create github-deployer --display-name "GitHub Actions deployer"
for role in roles/run.admin roles/artifactregistry.writer roles/iam.serviceAccountUser; do
  gcloud projects add-iam-policy-binding $PROJECT --member "serviceAccount:$SA" --role $role --condition=None -q >/dev/null
done

# 2. Trust GitHub's OIDC tokens, but ONLY from this one repository.
gcloud iam workload-identity-pools describe github --location global >/dev/null 2>&1 \
  || gcloud iam workload-identity-pools create github --location global --display-name "GitHub Actions"
gcloud iam workload-identity-pools providers describe github-oidc --location global --workload-identity-pool github >/dev/null 2>&1 \
  || gcloud iam workload-identity-pools providers create-oidc github-oidc --location global \
       --workload-identity-pool github --issuer-uri https://token.actions.githubusercontent.com \
       --attribute-mapping "google.subject=assertion.sub,attribute.repository=assertion.repository" \
       --attribute-condition "assertion.repository=='$GH_REPO'"

# 3. Let workflows from that repo impersonate the service account.
gcloud iam service-accounts add-iam-policy-binding $SA --role roles/iam.workloadIdentityUser \
  --member "principalSet://iam.googleapis.com/projects/$PN/locations/global/workloadIdentityPools/github/attribute.repository/$GH_REPO" -q >/dev/null

echo "== done. Provider: projects/$PN/locations/global/workloadIdentityPools/github/providers/github-oidc"
echo "== Service account: $SA"
