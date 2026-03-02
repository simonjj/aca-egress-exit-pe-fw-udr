# ACA Private Endpoint Egress Bypass — Reproduction

Does enabling a **Private Endpoint** on an Azure Container Apps environment change the outbound (egress) routing path, bypassing customer-controlled firewall controls?

## Architecture

```
                          Internet
                              ▲
                              │
                    ┌─────────┴──────────┐
                    │  Azure Firewall     │
                    │  (Public IP: known) │
                    └─────────┬──────────┘
                              │
┌─────────────────────────────┼──────────────────────────┐
│  VNet 10.0.0.0/16           │                          │
│                             │                          │
│  ┌──────────────────────────┴───────┐                  │
│  │  AzureFirewallSubnet 10.0.4.0/26│                  │
│  └──────────────────────────────────┘                  │
│                                                        │
│  ┌──────────────────────────────────┐   UDR            │
│  │  aca-infra 10.0.0.0/23          │   0.0.0.0/0      │
│  │  (delegated, route table)       │──→ FW 10.0.4.4   │
│  │                                 │                   │
│  │  ┌────────────┐ ┌─────────────┐ │                   │
│  │  │ app-con    │ │ app-ded     │ │                   │
│  │  │ Consumption│ │ Dedicated-D4│ │                   │
│  │  │ logs IP    │ │ logs IP     │ │                   │
│  │  └────────────┘ └─────────────┘ │                   │
│  │                                 │                   │
│  │  ACA Env (internal: true)       │                   │
│  └──────────────────────────────────┘                  │
│                                                        │
│  ┌──────────────────────────────────┐                  │
│  │  pe-subnet 10.0.2.0/24          │                  │
│  │  (Private Endpoint — Phase 2)   │                  │
│  └──────────────────────────────────┘                  │
│                                                        │
│  Private DNS Zone (Phase 2)                            │
│    privatelink.<region>.azurecontainerapps.io           │
└────────────────────────────────────────────────────────┘
```

### How egress is tested

Each container app calls `api.ipify.org` on startup via `wget` and logs the returned IP to stdout. We read these logs with `az containerapp logs show` and compare them to the Azure Firewall's public IP.

- **If the IP matches the Firewall** → egress is going through the UDR path ✅
- **If the IP does NOT match** → egress is bypassing the firewall 🚨

## Prerequisites

- Azure CLI ≥ 2.60 with the `containerapp` extension
- PowerShell 7+
- A subscription with Contributor access

```powershell
az upgrade
az extension add --name containerapp --upgrade --allow-preview true
az login
```

## Files

| File | Description |
|------|-------------|
| `main.bicep` | Everything: VNet, Azure Firewall, UDR, ACA env (internal), 2 apps, optional PE + DNS |
| `deploy.ps1` | Automated 2-phase deployment (optional — this README is the manual path) |
| `test-egress.ps1` | Log parser helper (optional) |

---

## Step-by-Step Reproduction

### Variables — set once

```powershell
$RG       = "aca-pe-egress-test"
$LOCATION = "australiaeast"
```

---

### Phase 1 — Deploy baseline (VNet + Firewall + UDR + ACA, no PE)

#### 1.1 Create resource group and deploy

```powershell
az group create --name $RG --location $LOCATION

az deployment group create `
    --resource-group $RG `
    --template-file main.bicep `
    --parameters location=$LOCATION enablePrivateEndpoint=false testRunId="baseline-1"
```

> ⏱ Takes ~15–20 minutes (Azure Firewall creation is the bottleneck).

This deploys:
- VNet with 3 subnets (ACA infra + PE + AzureFirewallSubnet)
- Azure Firewall with allow-all outbound rule + static public IP
- Route table: `0.0.0.0/0 → 10.0.4.4` (Firewall) on the ACA subnet
- ACA environment (`internal: true`) with Consumption + Dedicated-D4 profiles
- Two container apps that log their egress IP on startup

#### 1.2 Record the Firewall public IP

This is the IP all egress traffic should be using:

```powershell
az network public-ip show --name egress-fw-ip --resource-group $RG --query ipAddress -o tsv
```

**Write it down — this is your expected egress IP for all tests.**

#### 1.3 Verify the UDR is attached

```powershell
az network vnet subnet show `
    --name aca-infra --vnet-name egress-vnet --resource-group $RG `
    --query "{routeTable: routeTable.id}" -o json
