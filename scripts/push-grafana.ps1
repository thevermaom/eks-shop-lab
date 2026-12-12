<#
  Puts the 2 dashboards and the 3 alert rules into Grafana Cloud. Safe to re-run after editing them.

    $env:GRAFANA_SA_TOKEN = "glsa_..."    # Grafana -> Administration -> Service accounts -> Add (role Admin) -> Add token
    .\scripts\push-grafana.ps1

  Alerts go to the Slack contact point "shop-cart" (Grafana -> Alerting -> Contact points).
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
    try {
        Invoke-RestMethod -Uri "$grafana$path" -Method $method -Headers ($auth + $extraHeaders) `
            -ContentType 'application/json' -Body ([Text.Encoding]::UTF8.GetBytes($json))
    }
    catch {
        # PowerShell hides Grafana's answer; read it so the error says WHY (e.g. missing permission).
        $answer = if ($_.Exception.Response) { (New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())).ReadToEnd() } else { '' }
        throw "Grafana refused $method $path : $($_.Exception.Message) $answer"
    }
}

# 0. Check it is the right kind of token.
if ($env:GRAFANA_SA_TOKEN -notlike 'glsa_*') { throw 'This needs a SERVICE ACCOUNT token (starts with glsa_), not the glc_ token Alloy uses.' }

# 1. Folder "Shop lab": create it only if it isn't there yet.
$folders = Invoke-RestMethod -Uri "$grafana/api/folders" -Headers $auth | ForEach-Object { $_ }
if ($folders | Where-Object { $_.uid -eq 'shop-lab' }) { Write-Host 'Folder Shop lab already exists' }
else { Send-Grafana POST '/api/folders' '{"uid":"shop-lab","title":"Shop lab"}' | Out-Null; Write-Host 'Created folder Shop lab' }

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
$rules = (Get-Content (Join-Path $folder 'alerts.json') -Raw -Encoding UTF8).Replace('__PROM_UID__', $prom.uid).Replace('__FOLDER_UID__', 'shop-lab').Replace('__CONTACT_POINT__', 'shop-cart')

# Upload the whole rule group (creates it the first time, replaces it after).
# X-Disable-Provenance: true = the rules stay editable in the Grafana UI.
Send-Grafana PUT '/api/v1/provisioning/folder/shop-lab/rule-groups/shop-lab' $rules @{ 'X-Disable-Provenance' = 'true' } | Out-Null
Write-Host "Alert rules -> $grafana/alerting/list" -ForegroundColor Green

# 4. The Slack message template "shop" (plain-words alerts, monitoring/slack-message.tmpl).
# (read as plain text: Get-Content would add hidden properties that ConvertTo-Json also sends)
$template = [IO.File]::ReadAllText((Join-Path $folder 'slack-message.tmpl'))
Send-Grafana PUT '/api/v1/provisioning/templates/shop' (@{ template = $template } | ConvertTo-Json) @{ 'X-Disable-Provenance' = 'true' } | Out-Null
Write-Host 'Slack message template "shop" uploaded.' -ForegroundColor Green
Write-Host 'Once only: Alerting -> Contact points -> shop-cart -> Edit -> Optional Slack settings:'
Write-Host '   Title     = {{ template "shop.title" . }}'
Write-Host '   Text Body = {{ template "shop.text" . }}'
Write-Host '   Disable resolved message = ON'
