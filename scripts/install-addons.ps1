<#
  Installs the cluster add-ons in the order they depend on each other. Safe to re-run (helm upgrade --install).

    1. External Secrets      CRDs + controller (the shop chart's ExternalSecrets need the CRDs)
    2. AWS LB Controller     builds the ALB from the Ingress
    3. ExternalDNS           writes shop.omverma.trade into Cloudflare (waits for its token Secret)
    4. Reloader              restarts pods when their Secrets change

    .\scripts\install-addons.ps1

  Run after: terraform apply, aws eks update-kubeconfig, and scripts/set-secrets.ps1.
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$addons = Join-Path $root 'helm/addons'

function Invoke-Native([string]$what, [scriptblock]$cmd) {
    & $cmd
    if ($LASTEXITCODE -ne 0) { throw "$what failed (exit $LASTEXITCODE)" }
}

Push-Location (Join-Path $root 'terraform')
try {
    $cluster = terraform output -raw cluster_name
    $vpc = terraform output -raw vpc_id
}
finally { Pop-Location }
Write-Host "Cluster $cluster, VPC $vpc" -ForegroundColor Cyan

Invoke-Native 'helm repo add' {
    helm repo add external-secrets https://charts.external-secrets.io --force-update
    helm repo add eks https://aws.github.io/eks-charts --force-update
    helm repo add external-dns https://kubernetes-sigs.github.io/external-dns/ --force-update
    helm repo add stakater https://stakater.github.io/stakater-charts --force-update
}
# Only these four: other repos on the machine (e.g. an old istio one) must not break the install
Invoke-Native 'helm repo update' { helm repo update external-secrets eks external-dns stakater }

Write-Host "`n== 1/4 External Secrets" -ForegroundColor Cyan
Invoke-Native 'external-secrets' {
    helm upgrade --install external-secrets external-secrets/external-secrets --version 2.15.0 `
        -n external-secrets --create-namespace -f "$addons/external-secrets.yaml" --wait
}

Write-Host "`n== 2/4 AWS Load Balancer Controller" -ForegroundColor Cyan
Invoke-Native 'aws-load-balancer-controller' {
    helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller --version 3.7.1 `
        -n kube-system -f "$addons/aws-load-balancer-controller.yaml" `
        --set clusterName=$cluster --set vpcId=$vpc --wait
}

Write-Host "`n== 3/4 ExternalDNS (pod waits until the shop chart syncs its Cloudflare token)" -ForegroundColor Cyan
Invoke-Native 'external-dns' {
    # no --wait: its Secret only appears after `helm install shop` creates the ExternalSecret
    helm upgrade --install external-dns external-dns/external-dns --version 1.24.0 `
        -n external-dns --create-namespace -f "$addons/external-dns.yaml"
}

Write-Host "`n== 4/4 Reloader" -ForegroundColor Cyan
Invoke-Native 'reloader' {
    helm upgrade --install reloader stakater/reloader --version 2.2.21 -n reloader --create-namespace --wait
}

Write-Host "`nAdd-ons installed:" -ForegroundColor Green
helm list -A
