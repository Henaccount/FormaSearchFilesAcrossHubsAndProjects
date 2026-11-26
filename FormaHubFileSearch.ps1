#requires -Version 5.1
<#
Forma Hub File Search

Setup:
  1. Create an APS app in https://aps.autodesk.com/myapps and enable Data Management.
  2. Configure it as a public/native client that supports Authorization Code + PKCE.
  3. Add this exact callback URL to the app: http://localhost:8765/oauth/callback/
  4. A hub administrator must add this Client ID in each desired Forma hub's
     Admin > Custom Integrations, including hubs owned by other organizations.
  5. Sign in as a project member with Docs > Files access to visible files.
  6. Run: powershell.exe -ExecutionPolicy Bypass -File .\FormaHubFileSearch.ps1

The app requests only data:read, uses a local loopback OAuth callback, and keeps
the access token in memory. APS returns hubs accessible to the signed-in user;
the region selector filters that response. File search walks every highest
accessible folder and its descendants with paginated folder contents requests.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:ApiRoot = 'https://developer.api.autodesk.com'
$script:RedirectUri = 'http://localhost:8765/oauth/callback/'
$script:Token = $null
$script:LoginStage = 'not started'
$script:FormaHubs = @()
$script:UnverifiedHubs = @()
$script:HubWarnings = @()
$script:LastHubScan = $null
$script:SupportedRegions = @('US','EMEA','AUS','CAN','DEU','IND','JPN','GBR')
$script:RegionNames = @{
    US = 'United States'; EMEA = 'Europe, Middle East and Africa'; AUS = 'Australia'; CAN = 'Canada'
    DEU = 'Germany'; IND = 'India'; JPN = 'Japan'; GBR = 'United Kingdom'
}
$script:Projects = @()
$script:Results = [System.Collections.Generic.List[object]]::new()

function Encode-QueryValue([string]$Value) {
    return [Uri]::EscapeDataString($Value)
}

function Invoke-ApsGet([string]$Url) {
    $headers = @{ Authorization = "Bearer $($script:Token)"; Accept = 'application/json' }
    return Invoke-RestMethod -Method Get -Uri $Url -Headers $headers
}

function Get-JsonMember($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        $value = $Object[$Name]
        if ($value -is [Array]) { return ,$value }
        return $value
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    if ($property.Value -is [Array]) { return ,$property.Value }
    return $property.Value
}

function Get-FormaHubs {
    $hubs = [System.Collections.Generic.List[object]]::new()
    $unverifiedHubs = [System.Collections.Generic.List[object]]::new()
    $seen = @{}
    $warnings = [System.Collections.Generic.List[string]]::new()
    $seenTypes = [System.Collections.Generic.List[string]]::new()
    $projectFailures = [System.Collections.Generic.List[string]]::new()
    $excludedAccounts = [System.Collections.Generic.List[string]]::new()
    $accountCandidates = 0
    $withoutFormaProjects = 0
    Set-Status 'Loading accessible Forma/ACC hubs from APS...'
    $response = Invoke-ApsGet "$($script:ApiRoot)/project/v1/hubs"
    $hubDataProperty = $response.PSObject.Properties['data']
    if ($null -eq $hubDataProperty) { throw 'The APS hubs response did not include a data collection.' }
    $hubData = @($hubDataProperty.Value)

    $regionalWarnings = Get-JsonMember (Get-JsonMember $response 'meta') 'warnings'
    foreach ($warning in $regionalWarnings) {
        if ($null -eq $warning) { continue }
        $code = Get-JsonMember $warning 'HttpStatusCode'
        $title = Get-JsonMember $warning 'Title'
        $detail = Get-JsonMember $warning 'Detail'
        $warnings.Add(("{0} {1} - {2}" -f $code,$title,$detail).Trim())
    }

    foreach ($hub in $hubData) {
        $id = [string](Get-JsonMember $hub 'id')
        $attributes = Get-JsonMember $hub 'attributes'
        $extension = Get-JsonMember $attributes 'extension'
        $hubType = [string](Get-JsonMember $extension 'type')
        if ($hubType -and -not $seenTypes.Contains($hubType)) { $seenTypes.Add($hubType) }
        # b. IDs identify account hubs; their projects distinguish Forma from BIM 360.
        if (-not $id.StartsWith('b.', [StringComparison]::OrdinalIgnoreCase)) { continue }
        $explicitFormaHub = $hubType -eq 'hubs:autodesk.acc:Account'
        if ($seen.ContainsKey($id)) { continue }
        $seen[$id] = $true
        $accountCandidates++

        $region = [string](Get-JsonMember $attributes 'region')
        if ([string]::IsNullOrWhiteSpace($region)) { $region = 'Unknown' }
        $hubName = [string](Get-JsonMember $attributes 'name')
        if ([string]::IsNullOrWhiteSpace($hubName)) { $hubName = $id }

        Set-Status "Checking Forma projects in account hub $accountCandidates`: $hubName..."
        try { $allProjects = @(Get-AllProjects $id) }
        catch {
            $projectFailures.Add("$hubName ($region): $($_.Exception.Message)")
            if (-not $explicitFormaHub) { continue }
            $allProjects = @()
        }
        $formaProjects = [System.Collections.Generic.List[object]]::new()
        $untypedProjects = [System.Collections.Generic.List[object]]::new()
        $bim360Projects = 0
        foreach ($project in $allProjects) {
            $projectAttributes = Get-JsonMember $project 'attributes'
            $projectExtension = Get-JsonMember $projectAttributes 'extension'
            $projectType = [string](Get-JsonMember (Get-JsonMember $projectExtension 'data') 'projectType')
            if ($projectType -eq 'ACC' -or ($explicitFormaHub -and -not $projectType)) {
                $formaProjects.Add($project)
            } elseif (-not $projectType) {
                $untypedProjects.Add($project)
            } elseif ($projectType -eq 'BIM360') {
                $bim360Projects++
            }
        }
        $regionName = $script:RegionNames[$region]
        if (-not $regionName) { $regionName = $region }
        $entry = [pscustomobject]@{
            Id = $id
            Name = $hubName
            Region = $region
            Display = "$hubName ($regionName)"
            Projects = $formaProjects.ToArray()
            UnverifiedProjects = $untypedProjects.ToArray()
        }
        if ($formaProjects.Count -gt 0 -or $explicitFormaHub) {
            $hubs.Add($entry)
        } elseif ($untypedProjects.Count -gt 0) {
            $entry.Display = "[Unverified account] $hubName ($regionName)"
            $unverifiedHubs.Add($entry)
        } else {
            $withoutFormaProjects++
            $excludedAccounts.Add("$hubName ($region) - $id; $bim360Projects BIM 360 project(s), no untyped or ACC projects")
        }
    }
    return [pscustomobject]@{
        Hubs = $hubs.ToArray()
        UnverifiedHubs = $unverifiedHubs.ToArray()
        Warnings = $warnings.ToArray()
        Types = $seenTypes.ToArray()
        Total = $hubData.Count
        AccountCandidates = $accountCandidates
        WithoutFormaProjects = $withoutFormaProjects
        ExcludedAccounts = $excludedAccounts.ToArray()
        ProjectFailures = $projectFailures.ToArray()
    }
}

