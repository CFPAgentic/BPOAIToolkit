[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$SubscriptionId,

    [Parameter(Mandatory)]
    [string]$ResourceGroup,

    [Parameter(Mandatory)]
    [string]$FoundryName,

    [string]$ProjectName = "cua-project",
    [string]$Location = "eastus",
    [string]$VnetName = "foundry-agents-vnet",
    [string]$VnetCidr = "10.80.0.0/16",
    [string]$PeSubnetName = "default",
    [string]$PeSubnetCidr = "10.80.0.0/24",
    [string]$AgentSubnetName = "foundry-agents",
    [string]$AgentSubnetCidr = "10.80.1.0/24",
    [string]$NatGatewayName = "foundry-nat-gw",

    # Optional: full resource ID of an existing Standard Public IP in the same region.
    # Leave empty to create a new Standard Public IP automatically.
    [string]$ExistingPublicIpId = "",

    # Optional: array of IPv4 addresses/CIDRs to allowlist under Selected Networks.
    # Leave empty for Private Endpoints only (defaultAction = Deny, no public IPs).
    [string[]]$AllowedIps = @()
)

$ErrorActionPreference = "Stop"

function Invoke-AzChecked {
    param([Parameter(Mandatory)][scriptblock]$Command, [string]$StepName)
    & $Command
    if ($LASTEXITCODE -ne 0) {
        throw "Azure CLI step '$StepName' failed with exit code $LASTEXITCODE."
    }
}

Write-Host "=== 1. Creating Resource Group ($ResourceGroup in $Location) ==="
Invoke-AzChecked -StepName "Create RG" -Command {
    az group create --subscription $SubscriptionId -n $ResourceGroup -l $Location --only-show-errors -o none
}

Write-Host "=== 2. Creating VNet and Subnets ==="
Invoke-AzChecked -StepName "Create VNet" -Command {
    az network vnet create --subscription $SubscriptionId -g $ResourceGroup -n $VnetName -l $Location `
        --address-prefixes $VnetCidr `
        --subnet-name $PeSubnetName --subnet-prefixes $PeSubnetCidr --only-show-errors -o none
}

Invoke-AzChecked -StepName "Create delegated agent subnet" -Command {
    az network vnet subnet create --subscription $SubscriptionId -g $ResourceGroup `
        --vnet-name $VnetName -n $AgentSubnetName `
        --address-prefixes $AgentSubnetCidr `
        --delegations Microsoft.App/environments --only-show-errors -o none
}

Write-Host "=== 3. Configuring NAT Gateway on $AgentSubnetName ==="
if ([string]::IsNullOrWhiteSpace($ExistingPublicIpId)) {
    $pipName = "$NatGatewayName-pip"
    Invoke-AzChecked -StepName "Create Public IP" -Command {
        az network public-ip create --subscription $SubscriptionId -g $ResourceGroup -n $pipName -l $Location `
            --sku Standard --allocation-method Static --only-show-errors -o none
    }
    $pipId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.Network/publicIPAddresses/$pipName"
} else {
    $pipId = $ExistingPublicIpId
}

