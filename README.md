# EKS CI/CD with Terraform and Jenkins

Infrastructure as code for a small AWS delivery platform: remote Terraform state, a Jenkins server and a Terraform build agent, and a Jenkins pipeline (with a manual approval gate) that creates and destroys an Amazon EKS cluster.

This is a rebuild of an earlier group project (Jenkins + Terraform + EKS). I rebuilt it from scratch and replaced everything that had gone out of date. It is a **lab environment built to production practices**, not a production system.

**Status:** remote state, Jenkins and Terraform nodes, the pipeline, and the EKS cluster are working and tested end to end. Maven and SonarQube (code quality gate) are planned next. See [Roadmap](#roadmap).

---

## Architecture

```
 Your laptop ──terraform──►  01-state   S3 bucket (remote state + locking)
      │
      └───────terraform──►  02-nodes   Jenkins server (EC2)
                                           │  SSH over the private network
                                           ▼
 GitHub (private repo) ◄── checkout ── Terraform node (EC2, IAM role, no stored keys)
                                           │
                                           └──terraform──►  03-eks   VPC + EKS cluster + 2 worker nodes
```

1. The laptop bootstraps the foundation (state bucket, then the two servers).
2. After that, Terraform runs only from the Terraform node, triggered by Jenkins.
3. Every change to the cluster goes through the pipeline, and `apply` and `destroy` need a human to approve.

## Repository layout

```
.
├── 01-state/            S3 bucket for Terraform state (versioned, encrypted, private) + lock table
├── 02-nodes/            Jenkins server + Terraform node, security group, IAM role, key pair
├── 03-eks/              VPC and EKS cluster (community modules)
├── Jenkinsfile          Pipeline: init, validate, plan, approve, apply/destroy
├── docs/screenshots/    Evidence of each stage
└── .gitignore           Keeps state, plans, tfvars and keys out of Git
```

## Versions used

| Component | Version |
|---|---|
| Terraform | 1.17 (needs 1.10 or newer for S3 native locking) |
| AWS provider | ~> 6.0 |
| EKS module | terraform-aws-modules/eks/aws ~> 21.0 |
| VPC module | terraform-aws-modules/vpc/aws ~> 6.0 |
| Kubernetes | 1.35 (EKS managed node group, Amazon Linux 2023) |
| Servers | Ubuntu 24.04, Java 21, Jenkins LTS from the 2026 package key |
| Region | us-east-2 |

## Prerequisites

- An AWS account and an IAM user with CLI access (admin is fine for a short-lived lab). Run `aws configure`, then check with `aws sts get-caller-identity`.
- Terraform 1.10 or newer, Git, and the AWS CLI.
- An SSH key pair for the servers: `ssh-keygen -t ed25519 -f ~/.ssh/jenkins-lab -N "" -C "jenkins-lab"`.
- A GitHub fine-grained token with **Contents: Read-only** on this repository (for Jenkins to clone it).
- A budget alert in AWS Billing (see [Cost](#cost)).

## Quick start

### 1. Remote state

```bash
cd 01-state
terraform init
terraform plan -out=tfplan
terraform apply tfplan
```

This creates the bucket `tfstate-<your-account-id>-us-east-2`. Its own state stays local, because it creates the bucket the other modules use.

Open `02-nodes/versions.tf` and `03-eks/versions.tf` and set `bucket` to the bucket name you just created.

### 2. Jenkins and Terraform nodes

Create `02-nodes/terraform.tfvars` (Git ignores this file). Replace both values with your own:

```hcl
my_ip_cidr = "YOUR_PUBLIC_IP/32"
public_key = "YOUR_SSH_PUBLIC_KEY"
```

Get your IP with `curl -s https://checkip.amazonaws.com`. The public key is the contents of `~/.ssh/jenkins-lab.pub`.

```bash
cd 02-nodes
terraform init
terraform plan -out=tfplan
terraform apply tfplan
```

The outputs give the public IPs and the Jenkins URL (`http://JENKINS_IP:8080`). Wait 3 to 5 minutes for the install scripts to finish.

### 3. Set up Jenkins

1. Read the first admin password: `ssh -i ~/.ssh/jenkins-lab ubuntu@JENKINS_IP "sudo cat /var/lib/jenkins/secrets/initialAdminPassword"`.
2. Open the Jenkins URL, unlock it, install the suggested plugins, and create an admin user.
3. **Credentials** (Manage Jenkins, Credentials, Global):
   - `terraform-node-ssh`: SSH username with private key, username `ubuntu`, your private key.
   - `github-pat`: username with password, your GitHub username and the token.
4. **Agent** (Manage Jenkins, Nodes, New Node): name `terraform-node`, permanent agent, remote root `/home/ubuntu/jenkins`, label `terraform-node`, launch via SSH using the Terraform node's **private** IP and the `terraform-node-ssh` credential.
5. Set the built-in node's **number of executors to 0**, so jobs never run on the controller.

### 4. Create the pipeline job

New Item, name `eks-terraform`, type Pipeline. Set **Definition** to *Pipeline script from SCM*, SCM *Git*, this repository's HTTPS URL, credentials `github-pat`, branch `*/main`, script path `Jenkinsfile`.

### 5. Run it

Use **Build with Parameters**:

| Parameter | Values | Notes |
|---|---|---|
| `ACTION` | `plan`, `apply`, `destroy` | `plan` is read-only and is the default |
| `TF_DIR` | `03-eks` | The Terraform folder to run |

Pipeline stages: **Checkout, Terraform init, Terraform validate, Terraform plan** (saved to `tfplan`, with `-destroy` for destroy), **Manual approval** (only for apply and destroy, times out after 30 minutes), **Terraform apply** (runs the saved plan).

An `apply` takes about 12 minutes and a `destroy` about 10.

### 6. Verify the cluster

On the Terraform node (it is the cluster creator, so it is the admin):

```bash
ssh -i ~/.ssh/jenkins-lab ubuntu@TERRAFORM_NODE_IP
sudo snap install kubectl --classic
aws eks update-kubeconfig --region us-east-2 --name eks-cicd-lab
kubectl get nodes
```

Expect two nodes in `Ready` state.

## Tear down (in this order)

1. **EKS:** run the pipeline with `ACTION = destroy`, `TF_DIR = 03-eks`, and approve.
2. **Nodes:** `cd 02-nodes && terraform destroy`.
3. **State:** `cd 01-state && terraform destroy` (the bucket uses `force_destroy` for lab use).
4. Delete the IAM access key, the GitHub token, and the SSH key pair if you no longer need them.
5. In the AWS console, check for leftovers: EKS clusters, NAT gateways, Elastic IPs, load balancers, EC2 instances and volumes.

The nodes and state go last because the other modules keep their state in the bucket.

## Cost

While the EKS stack is up it costs roughly **$0.25 per hour** (EKS control plane, one NAT gateway, two `t3.medium` workers). The two servers add about **$0.06 per hour**. Create a monthly budget with email alerts, and destroy after every session. A budget only alerts; it does not stop spending.

## Design decisions

- **Remote state with locking**, so two runs can not corrupt state. S3 is versioned, encrypted, and blocks public access.
- **Separate Jenkins server and Terraform node.** Jenkins orchestrates; the node does the infrastructure changes.
- **IAM instance role** on the Terraform node, so no AWS keys are stored on servers or in Jenkins.
- **Manual approval gate** before any `apply` or `destroy`.
- **Saved plan.** `apply` runs exactly the plan that was reviewed.
- **No builds on the Jenkins controller** (built-in node set to 0 executors).
- **Network limits.** SSH and the Jenkins port accept only the operator's IP. SSH between the two servers uses the private network. The servers require IMDSv2.
- **Secrets stay out of Git.** The `.gitignore` excludes state, plans, `*.tfvars`, and keys.
- **Cost control.** Destroy after use, with a budget alert.

## What changed from the original project

| Original | This rebuild |
|---|---|
| Kubernetes 1.27, EKS module 19.x, AWS provider 3/5 | Kubernetes 1.35, EKS module 21.x, provider 6 |
| Variables inside the S3 backend block (Terraform rejects this) | Backend values written directly, S3 native locking |
| Pipeline approval did not stop the run on "Reject" | `input` step, so declining aborts the build |
| Plan and apply were separate, unsaved steps | `plan -out`, then apply the saved plan |
| Ports 22 and 8080 open to the internet | Restricted to one IP |
| Old Java, old Jenkins repository key, Ubuntu 20.04 | Java 21, 2026 Jenkins key, Ubuntu 24.04 |
| Credentials in a committed `terraform.tfvars` | `*.tfvars` ignored by Git |

## Known limitations

- The Terraform node role has **AdministratorAccess**. That is fine for a lab; scope it down for real use.
- The EKS API endpoint is public. A private endpoint (or a restricted CIDR list) is better in production.
- The EKS add-ons are the defaults only (CoreDNS, kube-proxy, VPC CNI, Pod Identity agent). There is no monitoring or ingress yet.
- `kubectl` is installed by hand on the Terraform node.
- Single environment, single region, one NAT gateway.

## Roadmap

- [ ] Maven build and SonarQube analysis with a quality gate in the pipeline
- [ ] Deploy a sample app to the cluster (nginx, then the Java app)
- [ ] Email notifications on failed builds
- [ ] Scoped-down IAM role for the Terraform node
- [ ] Private EKS endpoint, monitoring and alerting
- [ ] Separate environments (dev and staging)

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| SSH or the Jenkins page times out | Your public IP changed. Update `my_ip_cidr` in `terraform.tfvars` and apply `02-nodes` again. |
| Jenkins: "Invalid username or token" | The `github-pat` credential is missing or wrong. Check it exists and is selected on the job. |
| Jenkins: 403 "Write access not granted" | The token has no permissions. Give it **Contents: Read-only** on this repository. |
| "Unable to find Jenkinsfile" | `Jenkinsfile` is missing from the repo root, empty, or not pushed. |
| Agent offline | Use the Terraform node's private IP, and check Java and Terraform installed (`cloud-init status`). |
| Red "swap 0 B" warning on nodes | Harmless for this lab. Ubuntu on EC2 has no swap by default. |
| Terraform "permission denied" on Windows | Smart App Control blocked an unsigned launcher. Run the real `terraform.exe` or reinstall Terraform. |

## Screenshots

| Stage | Image |
|---|---|
| Nodes created (`terraform apply`) | `docs/screenshots/02-nodes-apply.png` |
| Terraform node connected as a Jenkins agent | `docs/screenshots/03-jenkins-agent-online.png` |

<!-- Add the others as you save them: plan success, approval gate, apply running and green,
     kubectl get nodes, EKS cluster Active, VPC resource map, destroy and clean console. -->

Before you publish screenshots, blur account numbers and public IP addresses.
