#Requires -Version 5.1
<#
.SYNOPSIS
    Interactief installatie- en configuratiescript voor SMTP2Graph.

.DESCRIPTION
    Biedt een interactief keuzemenu (spatiebalk om opties te selecteren) voor:
      1. Een Entra ID App Registration aanmaken (Microsoft Graph Mail.Send + admin consent + client secret)
      2. De nieuwste GitHub release van SMTP2Graph downloaden en de MSI silent installeren
      3. De minimale config.yml (met client secret en listening port) aanmaken/bijwerken in C:\ProgramData\SMTP2Graph\config.yml

    Mailbox-beperkingen (Application Access Policies / distributielijsten) worden bewust buiten beschouwing gelaten.

.PARAMETER ConfigPath
    Pad naar het SMTP2Graph configuratiebestand. Standaard: C:\ProgramData\SMTP2Graph\config.yml

.PARAMETER SkipMenu
    Sla het interactieve keuzemenu over en gebruik de opgegeven switches (-CreateAppRegistration, -InstallSoftware, -Configure).

.PARAMETER CreateAppRegistration
    Maak de Entra ID App Registration aan (alleen gebruikt met -SkipMenu).

.PARAMETER InstallSoftware
    Download en installeer de nieuwste SMTP2Graph MSI (alleen gebruikt met -SkipMenu).

.PARAMETER Configure
    Maak of werk config.yml bij (alleen gebruikt met -SkipMenu).

.EXAMPLE
    .\Install-SMTP2Graph.ps1

.EXAMPLE
    .\Install-SMTP2Graph.ps1 -SkipMenu -InstallSoftware -Configure
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$ConfigPath = 'C:\ProgramData\SMTP2Graph\config.yml',

    [Parameter()]
    [switch]$SkipMenu,

    [Parameter()]
    [switch]$CreateAppRegistration,

    [Parameter()]
    [switch]$InstallSoftware,

    [Parameter()]
    [switch]$Configure
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Constanten (geverifieerd op basis van SMTP2Graph/SMTP2Graph main)
$script:GitHubLatestReleaseUrl = 'https://api.github.com/repos/SMTP2Graph/SMTP2Graph/releases/latest'
$script:SetupAssetName         = 'SMTP2Graph-setup.zip'
$script:ServiceName            = 'smtp2graph'
$script:ConfigSchemaUrl        = 'https://raw.githubusercontent.com/SMTP2Graph/SMTP2Graph/main/config.schema.json'
$script:MicrosoftGraphAppId    = '00000003-0000-0000-c000-000000000000'
$script:GraphScopes            = @('Application.ReadWrite.All', 'AppRoleAssignment.ReadWrite.All')
$script:GuidPattern            = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
$script:TenantLabelPattern     = '^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$'

#region Hulpfuncties

function ConvertFrom-SecureStringToPlainText {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [securestring]$SecureString
    )

    $bstr = [IntPtr]::Zero
    try {
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureString)
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    }
    finally {
        if ($bstr -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
    }
}

function ConvertTo-PlainTextSecureString {
    [CmdletBinding()]
    [OutputType([securestring])]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$PlainText
    )

    $secure = New-Object System.Security.SecureString
    foreach ($char in $PlainText.ToCharArray()) {
        $secure.AppendChar($char)
    }
    $secure.MakeReadOnly()
    return $secure
}

function Test-IsAdministrator {
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Enable-Tls12 {
    [CmdletBinding()]
    param()

    $tls12 = [Net.SecurityProtocolType]::Tls12
    if (([Net.ServicePointManager]::SecurityProtocol -band $tls12) -eq 0) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor $tls12
    }
}

function ConvertTo-YamlSingleQuotedString {
    <#
    .SYNOPSIS
        Escape en omsluit een waarde met enkele quotes voor veilige YAML 1.2 scalar output.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Value
    )

    if ($Value -match '[\r\n]') {
        throw 'YAML value must not contain line breaks.'
    }

    return "'" + $Value.Replace("'", "''") + "'"
}

function Resolve-NormalizedTenant {
    <#
    .SYNOPSIS
        Normaliseert en valideert een Entra ID tenant naam (prefix voor .onmicrosoft.com) of tenant GUID.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Tenant
    )

    $trimmed = $Tenant.Trim()
    $wasNormalized = $false

    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        throw 'Tenant must not be empty.'
    }

    if ($trimmed -match $script:GuidPattern) {
        return [pscustomobject]@{
            Value         = $trimmed.ToLowerInvariant()
            IsGuid        = $true
            WasNormalized = $false
        }
    }

    if ($trimmed -match '\.onmicrosoft\.com$') {
        $trimmed = $trimmed -replace '\.onmicrosoft\.com$', ''
        $wasNormalized = $true
    }

    if ($trimmed -notmatch $script:TenantLabelPattern) {
        throw "Invalid tenant '$Tenant'. Enter the tenant ID (GUID) or the prefix before '.onmicrosoft.com' (e.g. 'contoso')."
    }

    return [pscustomobject]@{
        Value         = $trimmed
        IsGuid        = $false
        WasNormalized = $wasNormalized
    }
}

function Test-ValidPort {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PortInput
    )

    $parsed = 0
    if (-not [int]::TryParse($PortInput.Trim(), [ref]$parsed)) {
        return $false
    }
    return ($parsed -ge 1 -and $parsed -le 65535)
}

function Escape-ODataString {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Value
    )

    return $Value.Replace("'", "''")
}

function Get-ObjectPropertyValue {
    <#
    .SYNOPSIS
        Leest een eigenschap veilig uit een Hashtable/IDictionary of PSObject onder Set-StrictMode Latest.
    #>
    [CmdletBinding()]
    param(
        [Parameter()]
        [AllowNull()]
        $InputObject,

        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $prop = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $prop) { return $prop.Value }
    return $null
}

