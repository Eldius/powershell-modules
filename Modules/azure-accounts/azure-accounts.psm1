
# az account set --subscription "ITEC-BRAZIL-DEV"
# az account set --subscription "TKTSRV-DEV"

function GetAzureAccountsConfig {
    $configPath = Join-Path $PSScriptRoot 'accounts.json'
    if (-not (Test-Path -LiteralPath $configPath)) {
        throw "Azure accounts config file was not found: $configPath"
    }

    $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
    if ($null -eq $config) {
        throw "Azure accounts config file is empty or invalid: $configPath"
    }

    if (-not $config.PSObject.Properties['defaultSubscription']) {
        $config | Add-Member -MemberType NoteProperty -Name defaultSubscription -Value $null
    }

    if (-not $config.PSObject.Properties['subscriptions']) {
        $config | Add-Member -MemberType NoteProperty -Name subscriptions -Value @()
    }

    return $config
}

function SaveAzureAccountsConfig {
    param (
        [Parameter(Mandatory = $true)]
        [object]$Config
    )

    $configPath = Join-Path $PSScriptRoot 'accounts.json'
    $Config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $configPath -Encoding UTF8
}

function ResolveAzureSubscription {
    param (
        [Parameter(Mandatory = $true)]
        [object]$Config,

        [Parameter(Mandatory = $true)]
        [string]$SubscriptionName
    )

    $configuredSubscription = $Config.subscriptions |
        Where-Object { $_.name -eq $SubscriptionName -or $_.alias -eq $SubscriptionName } |
        Select-Object -First 1

    if ($configuredSubscription) {
        return $configuredSubscription.name
    }

    return $SubscriptionName
}

function setActiveAccount {
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [string]$subscriptionName
    )

    $config = GetAzureAccountsConfig
    if ([string]::IsNullOrWhiteSpace($subscriptionName)) {
        $subscriptionName = $config.defaultSubscription
    }

    if ([string]::IsNullOrWhiteSpace($subscriptionName)) {
        throw 'Specify a subscription name or alias, or set defaultSubscription in accounts.json.'
    }

    $subscriptionName = ResolveAzureSubscription -Config $config -SubscriptionName $subscriptionName

    if ($PSCmdlet.ShouldProcess($subscriptionName, 'Set active Azure subscription')) {
        az account set --subscription $subscriptionName
    }
}

<#
.SYNOPSIS
Adds an alias for an Azure subscription.

.DESCRIPTION
Stores the subscription name and alias in the module's accounts.json file.
Multiple aliases can point to the same subscription.

.PARAMETER SubscriptionName
The Azure subscription name or ID the alias should resolve to.

.PARAMETER Alias
The alias to add.
#>
function Add-SubscriptionAlias {
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Add')]
    param (
        [Parameter(Mandatory = $true, ParameterSetName = 'Add')]
        [string]$SubscriptionName,

        [Parameter(Mandatory = $true, ParameterSetName = 'Add')]
        [string]$Alias,

        [Parameter(Mandatory = $true, ParameterSetName = 'Help')]
        [switch]$Help
    )

    if ($Help) {
        Get-Help -Full Add-SubscriptionAlias
        return
    }

    if ([string]::IsNullOrWhiteSpace($SubscriptionName) -or [string]::IsNullOrWhiteSpace($Alias)) {
        throw 'SubscriptionName and Alias must not be empty.'
    }

    $SubscriptionName = $SubscriptionName.Trim()
    $Alias = $Alias.Trim()
    $config = GetAzureAccountsConfig
    $existingAlias = $config.subscriptions |
        Where-Object { $_.alias -eq $Alias } |
        Select-Object -First 1

    if ($existingAlias) {
        if ($existingAlias.name -eq $SubscriptionName) {
            return
        }

        throw "Alias '$Alias' is already assigned to subscription '$($existingAlias.name)'."
    }

    $config.subscriptions = @($config.subscriptions) + [pscustomobject]@{
        name  = $SubscriptionName
        alias = $Alias
    }

    $configPath = Join-Path $PSScriptRoot 'accounts.json'
    if ($PSCmdlet.ShouldProcess($configPath, "Add alias '$Alias' for subscription '$SubscriptionName'")) {
        SaveAzureAccountsConfig -Config $config
    }
}

<#
.SYNOPSIS
Sets the default Azure subscription.

.DESCRIPTION
Stores a subscription name in defaultSubscription in the module's accounts.json file.
Configured aliases are resolved to their subscription name before saving.

.PARAMETER SubscriptionName
The Azure subscription name, ID, or configured alias to use as the default.
#>
function Set-DefaultAccount {
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Set')]
    param (
        [Parameter(Mandatory = $true, ParameterSetName = 'Set')]
        [string]$SubscriptionName,

        [Parameter(Mandatory = $true, ParameterSetName = 'Help')]
        [switch]$Help
    )

    if ($Help) {
        Get-Help -Full Set-DefaultAccount
        return
    }

    if ([string]::IsNullOrWhiteSpace($SubscriptionName)) {
        throw 'SubscriptionName must not be empty.'
    }

    $config = GetAzureAccountsConfig
    $SubscriptionName = ResolveAzureSubscription -Config $config -SubscriptionName $SubscriptionName.Trim()
    $config.defaultSubscription = $SubscriptionName

    $configPath = Join-Path $PSScriptRoot 'accounts.json'
    if ($PSCmdlet.ShouldProcess($configPath, "Set default subscription to '$SubscriptionName'")) {
        SaveAzureAccountsConfig -Config $config
    }
}

export-ModuleMember -Function setActiveAccount, Add-SubscriptionAlias, Set-DefaultAccount
