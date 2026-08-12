# Deploy Foundry models with Azure CLI

Script [`deploy-foundry-models.sh`](./deploy-foundry-models.sh) discovers an Azure AI Foundry project in the active subscription and deploys:

- `gpt-5.6-sol`: 100,000 TPM
- `gpt-5.6-luna`: 100,000 TPM
- `gpt-image-2`: Azure's default capacity

The script resolves each model's available version and deployment SKU from the target AI Services account. It is safe to run again to update the same named deployments.

## Run

Requirements: Bash, Azure CLI, and permission to read Foundry resources and manage model deployments.

```bash
az login
chmod +x deploy-foundry-models.sh
./deploy-foundry-models.sh
```

If the subscription has more than one project, select one explicitly:

```bash
FOUNDRY_PROJECT_NAME="my-project" ./deploy-foundry-models.sh
```

Useful overrides:

```bash
AZURE_SUBSCRIPTION_ID="..." \
FOUNDRY_PROJECT_NAME="my-project" \
FOUNDRY_RESOURCE_GROUP="my-rg" \
DEPLOYMENT_SKU="GlobalStandard" \
./deploy-foundry-models.sh
```

To bypass project discovery and target its parent account directly, set both `FOUNDRY_ACCOUNT_NAME` and `FOUNDRY_RESOURCE_GROUP`.

Preview the deployment commands without changing Azure:

```bash
DRY_RUN=1 FOUNDRY_PROJECT_NAME="my-project" ./deploy-foundry-models.sh
```

`az cognitiveservices account deployment create` expresses standard deployment capacity in units rather than raw TPM. The script uses 1,000 TPM per unit by default, so 100,000 TPM becomes `--sku-capacity 100`. Override `TPM_PER_CAPACITY_UNIT` if Azure reports a different unit ratio for these model/SKU combinations in your subscription.
