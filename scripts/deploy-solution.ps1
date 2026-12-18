<#
.SYNOPSIS
Packs the unpacked Power Platform solution in ./solution and deploys it to a target Dataverse environment
using config/deployment-settings.json and the active Azure CLI session.
#>
param(
    [string]$EnvironmentUrl = "https://org20dff27c.crm8.dynamics.com",
    [string]$SolutionFolder = (Join-Path $PSScriptRoot "..\solution"),
    [string]$SettingsFile = (Join-Path $PSScriptRoot "..\config\deployment-settings.json"),
    [switch]$SkipStage
)

$ErrorActionPreference = "Stop"
$EnvironmentUrl = $EnvironmentUrl.TrimEnd('/')

$resolvedSolution = (Resolve-Path $SolutionFolder).Path
$resolvedSettings = (Resolve-Path $SettingsFile).Path

Write-Host "Packing solution from: $resolvedSolution"
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$tempZip = Join-Path $env:TEMP ("TravelPolicyQnAAssistant_" + [Guid]::NewGuid().ToString("N") + ".zip")
try {
    $zip = [System.IO.Compression.ZipFile]::Open($tempZip, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $files = Get-ChildItem -Path $resolvedSolution -File -Recurse
        foreach ($f in $files) {
            $relPath = $f.FullName.Substring($resolvedSolution.Length).TrimStart('\', '/') -replace '\\', '/'
            [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $f.FullName, $relPath) | Out-Null
        }
    } finally {
        $zip.Dispose()
    }

    $zipBytes = [System.IO.File]::ReadAllBytes($tempZip)
    $zipBase64 = [Convert]::ToBase64String($zipBytes)
    Write-Host "Packed zip size: $($zipBytes.Length) bytes"

    $settings = Get-Content -Path $resolvedSettings -Raw | ConvertFrom-Json
    $componentParameters = @()
    foreach ($cr in $settings.ConnectionReferences) {
        $componentParameters += @{
            "@odata.type"                    = "Microsoft.Dynamics.CRM.connectionreference"
            "connectionreferencelogicalname" = $cr.LogicalName
            "connectorid"                    = $cr.ConnectorId
            "connectionid"                   = $cr.ConnectionId
        }
    }

    Write-Host "Acquiring Dataverse access token for $EnvironmentUrl ..."
    $token = az account get-access-token --resource $EnvironmentUrl --query accessToken -o tsv
    if (-not $token) {
        throw "Failed to acquire access token. Run 'az login' first."
    }

    $headers = @{
        "Authorization"    = "Bearer $token"
        "Content-Type"     = "application/json; charset=utf-8"
        "OData-MaxVersion" = "4.0"
        "OData-Version"    = "4.0"
        "Accept"           = "application/json"
    }

    $who = Invoke-RestMethod -Uri "$EnvironmentUrl/api/data/v9.2/WhoAmI" -Headers $headers -Method Get
    Write-Host "Connected as UserId: $($who.UserId)"

    if (-not $SkipStage) {
        Write-Host "Running StageSolution dependency check..."
        $stageBody = @{ CustomizationFile = $zipBase64 } | ConvertTo-Json -Depth 4 -Compress
        $stageRes = Invoke-RestMethod -Uri "$EnvironmentUrl/api/data/v9.2/StageSolution" -Headers $headers -Method Post -Body $stageBody
        $missing = $stageRes.StageSolutionResults.MissingDependencies
        if ($missing -and $missing.Count -gt 0) {
            Write-Warning "Missing dependencies detected:"
            $missing | ConvertTo-Json -Depth 5 | Write-Warning
            throw "StageSolution reported $($missing.Count) missing dependency item(s)."
        }
        Write-Host "StageSolution succeeded: 0 missing dependencies (StageSolutionUploadId=$($stageRes.StageSolutionResults.StageSolutionUploadId))."
    }

    Write-Host "Starting ImportSolutionAsync..."
    $importObj = [ordered]@{
        CustomizationFile                = $zipBase64
        OverwriteUnmanagedCustomizations = $true
        PublishWorkflows                 = $true
    }
    if ($componentParameters.Count -gt 0) {
        $importObj["ComponentParameters"] = $componentParameters
    }
    $importBody = $importObj | ConvertTo-Json -Depth 6 -Compress
    $importRes = Invoke-RestMethod -Uri "$EnvironmentUrl/api/data/v9.2/ImportSolutionAsync" -Headers $headers -Method Post -Body $importBody
    $asyncOpId = $importRes.AsyncOperationId
    $importJobKey = $importRes.ImportJobKey
    Write-Host "Import started: AsyncOperationId=$asyncOpId | ImportJobKey=$importJobKey"

    $maxAttempts = 60
    $terminal = $null
    for ($i = 1; $i -le $maxAttempts; $i++) {
        Start-Sleep -Seconds 5
        $op = Invoke-RestMethod -Uri "$EnvironmentUrl/api/data/v9.2/asyncoperations($asyncOpId)?`$select=statecode,statuscode,message,friendlymessage" -Headers $headers -Method Get
        Write-Host "  [$i/$maxAttempts] statecode=$($op.statecode) statuscode=$($op.statuscode)"
        if ($op.statecode -eq 3) {
            $terminal = $op
            break
        }
    }

    if (-not $terminal) {
        throw "Timed out polling AsyncOperationId=$asyncOpId"
    }
    if ($terminal.statuscode -ne 30) {
        throw "Import failed (statuscode=$($terminal.statuscode)): $($terminal.friendlymessage) $($terminal.message)"
    }

    Write-Host "Import succeeded! Checking ImportJob ($importJobKey)..."
    $job = Invoke-RestMethod -Uri "$EnvironmentUrl/api/data/v9.2/importjobs($importJobKey)?`$select=solutionname,completedon,progress,data" -Headers $headers -Method Get
    Write-Host "ImportJob completedon=$($job.completedon) progress=$($job.progress)%"

    if ($job.data) {
        [xml]$jobXml = $job.data
        $failures = $jobXml.SelectNodes("//*[@result='failure']")
        $warnings = $jobXml.SelectNodes("//*[@result='warning']")
        $successes = $jobXml.SelectNodes("//*[@result='success']")
        Write-Host "Component results -> success=$($successes.Count) warning=$($warnings.Count) failure=$($failures.Count)"
        if ($failures.Count -gt 0) {
            foreach ($fail in $failures) {
                Write-Warning "Failure node: $($fail.OuterXml)"
            }
            throw "Solution import completed with $($failures.Count) component failure(s)."
        }
    }

    Write-Host "Verifying solution record in Dataverse..."
    $sol = (Invoke-RestMethod -Uri "$EnvironmentUrl/api/data/v9.2/solutions?`$filter=uniquename eq 'TravelPolicyQnAAssistant'&`$select=solutionid,uniquename,friendlyname,version,ismanaged,modifiedon" -Headers $headers -Method Get).value
    $sol | Format-Table -AutoSize
} finally {
    if (Test-Path $tempZip) {
        Remove-Item $tempZip -Force -ErrorAction SilentlyContinue
    }
}
