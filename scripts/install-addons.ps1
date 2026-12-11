<#
  Installs the cluster add-ons in the order they depend on each other. Safe to re-run (helm upgrade --install).

    1. External Secrets      CRDs + controller (the shop chart's ExternalSecrets need the CRDs)
    2. AWS LB Controller     builds the ALB from the Ingress
    3. ExternalDNS           writes shop.omverma.trade into Cloudflare (waits for its token Secret)
    4. Reloader              restarts pods when their Secrets change
    5. Deployer RBAC         lets the GitHub Actions deploy job run helm upgrade (k8s/github-actions-deployer.yaml)

    .\scripts\install-addons.ps1

  Run after: terraform apply, aws eks update-kubeconfig, and scripts/set-secrets.ps1.
#>

# Stop at the first error.
$ErrorActionPreference = 'Stop'
# The repo folder (one level up from scripts/).
$root = Split-Path $PSScriptRoot -Parent
# The folder with each add-on's settings file.
$addons = Join-Path $root 'helm/addons'

# Run a command-line program and stop the script if it failed (programs report failure via exit code).
function Invoke-Native([string]$what, [scriptblock]$cmd) {
    & $cmd
    if ($LASTEXITCODE -ne 0) { throw "$what failed (exit $LASTEXITCODE)" }
}

# Read the cluster name and VPC ID from Terraform's outputs (run inside the terraform folder).
Push-Location (Join-Path $root 'terraform')
try {
    $cluster = terraform output -raw cluster_name
    $vpc = terraform output -raw vpc_id
}
# Go back to the folder we started in.
finally { Pop-Location }
Write-Host "Cluster $cluster, VPC $vpc" -ForegroundColor Cyan

# Register the four chart repositories (where Helm downloads the add-on charts from).
Invoke-Native 'helm repo add' {
    helm repo add external-secrets https://charts.external-secrets.io --force-update
    helm repo add eks https://aws.github.io/eks-charts --force-update
    helm repo add external-dns https://kubernetes-sigs.github.io/external-dns/ --force-update
    helm repo add stakater https://stakater.github.io/stakater-charts --force-update
}
# Refresh the chart lists. Only these four: other repos on the machine (e.g. an old istio one) must not break the install.
Invoke-Native 'helm repo update' { helm repo update external-secrets eks external-dns stakater }

# 1. External Secrets Operator, pinned to version 2.15.0, in its own namespace. --wait = until its pods are ready.
Write-Host "`n== 1/5 External Secrets" -ForegroundColor Cyan
Invoke-Native 'external-secrets' {
    helm upgrade --install external-secrets external-secrets/external-secrets --version 2.15.0 `
        -n external-secrets --create-namespace -f "$addons/external-secrets.yaml" --wait
}

# 2. AWS Load Balancer Controller in kube-system. It needs the cluster name and VPC ID.
Write-Host "`n== 2/5 AWS Load Balancer Controller" -ForegroundColor Cyan
Invoke-Native 'aws-load-balancer-controller' {
    helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller --version 3.7.1 `
        -n kube-system -f "$addons/aws-load-balancer-controller.yaml" `
        --set clusterName=$cluster --set vpcId=$vpc --wait
}

# 3. ExternalDNS for Cloudflare.
Write-Host "`n== 3/5 ExternalDNS (pod waits until the shop chart syncs its Cloudflare token)" -ForegroundColor Cyan
Invoke-Native 'external-dns' {
    # No --wait: its Secret only appears after `helm install shop` creates the ExternalSecret.
    helm upgrade --install external-dns external-dns/external-dns --version 1.24.0 `
        -n external-dns --create-namespace -f "$addons/external-dns.yaml"
}

# 4. Reloader (default settings are fine, so no values file).
Write-Host "`n== 4/5 Reloader" -ForegroundColor Cyan
Invoke-Native 'reloader' {
    helm upgrade --install reloader stakater/reloader --version 2.2.21 -n reloader --create-namespace --wait
}

# 5. Kubernetes permissions for the GitHub Actions deploy job (group from terraform/eks.tf → ClusterRole edit).
Write-Host "`n== 5/5 GitHub Actions deployer permissions" -ForegroundColor Cyan
Invoke-Native 'github-actions-deployer' { kubectl apply -f (Join-Path $root 'k8s/github-actions-deployer.yaml') }

# Show everything Helm has installed, in all namespaces.
Write-Host "`nAdd-ons installed:" -ForegroundColor Green
helm list -A
