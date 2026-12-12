# Shop lab: Cart and Order services on AWS EKS

Two Flask services on EKS behind one HTTPS ALB at **https://shop.omverma.trade**, backed by Redis, RDS,
SQS, SNS and S3. Secrets live in AWS Secrets Manager and reach pods through External Secrets; pods get
AWS permissions through EKS Pod Identity. No credentials in this repo.

> **Payments are simulated in this deployment.** Razorpay would not issue Test Mode API keys without
> business KYC (a business PAN), so the order service runs with `paymentMode: mock`: a built-in
> gateway stands in for Razorpay Checkout. Everything around it is the real flow: the order is
> created PENDING in RDS, the simulated payment is signed exactly as Razorpay signs one
> (HMAC-SHA256 of `order_id|payment_id` with a key secret held in Secrets Manager), `/verify` checks
> that signature (and refuses a tampered one) before setting PAID and publishing to SQS. The real
> Razorpay integration is in the code: with test keys, run `set-secrets.ps1 -Only razorpay` and
> deploy with `--set paymentMode=""`.

Interactive walkthrough of every request flow: [docs/workflow.html](docs/workflow.html).

```
Cloudflare DNS shop.omverma.trade
        │ CNAME (written by ExternalDNS)
        ▼
ALB (public subnets, HTTPS with ACM *.omverma.trade, HTTP→HTTPS redirect)
  ├─ /api/cart ─→ cart pods ×2 ──┬─→ Redis (cart:<user>, TTL 60 s)       database subnets,
  │                              ├─→ RDS PostgreSQL (source of truth)     no internet route
  │                              └─→ http://order-service.shop.svc.cluster.local/order
  └─ /order ────→ order pods ×2 ─┬─→ RDS (orders: PENDING → PAID)
                                 ├─→ payment gateway (simulated; Razorpay API with test keys)
                                 ├─→ S3 private bucket (order documents)
                                 └─→ SQS order-events ─→ order-worker ─→ SNS ─→ email
                                          └─ after 3 failures → DLQ
```

## Repo layout

| Path | What |
|---|---|
| `terraform/` | VPC, EKS, RDS, Redis, SQS/SNS, S3, ECR, IAM (Pod Identity), Secrets Manager. State in S3 `omverma-tfstate` |
| `services/cart/` | Cart Service (Flask): cache-aside over RDS, checkout calls Order |
| `services/order/` | Order Service (Flask) + `worker.py` (SQS → SNS), Razorpay checkout page |
| `services/common/` | Logging, Postgres pool, schema bootstrap, `/metrics` page, shared by both images |
| `db/schema.sql` | Tables `cart_items`, `orders` (applied automatically at start-up) |
| `helm/shop/` | The app chart: Deployments, ClusterIP Services, Ingress, ExternalSecrets, PDBs |
| `helm/addons/` | Values for External Secrets, AWS Load Balancer Controller, ExternalDNS |
| `monitoring/` | Alloy settings, 2 Grafana dashboards, alert rules (Grafana Cloud) |
| `.github/workflows/build-images.yml` | CI/CD: on every push to main, builds both images, pushes them to ECR, then `helm upgrade`s the cluster to the new tag (GitHub OIDC, no stored keys) |
| `scripts/` | `local-test`, `set-secrets`, `install-addons`, `push-grafana`, `build-push`, `demo` |
| `docs/demo-logs/` | Output of the demo run |

## What each Kubernetes piece does here

| Piece | Role in this lab |
|---|---|
| **Cluster** | EKS control plane run by AWS (API server, scheduler, etcd). `shop-lab`, Kubernetes 1.37 |
| **Nodes** | 2 × t3.medium EC2 in private subnets; the kubelet runs pods, the VPC CNI gives each pod a VPC IP |
| **Pods** | One running container each: cart ×2, order ×2, order-worker ×1. Disposable, no state inside |
| **Deployment** | Keeps the replica count, replaces deleted pods, rolls out new image tags with zero downtime |
| **Service (ClusterIP)** | Stable virtual IP and DNS name inside the cluster: `cart-service`, `order-service` |
| **Ingress** | Routing rules; the AWS Load Balancer Controller turns them into the ALB |