function New-Smtp2GraphConfigYaml {
    <#
    .SYNOPSIS
        Genereert de minimale YAML configuratie (mode: full, client secret, listening port).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Tenant,

        [Parameter(Mandatory = $true)]
        [string]$ClientId,

        [Parameter(Mandatory = $true)]
        [securestring]$ClientSecret,

        [Parameter()]
        [ValidateRange(1, 65535)]
        [int]$Port = 25
    )

    $normalizedTenant = Resolve-NormalizedTenant -Tenant $Tenant
    $trimmedClientId = $ClientId.Trim()
    if ($trimmedClientId -notmatch $script:GuidPattern) {
        throw "Invalid Client ID '$ClientId'. Expected a valid GUID."
    }

    $plainSecret = ConvertFrom-SecureStringToPlainText -SecureString $ClientSecret
    try {
        if ([string]::IsNullOrWhiteSpace($plainSecret)) {
            throw 'Client secret must not be empty.'
        }

        $yamlTenant = ConvertTo-YamlSingleQuotedString -Value $normalizedTenant.Value
        $yamlClientId = ConvertTo-YamlSingleQuotedString -Value $trimmedClientId
        $yamlSecret = ConvertTo-YamlSingleQuotedString -Value $plainSecret

        $lines = @(
            "# yaml-language-server: `$schema=$($script:ConfigSchemaUrl)"
            'mode: full'
            ''
            'send:'
            '  appReg:'
            "    tenant: $yamlTenant"
            "    id: $yamlClientId"
            "    secret: $yamlSecret"
            ''
            'receive:'
            "  port: $Port"
        )
        return ($lines -join "`r`n") + "`r`n"
    }
    finally {
        $plainSecret = $null
    }
}

function Save-Smtp2GraphConfig {
    <#
    .SYNOPSIS
        Schrijft config.yml als UTF-8 zonder BOM, maakt eventueel een backup en beperkt NTFS-rechten tot SYSTEM en Administrators.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$YamlContent,

        [Parameter()]
        [switch]$SkipAcl
    )

    $parentDir = Split-Path -Path $Path -Parent
    if ($parentDir -and -not (Test-Path -LiteralPath $parentDir)) {
        if ($PSCmdlet.ShouldProcess($parentDir, 'Create configuration directory')) {
            $null = New-Item -Path $parentDir -ItemType Directory -Force
        }
    }

    $backupPath = $null
    if (Test-Path -LiteralPath $Path) {
        $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $backupPath = "$Path.bak-$timestamp"
        if ($PSCmdlet.ShouldProcess($Path, "Create backup at '$backupPath'")) {
            Copy-Item -LiteralPath $Path -Destination $backupPath -Force
            Write-Host "  Existing configuration backed up to: $backupPath" -ForegroundColor DarkGray
        }
    }

    if ($PSCmdlet.ShouldProcess($Path, 'Write config.yml (UTF-8 without BOM)')) {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($Path, $YamlContent, $utf8NoBom)
    }

    if (-not $SkipAcl -and $PSCmdlet.ShouldProcess($Path, 'Restrict NTFS permissions to SYSTEM and Administrators')) {
        try {
            $acl = New-Object System.Security.AccessControl.FileSecurity
            $acl.SetAccessRuleProtection($true, $false)

            $systemSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
            $adminsSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')

            $systemRule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                $systemSid,
                [System.Security.AccessControl.FileSystemRights]::FullControl,
                [System.Security.AccessControl.AccessControlType]::Allow
            )
            $adminsRule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                $adminsSid,
                [System.Security.AccessControl.FileSystemRights]::FullControl,
                [System.Security.AccessControl.AccessControlType]::Allow
            )

            $acl.AddAccessRule($systemRule)
            $acl.AddAccessRule($adminsRule)
            Set-Acl -LiteralPath $Path -AclObject $acl
        }
        catch {
            Write-Warning "Could not restrict NTFS permissions on '$Path': $($_.Exception.Message). Manually verify that only SYSTEM and Administrators have read access."
        }
    }

    return [pscustomobject]@{
        Path       = $Path
        BackupPath = $backupPath
    }
}

#endregion Hulpfuncties

#region Interactief Menu & Prompts

