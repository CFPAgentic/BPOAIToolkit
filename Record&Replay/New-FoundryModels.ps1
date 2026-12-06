[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$SubscriptionId,

    [Parameter(Mandatory)]
    [string]$ResourceGroup,

    [Parameter(Mandatory)]
    [string]$FoundryName,

    [string]$VideoModelDeploymentName      = "gpt-5.2",
    [string]$VideoModelVersion             = "2025-12-11",
    [string]$VideoModelSku                 = "DataZoneStandard",
    [int]$VideoModelCapacity               = 50,

    [string]$ComplianceModelDeploymentName = "gpt-5.4",
    [string]$ComplianceModelVersion        = "2026-03-05",
    [string]$ComplianceModelSku            = "DataZoneStandard",
    [int]$ComplianceModelCapacity          = 30,

    [string]$EmbeddingDeploymentName       = "text-embedding-3-large",
    [string]$EmbeddingModelVersion         = "1",
    [string]$EmbeddingModelSku             = "GlobalStandard",
    [int]$EmbeddingModelCapacity           = 100
)

$ErrorActionPreference = "Stop"

$foundryId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.CognitiveServices/accounts/$FoundryName"

function New-FoundryDeployment {
    param(
        [string]$DeploymentName,
        [string]$ModelName,
        [string]$ModelVersion,
        [string]$SkuName,
        [int]$Capacity
    )

    Write-Host "Deploying $DeploymentName ($ModelName $ModelVersion, $SkuName, capacity $Capacity)..."
    $bodyFile = [System.IO.Path]::GetTempFileName()
    try {
        @{
            sku = @{
                name     = $SkuName
                capacity = $Capacity
            }
            properties = @{
                model = @{
                    format  = "OpenAI"
                    name    = $ModelName
                    version = $ModelVersion
                }
                versionUpgradeOption = "OnceNewDefaultVersionAvailable"
            }
        } | ConvertTo-Json -Depth 10 | Set-Content -Path $bodyFile -Encoding UTF8

        az rest --method PUT `
            --url "https://management.azure.com${foundryId}/deployments/${DeploymentName}?api-version=2025-12-01" `
            --body "@$bodyFile" --only-show-errors -o none
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to deploy '$DeploymentName'."
        }
    } finally {
        Remove-Item $bodyFile -Force -ErrorAction SilentlyContinue
    }
}

New-FoundryDeployment -DeploymentName $VideoModelDeploymentName      -ModelName "gpt-5.2"                -ModelVersion $VideoModelVersion      -SkuName $VideoModelSku      -Capacity $VideoModelCapacity
New-FoundryDeployment -DeploymentName $ComplianceModelDeploymentName -ModelName "gpt-5.4"                -ModelVersion $ComplianceModelVersion -SkuName $ComplianceModelSku -Capacity $ComplianceModelCapacity
New-FoundryDeployment -DeploymentName $EmbeddingDeploymentName       -ModelName "text-embedding-3-large" -ModelVersion $EmbeddingModelVersion  -SkuName $EmbeddingModelSku  -Capacity $EmbeddingModelCapacity

Write-Host "`n=== Deployed Models ==="
az rest --method GET --url "https://management.azure.com${foundryId}/deployments?api-version=2025-12-01" `
    --query "value[].{DeploymentName:name,Model:properties.model.name,Version:properties.model.version,Sku:sku.name,Capacity:sku.capacity,State:properties.provisioningState}" -o table --only-show-errors