## Prerequisites

- AWS CLI v2 (logged in), Terraform ≥ 1.6, kubectl, Helm 3, GitHub CLI (`gh`). **No Docker needed**: images are built by GitHub Actions
- Optional: Razorpay **Test Mode** key id + secret. Without them the simulated gateway is used (see the note at the top)
- Cloudflare API token with **Edit zone DNS** on `omverma.trade`
- An email inbox for order notifications

## Optional: test locally (needs Docker, free)

Skip this on a small laptop: the real test runs on EKS and images are built by GitHub Actions.

```powershell
cd A:\Resume\application
docker compose up -d --build        # Postgres, Redis, cart (:8001), order (:8002)
.\scripts\local-test.ps1            # cache hit/miss, checkout, bad + good signature → PAID
start http://localhost:8001/api/cart
docker compose down -v
```

Locally Razorpay runs "offline" (API not called) unless you put real test keys in a `.env` file
(see `docker-compose.yml`). SQS, SNS and S3 are skipped locally and tested on EKS.

## Deploy to AWS

Running cost is about **$7–8 per day** (EKS $2.40, nodes $2.15, NAT $1.20, ALB $0.60, RDS and Redis
$0.45 each). Destroy the same day.

### 1. Infrastructure (Terraform, ~20 min)

| File | Creates |
|---|---|
| `vpc.tf` | VPC 10.20.0.0/16 over 2 AZs: public (ALB, NAT), private (nodes), database (no internet route); S3 gateway endpoint |
| `eks.tf` | EKS 1.37, 2 × t3.medium, add-ons vpc-cni, coredns, kube-proxy, pod identity agent |
| `data.tf` | RDS PostgreSQL 17 (password managed by RDS in Secrets Manager), Redis 7.1 with TLS; both only reachable from the node security group |
| `messaging.tf` | SQS + DLQ, SNS + email subscription, private S3 bucket, ECR repos, lookup of the existing ACM certificate |
| `iam.tf` | Pod Identity roles: order, order-worker, external-secrets, aws-load-balancer-controller |
| `secrets.tf` | Empty secrets `shop/razorpay`, `shop/cloudflare`, `shop/grafana-cloud` |
| `github.tf` | IAM role `shop-lab-github-actions`: only `main` of `thevermaom/eks-shop-lab` may assume it (GitHub OIDC), only to push to the two ECR repos |

```powershell
cd A:\Resume\application\terraform
Copy-Item terraform.tfvars.example terraform.tfvars   # put your email in it
terraform init
terraform plan -out tfplan      # read it: everything new, nothing destroyed
terraform apply tfplan
aws eks update-kubeconfig --region ap-south-1 --name shop-lab
kubectl get nodes               # 2 x Ready
```

Then click **Confirm subscription** in the email from AWS Notifications.

### 2. Secret values (into Secrets Manager, never into Git)

```powershell
cd A:\Resume\application
.\scripts\set-secrets.ps1 -MockRazorpay   # generated signing secret for the simulated gateway + prompts for the Cloudflare token and Grafana Cloud
# with real Razorpay test keys instead:  .\scripts\set-secrets.ps1   (prompts for key id, secret, token and Grafana Cloud)
```

### 3. Cluster add-ons

```powershell
.\scripts\install-addons.ps1    # External Secrets, LB Controller, ExternalDNS, Reloader
```

ExternalDNS shows `CreateContainerConfigError` until step 5 creates its token Secret. That's expected.

### 4. Images (GitHub Actions, ~3 min)

```
git push → .github/workflows/build-images.yml → OIDC → role shop-lab-github-actions → ECR shop-lab/{cart,order}:<sha7>
                                                                                    → helm upgrade shop (after step 5)
```

One-time: tell the workflow which role to assume (a repo *variable*, not a secret: an ARN is not a credential).

```powershell
gh variable set AWS_ROLE_ARN --repo thevermaom/eks-shop-lab --body (terraform -chdir=terraform output -raw github_actions_role_arn)
```

