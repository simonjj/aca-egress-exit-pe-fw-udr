# Test egress IPs from both container apps (Consumption + Dedicated)
# Usage: .\test-egress.ps1 [-ResourceGroup <name>] [-Label <text>] [-Refresh]

param(
    [string]$ResourceGroup = "aca-pe-egress-test",
    [string]$Label = "",
    [switch]$Refresh
)

$ErrorActionPreference = "Stop"

$apps = @(
    @{ Name = "egress-app-con"; Profile = "Consumption" }
    @{ Name = "egress-app-ded"; Profile = "Dedicated-D4" }
)

# Force new revisions if requested (triggers fresh egress IP check)
if ($Refresh) {
    $ts = Get-Date -Format "yyyyMMddHHmmss"
    Write-Host "Triggering new revisions..." -ForegroundColor Yellow
    foreach ($app in $apps) {
        az containerapp update --name $app.Name --resource-group $ResourceGroup `
            --set-env-vars "TEST_RUN_ID=$ts" --output none 2>$null
    }
    Write-Host "Waiting 90s for new revisions to start..."
    Start-Sleep -Seconds 90
}

# Read and display results
$labelText = if ($Label) { " - $Label" } else { "" }
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host " Egress Test Results$labelText" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

foreach ($app in $apps) {
    $appName = $app.Name
    $profile = $app.Profile

    Write-Host ""
    Write-Host "  $profile profile ($appName):" -ForegroundColor Yellow

    $egressIp = "NOT FOUND"
    $verifyIp = "NOT FOUND"
    $found = $false

    # Retry loop — logs may take a moment to appear
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            $rawLogs = az containerapp logs show `
                --name $appName --resource-group $ResourceGroup `
                --tail 200 2>&1

            # Logs come back as JSON lines: {"TimeStamp":"...","Log":"F EGRESS_IP=..."}
            foreach ($line in ($rawLogs -split "`n")) {
                # Extract the Log field value
                $logMsg = ""
                if ($line -match '"Log"\s*:\s*"([^"]*)"') {
                    $logMsg = $Matches[1]
                } else {
                    $logMsg = $line
                }

                if ($logMsg -match "EGRESS_IP_VERIFY=(\d+\.\d+\.\d+\.\d+)") {
                    $verifyIp = $Matches[1]
                } elseif ($logMsg -match "(?<!VERIFY)EGRESS_IP=(\d+\.\d+\.\d+\.\d+)") {
                    $egressIp = $Matches[1]
                }
            }

            if ($verifyIp -ne "NOT FOUND") {
                $found = $true
                break
            }
        } catch {
            # Ignore and retry
        }

        if ($attempt -lt 5) {
            Write-Host "    Waiting for logs (attempt $attempt/5)..." -ForegroundColor DarkGray
            Start-Sleep -Seconds 15
        }
    }

    # ipify.org returns clean IPs; ifconfig.me may return HTML via wget
    $primaryIp = if ($verifyIp -ne "NOT FOUND") { $verifyIp } else { $egressIp }

    Write-Host "    Egress IP (ipify.org):    $verifyIp"
    Write-Host "    Egress IP (ifconfig.me):  $egressIp"

    if ($found) {
        Write-Host "    Status: OK" -ForegroundColor Green
    } else {
        Write-Host "    Status: Could not determine egress IP (container may still be starting)" -ForegroundColor DarkYellow
    }
}

Write-Host ""
