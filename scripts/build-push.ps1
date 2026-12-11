<#
  Builds the images with the GitHub Actions workflow (.github/workflows/build-images.yml) and waits for it.
  A push to main that changes services/ or db/ already starts the build by itself; this script is for
  building on demand and getting the tag back.

    .\scripts\build-push.ps1

  Needs: gh CLI logged in, local main pushed to GitHub.
  Prints the helm command for the image tag (= first 7 characters of the commit SHA on main).
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent

git -C $root fetch origin main --quiet
$local = git -C $root rev-parse main
$remote = git -C $root rev-parse origin/main
if ($local -ne $remote) { Write-Warning "Local main ($($local.Substring(0,7))) differs from origin/main ($($remote.Substring(0,7))). The build uses origin/main: git push first if you want your local commits built." }
$tag = $remote.Substring(0, 7)

Write-Host "Starting workflow build-images on main (tag $tag)" -ForegroundColor Cyan
gh workflow run build-images.yml --ref main
if ($LASTEXITCODE -ne 0) { throw 'gh workflow run failed' }

# The new run takes a few seconds to appear
$runId = $null
for ($i = 0; $i -lt 12 -and -not $runId; $i++) {
    Start-Sleep 5
    $runId = gh run list --workflow build-images.yml --branch main --event workflow_dispatch --limit 1 --json databaseId,headSha `
        --jq ".[] | select(.headSha == `"$remote`") | .databaseId"
}
if (-not $runId) { throw 'Could not find the workflow run: check the Actions tab' }

gh run watch $runId --exit-status
if ($LASTEXITCODE -ne 0) { throw "Build failed: gh run view $runId --log-failed" }

Write-Host "`nImages shop-lab/cart:$tag and shop-lab/order:$tag are in ECR." -ForegroundColor Green
Write-Host "Deploy this version:" -ForegroundColor Green
Write-Host "  helm upgrade --install shop helm/shop -n shop --create-namespace -f helm/shop/values-aws.yaml --set image.tag=$tag"