function Show-MultiSelectMenu {
    <#
    .SYNOPSIS
        Interactief keuzemenu met pijltoetsen, spatiebalk om te (de)selecteren en Enter om te bevestigen.
        Valt automatisch terug op genummerde invoer wanneer console-invoer wordt omgeleid.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Title,

        [Parameter(Mandatory = $true)]
        [hashtable[]]$Options
    )

    # Kopieer selectiestatus zodat aanroeper niet onbedoeld gemuteerd wordt
    $items = @()
    foreach ($opt in $Options) {
        $items += [pscustomobject]@{
            Key         = $opt.Key
            Label       = $opt.Label
            Description = $opt.Description
            Selected    = [bool]$opt.Selected
        }
    }

    $useFallback = $false
    try {
        $useFallback = [Console]::IsInputRedirected -or [Console]::IsOutputRedirected
    }
    catch {
        $useFallback = $true
    }

    if ($useFallback) {
        Write-Host "`n$Title" -ForegroundColor Cyan
        for ($i = 0; $i -lt $items.Count; $i++) {
            $defaultMark = if ($items[$i].Selected) { ' (default)' } else { '' }
            Write-Host "  [$($i + 1)] $($items[$i].Label)$defaultMark"
        }
        $inputLine = Read-Host 'Enter comma-separated numbers (e.g. 1,2,3) or press Enter for defaults'
        if ([string]::IsNullOrWhiteSpace($inputLine)) {
            return @($items | Where-Object { $_.Selected } | ForEach-Object { $_.Key })
        }
        $selectedKeys = @()
        foreach ($token in ($inputLine -split ',')) {
            $idx = 0
            if ([int]::TryParse($token.Trim(), [ref]$idx) -and $idx -ge 1 -and $idx -le $items.Count) {
                $selectedKeys += $items[$idx - 1].Key
            }
        }
        return @($selectedKeys | Select-Object -Unique)
    }

    $cursorIndex = 0
    $validationMessage = ''
    $headerLines = 4

    $renderMenu = {
        param([int]$StartTop)
        try {
            [Console]::SetCursorPosition(0, $StartTop)
        }
        catch {
            Clear-Host
        }

        Write-Host ($Title.PadRight([Math]::Max(1, [Console]::WindowWidth - 1))) -ForegroundColor Cyan
        Write-Host ('Use Up/Down to navigate, [Space] to select, [A] to toggle all, [Enter] to confirm, [Esc] to cancel'.PadRight([Math]::Max(1, [Console]::WindowWidth - 1))) -ForegroundColor DarkGray
        Write-Host (''.PadRight([Math]::Max(1, [Console]::WindowWidth - 1)))

        for ($i = 0; $i -lt $items.Count; $i++) {
            $item = $items[$i]
            $checkbox = if ($item.Selected) { '[x]' } else { '[ ]' }
            $pointer = if ($i -eq $cursorIndex) { '>' } else { ' ' }
            $line = " $pointer $checkbox $($item.Label)"
            $maxWidth = [Math]::Max(1, [Console]::WindowWidth - 1)
            if ($line.Length -gt $maxWidth) {
                $line = $line.Substring(0, $maxWidth)
            }
            $line = $line.PadRight($maxWidth)

            if ($i -eq $cursorIndex) {
                Write-Host $line -ForegroundColor Black -BackgroundColor Cyan
            }
            elseif ($item.Selected) {
                Write-Host $line -ForegroundColor Green
            }
            else {
                Write-Host $line -ForegroundColor Gray
            }

            $desc = "       $($item.Description)"
            if ($desc.Length -gt $maxWidth) {
                $desc = $desc.Substring(0, $maxWidth)
            }
            Write-Host ($desc.PadRight($maxWidth)) -ForegroundColor DarkGray
        }

        Write-Host (''.PadRight([Math]::Max(1, [Console]::WindowWidth - 1)))
        $msg = if ($validationMessage) { $validationMessage } else { '' }
        $maxW = [Math]::Max(1, [Console]::WindowWidth - 1)
        Write-Host ($msg.PadRight($maxW)) -ForegroundColor Yellow
    }

    $previousCursorVisible = $true
    try {
        $previousCursorVisible = [Console]::CursorVisible
        [Console]::CursorVisible = $false
    }
    catch {
        # Negeer in hosts die CursorVisible niet ondersteunen
    }

    try {
        # Reserveer schermruimte zodat scrollen het menu niet breekt
        $totalLines = $headerLines + ($items.Count * 2) + 2
        if (([Console]::CursorTop + $totalLines) -ge [Console]::BufferHeight) {
            Clear-Host
        }
        $startTop = [Console]::CursorTop

        while ($true) {
            & $renderMenu $startTop
            $keyInfo = [Console]::ReadKey($true)
            $validationMessage = ''

            switch ($keyInfo.Key) {
                'UpArrow' {
                    $cursorIndex = if ($cursorIndex -eq 0) { $items.Count - 1 } else { $cursorIndex - 1 }
                }
                'DownArrow' {
                    $cursorIndex = if ($cursorIndex -eq ($items.Count - 1)) { 0 } else { $cursorIndex + 1 }
                }
                'Spacebar' {
                    $items[$cursorIndex].Selected = -not $items[$cursorIndex].Selected
                }
                'A' {
                    $allSelected = @($items | Where-Object { -not $_.Selected }).Count -eq 0
                    foreach ($item in $items) {
                        $item.Selected = -not $allSelected
                    }
                }
                'Enter' {
                    $selected = @($items | Where-Object { $_.Selected } | ForEach-Object { $_.Key })
                    if ($selected.Count -eq 0) {
                        $validationMessage = 'Select at least 1 option with [Space] before continuing.'
                        continue
                    }
                    return $selected
                }
                'Escape' {
                    return @()
                }
                default {
                    if ($keyInfo.KeyChar -eq 'k' -or $keyInfo.KeyChar -eq 'K') {
                        $cursorIndex = if ($cursorIndex -eq 0) { $items.Count - 1 } else { $cursorIndex - 1 }
                    }
                    elseif ($keyInfo.KeyChar -eq 'j' -or $keyInfo.KeyChar -eq 'J') {
                        $cursorIndex = if ($cursorIndex -eq ($items.Count - 1)) { 0 } else { $cursorIndex + 1 }
                    }
                    elseif ($keyInfo.KeyChar -eq 'q' -or $keyInfo.KeyChar -eq 'Q') {
                        return @()
                    }
                }
            }
        }
    }
    finally {
        try {
            [Console]::CursorVisible = $previousCursorVisible
        }
        catch {
            # Negeer
        }
    }
}

function Read-ValidatedInput {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Prompt,

        [Parameter()]
        [string]$DefaultValue = '',

        [Parameter()]
        [scriptblock]$Validator,

        [Parameter()]
        [string]$ErrorMessage = 'Invalid input, please try again.'
    )

    while ($true) {
        $displayPrompt = if ($DefaultValue) { "$Prompt [$DefaultValue]" } else { $Prompt }
        $raw = Read-Host $displayPrompt
        $value = if ([string]::IsNullOrWhiteSpace($raw) -and $DefaultValue) { $DefaultValue } else { $raw }

        if ($Validator) {
            if (& $Validator $value) {
                return $value.Trim()
            }
            Write-Host "  $ErrorMessage" -ForegroundColor Red
            continue
        }

        if (-not [string]::IsNullOrWhiteSpace($value)) {
            return $value.Trim()
        }
        Write-Host '  Value must not be empty.' -ForegroundColor Red
    }
}