function Get-PkceVerifier {
    $bytes = New-Object byte[] 48
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    return [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+','-').Replace('/','_')
}

function Get-PkceChallenge([string]$Verifier) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash([Text.Encoding]::ASCII.GetBytes($Verifier)) }
    finally { $sha.Dispose() }
    return [Convert]::ToBase64String($hash).TrimEnd('=').Replace('+','-').Replace('/','_')
}

function Start-ApsLogin([string]$ClientId) {
    $script:LoginStage = 'validating APS Client ID'
    if ([string]::IsNullOrWhiteSpace($ClientId)) { throw 'Enter your APS Client ID first.' }
    $listener = [System.Net.HttpListener]::new()
    try {
        $script:LoginStage = 'starting the local OAuth callback listener'
        $listener.Prefixes.Add($script:RedirectUri)
        $listener.Start()
    } catch {
        $listener.Close()
        throw "Could not start the local OAuth callback at $($script:RedirectUri). Check that the port is unused and that the callback is registered exactly in your APS app. Details: $($_.Exception.Message)"
    }
    $state = [guid]::NewGuid().ToString('N')
    $verifier = Get-PkceVerifier
    $challenge = Get-PkceChallenge $verifier
    $query = 'response_type=code&client_id={0}&redirect_uri={1}&scope={2}&state={3}&code_challenge={4}&code_challenge_method=S256' -f `
        (Encode-QueryValue $ClientId), (Encode-QueryValue $script:RedirectUri), (Encode-QueryValue 'data:read'), $state, $challenge
    $authUrl = "$($script:ApiRoot)/authentication/v2/authorize?$query"
    $script:LoginStage = 'waiting for Autodesk sign-in in the browser'
    Start-Process $authUrl
    try {
        $request = $null
        $queryValues = $null
        $lastRawUrl = $null
        while ($null -eq $request) {
            $pendingContext = $listener.GetContextAsync()
            if (-not $pendingContext.Wait(120000)) {
                throw "Timed out waiting for Autodesk's OAuth callback. Last request received: $lastRawUrl"
            }
            $context = $pendingContext.GetAwaiter().GetResult()
            $candidate = $context.Request
            $candidateQuery = $candidate.QueryString
            $lastRawUrl = $candidate.RawUrl
            if ($candidateQuery -and ($candidateQuery.Get('state') -or $candidateQuery.Get('code') -or $candidateQuery.Get('error'))) {
                $request = $candidate
                $queryValues = $candidateQuery
                break
            }

            $script:LoginStage = 'ignoring a callback request without OAuth parameters'
            $notice = '<html><body style="font-family:Segoe UI;text-align:center;margin-top:60px"><h2>No OAuth response in this request</h2><p>Return to the Autodesk sign-in tab and complete authorization. Keep Forma Hub File Search open.</p></body></html>'
            $noticeBytes = [Text.Encoding]::UTF8.GetBytes($notice)
            $context.Response.ContentType = 'text/html; charset=utf-8'
            $context.Response.ContentLength64 = $noticeBytes.Length
            $context.Response.OutputStream.Write($noticeBytes,0,$noticeBytes.Length)
            $context.Response.Close()
            $script:LoginStage = 'waiting for Autodesk sign-in in the browser'
        }
        $response = $context.Response
        $html = '<html><body style="font-family:Segoe UI;text-align:center;margin-top:60px"><h2>Autodesk sign-in received</h2><p>You can close this tab and return to Forma Hub File Search.</p></body></html>'
        $buffer = [Text.Encoding]::UTF8.GetBytes($html)
        $response.ContentType = 'text/html; charset=utf-8'
        $response.ContentLength64 = $buffer.Length
        $response.OutputStream.Write($buffer,0,$buffer.Length)
        $response.Close()
        $script:LoginStage = 'reading the OAuth callback'
        $returnedState = $queryValues.Get('state')
        if ($returnedState -cne $state) { throw 'OAuth state validation failed. Please sign in again.' }
        $oauthError = $queryValues.Get('error')
        if ($oauthError) { throw "Autodesk authorization failed: $oauthError $($queryValues.Get('error_description'))" }
        $code = $queryValues.Get('code')
        if ([string]::IsNullOrWhiteSpace($code)) { throw 'Autodesk did not return an authorization code.' }
        $body = @{
            grant_type = 'authorization_code'
            client_id = $ClientId
            code = $code
            redirect_uri = $script:RedirectUri
            code_verifier = $verifier
        }
        $script:LoginStage = 'exchanging the authorization code for a token'
        $tokenResponse = Invoke-RestMethod -Method Post -Uri "$($script:ApiRoot)/authentication/v2/token" -ContentType 'application/x-www-form-urlencoded' -Body $body
        $script:Token = $tokenResponse.access_token
        if (-not $script:Token) { throw 'The APS token response did not include an access token.' }
        $script:LoginStage = 'Autodesk sign-in complete'
    } finally { $listener.Stop(); $listener.Close() }
}

function Get-AllProjects([string]$HubId) {
    $all = [System.Collections.Generic.List[object]]::new()
    for ($page = 0; $page -lt 100; $page++) {
        $url = "$($script:ApiRoot)/project/v1/hubs/$(Encode-QueryValue $HubId)/projects?page%5Bnumber%5D=$page&page%5Blimit%5D=200"
        $resp = Invoke-ApsGet $url
        $dataProperty = $resp.PSObject.Properties['data']
        if ($null -eq $dataProperty) { throw "APS did not return a project data collection for hub $HubId." }
        $data = @($dataProperty.Value)
        foreach ($p in $data) { $all.Add($p) }
        $next = Get-JsonMember (Get-JsonMember $resp 'links') 'next'
        if (-not $next -or $data.Count -eq 0) { break }
        if ($page -eq 99) { throw "The project list for hub $HubId exceeds 100 pages; its Forma classification would be incomplete." }
    }
    return $all.ToArray()
}

function Get-TopFolders([string]$HubId, [string]$ProjectId) {
    $url = "$($script:ApiRoot)/project/v1/hubs/$(Encode-QueryValue $HubId)/projects/$(Encode-QueryValue $ProjectId)/topFolders?excludeDeleted=true"
    $resp = Invoke-ApsGet $url
    return $resp.data
}

function Get-NextApsUrl($Response, [string]$CurrentUrl) {
    $next = Get-JsonMember (Get-JsonMember $Response 'links') 'next'
    if ($null -eq $next) { return $null }
    if ($next -is [string]) { $href = $next }
    else { $href = [string](Get-JsonMember $next 'href') }
    if ([string]::IsNullOrWhiteSpace($href)) { return $null }
    $baseUrl = "$($script:ApiRoot)/"
    if ($href.StartsWith('?')) { $baseUrl = $CurrentUrl }
    $uri = [Uri]::new([Uri]$baseUrl, $href)
    if ($uri.Host -ne ([Uri]$script:ApiRoot).Host -or $uri.Scheme -ne 'https') {
        throw 'APS returned a pagination link outside the expected API host.'
    }
    return $uri.AbsoluteUri
}

function Get-ItemTip([string]$ProjectId, [string]$ItemId) {
    $url = "$($script:ApiRoot)/data/v1/projects/$(Encode-QueryValue $ProjectId)/items/$(Encode-QueryValue $ItemId)/tip"
    return Get-JsonMember (Invoke-ApsGet $url) 'data'
}

function Set-Status([string]$Text) {
    $statusLabel.Text = $Text
    $statusLabel.Refresh()
    [System.Windows.Forms.Application]::DoEvents()
}

# Main window
$form = New-Object System.Windows.Forms.Form
$form.Text = 'Forma Hub File Search'
$form.StartPosition = 'CenterScreen'
$form.Size = New-Object System.Drawing.Size(1060,780)
$form.MinimumSize = New-Object System.Drawing.Size(900,720)
$form.Font = New-Object System.Drawing.Font('Segoe UI',9)

$lblClient = New-Object System.Windows.Forms.Label
$lblClient.Text = 'APS Client ID:'; $lblClient.Location = New-Object Drawing.Point(16,18); $lblClient.AutoSize = $true
$form.Controls.Add($lblClient)
$txtClient = New-Object System.Windows.Forms.TextBox
$txtClient.Location = New-Object Drawing.Point(105,15); $txtClient.Size = New-Object Drawing.Size(300,25)
$form.Controls.Add($txtClient)
$btnLogin = New-Object System.Windows.Forms.Button
$btnLogin.Text = 'Sign in with Autodesk'; $btnLogin.Location = New-Object Drawing.Point(420,13); $btnLogin.Size = New-Object Drawing.Size(155,29)
$form.Controls.Add($btnLogin)
$loginLabel = New-Object System.Windows.Forms.Label
$loginLabel.Text = 'Not signed in'; $loginLabel.ForeColor = [Drawing.Color]::Firebrick; $loginLabel.Location = New-Object Drawing.Point(590,19); $loginLabel.AutoSize = $true
$form.Controls.Add($loginLabel)
$btnHubDetails = New-Object System.Windows.Forms.Button
$btnHubDetails.Text = 'Hub API details'; $btnHubDetails.Location = New-Object Drawing.Point(765,13); $btnHubDetails.Size = New-Object Drawing.Size(125,29); $btnHubDetails.Enabled = $false
$form.Controls.Add($btnHubDetails)
$chkUnverified = New-Object System.Windows.Forms.CheckBox
$chkUnverified.Text = 'Include unverified account hubs/projects (may include BIM 360)'; $chkUnverified.Location = New-Object Drawing.Point(16,55); $chkUnverified.Size = New-Object Drawing.Size(500,24); $chkUnverified.Enabled = $false
$form.Controls.Add($chkUnverified)

$lblHub = New-Object System.Windows.Forms.Label
$lblHub.Text = 'Forma hubs (select one or more):'; $lblHub.Location = New-Object Drawing.Point(16,93); $lblHub.AutoSize = $true
$form.Controls.Add($lblHub)
$hubList = New-Object System.Windows.Forms.CheckedListBox
$hubList.Location = New-Object Drawing.Point(16,115); $hubList.Size = New-Object Drawing.Size(1010,80); $hubList.Anchor = 'Top,Left,Right'; $hubList.CheckOnClick = $true; $hubList.DisplayMember = 'Display'
$form.Controls.Add($hubList)
$btnLoadProjects = New-Object System.Windows.Forms.Button
$btnLoadProjects.Text = 'Load projects'; $btnLoadProjects.Location = New-Object Drawing.Point(580,51); $btnLoadProjects.Size = New-Object Drawing.Size(115,29); $btnLoadProjects.Enabled = $false
$form.Controls.Add($btnLoadProjects)
$lblRegion = New-Object System.Windows.Forms.Label
$lblRegion.Text = 'Region:'; $lblRegion.Location = New-Object Drawing.Point(710,57); $lblRegion.AutoSize = $true
$form.Controls.Add($lblRegion)
$cmbRegion = New-Object System.Windows.Forms.ComboBox
$cmbRegion.Location = New-Object Drawing.Point(765,53); $cmbRegion.Size = New-Object Drawing.Size(260,26); $cmbRegion.DropDownStyle = 'DropDownList'; $cmbRegion.DisplayMember = 'Display'; $cmbRegion.Enabled = $false
$form.Controls.Add($cmbRegion)

function Update-HubChoices {
    if (-not $cmbRegion.SelectedItem) { return }
    $regionCode = $cmbRegion.SelectedItem.Code
    $hubPool = @($script:FormaHubs)
    if ($chkUnverified.Checked) { $hubPool += @($script:UnverifiedHubs) }
    if ($regionCode -eq 'ALL') { $availableHubs = $hubPool }
    else { $availableHubs = @($hubPool | Where-Object { $_.Region -eq $regionCode }) }

    $hubList.BeginUpdate()
    try {
        $hubList.Items.Clear()
        foreach ($hub in $availableHubs) {
            [void]$hubList.Items.Add($hub, $true)
        }
    } finally { $hubList.EndUpdate() }
    $btnLoadProjects.Enabled = $hubList.Items.Count -gt 0
    if ($hubList.Items.Count -eq 0) {
        Set-Status "No confirmed Forma hubs in $($cmbRegion.SelectedItem.Display). Check Hub API details or include unverified accounts."
    } else {
        Set-Status "$($hubList.Items.Count) hub(s) available. Select hubs, then load projects."
    }
}
$lblProjects = New-Object System.Windows.Forms.Label
$lblProjects.Text = 'Projects (select one or more):'; $lblProjects.Location = New-Object Drawing.Point(16,203); $lblProjects.AutoSize = $true
$form.Controls.Add($lblProjects)
$projectList = New-Object System.Windows.Forms.CheckedListBox
$projectList.Location = New-Object Drawing.Point(16,225); $projectList.Size = New-Object Drawing.Size(1010,100); $projectList.Anchor = 'Top,Left,Right'; $projectList.CheckOnClick = $true; $projectList.DisplayMember = 'Display'
$form.Controls.Add($projectList)
$cmbRegion.Add_SelectedIndexChanged({
    Update-HubChoices
    $projectList.Items.Clear()
    $btnSearch.Enabled = $false
    $script:Results.Clear()
    $grid.Rows.Clear()
    $btnCsv.Enabled = $false
})
$chkUnverified.Add_CheckedChanged({
    Update-HubChoices
    $projectList.Items.Clear()
    $btnSearch.Enabled = $false
    $script:Results.Clear()
    $grid.Rows.Clear()
    $btnCsv.Enabled = $false
})

$lblPattern = New-Object System.Windows.Forms.Label
$lblPattern.Text = 'Filename pattern:'; $lblPattern.Location = New-Object Drawing.Point(16,340); $lblPattern.AutoSize = $true
$form.Controls.Add($lblPattern)
$txtPattern = New-Object System.Windows.Forms.TextBox
$txtPattern.Location = New-Object Drawing.Point(125,337); $txtPattern.Size = New-Object Drawing.Size(310,25); $txtPattern.Text = '*'
$form.Controls.Add($txtPattern)
$hint = New-Object System.Windows.Forms.Label
$hint.Text = 'Use * for any characters and ? for one character (example: *plan*.pdf)'; $hint.Location = New-Object Drawing.Point(445,341); $hint.AutoSize = $true
$form.Controls.Add($hint)
$btnSearch = New-Object System.Windows.Forms.Button
$btnSearch.Text = 'Search selected projects'; $btnSearch.Location = New-Object Drawing.Point(16,371); $btnSearch.Size = New-Object Drawing.Size(190,32); $btnSearch.Enabled = $false
$form.Controls.Add($btnSearch)
$btnCsv = New-Object System.Windows.Forms.Button
$btnCsv.Text = 'Export results to CSV'; $btnCsv.Location = New-Object Drawing.Point(216,371); $btnCsv.Size = New-Object Drawing.Size(155,32); $btnCsv.Enabled = $false
$form.Controls.Add($btnCsv)
$statusLabel = New-Object System.Windows.Forms.Label
$statusLabel.Text = 'Enter your APS Client ID to begin.'; $statusLabel.Location = New-Object Drawing.Point(390,380); $statusLabel.AutoSize = $true
$form.Controls.Add($statusLabel)

$grid = New-Object System.Windows.Forms.DataGridView
$grid.Location = New-Object Drawing.Point(16,415); $grid.Size = New-Object Drawing.Size(1010,285); $grid.Anchor = 'Top,Bottom,Left,Right'
$grid.ReadOnly = $true; $grid.AllowUserToAddRows = $false; $grid.AllowUserToDeleteRows = $false; $grid.AutoSizeColumnsMode = 'Fill'; $grid.SelectionMode = 'FullRowSelect'; $grid.MultiSelect = $false
[void]$grid.Columns.Add('FileName','File name')
[void]$grid.Columns.Add('Project','Project')
[void]$grid.Columns.Add('Hub','Hub')
[void]$grid.Columns.Add('Region','Region')
[void]$grid.Columns.Add('Folder','Containing folder')
[void]$grid.Columns.Add('Version','Version')
[void]$grid.Columns.Add('Modified','Last modified')
[void]$grid.Columns.Add('Open','Open link')
$form.Controls.Add($grid)

$btnLogin.Add_Click({
    try {
        $script:LoginStage = 'opening Autodesk sign-in'
        $form.UseWaitCursor = $true; Set-Status 'Opening Autodesk sign-in...'
        Start-ApsLogin $txtClient.Text.Trim()
        $loginLabel.Text = 'Signed in'; $loginLabel.ForeColor = [Drawing.Color]::DarkGreen
        $script:LoginStage = 'loading accessible Forma hubs'
        $hubScan = Get-FormaHubs
        $script:LastHubScan = $hubScan
        $script:FormaHubs = @($hubScan.Hubs)
        $script:UnverifiedHubs = @($hubScan.UnverifiedHubs)
        $script:HubWarnings = @($hubScan.Warnings)
        $btnHubDetails.Enabled = $true
        $chkUnverified.Enabled = $script:UnverifiedHubs.Count -gt 0
        $chkUnverified.Checked = $false

        $cmbRegion.Items.Clear()
        [void]$cmbRegion.Items.Add([pscustomobject]@{ Code='ALL'; Display='All regions' })
        foreach ($regionCode in $script:SupportedRegions) {
            $regionName = $script:RegionNames[$regionCode]
            [void]$cmbRegion.Items.Add([pscustomobject]@{ Code=$regionCode; Display="$regionName ($regionCode)" })
        }
        $allHubRegions = @($script:FormaHubs) + @($script:UnverifiedHubs)
        foreach ($regionCode in @($allHubRegions | ForEach-Object { $_.Region } | Sort-Object -Unique)) {
            if ($regionCode -and $regionCode -notin $script:SupportedRegions) {
                [void]$cmbRegion.Items.Add([pscustomobject]@{ Code=$regionCode; Display=$regionCode })
            }
        }
        $cmbRegion.Enabled = $true
        $cmbRegion.SelectedIndex = 0
        $btnLoadProjects.Enabled = $hubList.Items.Count -gt 0
        if ($script:FormaHubs.Count -gt 0) {
            Set-Status "Found $($script:FormaHubs.Count) confirmed Forma hub(s) and $($script:UnverifiedHubs.Count) unverified account hub(s)."
        } else {
            $message = "APS returned $($hubScan.Total) hub(s), including $($hubScan.AccountCandidates) account candidate(s), but no Forma hub could be confirmed. $($script:UnverifiedHubs.Count) account hub(s) have projects without platform metadata. $($hubScan.WithoutFormaProjects) account candidate(s) had no visible ACC or untyped projects.`r`n`r`nIf you recognize an unverified hub as Forma, enable 'Include unverified account hubs/projects'. Otherwise check that a hub administrator in each external hub added this Client ID in Custom Integrations, Data Management is enabled for the app, and your signed-in user can see files in that hub's projects."
            if ($hubScan.Types.Count -gt 0) { $message += "`r`n`r`nHub types returned: $($hubScan.Types -join ', ')" }
            if ($hubScan.ProjectFailures.Count -gt 0) { $message += "`r`n`r`nProject lookup failures:`r`n$($hubScan.ProjectFailures -join "`r`n")" }
            if ($script:HubWarnings.Count -gt 0) { $message += "`r`n`r`nAPS regional warnings:`r`n$($script:HubWarnings -join "`r`n")" }
            [System.Windows.Forms.MessageBox]::Show($message,'No Forma hubs found','OK','Information') | Out-Null
            Set-Status 'No Forma hubs confirmed. Inspect Hub API details and unverified account hubs.'
        }
    } catch {
        $details = "Stage: $($script:LoginStage)`r`n`r`n$($_.Exception.ToString())"
        if ($_.InvocationInfo -and $_.InvocationInfo.PositionMessage) { $details += "`r`n`r`nLocation:`r`n$($_.InvocationInfo.PositionMessage)" }
        if ($_.ScriptStackTrace) { $details += "`r`n`r`nPowerShell stack:`r`n$($_.ScriptStackTrace)" }
        [System.Windows.Forms.MessageBox]::Show($details,'Sign-in or hub load failed','OK','Error') | Out-Null
        Set-Status 'Sign-in failed.'
    }
    finally { $form.UseWaitCursor = $false }
})

$btnHubDetails.Add_Click({
    if ($null -eq $script:LastHubScan) { return }
    $details = "APS returned $($script:LastHubScan.Total) total hub(s), including $($script:LastHubScan.AccountCandidates) account candidate(s). Confirmed Forma hubs: $($script:FormaHubs.Count). Unverified account hubs: $($script:UnverifiedHubs.Count). Accounts without visible ACC or untyped projects: $($script:LastHubScan.WithoutFormaProjects)."
    $details += "`r`n`r`nA hub qualifies when it has the ACC hub extension or an accessible project with projectType ACC."
    if ($script:LastHubScan.Types.Count -gt 0) {
        $details += "`r`n`r`nHub types: $($script:LastHubScan.Types -join ', ')"
    }
    if ($script:FormaHubs.Count -gt 0) {
        $hubLines = @($script:FormaHubs | ForEach-Object { "$($_.Name) [$($_.Region)] - $($_.Id)" })
        $details += "`r`n`r`nForma/ACC hubs returned:`r`n$($hubLines -join "`r`n")"
    }
    if ($script:UnverifiedHubs.Count -gt 0) {
        $hubLines = @($script:UnverifiedHubs | ForEach-Object {
            $count = @($_.UnverifiedProjects).Count
            '{0} [{1}] - {2}: {3} untyped project(s)' -f $_.Name,$_.Region,$_.Id,$count
        })
        $details += "`r`n`r`nAccount hubs with untyped projects (may be BIM 360):`r`n$($hubLines -join "`r`n")"
    }
    if ($script:LastHubScan.ExcludedAccounts.Count -gt 0) {
        $details += "`r`n`r`nOther account hubs returned by APS:`r`n$($script:LastHubScan.ExcludedAccounts -join "`r`n")"
    }
    if ($script:LastHubScan.ProjectFailures.Count -gt 0) {
        $details += "`r`n`r`nProject lookup failures (these account hubs could not be classified unless their hub extension identified ACC):`r`n$($script:LastHubScan.ProjectFailures -join "`r`n")"
    }
    if ($script:HubWarnings.Count -gt 0) {
        $details += "`r`n`r`nAPS regional warnings:`r`n$($script:HubWarnings -join "`r`n")"
    }
    $details += "`r`n`r`nAPS does not restrict these calls to hub owners. A hub missing entirely from this response requires a hub administrator there to enable this Client ID in Custom Integrations, plus Docs > Files visibility for the signed-in user."
    [System.Windows.Forms.MessageBox]::Show($details,'APS hub discovery details','OK','Information') | Out-Null
})

$btnLoadProjects.Add_Click({
    if (-not $script:Token) { return }
    $hubsToLoad = @($hubList.CheckedItems)
    if ($hubsToLoad.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show('Check at least one hub first.','No hubs selected','OK','Information') | Out-Null
        return
    }
    try {
        $form.UseWaitCursor = $true; $projectList.Items.Clear(); $script:Results.Clear(); $grid.Rows.Clear(); $btnCsv.Enabled = $false; Set-Status 'Listing Forma projects...'
        $loadedProjects = [System.Collections.Generic.List[object]]::new()
        foreach ($hub in $hubsToLoad) {
            $hubProjects = @($hub.Projects)
            if ($chkUnverified.Checked) { $hubProjects += @($hub.UnverifiedProjects) }
            foreach ($p in $hubProjects) {
                $attributes = Get-JsonMember $p 'attributes'
                $name = [string](Get-JsonMember $attributes 'name')
                $projectId = [string](Get-JsonMember $p 'id')
                if (-not $name) { $name = $projectId }
                $projectDisplay = "$name - $($hub.Name) ($($hub.Region))"
                if ($p -in $hub.UnverifiedProjects) { $projectDisplay = "[Unverified] $projectDisplay" }
                $loadedProjects.Add([pscustomobject]@{
                    Id = $projectId
                    Name = $name
                    Display = $projectDisplay
                    HubId = $hub.Id
                    HubName = $hub.Name
                    Region = $hub.Region
                })
            }
        }
        $script:Projects = $loadedProjects.ToArray()
        foreach ($project in $script:Projects) {
            [void]$projectList.Items.Add($project, $true)
        }
        $btnSearch.Enabled = $script:Projects.Count -gt 0
        if ($script:Projects.Count -gt 0) {
            Set-Status "Loaded $($script:Projects.Count) project(s) from $($hubsToLoad.Count) selected hub(s)."
        } else {
            Set-Status 'No projects with accessible files in the selected hubs. Open Hub API details for lookup failures.'
        }
    } catch { [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,'Project load failed','OK','Error') | Out-Null; Set-Status 'Could not load projects.' }
    finally { $form.UseWaitCursor = $false }
})

$btnSearch.Add_Click({
    if (-not $script:Token) { return }
    $selected = @($projectList.CheckedItems)
    if ($selected.Count -eq 0) { [System.Windows.Forms.MessageBox]::Show('Select at least one project.','No projects selected','OK','Information') | Out-Null; return }
    $pattern = $txtPattern.Text.Trim(); if (-not $pattern) { $pattern = '*' }
    $script:Results.Clear(); $grid.Rows.Clear(); $btnCsv.Enabled = $false
    $btnSearch.Enabled = $false; $btnLoadProjects.Enabled = $false; $btnLogin.Enabled = $false; $cmbRegion.Enabled = $false; $chkUnverified.Enabled = $false; $hubList.Enabled = $false; $projectList.Enabled = $false; $txtPattern.Enabled = $false
    try {
        $form.UseWaitCursor = $true
        $searchErrors = [System.Collections.Generic.List[string]]::new()
        $foldersVisited = 0
        $projectIndex = 0
        foreach ($project in $selected) {
            $projectIndex++
            Set-Status "Project $projectIndex of $($selected.Count): $($project.Display) - finding accessible folders..."
            try { $folders = @(Get-TopFolders $project.HubId $project.Id) }
            catch {
                $searchErrors.Add("$($project.Display): cannot list accessible folders: $($_.Exception.Message)")
                continue
            }
            $queue = [System.Collections.Generic.Queue[object]]::new()
            foreach ($folder in $folders) {
                $folderAttributes = Get-JsonMember $folder 'attributes'
                if ((Get-JsonMember $folderAttributes 'hidden') -eq $true) { continue }
                $folderId = [string](Get-JsonMember $folder 'id')
                if (-not $folderId) {
                    $searchErrors.Add("$($project.Display): a top folder has no ID")
                    continue
                }
                $folderName = [string](Get-JsonMember $folderAttributes 'displayName')
                if (-not $folderName) { $folderName = [string](Get-JsonMember $folderAttributes 'name') }
                if (-not $folderName) { $folderName = $folderId }
                $queue.Enqueue([pscustomobject]@{ Id=$folderId; Path=$folderName })
            }
            $seenFolders = @{}
            while ($queue.Count -gt 0) {
                $node = $queue.Dequeue()
                if ($seenFolders.ContainsKey($node.Id)) { continue }
                $seenFolders[$node.Id] = $true
                $foldersVisited++
                Set-Status "Project $projectIndex of $($selected.Count): $($project.Name) / $($node.Path) ($foldersVisited folders)..."
                $url = "$($script:ApiRoot)/data/v1/projects/$(Encode-QueryValue $project.Id)/folders/$(Encode-QueryValue $node.Id)/contents?page%5Bnumber%5D=0&page%5Blimit%5D=200"
                $seenPages = @{}
                while ($url) {
                    if ($seenPages.ContainsKey($url)) {
                        $searchErrors.Add("$($project.Display) / $($node.Path): APS repeated a contents page")
                        break
                    }
                    $seenPages[$url] = $true
                    try { $resp = Invoke-ApsGet $url }
                    catch {
                        $searchErrors.Add("$($project.Display) / $($node.Path): $($_.Exception.Message)")
                        break
                    }
                    if ($null -eq $resp.PSObject.Properties['data']) {
                        $searchErrors.Add("$($project.Display) / $($node.Path): APS omitted the contents data collection")
                        break
                    }
                    $tips = @{}
                    foreach ($tip in (Get-JsonMember $resp 'included')) {
                        $tipId = [string](Get-JsonMember $tip 'id')
                        if ($tipId) { $tips[$tipId] = $tip }
                    }
                    foreach ($entry in (Get-JsonMember $resp 'data')) {
                        $entryType = [string](Get-JsonMember $entry 'type')
                        $entryAttributes = Get-JsonMember $entry 'attributes'
                        if ((Get-JsonMember $entryAttributes 'hidden') -eq $true) { continue }
                        if ($entryType -eq 'folders') {
                            $childId = [string](Get-JsonMember $entry 'id')
                            if (-not $childId) {
                                $searchErrors.Add("$($project.Display) / $($node.Path): a child folder has no ID")
                                continue
                            }
                            $childName = [string](Get-JsonMember $entryAttributes 'displayName')
                            if (-not $childName) { $childName = [string](Get-JsonMember $entryAttributes 'name') }
                            if (-not $childName) { $childName = $childId }
                            $queue.Enqueue([pscustomobject]@{ Id=$childId; Path="$($node.Path)/$childName" })
                            continue
                        }
                        if ($entryType -ne 'items') { continue }
                        $itemId = [string](Get-JsonMember $entry 'id')
                        $tipData = Get-JsonMember (Get-JsonMember (Get-JsonMember $entry 'relationships') 'tip') 'data'
                        $tipId = [string](Get-JsonMember $tipData 'id')
                        $tip = $null
                        if ($tipId -and $tips.ContainsKey($tipId)) { $tip = $tips[$tipId] }
                        elseif ($itemId) {
                            try { $tip = Get-ItemTip $project.Id $itemId }
                            catch {
                                $searchErrors.Add("$($project.Display) / $($node.Path): could not read file $itemId`: $($_.Exception.Message)")
                                continue
                            }
                        }
                        if ($null -eq $tip) {
                            $searchErrors.Add("$($project.Display) / $($node.Path): file $itemId has no latest version")
                            continue
                        }
                        $attributes = Get-JsonMember $tip 'attributes'
                        $name = [string](Get-JsonMember $attributes 'name')
                        if (-not $name) { $name = [string](Get-JsonMember $entryAttributes 'displayName') }
                        if (-not $name -or -not ($name -like $pattern)) { continue }
                        $version = Get-JsonMember $attributes 'versionNumber'
                        $modified = Get-JsonMember $attributes 'lastModifiedTime'
                        $link = Get-JsonMember (Get-JsonMember (Get-JsonMember $tip 'links') 'webView') 'href'
                        if (-not $link) { $link = Get-JsonMember (Get-JsonMember (Get-JsonMember $entry 'links') 'webView') 'href' }
                        $record = [pscustomobject]@{ FileName=$name; Project=$project.Name; Hub=$project.HubName; Region=$project.Region; Folder=$node.Path; Version=$version; Modified=$modified; Link=$link }
                        $script:Results.Add($record)
                        [void]$grid.Rows.Add($name,$project.Name,$project.HubName,$project.Region,$node.Path,$version,$modified,$link)
                    }
                    try { $url = Get-NextApsUrl $resp $url }
                    catch {
                        $searchErrors.Add("$($project.Display) / $($node.Path): $($_.Exception.Message)")
                        break
                    }
                }
            }
        }
        $btnCsv.Enabled = $script:Results.Count -gt 0
        if ($searchErrors.Count -gt 0) {
            Set-Status "Partial search: $($script:Results.Count) file(s), $($searchErrors.Count) folder or file error(s)."
            $shownErrors = @($searchErrors | Select-Object -First 25)
            $message = "$($searchErrors.Count) path(s) could not be searched fully:`r`n`r`n$($shownErrors -join "`r`n")"
            if ($searchErrors.Count -gt 25) { $message += "`r`n... and $($searchErrors.Count - 25) more." }
            [System.Windows.Forms.MessageBox]::Show($message,'Partial search results','OK','Warning') | Out-Null
        } else {
            Set-Status "Search complete: $($script:Results.Count) matching file(s) across $foldersVisited folder(s)."
        }
    } catch {
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,'Search failed','OK','Error') | Out-Null
        Set-Status 'Search stopped. Check access and try again.'
    } finally { $btnSearch.Enabled = $projectList.Items.Count -gt 0; $btnLoadProjects.Enabled = $hubList.Items.Count -gt 0; $btnLogin.Enabled = $true; $cmbRegion.Enabled = $true; $chkUnverified.Enabled = $script:UnverifiedHubs.Count -gt 0; $hubList.Enabled = $true; $projectList.Enabled = $true; $txtPattern.Enabled = $true; $form.UseWaitCursor = $false }
})

$btnCsv.Add_Click({
    if ($script:Results.Count -eq 0) { return }
    $dialog = New-Object System.Windows.Forms.SaveFileDialog
    $dialog.Filter = 'CSV file (*.csv)|*.csv'; $dialog.FileName = 'Forma-file-search.csv'
    if ($dialog.ShowDialog() -eq 'OK') {
        $script:Results | Export-Csv -LiteralPath $dialog.FileName -NoTypeInformation -Encoding UTF8
        Set-Status "Exported $($script:Results.Count) result(s)."
    }
})

$grid.Add_CellDoubleClick({
    param($sender,$e)
    if ($e.RowIndex -ge 0) {
        $link = [string]$grid.Rows[$e.RowIndex].Cells['Open'].Value
        if ($link -match '^https://') { Start-Process $link }
    }
})

[void]$form.ShowDialog()