Invoke-AzChecked -StepName "Create NAT Gateway" -Command {
    az network nat gateway create --subscription $SubscriptionId -g $ResourceGroup -n $NatGatewayName -l $Location `
        --public-ip-addresses $pipId --idle-timeout 10 --only-show-errors -o none
}

Invoke-AzChecked -StepName "Attach NAT Gateway" -Command {
    az network vnet subnet update --subscription $SubscriptionId -g $ResourceGroup `
        --vnet-name $VnetName -n $AgentSubnetName `
        --nat-gateway $NatGatewayName --only-show-errors -o none
}

Write-Host "=== 4. Creating and Linking Private DNS Zones ==="
$zones = @(
    "privatelink.services.ai.azure.com",
    "privatelink.cognitiveservices.azure.com",
    "privatelink.openai.azure.com"
)
foreach ($zone in $zones) {
    $linkName = ($zone -replace '\.', '-') + "-link"
    az network private-dns zone show --subscription $SubscriptionId -g $ResourceGroup -n $zone --only-show-errors -o none 2>$null
    if ($LASTEXITCODE -ne 0) {
        Invoke-AzChecked -StepName "Create DNS zone $zone" -Command {
            az network private-dns zone create --subscription $SubscriptionId -g $ResourceGroup -n $zone --only-show-errors -o none
        }
    } else {
        Write-Host "  DNS zone $zone already exists; skipping create."
    }

    az network private-dns link vnet show --subscription $SubscriptionId -g $ResourceGroup --zone-name $zone -n $linkName --only-show-errors -o none 2>$null
    if ($LASTEXITCODE -ne 0) {
        Invoke-AzChecked -StepName "Link DNS zone $zone" -Command {
            az network private-dns link vnet create --subscription $SubscriptionId -g $ResourceGroup `
                --zone-name $zone --name $linkName `
                --virtual-network $VnetName --registration-enabled false --only-show-errors -o none
        }
    } else {
        Write-Host "  VNet link $linkName already exists; skipping link."
    }
}

Write-Host "=== 5. Creating VNet-Injected Foundry Account (Selected Networks & Private Endpoints) ==="
$agentSubnetId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.Network/virtualNetworks/$VnetName/subnets/$AgentSubnetName"
$foundryId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.CognitiveServices/accounts/$FoundryName"

$ipRules = @()
foreach ($ip in $AllowedIps) {
    if (-not [string]::IsNullOrWhiteSpace($ip)) {
        $ipRules += @{ value = $ip.Trim() }
    }
}

$foundryBodyFile = [System.IO.Path]::GetTempFileName()
try {
    @{
        location = $Location
        kind     = "AIServices"
        sku      = @{ name = "S0" }
        identity = @{ type = "SystemAssigned" }
        properties = @{
            customSubDomainName           = $FoundryName
            allowProjectManagement        = $true
            disableLocalAuth              = $true
            restrictOutboundNetworkAccess = $true
            publicNetworkAccess           = "Enabled"
            networkAcls = @{
                defaultAction = "Deny"
                ipRules       = $ipRules
            }
            networkInjections = @(
                @{
                    scenario                   = "agent"
                    subnetArmId                = $agentSubnetId
                    useMicrosoftManagedNetwork = $false
                }
            )
        }
    } | ConvertTo-Json -Depth 10 | Set-Content -Path $foundryBodyFile -Encoding UTF8

    Invoke-AzChecked -StepName "Create Foundry account" -Command {
        az rest --method PUT `
            --url "https://management.azure.com${foundryId}?api-version=2025-12-01" `
            --body "@$foundryBodyFile" --only-show-errors -o none
    }
} finally {
    Remove-Item $foundryBodyFile -Force -ErrorAction SilentlyContinue
}

Write-Host "Waiting for Foundry account provisioning (VNet injection takes ~5-8 minutes)..."
while ($true) {
    $state = az rest --method GET --url "https://management.azure.com${foundryId}?api-version=2025-12-01" `
        --query "properties.provisioningState" -o tsv --only-show-errors
    Write-Host "  Foundry state: $state"
    if ($state -eq "Succeeded") { break }
    if ($state -eq "Failed") { throw "Foundry account provisioning failed." }
    Start-Sleep -Seconds 15
}

Write-Host "=== 6. Creating Private Endpoint and DNS Zone Group ==="
$peName = "pe-$FoundryName"
Invoke-AzChecked -StepName "Create Private Endpoint" -Command {
    az network private-endpoint create --subscription $SubscriptionId -g $ResourceGroup -n $peName -l $Location `
        --vnet-name $VnetName --subnet $PeSubnetName `
        --private-connection-resource-id $foundryId `
        --group-id account `
        --connection-name "conn-$FoundryName" --only-show-errors -o none
}

Invoke-AzChecked -StepName "Create DNS zone group" -Command {
    az network private-endpoint dns-zone-group create --subscription $SubscriptionId -g $ResourceGroup `
        --endpoint-name $peName --name default `
        --private-dns-zone privatelink.services.ai.azure.com --zone-name services-ai --only-show-errors -o none
}

Invoke-AzChecked -StepName "Add cognitiveservices DNS zone" -Command {
    az network private-endpoint dns-zone-group add --subscription $SubscriptionId -g $ResourceGroup `
        --endpoint-name $peName --name default `
        --private-dns-zone privatelink.cognitiveservices.azure.com --zone-name cognitiveservices --only-show-errors -o none
}

Invoke-AzChecked -StepName "Add openai DNS zone" -Command {
    az network private-endpoint dns-zone-group add --subscription $SubscriptionId -g $ResourceGroup `
        --endpoint-name $peName --name default `
        --private-dns-zone privatelink.openai.azure.com --zone-name openai --only-show-errors -o none
}

Write-Host "=== 7. Creating Foundry Project ($ProjectName) ==="
$projBodyFile = [System.IO.Path]::GetTempFileName()
try {
    @{
        location = $Location
        identity = @{ type = "SystemAssigned" }
        properties = @{
            displayName = $ProjectName
        }
    } | ConvertTo-Json -Depth 10 | Set-Content -Path $projBodyFile -Encoding UTF8

    Invoke-AzChecked -StepName "Create Foundry project" -Command {
        az rest --method PUT `
            --url "https://management.azure.com${foundryId}/projects/${ProjectName}?api-version=2025-12-01" `
            --body "@$projBodyFile" --only-show-errors -o none
    }
} finally {
    Remove-Item $projBodyFile -Force -ErrorAction SilentlyContinue
}

while ($true) {
    $pstate = az rest --method GET --url "https://management.azure.com${foundryId}/projects/${ProjectName}?api-version=2025-12-01" `
        --query "properties.provisioningState" -o tsv --only-show-errors
    Write-Host "  Project state: $pstate"
    if ($pstate -eq "Succeeded") { break }
    if ($pstate -eq "Failed") { throw "Foundry project provisioning failed." }
    Start-Sleep -Seconds 10
}

Write-Host "=== Done ==="
Write-Host "Foundry Account ID: $foundryId"
Write-Host "Foundry Project ID: $foundryId/projects/$ProjectName"