function Read-YesNo {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Prompt,

        [Parameter()]
        [bool]$DefaultYes = $false
    )

    $hint = if ($DefaultYes) { '[Y/n]' } else { '[y/N]' }
    while ($true) {
        $answer = (Read-Host "$Prompt $hint").Trim().ToLowerInvariant()
        if ([string]::IsNullOrEmpty($answer)) {
            return $DefaultYes
        }
        if ($answer -in @('j', 'ja', 'y', 'yes')) {
            return $true
        }
        if ($answer -in @('n', 'nee', 'no')) {
            return $false
        }
        Write-Host '  Answer with Y (yes) or N (no).' -ForegroundColor Red
    }
}

function Read-RequiredSecureSecret {
    [CmdletBinding()]
    [OutputType([securestring])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Prompt
    )

    while ($true) {
        $secure = Read-Host $Prompt -AsSecureString
        $plain = ConvertFrom-SecureStringToPlainText -SecureString $secure
        try {
            if (-not [string]::IsNullOrWhiteSpace($plain) -and $plain -notmatch '[\r\n]') {
                return $secure
            }
            Write-Host '  Client secret must not be empty or contain line breaks.' -ForegroundColor Red
        }
        finally {
            $plain = $null
        }
    }
}

#endregion Interactief Menu & Prompts

#region Stap 1: Entra ID App Registration

function Test-GraphModuleAvailable {
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    return [bool](Get-Module -ListAvailable -Name 'Microsoft.Graph.Authentication')
}

function Ensure-GraphAuthModule {
    [CmdletBinding()]
    param()

    if (-not (Test-GraphModuleAvailable)) {
        Write-Host '  Module "Microsoft.Graph.Authentication" is not installed.' -ForegroundColor Yellow
        $install = Read-YesNo -Prompt '  Do you want to install "Microsoft.Graph.Authentication" for the current user?' -DefaultYes $true
        if (-not $install) {
            throw 'Microsoft.Graph.Authentication is required to create an App Registration automatically.'
        }

        Enable-Tls12
        Install-Module -Name 'Microsoft.Graph.Authentication' -Scope CurrentUser -Repository PSGallery -Force
    }

    Import-Module -Name 'Microsoft.Graph.Authentication' -ErrorAction Stop
}