Every push to `main` that changes `services/` or `db/` builds both images, tagged with the first 7
characters of the commit SHA. To build on demand and wait for it:

```powershell
.\scripts\build-push.ps1        # runs the workflow, follows it, prints the helm command for the tag
```

Re-running a commit that is already in ECR skips the build (ECR tags are immutable). Logs: the
repo's Actions tab, or `gh run view --log-failed`.

### 5. The app

All chart settings, including the AWS endpoints and ARNs Terraform made, are in one committed file:
[`helm/shop/values.yaml`](helm/shop/values.yaml). It has no secrets. After a fresh `terraform apply`,
copy the new values from `terraform output` into its `aws:` block (each line names its output) and push.

First install, once, from your laptop (cluster admin):

```powershell
helm upgrade --install shop helm/shop -n shop --create-namespace --set image.tag=<sha7>
```

After that, every push to `main` that changes `services/` or `db/` deploys itself. The workflow runs:

```bash
helm upgrade shop helm/shop -n shop --set image.tag=<sha7> --wait --timeout 5m --rollback-on-failure
```

Both read the same `values.yaml`; only the image tag (7-character commit SHA, already in ECR) is passed
on the command line. CI can't do the first install: its Kubernetes role (`edit`) can't create the
namespace or the cluster-wide `ClusterSecretStore`. If new pods aren't Ready within 5 minutes, Helm
rolls back to the previous revision.

Checks:

```powershell
kubectl get externalsecret -A               # 3 x SecretSynced (4 after step 6)
kubectl get pods -n shop                    # cart 2, order 2, order-worker 1, all Running
kubectl get ingress -n shop                 # ADDRESS = shop-lab-....elb.amazonaws.com
kubectl logs -n external-dns deploy/external-dns | Select-String shop   # CNAME created
curl.exe -s https://shop.omverma.trade/api/cart/u1
```

### 6. Monitoring: Grafana Cloud (logs, metrics, dashboards, Slack alerts)

Everything is stored and drawn in the existing Grafana Cloud stack **orangeelephant1089.grafana.net**.
The cluster only runs **Alloy**, one small pod per node:

```
 every node: Alloy pod                                              Grafana Cloud
   all container log files (/var/log/pods)  ───────────────────────→  Loki        ─┐
   cart + order  GET :8000/metrics  (every 30 s)  ─┐                                ├─→ 2 dashboards
   kubelet: node + pod CPU/memory   (every 60 s)  ─┴──────────────→  Prometheus  ─┘    3 alerts ─→ Slack
```

The whole setup is 6 files:

| File | What |
|---|---|
| [`monitoring/alloy-values.yaml`](monitoring/alloy-values.yaml) | Alloy: what to collect and where to send it, plus the ExternalSecret that brings the Grafana Cloud login from Secrets Manager |
| [`monitoring/dashboard-app.json`](monitoring/dashboard-app.json) | Application dashboard |
| [`monitoring/dashboard-infra.json`](monitoring/dashboard-infra.json) | Infrastructure dashboard |
| [`monitoring/alerts.json`](monitoring/alerts.json) | 3 alert rules (in plain words) |
| [`monitoring/slack-message.tmpl`](monitoring/slack-message.tmpl) | How alerts look in Slack: What happened / What to do |
| [`scripts/push-grafana.ps1`](scripts/push-grafana.ps1) | Uploads the dashboards, alerts and Slack template to Grafana Cloud |

The numbers come from the apps themselves: `services/common/shop_common.py` adds the `/metrics` page (not
reachable through the ALB), `services/order/app.py` counts orders, payments and revenue,
`services/cart/app.py` counts active users.

