<#
  Puts the 2 dashboards and the 3 alert rules into Grafana Cloud. Safe to re-run after editing them.

    $env:GRAFANA_SA_TOKEN = "glsa_..."    # Grafana -> Administration -> Service accounts -> Add (role Admin) -> Add token
    .\scripts\push-grafana.ps1

  Alerts go to the Slack contact point that already exists: slack-pdf-alerts.
#>

# Stop at the first error.
$ErrorActionPreference = 'Stop'
# Your Grafana Cloud address.
$grafana = 'https://orangeelephant1089.grafana.net'
# The repo's monitoring folder (one level up from scripts/).
$folder = Join-Path (Split-Path $PSScriptRoot -Parent) 'monitoring'
# Refuse to start without the token.
if (-not $env:GRAFANA_SA_TOKEN) { throw 'Set $env:GRAFANA_SA_TOKEN first (see the top of this file).' }
# Every API call sends the token in this header.
$auth = @{ Authorization = "Bearer $env:GRAFANA_SA_TOKEN" }

# Helper: call the Grafana API with a JSON body (sent as UTF-8 so the rupee sign survives).
function Send-Grafana($method, $path, $json, $extraHeaders = @{}) {
    Invoke-RestMethod -Uri "$grafana$path" -Method $method -Headers ($auth + $extraHeaders) `
        -ContentType 'application/json' -Body ([Text.Encoding]::UTF8.GetBytes($json))
}

# 1. Folder "Shop lab": create it once (an error here just means it exists already).
try { Send-Grafana POST '/api/folders' '{"uid":"shop-lab","title":"Shop lab"}' | Out-Null; Write-Host 'Created folder Shop lab' }
catch { Write-Host 'Folder Shop lab already exists' }

# 2. Dashboards: wrap each file in {"dashboard": ..., "folderUid": ..., "overwrite": true} and upload it.
foreach ($file in 'dashboard-app.json', 'dashboard-infra.json') {
    $dashboard = Get-Content (Join-Path $folder $file) -Raw -Encoding UTF8
    $result = Send-Grafana POST '/api/dashboards/db' ('{"dashboard":' + $dashboard + ',"folderUid":"shop-lab","overwrite":true}')
    Write-Host "Dashboard $file -> $grafana$($result.url)" -ForegroundColor Green
}

# 3. The alert rules need the id (uid) of the Prometheus data source: find the one named grafanacloud-...-prom.
$sources = Invoke-RestMethod -Uri "$grafana/api/datasources" -Headers $auth
$prom = $sources | ForEach-Object { $_ } | Where-Object { $_.name -match '^grafanacloud-.+-prom$' -and $_.name -notmatch 'usage' } | Select-Object -First 1
Write-Host "Prometheus data source: $($prom.name)"

# Fill the placeholders in alerts.json: data source id, folder, Slack contact point.
$rules = (Get-Content (Join-Path $folder 'alerts.json') -Raw -Encoding UTF8).Replace('__PROM_UID__', $prom.uid).Replace('__FOLDER_UID__', 'shop-lab').Replace('__CONTACT_POINT__', 'slack-pdf-alerts')

# Upload the whole rule group (creates it the first time, replaces it after).
# X-Disable-Provenance: true = the rules stay editable in the Grafana UI.
Send-Grafana PUT '/api/v1/provisioning/folder/shop-lab/rule-groups/shop-lab' $rules @{ 'X-Disable-Provenance' = 'true' } | Out-Null
Write-Host "Alert rules -> $grafana/alerting/list" -ForegroundColor Green