function New-Smtp2GraphAppRegistration {
    <#
    .SYNOPSIS
        Maakt (of hergebruikt) een Entra ID App Registration met Mail.Send Application permission,
        admin consent en een nieuw client secret volgens de SMTP2Graph documentatie.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$DisplayName,

        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$SecretDescription = 'SMTP2Graph Client Secret',

        [Parameter()]
        [ValidateRange(1, 24)]
        [int]$SecretValidityMonths = 24
    )

    # Haal Microsoft Graph service principal op om Mail.Send Application Role ID dynamisch te bepalen
    $graphSpFilter = [System.Uri]::EscapeDataString("appId eq '$($script:MicrosoftGraphAppId)'")
    $graphSpUri = "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=$graphSpFilter&`$select=id,appId,displayName,appRoles"
    $graphSpResponse = Invoke-MgGraphRequest -Method GET -Uri $graphSpUri -ErrorAction Stop
    $graphSpValues = @(Get-ObjectPropertyValue -InputObject $graphSpResponse -Name 'value')

    if ($graphSpValues.Count -eq 0 -or $null -eq $graphSpValues[0]) {
        throw 'Microsoft Graph Service Principal not found in this tenant.'
    }

    $graphSp = $graphSpValues[0]
    $graphSpId = Get-ObjectPropertyValue -InputObject $graphSp -Name 'id'
    $appRoles = @(Get-ObjectPropertyValue -InputObject $graphSp -Name 'appRoles')
    $mailSendRole = @($appRoles | Where-Object {
        (Get-ObjectPropertyValue -InputObject $_ -Name 'value') -eq 'Mail.Send' -and
        (@(Get-ObjectPropertyValue -InputObject $_ -Name 'allowedMemberTypes') -contains 'Application')
    }) | Select-Object -First 1

    if (-not $mailSendRole) {
        throw 'Could not find the Microsoft Graph Application permission "Mail.Send".'
    }
    $mailSendRoleId = Get-ObjectPropertyValue -InputObject $mailSendRole -Name 'id'

    # Controleer op bestaande app registration met dezelfde naam
    $escapedName = Escape-ODataString -Value $DisplayName
    $existingFilter = [System.Uri]::EscapeDataString("displayName eq '$escapedName'")
    $existingUri = "https://graph.microsoft.com/v1.0/applications?`$filter=$existingFilter&`$select=id,appId,displayName"
    $existingResponse = Invoke-MgGraphRequest -Method GET -Uri $existingUri -ErrorAction Stop
    $existingValues = @(Get-ObjectPropertyValue -InputObject $existingResponse -Name 'value')

    $app = $null
    if ($existingValues.Count -gt 0 -and $null -ne $existingValues[0]) {
        $existingApp = $existingValues[0]
        $existingAppId = Get-ObjectPropertyValue -InputObject $existingApp -Name 'appId'
        Write-Host "  An App Registration named '$DisplayName' already exists (AppId: $existingAppId)." -ForegroundColor Yellow
        $reuse = Read-YesNo -Prompt '  Do you want to reuse this App Registration, create a new client secret and verify Mail.Send permissions?' -DefaultYes $false
        if (-not $reuse) {
            throw "Cancelled because App Registration '$DisplayName' already exists. Run again with a different name."
        }
        $app = $existingApp
    }
    else {
        if ($PSCmdlet.ShouldProcess($DisplayName, 'Create Entra ID App Registration')) {
            $appBody = @{
                displayName            = $DisplayName
                signInAudience         = 'AzureADMyOrg'
                requiredResourceAccess = @(
                    @{
                        resourceAppId  = $script:MicrosoftGraphAppId
                        resourceAccess = @(
                            @{
                                id   = $mailSendRoleId
                                type = 'Role'
                            }
                        )
                    }
                )
            }
            $app = Invoke-MgGraphRequest -Method POST -Uri 'https://graph.microsoft.com/v1.0/applications' -Body ($appBody | ConvertTo-Json -Depth 6) -ContentType 'application/json' -ErrorAction Stop
            Write-Host "  App Registration created: $(Get-ObjectPropertyValue -InputObject $app -Name 'displayName') (AppId: $(Get-ObjectPropertyValue -InputObject $app -Name 'appId'))" -ForegroundColor Green
        }
        else {
            return $null
        }
    }

    $appObjectId = Get-ObjectPropertyValue -InputObject $app -Name 'id'
    $appClientId = Get-ObjectPropertyValue -InputObject $app -Name 'appId'
    $appDisplayName = Get-ObjectPropertyValue -InputObject $app -Name 'displayName'

    # Service Principal ophalen of aanmaken
    $spFilter = [System.Uri]::EscapeDataString("appId eq '$appClientId'")
    $spUri = "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=$spFilter&`$select=id,appId,displayName"
    $spResponse = Invoke-MgGraphRequest -Method GET -Uri $spUri -ErrorAction Stop
    $spValues = @(Get-ObjectPropertyValue -InputObject $spResponse -Name 'value')
    $sp = $null

    if ($spValues.Count -gt 0 -and $null -ne $spValues[0]) {
        $sp = $spValues[0]
    }
    elseif ($PSCmdlet.ShouldProcess($appClientId, 'Create Service Principal')) {
        $spBody = @{ appId = $appClientId }
        $sp = Invoke-MgGraphRequest -Method POST -Uri 'https://graph.microsoft.com/v1.0/servicePrincipals' -Body ($spBody | ConvertTo-Json) -ContentType 'application/json' -ErrorAction Stop
        Write-Host "  Service Principal created (ObjectId: $(Get-ObjectPropertyValue -InputObject $sp -Name 'id'))" -ForegroundColor Green
    }
    else {
        return $null
    }

    $spId = Get-ObjectPropertyValue -InputObject $sp -Name 'id'

    # Admin consent toekennen voor Mail.Send (alleen als deze nog niet bestaat)
    $assignmentsUri = "https://graph.microsoft.com/v1.0/servicePrincipals/$spId/appRoleAssignments?`$select=id,resourceId,appRoleId"
    $existingAssignments = Invoke-MgGraphRequest -Method GET -Uri $assignmentsUri -ErrorAction Stop
    $assignmentValues = @(Get-ObjectPropertyValue -InputObject $existingAssignments -Name 'value')
    $hasConsent = @($assignmentValues | Where-Object {
        (Get-ObjectPropertyValue -InputObject $_ -Name 'resourceId') -eq $graphSpId -and
        (Get-ObjectPropertyValue -InputObject $_ -Name 'appRoleId') -eq $mailSendRoleId
    }).Count -gt 0

    if ($hasConsent) {
        Write-Host '  Admin consent for Mail.Send has already been granted.' -ForegroundColor DarkGray
    }
    elseif ($PSCmdlet.ShouldProcess("$appDisplayName", 'Grant admin consent for Microsoft Graph Mail.Send')) {
        $grantBody = @{
            principalId = $spId
            resourceId  = $graphSpId
            appRoleId   = $mailSendRoleId
        }
        $null = Invoke-MgGraphRequest -Method POST -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$spId/appRoleAssignments" -Body ($grantBody | ConvertTo-Json) -ContentType 'application/json' -ErrorAction Stop
        Write-Host '  Admin consent granted for Microsoft Graph Mail.Send.' -ForegroundColor Green
    }

    # Client secret aanmaken
    $expiresAt = (Get-Date).ToUniversalTime().AddMonths($SecretValidityMonths)
    $secretText = $null
    if ($PSCmdlet.ShouldProcess($appDisplayName, "Create client secret (valid until $($expiresAt.ToString('yyyy-MM-dd')))")) {
        $secretBody = @{
            passwordCredential = @{
                displayName = $SecretDescription
                endDateTime = $expiresAt.ToString('yyyy-MM-ddTHH:mm:ssZ')
            }
        }
        $secretResponse = Invoke-MgGraphRequest -Method POST -Uri "https://graph.microsoft.com/v1.0/applications/$appObjectId/addPassword" -Body ($secretBody | ConvertTo-Json -Depth 4) -ContentType 'application/json' -ErrorAction Stop
        $secretText = Get-ObjectPropertyValue -InputObject $secretResponse -Name 'secretText'
        if ([string]::IsNullOrWhiteSpace($secretText)) {
            throw 'Microsoft Graph did not return secretText when creating the client secret.'
        }
        Write-Host "  Client secret created (expires on $($expiresAt.ToString('yyyy-MM-dd')) UTC)." -ForegroundColor Green
    }
    else {
        return $null
    }

    $ctx = Get-MgContext
    $secureSecret = ConvertTo-PlainTextSecureString -PlainText $secretText
    $secretText = $null

    return [pscustomobject]@{
        DisplayName        = $appDisplayName
        TenantId           = Get-ObjectPropertyValue -InputObject $ctx -Name 'TenantId'
        ClientId           = $appClientId
        ObjectId           = $appObjectId
        ServicePrincipalId = $spId
        ClientSecret       = $secureSecret
        SecretExpiresAt    = $expiresAt
    }
}