Install (after step 5; run `terraform apply` once more first if the secret `shop/grafana-cloud` doesn't exist yet):

```powershell
.\scripts\set-secrets.ps1 -Only grafana       # Grafana Cloud push URLs, user ids, token (metrics:write + logs:write)
helm repo add grafana https://grafana.github.io/helm-charts
helm upgrade --install alloy grafana/alloy --version 1.16.1 -n monitoring --create-namespace -f monitoring/alloy-values.yaml
$env:GRAFANA_SA_TOKEN = "glsa_..."            # Grafana service account token (role Admin), NOT the Alloy token
.\scripts\push-grafana.ps1                    # folder "Shop lab": both dashboards + the alert rules
```

Open the dashboards (sign in to the Grafana Cloud stack first):

- [Application dashboard](https://orangeelephant1089.grafana.net/d/shop-app/shop-lab-application)
- [Infrastructure dashboard](https://orangeelephant1089.grafana.net/d/shop-infra/shop-lab-infrastructure)

**Application dashboard**: orders today, payments succeeded today (**green**), payments failed today
(**red**), success rate, revenue today, active users (last 15 min); payments over time (green/red bars),
orders over time, requests per second, 5xx %; logs: payment events, errors, all shop logs with a search box.

**Infrastructure dashboard**: CPU and memory of each node and each pod, memory as % of each container's
limit; logs: errors from every pod, all logs with a search box.

| Metric | Where it's counted | Meaning |
|---|---|---|
| `shop_orders_total` | order | +1 per order created |
| `shop_payments_total{result="success"\|"failed"}` | order | +1 per payment attempt; failed = declined card, bad signature, wrong order, gateway error |
| `shop_revenue_rupees_total` | order | + the amount of every successful payment |
| `shop_active_users` | cart (Redis sorted set `shop:active_users`) | users who used their cart in the last 15 minutes |
| `shop_http_requests_total{service,status}` | cart, order | +1 per HTTP answer (health checks not counted) |

**Slack channel `#shop-cart`** gets two kinds of messages, written for people who aren't technical:

1. **One message per payment**, sent by the order service the moment it happens (`tell_slack` in
   `services/order/app.py`, webhook from Secrets Manager `shop/slack`):
   - ✅ **Payment received** (green): order number, amount, customer.
   - ❌ **Payment failed** (red): order number, amount, customer, and why in plain words (card declined,
     payment could not be verified, payment service unreachable).
2. **Grafana alerts** when something is wrong for a while (contact point `shop-cart`, words from
   `monitoring/alerts.json`, layout from `monitoring/slack-message.tmpl`):
   `🔴 Problem: ...` with *What happened* / *What to do* and a link to the chart. No "back to normal"
   message is sent (contact point setting *Disable resolved message*).

| Alert | Fires when |
|---|---|
| Many payments are failing | more than 2 failed payments in 10 minutes |
| Customers are seeing errors | more than 5 % of visits to cart or order end in a server error (5xx) for 5 minutes |
| Part of the shop is running out of memory | a container uses more than 90 % of its memory limit for 5 minutes |

Set up once: `.\scripts\set-secrets.ps1 -Only slack` (the channel's webhook URL), and in Grafana:
Alerting → Contact points → `shop-cart` → Edit → Optional Slack settings → Title
`{{ template "shop.title" . }}`, Text Body `{{ template "shop.text" . }}`, and tick **Disable resolved message**.

Try it: on an order's pay page press **Pay**: Slack shows ✅ Payment received. Press **Simulate a declined
card** three times: three ❌ messages, then `🔴 Problem: Many payments are failing` 1–3 minutes later.

## Demo

```powershell
.\scripts\demo.ps1               # all four scenes; logs go to docs/demo-logs/
.\scripts\demo.ps1 -AutoPay      # scene 2 pays through the API instead of the browser
```

| Scene | Shows | Recorded run |
|---|---|---|
| 1 | Add an item; `source: redis`; delete the key; `source: rds`; next read cached again | [1-cache.log](docs/demo-logs/1-cache.log) |
| 2 | Checkout → a tampered payment is refused → simulated payment with a valid signature → the same order ID in RDS, order logs, worker logs (SQS → SNS) and the email | [2-checkout-trace.log](docs/demo-logs/2-checkout-trace.log) |
| 3 | Upload a document to private S3, fetch it by order ID with a presigned URL; unsigned access is 403 | [3-document.log](docs/demo-logs/3-document.log) |
| 4 | Delete a cart pod while calling the service every second; the Deployment replaces it | [4-self-heal.log](docs/demo-logs/4-self-heal.log) |

The recorded run (order 7) passed scenes 1–3 as expected. In scene 4, 39 of 40 requests returned 200: one request
timed out in the seconds after the pod was deleted, while the ALB was still sending it traffic.

## How a request reaches a pod

1. The browser resolves `shop.omverma.trade`: a Cloudflare CNAME (made by ExternalDNS) to the ALB's DNS name.
2. HTTPS to the ALB; TLS ends there with the ACM certificate. HTTP gets a 301 to HTTPS.
3. The ALB listener rule matches the path: `/api/cart*` → cart target group, `/order*` → order target group.
4. With `target-type: ip` the target groups hold **pod IPs** directly (the controller keeps them in sync
   with the Service endpoints), so the ALB sends the request straight to a ready pod.
5. Cart → Order is internal: CoreDNS resolves `order-service.shop.svc.cluster.local` to the ClusterIP,
   and kube-proxy forwards to one of the order pods.

## Troubleshooting: where to look

Work from the outside in: DNS → ALB → Service/pods → the AWS service the pod calls.

| Symptom | First command | Usual cause |
|---|---|---|
| Name does not resolve | `Resolve-DnsName shop.omverma.trade -Server 1.1.1.1`; `kubectl logs -n external-dns deploy/external-dns` | Token Secret missing, token lacks DNS edit, Ingress has no ADDRESS yet |
| Ingress has no ADDRESS | `kubectl describe ingress -n shop shop`; `kubectl logs -n kube-system deploy/aws-load-balancer-controller` | Controller IAM (Pod Identity association), certificate ARN wrong |
| ALB 503 | `kubectl get endpoints -n shop`; target health in the EC2 console | No ready pods: readiness `/readyz` failing |
| ALB 502 | `kubectl describe pod -n shop <pod>` | Pod restarting, wrong container port |
| Pod `CreateContainerConfigError` | `kubectl get externalsecret -n shop` | Secret not synced yet |
| ExternalSecret `SecretSyncedError` | `kubectl describe externalsecret -n shop <name>` | AccessDenied (ESO role), wrong secret name, value not set (`set-secrets.ps1`) |
| `/readyz` fails on DB or Redis | `kubectl logs -n shop deploy/cart` | Security group, `DB_SSLMODE`, Redis TLS (`rediss://`) |
| AccessDenied to S3/SQS/SNS | `aws eks list-pod-identity-associations --cluster-name shop-lab` | Deployment uses the wrong service account |
| Payment verify 400 | `kubectl logs -n shop -l app=order \| Select-String verify` | Key secret doesn't match the key id |
| No email | worker logs; `aws sqs get-queue-attributes` on the DLQ | Subscription not confirmed, messages in the DLQ |
| Grafana panels say "No data" | `kubectl logs -n monitoring ds/alloy -c alloy \| Select-String 'level=error'`; `kubectl port-forward -n monitoring ds/alloy 12345` | Secret `grafana-cloud` not synced (`kubectl get externalsecret -n monitoring`), wrong push URL/user, token lacks metrics:write/logs:write; app panels: new image not deployed yet |
| Alert fires but Slack is silent | Grafana → Alerting → Contact points → `shop-cart` → Test | Webhook revoked; rule's contact point changed in the UI |

## Clean up

Order matters: the ALB and DNS record belong to Kubernetes controllers, so remove the app first.

```powershell
helm uninstall alloy -n monitoring           # Grafana Cloud keeps the data and dashboards
helm uninstall shop -n shop
kubectl get ingress -A                       # wait until empty (ALB deleted, DNS record removed)
helm uninstall external-dns -n external-dns
helm uninstall reloader -n reloader
helm uninstall aws-load-balancer-controller -n kube-system
helm uninstall external-secrets -n external-secrets
cd terraform; terraform destroy              # bucket and ECR images are emptied automatically
aws elbv2 describe-load-balancers --query "LoadBalancers[?contains(LoadBalancerName,'shop')]"   # → []
```
