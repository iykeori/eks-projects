# Project 4: a Laravel app on Amazon EKS

Runs the Nest app as two pods on Kubernetes, across two Availability Zones, behind an HTTPS Network Load Balancer. One script builds everything and one script removes it. Pods read the database password from AWS Secrets Manager with their own IAM role, so no password is stored in the code. Nest is a ready-made online shop with many sellers: a Laravel script built on the Botble CMS. It is the sample app here, and the work in this project is the cloud setup around it.

**In plain words:** a website runs in two identical copies on Kubernetes. If one copy stops, Kubernetes starts another. The database password stays in a locked store, and only this app may read it.

**Status:** deployed and confirmed working on 11 December 2026, then destroyed to stop the cost. The real output is in [How it went live](#how-it-went-live). Some files changed after that run: see [What was changed after the run](#what-was-changed-after-the-run).

## Architecture

```mermaid
flowchart LR
  user([Visitor]) -->|HTTPS 443| nlb[Network Load Balancer<br/>public subnets]
  r53[Route 53<br/>www CNAME] -.-> nlb
  nlb --> p1[Pod, AZ 1]
  nlb --> p2[Pod, AZ 2]
  p1 & p2 -->|MySQL over TLS| rds[(RDS MySQL<br/>private data subnets)]
  sm[Secrets Manager] -->|password, read with IRSA| p1 & p2
  ecr[ECR image, ARM64] --> p1 & p2
  fly[Flyway EC2<br/>runs once] -->|loads the schema| rds
```

Terraform is split into two layers with separate state, because the Kubernetes provider needs a cluster that already exists:

| Layer | Builds |
|---|---|
| `infra/` | VPC, NAT gateway, RDS, Flyway server, certificate, EKS cluster, 2 × `t4g.medium` ARM64 nodes (the group allows 1 to 3), OIDC provider, pod IAM role |
| `app/` | Secrets Store CSI driver (Helm chart 3.2.0), namespace, service account, Deployment, Service, DNS record |

### How a pod gets the password

1. The pod runs as the service account `nest-eks-service-account`.
2. The Secrets Store CSI driver swaps that account's token for temporary AWS credentials (IRSA).
3. The IAM role trusts only that service account, and can read only the secret `dev-secrets`.
4. The password is synced to the Kubernetes Secret `nest-db`, and the container reads it as `DB_PASSWORD`.

## Words used here

| Word | Meaning |
|---|---|
| Terraform | A tool that builds cloud resources from code files. `apply` builds, `destroy` removes |
| Terraform state | The file where Terraform remembers what it built. It is kept in an S3 bucket, and a DynamoDB table stops two runs at once |
| EKS | Amazon's managed Kubernetes, the system that runs and restarts containers |
| Image, ECR | An image is the app packed with everything it needs. ECR is where AWS stores images |
| Pod, node | A pod is one running copy of the app. A node is a server that pods run on |
| IRSA | Gives a pod its own AWS role, so no AWS keys are needed |
| Flyway | A tool that runs SQL files in order. Here it creates the database tables once, from a small temporary server |
| ARM64, x86 | Two processor types. An image built for one doesn't run on the other |

## Before you start

- Terraform 1.5 or newer (this project ran on 1.5.7), AWS CLI v2, `kubectl` (1.34 was used), and an AWS CLI profile
- An SSH key on your GitHub account. Terraform downloads the shared modules from [terraform_module_git](https://github.com/iykeori/terraform_module_git) over SSH. Test it with `ssh -T git@github.com`
- A public Route 53 hosted zone for your domain
- The AWS resources in [One-time setup](#one-time-setup)
- The secret `dev-secrets` in Secrets Manager, with `username`, `password`, `dbname` and `personal_access_token` (a GitHub token that can read your app repo). Use only letters and numbers in the password, because the build and migration scripts paste it into commands
- An **ARM64** image tagged `nest:latest` in ECR. An x86 image fails with `exec format error`. The database address is written into the image when it is built, so read [First time in a new account](#first-time-in-a-new-account)
- The SQL script `V1__nest.sql` in an S3 bucket
- Docker with `buildx`, and `jq`, to build the image
- **Your own app package.** The Nest app is in a private repo, so bring a PHP/Laravel app that meets these rules:

| Item | Requirement |
|---|---|
| GitHub repo | Contains `<app>.zip` at its root, tracked with Git LFS |
| The zip | Unpacks to a folder named `<app>/` holding `index.php`, an `.htaccess` that sends requests to `public/`, a `.env` file and the PHP dependencies (`vendor/`) |
| `.env` | Has an `APP_KEY`, and the keys `APP_NAME`, `APP_URL`, `APP_DEBUG`, `DB_HOST`, `DB_DATABASE`, `DB_USERNAME`, `DB_PASSWORD`. The build fills in the values |
| `config/database.php` | Reads `MYSQL_ATTR_SSL_CA` (Laravel's default file does) |

> **Run one Nest project at a time.** Projects 4, 5, 6 and 7 use the same resource names and the same `www` address, so destroy one before you build another.

> **Cost:** the EKS control plane, nodes, NAT gateway, load balancer and RDS are billed by the hour. Destroy the stack when you finish testing.

## One-time setup

Skip any part you already have. If you have no AWS CLI profile yet, create one with `aws configure --profile <your-profile>`. Then get the code and set your profile:

```bash
git clone https://github.com/iykeori/eks-projects.git
cd eks-projects
export AWS_PROFILE=<your-profile> AWS_REGION=us-east-1 AWS_PAGER=""
aws sts get-caller-identity      # shows your account if the profile works
```

**1. Create the state bucket and lock table:**

```bash
aws s3api create-bucket --bucket <your-state-bucket>
aws s3api put-bucket-versioning --bucket <your-state-bucket> \
  --versioning-configuration Status=Enabled
aws dynamodb create-table --table-name terraform-state-lock \
  --attribute-definitions AttributeName=LockID,AttributeType=S \
  --key-schema AttributeName=LockID,KeyType=HASH \
  --billing-mode PAY_PER_REQUEST
```

**2. Store the secrets.** Create a file named `dev-secrets.json` **outside this folder**:

```json
{
  "username": "admin",
  "password": "<letters and numbers only, 16 or more>",
  "dbname": "applicationdb",
  "personal_access_token": "<GitHub token that can read your app repo>"
}
```

```bash
aws secretsmanager create-secret --name dev-secrets --secret-string file://<path>/dev-secrets.json
rm <path>/dev-secrets.json
```

**3. Upload your files:**

```bash
aws s3api create-bucket --bucket <your-files-bucket>
aws s3 cp V1__nest.sql s3://<your-files-bucket>/V1__nest.sql
```

## Change these values

| File | Change |
|---|---|
| `infra/backend.tf` | State bucket, lock table, profile |
| `app/backend.tf` | The same values, in **both** blocks. The second one reads the `infra/` state |
| `infra/providers.tf`, `app/providers.tf` | AWS profile. In `app/providers.tf` it is also in `eks_token_args` |
| `infra/main.tf` | `domain_name`, `alternative_names`, `sql_script_s3_uri` |
| `app/main.tf` | The domain in the two DNS blocks. The image address needs no change, because the account ID is looked up |
| `app/outputs.tf` | Website address |
| `docker/build-push-image.sh` | The settings at the top: domain, GitHub user, app repo and zip name |
| `deploy.sh`, `destroy.sh` | `AWS_PROFILE` in both. In `deploy.sh`, also `SITE` and the hosted zone name |

The region is `us-east-1` throughout. To use another one, also change `amazon_linux_ami_id` in `infra/main.tf`, because images belong to one region.

## Deploy

```bash
./deploy.sh      # type "deploy" once to confirm
```

The script:

1. Checks the AWS profile, secret, image and hosted zone before anything is created
2. Applies `infra/` (46 resources; the cluster alone takes about 10 minutes)
3. Stops unless the cluster is `ACTIVE` and every node is `Ready`
4. Applies `app/` (7 resources)
5. Waits until `https://www.<domain>` returns 200

`curl` can return `000` for about 3 minutes while the new load balancer and DNS start up.

To see each stage, run the same steps by hand:

```bash
terraform -chdir=infra init
terraform -chdir=infra apply     # 46 to add, about 20 minutes
aws eks update-kubeconfig --name dev-nest-eks-cluster --region us-east-1
kubectl get nodes                # wait for 2 nodes, Ready
terraform -chdir=app init
terraform -chdir=app apply       # 7 to add, about 3 minutes
```

### First time in a new account

`deploy.sh` stops if the image is missing, but the image needs the address of a database that doesn't exist yet. The first time only, build the infrastructure before the image:

```bash
terraform -chdir=infra init
terraform -chdir=infra apply                # 46 to add

./docker/build-push-image.sh "$(terraform -chdir=infra output -raw rds_address)"

./deploy.sh
```

`deploy.sh` finds the infrastructure already there and goes on to the app.

Build on a computer with an ARM64 chip, such as an Apple silicon Mac. If you don't have one, use a small ARM64 (`t4g`) EC2 server with Docker, `git` and `jq`. Give its role permission to push to ECR and read `dev-secrets`, copy the `docker/` folder to it, and terminate it afterwards.

## Check that it works

```bash
kubectl get nodes -L kubernetes.io/arch          # 2 nodes, Ready, arm64
kubectl get pods -n nest-eks-namespace -o wide   # 2 pods, one per node
kubectl get secret nest-db -n nest-eks-namespace
curl -I https://www.<domain>                     # HTTP 200
```

**See it heal itself.** Delete a pod and watch Kubernetes replace it:

```bash
kubectl delete -n nest-eks-namespace $(kubectl get pods -n nest-eks-namespace -o name | head -1)
kubectl get pods -n nest-eks-namespace -w
```

## How it went live

These are the steps followed, with the real output from the terminal. `...` marks trimmed lines, and `<hidden>` replaces account details.

**1. Built the network, database and cluster** (the `infra/` layer).

```text
$ terraform -chdir=infra apply
aws_eks_node_group.this: Creation complete after 1m58s [id=dev-nest-eks-cluster:dev-nest-eks-cluster-nodes]

Apply complete! Resources: 46 added, 0 changed, 0 destroyed.
```

**2. Checked that both nodes had joined.** They are ARM64, which matches the image.

```text
$ kubectl get nodes -L kubernetes.io/arch
NAME                         STATUS   ROLES    AGE     VERSION ARCH
<hidden>   Ready    <none>   2m28s   v1.37.3-eks-ea69a9e arm64
<hidden>    Ready    <none>   2m29s   v1.37.3-eks-ea69a9e arm64
```

**3. Installed the app** (the `app/` layer).

```text
$ terraform -chdir=app apply app.tfplan
helm_release.secrets_provider: Creation complete after 28s [id=secrets-provider-aws]
...
kubernetes_deployment_v1.app: Creation complete after 1m16s [id=nest-eks-namespace/nest-eks-deployment]
...
Apply complete! Resources: 7 added, 0 changed, 0 destroyed.
```

**4. Checked that the password had arrived** from Secrets Manager.

```text
$ kubectl describe secret nest-db -n nest-eks-namespace
Name:         nest-db
Namespace:    nest-eks-namespace
Labels:       secrets-store.csi.k8s.io/managed=true
...
DB_PASSWORD:  <hidden> bytes
```

**5. Opened the site.**

```text
$ curl -sI https://www.iykeori.com | grep -iE "^HTTP|^location"
HTTP/1.1 200 OK
```

**6. Destroyed it, then did it all again with the scripts.** The first destroy hung (see below). After the fix, `deploy.sh` built everything from an empty account.

```text
$ ./deploy.sh
Apply complete! Resources: 46 added, 0 changed, 0 destroyed.
...
Apply complete! Resources: 7 added, 0 changed, 0 destroyed.
...
== 4/4 Verifying ==
deployment "nest-eks-deployment" successfully rolled out
NAME                                   READY   STATUS    RESTARTS   AGE     IP          NODE                         NOMINATED NODE   READINESS GATES
nest-eks-deployment-6c8b4d47f7-2s697   1/1     Running   0          2m10s   <hidden>   <hidden>   <none>           <none>
nest-eks-deployment-6c8b4d47f7-9bgpd   1/1     Running   0          2m10s   <hidden>    <hidden>    <none>           <none>
Website returned '000', waiting 15s... (1/40)
...
Website returned '000', waiting 15s... (13/40)
Website is UP: https://www.iykeori.com returned 200
```

**7. Removed everything with `destroy.sh`.** It was run twice, with the same clean result.

```text
$ ./destroy.sh
Destroy complete! Resources: 46 destroyed.
== 4/4 Leftover check (each line should be []) ==
EKS clusters:
[]
Load balancers:
[]
RDS instances:
[]
NAT gateways:
[]
Done. Everything from Project 4 is deleted.
```

**About the image.** These runs reused the ARM64 image built for Project 6, from `docker/Dockerfile.original`. That file downloads the RDS certificate bundle and sets `MYSQL_ATTR_SSL_CA`, so the app connects to MySQL 9.7 over TLS. It doesn't pin the PHP version. `docker/Dockerfile` is a later version: see [What was changed after the run](#what-was-changed-after-the-run).

### Problems met on the way

| Problem | Fix |
|---|---|
| Destroy hung for 5 minutes, because the CSI driver was removed before the pods | A `depends_on` makes Terraform remove the pods first |
| A module source used a local value, which Terraform doesn't allow | Each source is now the full Git URL |
| The shared RDS module no longer had the `rds_address` output | The address is now taken from `rds_endpoint` |
| `curl` returned `000` for about 3 minutes after the deploy | Nothing was broken. The script was then rewritten to wait for the load balancer and explain each delay. That newer version hasn't been run yet |
| The Helm chart version could change between deploys | Pinned to 3.2.0 |

## What was changed after the run

The output above is from the real run. These later changes are in this folder but **haven't been run on AWS yet**:

| Change | Why | Checked so far |
|---|---|---|
| `deploy.sh` waits for the load balancer and explains `curl` errors, such as "DNS not updated on this computer yet" | The version that was run printed only `Website returned '000'` | The script's syntax passes. The earlier version is the one that was run |
| The AWS account ID is looked up instead of written in the code | So that it isn't published | `terraform validate` passes |
| `docker/Dockerfile` replaces `docker/Dockerfile.original` | It pins PHP 8.4, turns Laravel's debug page off and keeps the GitHub token out of the image. The original leaves the token in `.git/config` inside the image | It is based on Project 7's Dockerfile, which ran live there on x86. The ARM64 image hasn't been built |
| `docker/build-push-image.sh` rewritten | The one used in the run had the account ID and database address written in it. This one looks up the first and takes the second as an argument | Tried with stand-in commands only. It builds with the same options as the original: `--no-cache --platform linux/arm64` |

## Destroy

```bash
./destroy.sh     # type "destroy" once to confirm
```

It removes `app/` first, waits for the load balancer to disappear, removes `infra/`, then checks that no cluster, load balancer, database or NAT gateway is left. The order matters: a leftover load balancer blocks the VPC from being deleted.

## If something goes wrong

| What you see | Cause and fix |
|---|---|
| Namespace stuck in `Terminating` | The CSI driver was removed before the pods, so they can't release their volume. `destroy.sh` handles this by force-removing the stuck pods and retrying |
| Pod stuck in `ContainerCreating` | The secret couldn't be mounted. Run `kubectl describe pod -n nest-eks-namespace <pod-name>`, then check the IAM role and the secret name `dev-secrets` |
| A pod is running but the site is broken | Read its log: `kubectl logs -n nest-eks-namespace <pod-name>` |
| Site redirects to `/install` | The database is empty or the app can't connect to it. Read `/var/log/cloud-init-output.log` on the Flyway server |
| `Error acquiring the state lock` | An earlier run was interrupted. Make sure nothing is running, then `terraform force-unlock <lock-id>` |
| `Module not installed` | Run `terraform init -upgrade` in that folder |
| `exec format error` | The image is x86 but the nodes are ARM64. Rebuild for `linux/arm64` |
| `curl` returns `000` | The load balancer or DNS isn't ready. Wait a few minutes |

## Known limits

- HTTPS only: there is no port 80 listener, so `http://` doesn't redirect. The AWS Load Balancer Controller with an Ingress would add this.
- No autoscaling of pods or nodes, and no PodDisruptionBudget.
- The image uses the `latest` tag, and a copy of the database password is written inside it when it is built. The value from Secrets Manager replaces it at run time.
- Health checks only test that port 80 is open, so a pod can be `Ready` while the app returns errors.
- The Kubernetes version, the MySQL version and the module sources aren't pinned.
- The cluster's API endpoint is public. Restrict it to known IP addresses.

## Files

| File | Purpose |
|---|---|
| `deploy.sh`, `destroy.sh` | Build and remove everything in the safe order |
| `infra/main.tf` | Network, database, Flyway server and certificate, from shared modules |
| `infra/eks.tf` | Cluster, nodes, OIDC provider and pod IAM role |
| `infra/outputs.tf` | Values that the app layer reads |
| `docker/` | Dockerfile, startup script and the script that builds and pushes the image |
| `docker/Dockerfile.original` | The Dockerfile used in the real run, kept for reference. Don't build from it |
| `app/main.tf` | CSI driver, namespace, Deployment, load balancer Service, DNS record |
| `*/backend.tf`, `*/providers.tf` | Remote state and providers for each layer |
