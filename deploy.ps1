# ACA PE Egress Path Reproduction
# Deploys ACA with Consumption + Dedicated profiles, tests egress with and without PE
# Usage: .\deploy.ps1 [-ResourceGroup <name>] [-Location <location>]

param(
    [string]$ResourceGroup = "aca-pe-egress-test",
    [string]$Location = "swedencentral"
)

$ErrorActionPreference = "Stop"
$scriptDir = $PSScriptRoot

Write-Host ""
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host " ACA PE Egress Path Reproduction" -ForegroundColor Cyan
Write-Host " Tests: Consumption vs Dedicated x No-PE vs PE" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "Resource Group: $ResourceGroup"
Write-Host "Location:       $Location"
Write-Host ""
Write-Host "NOTE: Dedicated-D4 profile incurs charges. Clean up after testing." -ForegroundColor Yellow
Write-Host ""

# ── Phase 1: Deploy WITHOUT Private Endpoint ─────────────────────────────────

Write-Host "[1/6] Creating resource group..." -ForegroundColor Yellow
az group create --name $ResourceGroup --location $Location --output none

Write-Host "[2/6] Deploying ACA environment WITHOUT Private Endpoint (~10-15 min)..." -ForegroundColor Yellow
$ts1 = Get-Date -Format "yyyyMMddHHmmss"
$deploy1Json = az deployment group create `
    --resource-group $ResourceGroup `
    --template-file "$scriptDir\main.bicep" `
    --parameters location=$Location enablePrivateEndpoint=false testRunId="nope-$ts1" `
    --output json 2>&1

if ($LASTEXITCODE -ne 0) {
    Write-Host "Deployment FAILED:" -ForegroundColor Red
    Write-Host $deploy1Json
    exit 1
}

Write-Host "  Deployment succeeded." -ForegroundColor Green

Write-Host "[3/6] Waiting 90s for containers to start and log egress IPs..." -ForegroundColor Yellow
Start-Sleep -Seconds 90

Write-Host ""
& "$scriptDir\test-egress.ps1" -ResourceGroup $ResourceGroup -Label "BASELINE (No Private Endpoint)"

# ── Phase 2: Redeploy WITH Private Endpoint ──────────────────────────────────

Write-Host ""
Write-Host "[4/6] Redeploying WITH Private Endpoint..." -ForegroundColor Yellow
$ts2 = Get-Date -Format "yyyyMMddHHmmss"
$deploy2Json = az deployment group create `
    --resource-group $ResourceGroup `
    --template-file "$scriptDir\main.bicep" `
    --parameters location=$Location enablePrivateEndpoint=true testRunId="pe-$ts2" `
    --output json 2>&1

if ($LASTEXITCODE -ne 0) {
    Write-Host "Deployment FAILED:" -ForegroundColor Red
    Write-Host $deploy2Json
    exit 1
}

$deploy2 = $deploy2Json | ConvertFrom-Json
$envName = $deploy2.properties.outputs.environmentName.value
$envDomain = $deploy2.properties.outputs.environmentDefaultDomain.value
$dnsZone = $deploy2.properties.outputs.privateDnsZoneName.value

Write-Host "  Deployment succeeded." -ForegroundColor Green

# Create DNS A records (base + wildcard)
Write-Host "[5/6] Creating DNS A records..." -ForegroundColor Yellow
$dnsRecordName = ($envDomain -split '\.')[0]
$peIp = az network private-endpoint list `
    --resource-group $ResourceGroup `
    --query "[0].customDnsConfigs[0].ipAddresses[0]" -o tsv

Write-Host "  Base record:     $dnsRecordName -> $peIp"
az network private-dns record-set a add-record `
    --resource-group $ResourceGroup --zone-name $dnsZone `
    --record-set-name $dnsRecordName --ipv4-address $peIp --output none 2>$null

Write-Host "  Wildcard record: *.$dnsRecordName -> $peIp"
az network private-dns record-set a add-record `
    --resource-group $ResourceGroup --zone-name $dnsZone `
    --record-set-name "*.$dnsRecordName" --ipv4-address $peIp --output none 2>$null

Write-Host "[6/6] Waiting 90s for new revisions to start and log egress IPs..." -ForegroundColor Yellow
Start-Sleep -Seconds 90

Write-Host ""
& "$scriptDir\test-egress.ps1" -ResourceGroup $ResourceGroup -Label "WITH Private Endpoint"

# ── Summary ──────────────────────────────────────────────────────────────────

Write-Host ""
Write-Host "============================================================" -ForegroundColor Green
Write-Host " Done. Compare the egress IPs from both phases above." -ForegroundColor Green
Write-Host " If IPs changed after PE, egress routing was altered." -ForegroundColor Green
Write-Host "============================================================" -ForegroundColor Green
Write-Host ""
Write-Host "To re-test egress on demand:" -ForegroundColor Yellow
Write-Host "  .\test-egress.ps1 -ResourceGroup $ResourceGroup -Refresh"
Write-Host ""
Write-Host "To clean up:" -ForegroundColor Yellow
Write-Host "  az group delete --name $ResourceGroup --yes --no-wait"