#endregion Stap 1: Entra ID App Registration

#region Stap 2: Software Download & MSI Installatie

function Get-Smtp2GraphLatestRelease {
    <#
    .SYNOPSIS
        Haalt de laatste GitHub release op en selecteert het SMTP2Graph-setup.zip asset.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter()]
        [string]$ReleaseApiUrl = $script:GitHubLatestReleaseUrl,

        [Parameter()]
        [string]$AssetName = $script:SetupAssetName
    )

    Enable-Tls12
    $headers = @{
        'User-Agent' = 'SMTP2Graph-Installer-PS'
        'Accept'     = 'application/vnd.github+json'
    }
    $release = Invoke-RestMethod -Uri $ReleaseApiUrl -Headers $headers -Method Get -UseBasicParsing -ErrorAction Stop

    $asset = @($release.assets | Where-Object { $_.name -eq $AssetName }) | Select-Object -First 1
    if (-not $asset) {
        $asset = @($release.assets | Where-Object { $_.name -like '*setup*.zip' }) | Select-Object -First 1
    }
    if (-not $asset) {
        throw "No '$AssetName' asset found in release '$($release.tag_name)'."
    }

    $expectedSha256 = $null
    if ($asset.PSObject.Properties.Match('digest').Count -gt 0 -and $asset.digest -match '^sha256:([0-9a-fA-F]{64})$') {
        $expectedSha256 = $Matches[1].ToLowerInvariant()
    }

    return [pscustomobject]@{
        TagName        = $release.tag_name
        PublishedAt    = $release.published_at
        AssetName      = $asset.name
        DownloadUrl    = $asset.browser_download_url
        SizeBytes      = [int64]$asset.size
        ExpectedSha256 = $expectedSha256
    }
}

function Test-FileSha256 {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $true)]
        [string]$ExpectedHash
    )

    $actualHash = (Get-FileHash -LiteralPath $FilePath -Algorithm SHA256).Hash.ToLowerInvariant()
    return ($actualHash -eq $ExpectedHash.Trim().ToLowerInvariant())
}