```

You should see `egress-rt` in the output. If null, the route table didn't associate.

#### 1.4 Read the baseline egress IPs

Wait ~90 seconds after deployment completes for the containers to start, then:

```powershell
az containerapp logs show --name egress-app-con --resource-group $RG --tail 50
az containerapp logs show --name egress-app-ded --resource-group $RG --tail 50
```

Look for the line:
```
"Log": "F EGRESS_IP=<ip>"
```

If you don't see it yet, wait another minute and try again — the container runs the check once on startup.

#### 1.5 Record Phase 1 results

```
PHASE 1 — BASELINE (No PE)
───────────────────────────────────────────────
Firewall Public IP:     __.__.__.__
Consumption egress IP:  __.__.__.__  ← should match FW
Dedicated-D4 egress IP: __.__.__.__  ← should match FW
───────────────────────────────────────────────
```

**Both IPs should match the Firewall public IP.** If they don't, the UDR isn't working and you need to troubleshoot before proceeding.

---

### Phase 2 — Add Private Endpoint (same environment)

#### 2.1 Redeploy with PE enabled

```powershell
az deployment group create `
    --resource-group $RG `
    --template-file main.bicep `
    --parameters location=$LOCATION enablePrivateEndpoint=true testRunId="pe-1"
```

This is an incremental update — adds a Private Endpoint + Private DNS Zone to the existing environment and triggers new container revisions. The Firewall and UDR remain unchanged.

> ⏱ Takes ~5–10 minutes.

#### 2.2 Verify the PE was created and the UDR is still attached

```powershell
# PE should exist with an approved connection
az network private-endpoint show --name egress-pe --resource-group $RG `
    --query "{ip: customDnsConfigs[0].ipAddresses[0], status: privateLinkServiceConnections[0].privateLinkServiceConnectionState.status}" -o json

# UDR should still be on the ACA subnet
az network vnet subnet show `
    --name aca-infra --vnet-name egress-vnet --resource-group $RG `
    --query "{routeTable: routeTable.id}" -o json
```

#### 2.3 Create DNS A records

These are for inbound resolution (not related to egress), but included for completeness:

```powershell
$ENV_DOMAIN = (az containerapp env show --name egress-env --resource-group $RG `
    --query "properties.defaultDomain" -o tsv).Trim()
$DNS_RECORD = ($ENV_DOMAIN -split '\.')[0]
$PE_IP = (az network private-endpoint show --name egress-pe --resource-group $RG `
    --query "customDnsConfigs[0].ipAddresses[0]" -o tsv).Trim()
$DNS_ZONE = "privatelink.$LOCATION.azurecontainerapps.io"

az network private-dns record-set a add-record `
    --resource-group $RG --zone-name $DNS_ZONE `
    --record-set-name $DNS_RECORD --ipv4-address $PE_IP

az network private-dns record-set a add-record `
    --resource-group $RG --zone-name $DNS_ZONE `
    --record-set-name "*.$DNS_RECORD" --ipv4-address $PE_IP
```

#### 2.4 Force fresh containers and read egress IPs

The deployment may have already triggered new revisions. Check if they're running:

```powershell
az containerapp revision list --name egress-app-con --resource-group $RG `
    --query "[].{name:name, running:properties.runningState, created:properties.createdTime}" -o table
```

If the latest revision shows `RunningAtMaxScale`, wait ~90 seconds then read logs:

```powershell
az containerapp logs show --name egress-app-con --resource-group $RG --tail 50
az containerapp logs show --name egress-app-ded --resource-group $RG --tail 50
```

If you still see the old `testRunId` in the logs, force new revisions:

```powershell
$TS = Get-Date -Format "yyyyMMddHHmmss"
az containerapp update --name egress-app-con --resource-group $RG --set-env-vars "TEST_RUN_ID=pe-$TS"
az containerapp update --name egress-app-ded --resource-group $RG --set-env-vars "TEST_RUN_ID=pe-$TS"
```

Wait ~90 seconds and read logs again.

#### 2.5 Record Phase 2 results

```
PHASE 2 — WITH PE
───────────────────────────────────────────────
Firewall Public IP:     __.__.__.__  (same as Phase 1)
Consumption egress IP:  __.__.__.__
Dedicated-D4 egress IP: __.__.__.__
───────────────────────────────────────────────
```

---

## Interpreting Results

| Phase 1 (no PE) | Phase 2 (with PE) | Conclusion |
|-----------------|-------------------|------------|
| Matches FW IP | Matches FW IP | ✅ PE does **not** bypass firewall egress |
| Matches FW IP | **Different IP** | 🚨 PE **bypasses** the firewall — egress changed |
| Matches FW IP | Different for one profile only | Issue is **workload-profile-specific** |

### Sweden Central results (for reference)

| Scenario | Consumption | Dedicated-D4 | Firewall IP |
|----------|-------------|--------------|-------------|
| UDR + FW, no PE | 20.91.192.109 | 20.91.192.109 | 20.91.192.109 |
| UDR + FW, with PE | 20.91.192.109 | 20.91.192.109 | 20.91.192.109 |

In Sweden Central, PE did **not** bypass the firewall. Results in other regions may differ.

---

## Clean Up

**⚠️ Azure Firewall (~$1.25/hr) and Dedicated-D4 incur charges even when idle. Delete promptly after testing.**

```powershell
az group delete --name $RG --yes --no-wait
```