function Install-Smtp2GraphRelease {
    <#
    .SYNOPSIS
        Downloadt de opgegeven SMTP2Graph setup ZIP, verifieert SHA256 (indien aanwezig),
        pakt de MSI uit en installeert deze silent via msiexec.exe.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Release
    )

    $tempDir = Join-Path -Path $env:TEMP -ChildPath ("SMTP2Graph-Install-" + [guid]::NewGuid().ToString('N'))
    $zipPath = Join-Path -Path $tempDir -ChildPath $Release.AssetName
    $extractDir = Join-Path -Path $tempDir -ChildPath 'extracted'
    $logPath = Join-Path -Path $env:TEMP -ChildPath ("SMTP2Graph-msi-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')

    $installSucceeded = $false
    try {
        if (-not $PSCmdlet.ShouldProcess($Release.DownloadUrl, "Download and install SMTP2Graph $($Release.TagName)")) {
            return [pscustomobject]@{
                Version  = $Release.TagName
                ExitCode = 0
                LogPath  = $logPath
            }
        }

        $null = New-Item -Path $extractDir -ItemType Directory -Force

        $sizeMb = [Math]::Round($Release.SizeBytes / 1MB, 1)
        Write-Host "  Downloading SMTP2Graph $($Release.TagName) ($($Release.AssetName), ${sizeMb} MB)..." -ForegroundColor Cyan
        Enable-Tls12
        Invoke-WebRequest -Uri $Release.DownloadUrl -OutFile $zipPath -Headers @{ 'User-Agent' = 'SMTP2Graph-Installer-PS' } -UseBasicParsing -ErrorAction Stop

        if ($Release.ExpectedSha256) {
            Write-Host '  Verifying SHA-256 checksum...' -ForegroundColor DarkGray
            if (-not (Test-FileSha256 -FilePath $zipPath -ExpectedHash $Release.ExpectedSha256)) {
                throw "SHA-256 verification failed for '$($Release.AssetName)'. Installation aborted."
            }
            Write-Host '  SHA-256 checksum verified.' -ForegroundColor Green
        }
        else {
            Write-Warning 'GitHub release does not contain a SHA-256 digest; checksum verification skipped.'
        }

        Write-Host '  Extracting installation package...' -ForegroundColor Cyan
        Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force

        $msiFile = Get-ChildItem -LiteralPath $extractDir -Filter '*.msi' -File -Recurse | Select-Object -First 1
        if (-not $msiFile) {
            throw "No .msi file found in '$($Release.AssetName)'."
        }

        Write-Host "  Installing $($msiFile.Name) (silent)..." -ForegroundColor Cyan
        $msiArgs = @(
            '/i'
            "`"$($msiFile.FullName)`""
            '/qn'
            '/norestart'
            '/l*v'
            "`"$logPath`""
        )
        $proc = Start-Process -FilePath 'msiexec.exe' -ArgumentList $msiArgs -Wait -PassThru -ErrorAction Stop

        if ($proc.ExitCode -notin @(0, 3010)) {
            throw "MSI installation failed with exit code $($proc.ExitCode). Check the log file: $logPath"
        }

        $installSucceeded = $true
        if ($proc.ExitCode -eq 3010) {
            Write-Warning "SMTP2Graph $($Release.TagName) installed, but Windows requires a restart (exit code 3010)."
        }
        else {
            Write-Host "  SMTP2Graph $($Release.TagName) installed successfully." -ForegroundColor Green
        }

        return [pscustomobject]@{
            Version  = $Release.TagName
            ExitCode = $proc.ExitCode
            LogPath  = $logPath
        }
    }
    finally {
        if (Test-Path -LiteralPath $tempDir) {
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        if ($installSucceeded -and (Test-Path -LiteralPath $logPath)) {
            Remove-Item -LiteralPath $logPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Restart-Smtp2GraphService {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter()]
        [string]$ServiceName = $script:ServiceName
    )

    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if (-not $svc) {
        Write-Warning "Windows service '$ServiceName' not found."
        return
    }

    if ($PSCmdlet.ShouldProcess($ServiceName, 'Start or restart service')) {
        if ($svc.Status -eq 'Running') {
            Restart-Service -Name $ServiceName -Force -ErrorAction Stop
        }
        else {
            Start-Service -Name $ServiceName -ErrorAction Stop
        }
        Start-Sleep -Seconds 2
        $svc = Get-Service -Name $ServiceName -ErrorAction Stop
        if ($svc.Status -eq 'Running') {
            Write-Host "  Service '$ServiceName' is running (Status: $($svc.Status))." -ForegroundColor Green
        }
        else {
            Write-Warning "Service '$ServiceName' has status '$($svc.Status)'. Check the logs in C:\ProgramData\SMTP2Graph."
        }
    }
}

#endregion Stap 2: Software Download & MSI Installatie

#region Hoofdprogramma

function Invoke-Smtp2GraphInstaller {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConfigPath,

        [Parameter()]
        [switch]$SkipMenu,

        [Parameter()]
        [switch]$CreateAppRegistration,

        [Parameter()]
        [switch]$InstallSoftware,

        [Parameter()]
        [switch]$Configure
    )

    Write-Host ''
    Write-Host '=============================================' -ForegroundColor Cyan
    Write-Host '  SMTP2Graph Interactive Installer' -ForegroundColor Cyan
    Write-Host '=============================================' -ForegroundColor Cyan
    Write-Host ''

    [string[]]$selectedActions = @()
    if ($SkipMenu) {
        if ($CreateAppRegistration) { $selectedActions += 'AppRegistration' }
        if ($InstallSoftware)       { $selectedActions += 'Install' }
        if ($Configure)             { $selectedActions += 'Config' }
        if ($selectedActions.Count -eq 0) {
            throw 'When using -SkipMenu, specify at least one of -CreateAppRegistration, -InstallSoftware or -Configure.'
        }
    }
    else {
        $menuOptions = @(
            @{
                Key         = 'AppRegistration'
                Label       = 'Create Entra ID App Registration'
                Description = 'Creates app + Mail.Send (Application) + admin consent + client secret via Microsoft Graph'
                Selected    = $true
            },
            @{
                Key         = 'Install'
                Label       = 'Install SMTP2Graph software'
                Description = 'Downloads the latest GitHub release (SMTP2Graph-setup.zip) and installs the MSI silently'
                Selected    = $true
            },
            @{
                Key         = 'Config'
                Label       = 'Create/update configuration file (config.yml)'
                Description = "Writes minimal config with client secret and listening port to $ConfigPath"
                Selected    = $true
            }
        )

        $selectedActions = Show-MultiSelectMenu -Title 'Which steps do you want to perform?' -Options $menuOptions
        if (-not $selectedActions -or $selectedActions.Count -eq 0) {
            Write-Host "`nCancelled by user." -ForegroundColor Yellow
            return
        }
    }

    $doAppReg  = $selectedActions -contains 'AppRegistration'
    $doInstall = $selectedActions -contains 'Install'
    $doConfig  = $selectedActions -contains 'Config'

    # Admin-controle alleen wanneer lokale installatie of ProgramData-configuratie gekozen is
    if (($doInstall -or $doConfig) -and -not (Test-IsAdministrator)) {
        throw 'Administrator privileges are required to install SMTP2Graph and/or write to C:\ProgramData\SMTP2Graph. Run PowerShell as Administrator.'
    }

    Write-Host ''
    Write-Host ('Selected steps: ' + ($selectedActions -join ', ')) -ForegroundColor Cyan

    # --- Stap 1: App Registration ---
    $appRegResult = $null
    if ($doAppReg) {
        Write-Host "`n--- [1] Entra ID App Registration ---" -ForegroundColor Cyan
        Ensure-GraphAuthModule

        $displayName = Read-ValidatedInput -Prompt 'App Registration name' -DefaultValue 'SMTP2Graph'
        $secretDesc = Read-ValidatedInput -Prompt 'Client secret description' -DefaultValue 'SMTP2Graph Client Secret'
        $secretMonthsStr = Read-ValidatedInput -Prompt 'Client secret validity in months (1-24)' -DefaultValue '24' -Validator {
            param($v)
            $n = 0
            return ([int]::TryParse($v.Trim(), [ref]$n) -and $n -ge 1 -and $n -le 24)
        } -ErrorMessage 'Enter a whole number between 1 and 24.'
        $secretMonths = [int]$secretMonthsStr

        $connectedByScript = $false
        try {
            Write-Host '  Connecting to Microsoft Graph...' -ForegroundColor Cyan
            Connect-MgGraph -Scopes $script:GraphScopes -NoWelcome -ErrorAction Stop
            $connectedByScript = $true

            $ctx = Get-MgContext
            Write-Host "  Connected as '$($ctx.Account)' in tenant '$($ctx.TenantId)'." -ForegroundColor DarkGray
            $confirmTenant = Read-YesNo -Prompt "  Do you want to create App Registration '$displayName' in this tenant?" -DefaultYes $true
            if (-not $confirmTenant) {
                throw 'App Registration creation cancelled by user.'
            }

            $appRegResult = New-Smtp2GraphAppRegistration -DisplayName $displayName -SecretDescription $secretDesc -SecretValidityMonths $secretMonths
            if ($appRegResult) {
                Write-Host "  Tenant ID : $($appRegResult.TenantId)" -ForegroundColor Green
                Write-Host "  Client ID : $($appRegResult.ClientId)" -ForegroundColor Green
                Write-Host "  Expires   : $($appRegResult.SecretExpiresAt.ToString('yyyy-MM-dd')) UTC" -ForegroundColor Green

                if (-not $doConfig) {
                    $showSecret = Read-YesNo -Prompt '  Do you want to display the client secret once so you can copy it?' -DefaultYes $false
                    if ($showSecret) {
                        $plainToShow = ConvertFrom-SecureStringToPlainText -SecureString $appRegResult.ClientSecret
                        try {
                            Write-Host "  Client Secret: $plainToShow" -ForegroundColor Yellow
                            Write-Host '  Note: store this secret securely; it will not be shown again.' -ForegroundColor DarkGray
                        }
                        finally {
                            $plainToShow = $null
                        }
                    }
                }
            }
        }
        finally {
            if ($connectedByScript) {
                Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null
            }
        }
    }

    # --- Stap 2: Configuratie (voor MSI installatie zodat de service direct goed start) ---
    $configWritten = $false
    if ($doConfig) {
        Write-Host "`n--- [2] Configuration ($ConfigPath) ---" -ForegroundColor Cyan

        if ($appRegResult) {
            $tenant = $appRegResult.TenantId
            $clientId = $appRegResult.ClientId
            $clientSecret = $appRegResult.ClientSecret
            Write-Host '  Values from the newly created App Registration are used automatically.' -ForegroundColor DarkGray
        }
        else {
            $tenantRaw = Read-ValidatedInput -Prompt 'Tenant ID (GUID) or name (before .onmicrosoft.com)' -Validator {
                param($v)
                try {
                    $null = Resolve-NormalizedTenant -Tenant $v
                    return $true
                }
                catch {
                    return $false
                }
            } -ErrorMessage "Enter a valid Tenant ID (GUID) or tenant name (e.g. 'contoso')."
            $resolvedTenant = Resolve-NormalizedTenant -Tenant $tenantRaw
            if ($resolvedTenant.WasNormalized) {
                Write-Host "  Removed '.onmicrosoft.com'; tenant will be saved as '$($resolvedTenant.Value)'." -ForegroundColor DarkGray
            }
            $tenant = $resolvedTenant.Value

            $clientId = Read-ValidatedInput -Prompt 'Application (client) ID (GUID)' -Validator {
                param($v)
                return ($v.Trim() -match $script:GuidPattern)
            } -ErrorMessage 'Enter a valid GUID.'

            $clientSecret = Read-RequiredSecureSecret -Prompt 'Client secret value (input is hidden)'
        }

        $portStr = Read-ValidatedInput -Prompt 'SMTP listening port' -DefaultValue '25' -Validator {
            param($v)
            return (Test-ValidPort -PortInput $v)
        } -ErrorMessage 'Enter a valid port number between 1 and 65535.'
        $port = [int]$portStr

        if (Test-Path -LiteralPath $ConfigPath) {
            $overwrite = Read-YesNo -Prompt "  File '$ConfigPath' already exists. Overwrite (a backup will be created)?" -DefaultYes $false
            if (-not $overwrite) {
                Write-Host '  Configuration update skipped.' -ForegroundColor Yellow
            }
            else {
                $yaml = New-Smtp2GraphConfigYaml -Tenant $tenant -ClientId $clientId -ClientSecret $clientSecret -Port $port
                $null = Save-Smtp2GraphConfig -Path $ConfigPath -YamlContent $yaml
                $configWritten = $true
                Write-Host "  Configuration saved to: $ConfigPath" -ForegroundColor Green
            }
        }
        else {
            $yaml = New-Smtp2GraphConfigYaml -Tenant $tenant -ClientId $clientId -ClientSecret $clientSecret -Port $port
            $null = Save-Smtp2GraphConfig -Path $ConfigPath -YamlContent $yaml
            $configWritten = $true
            Write-Host "  Configuration saved to: $ConfigPath" -ForegroundColor Green
        }
    }

    # --- Stap 3: Software installatie ---
    if ($doInstall) {
        Write-Host "`n--- [3] SMTP2Graph installation ---" -ForegroundColor Cyan
        $release = Get-Smtp2GraphLatestRelease
        Write-Host "  Latest release found: $($release.TagName) ($($release.AssetName))" -ForegroundColor DarkGray
        $null = Install-Smtp2GraphRelease -Release $release

        if (-not (Test-Path -LiteralPath $ConfigPath)) {
            Write-Warning "No configuration file exists at '$ConfigPath' yet. Service '$($script:ServiceName)' can only start properly after config.yml has been created."
        }
        elseif ($configWritten) {
            # Herstart/controleer de service zodat eventuele bestaande installatie de nieuwe config oppakt
            Restart-Smtp2GraphService
        }
    }
    elseif ($configWritten) {
        # Alleen configuratie gewijzigd -> service herstarten indien aanwezig
        Restart-Smtp2GraphService
    }

    Write-Host "`nDone!" -ForegroundColor Green
    if ($doConfig -and $configWritten) {
        Write-Host "  Configuration: $ConfigPath" -ForegroundColor DarkGray
        Write-Host "  Important    : Renew the client secret before it expires." -ForegroundColor DarkGray
    }
}

#endregion Hoofdprogramma

# Voer alleen uit als het script direct wordt gestart (niet bij dot-sourcing in Pester)
if ($MyInvocation.InvocationName -ne '.') {
    Invoke-Smtp2GraphInstaller -ConfigPath $ConfigPath -SkipMenu:$SkipMenu -CreateAppRegistration:$CreateAppRegistration -InstallSoftware:$InstallSoftware -Configure:$Configure
}
