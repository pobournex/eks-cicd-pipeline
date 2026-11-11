# EKS CI/CD with Terraform, Jenkins, Maven and SonarQube

Infrastructure as code for a small AWS delivery platform: remote Terraform state, a Jenkins server and a build agent, a SonarQube server, and two Jenkins pipelines. One pipeline (with a manual approval gate) creates and destroys an Amazon EKS cluster. The other builds and tests a Java app with Maven and blocks the build when it fails a SonarQube quality gate.

This is a rebuild of an earlier group project (Jenkins + Terraform + EKS + Maven + SonarQube). I rebuilt it from scratch and replaced everything that had gone out of date. It is a **lab environment built to production practices**, not a production system.

**Status:** remote state, Jenkins and Terraform nodes, the EKS pipeline, the SonarQube server, and the Maven pipeline with a quality gate are working and tested end to end. The EKS cluster was built and destroyed through the pipeline. See [Roadmap](#roadmap).

---

## Architecture

```
 Workstation ──terraform──►  01-state       S3 bucket (remote state + locking)
      │
      ├───────terraform──►  02-nodes       Jenkins server (EC2)
      │                                        │  SSH over the private network
      │                                        ▼
      │      GitHub (private repo) ◄─ checkout ─ Build node (EC2, IAM role, no stored keys)
      │                                        │
      │                                        ├──terraform──►  03-eks   VPC + EKS cluster + 2 workers
      │                                        │
      │                                        └──mvn verify + sonar──►  04-sonarqube  SonarQube + PostgreSQL
      │                                                                  (Docker, private network from the node)
      └───────terraform──►  04-sonarqube   SonarQube server (EC2)
```

1. The laptop or workstation bootstraps the foundation (state bucket, the two servers, the SonarQube server).
2. After that, builds and Terraform runs happen only on the build node, triggered by Jenkins.
3. Every change to the cluster goes through a pipeline, and `apply` and `destroy` need a human to approve.
4. Every Java build is scanned by SonarQube, and a failed quality gate stops the pipeline before packaging.

## Repository layout

```
.
├── 01-state/            S3 bucket for Terraform state (versioned, encrypted, private) + lock table
├── 02-nodes/            Jenkins server + build node, security group, IAM role, key pair
├── 03-eks/              VPC and EKS cluster (community modules)
├── 04-sonarqube/        SonarQube + PostgreSQL in Docker on one EC2 instance
├── app/                 Sample Java app, Maven build, tests, and its own Jenkinsfile
├── Jenkinsfile          Terraform pipeline: init, validate, plan, approve, apply/destroy
├── docs/screenshots/    Evidence of each stage
└── .gitignore           Keeps state, plans, tfvars, keys and build output out of Git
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
| Build tools | Maven 3.8, JDK 21, JUnit 5.10, JaCoCo 0.8.12 |
| SonarQube | Community Build 26.11 (Docker), PostgreSQL 16 |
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

Open the `versions.tf` file in `02-nodes`, `03-eks` and `04-sonarqube` and set `bucket` to the bucket name you just created.

### 2. Jenkins and build nodes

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

The outputs give the public IPs and the Jenkins URL (`http://JENKINS_IP:8080`). Wait 3 to 5 minutes for the install scripts to finish. The build node gets Terraform, the AWS CLI, JDK 21 and Maven.

### 3. Set up Jenkins

1. Read the first admin password: `ssh -i ~/.ssh/jenkins-lab ubuntu@JENKINS_IP "sudo cat /var/lib/jenkins/secrets/initialAdminPassword"`.
2. Open the Jenkins URL, unlock it, install the suggested plugins, and create an admin user.
3. **Credentials** (Manage Jenkins, Credentials, Global):
   - `terraform-node-ssh`: SSH username with private key, username `ubuntu`, your private key.
   - `github-pat`: username with password, your GitHub username and the token.
4. **Agent** (Manage Jenkins, Nodes, New Node): name `terraform-node`, permanent agent, remote root `/home/ubuntu/jenkins`, label `terraform-node`, launch via SSH using the build node's **private** IP and the `terraform-node-ssh` credential.
5. Set the built-in node's **number of executors to 0**, so jobs never run on the controller.
6. Optional: install the **Pipeline: Stage View** plugin for the per-stage table with average times.

### 4. Create the Terraform pipeline job

New Item, name `eks-terraform`, type Pipeline. Set **Definition** to *Pipeline script from SCM*, SCM *Git*, this repository's HTTPS URL, credentials `github-pat`, branch `*/main`, script path `Jenkinsfile`.

### 5. Run it

Use **Build with Parameters**:

| Parameter | Values | Notes |
|---|---|---|
| `ACTION` | `plan`, `apply`, `destroy` | `plan` is read-only and is the default |
| `TF_DIR` | `03-eks` | The Terraform folder to run |

Pipeline stages: **Checkout, Terraform init, Terraform validate, Terraform plan** (saved to `tfplan`, with `-destroy` for destroy), **Manual approval** (only for apply and destroy, times out after 30 minutes), **Terraform apply** (runs the saved plan).

An `apply` takes about 12 minutes and a `destroy` about 10 to 18.

### 6. Verify the cluster

On the build node (it is the cluster creator, so it is the admin):

```bash
ssh -i ~/.ssh/jenkins-lab ubuntu@BUILD_NODE_IP
sudo snap install kubectl --classic
aws eks update-kubeconfig --region us-east-2 --name eks-cicd-lab
kubectl get nodes
```

Expect two nodes in `Ready` state.

### 7. SonarQube server

`04-sonarqube` reads the same variable names as `02-nodes`, so reuse the values:

```bash
cd 04-sonarqube
cp ../02-nodes/terraform.tfvars .
terraform init
terraform plan -out=tfplan
terraform apply tfplan
terraform state show aws_instance.sonarqube | grep -E "public_ip|private_ip"
```

Wait about 4 minutes for Docker to pull the images, then open `http://SONARQUBE_PUBLIC_IP:9000`. Log in as `admin` / `admin` and set a new password when prompted. The database password is generated on the server at first boot and is never stored in Git.

Port 9000 accepts only your IP and the build node's security group, so the scanner reaches SonarQube over the private network.

### 8. Connect Jenkins to SonarQube

1. In SonarQube, create a local project with key `hello-app` and generate a **project analysis token**.
2. In Jenkins, add a **Secret text** credential with ID `sonar-token` holding that token.
3. In `app/Jenkinsfile`, set `-Dsonar.host.url` to the SonarQube **private** IP.
4. Under **Policies, Quality Gates** in SonarQube, create `lab-gate` and assign it to `hello-app` (project list on the gate's page). Conditions used: new-code issues above 0, hotspots reviewed below 100%, new-code coverage below 50%, duplicated lines above 3%, and **overall coverage below 50%**.

### 9. Create the app pipeline job

New Item, name `java-app`, type Pipeline, *Pipeline script from SCM*, Git, this repository, credentials `github-pat`, branch `*/main`, script path `app/Jenkinsfile`.

Pipeline stages: **Checkout, Build and test** (`mvn clean verify`, JUnit results published), **SonarQube analysis and quality gate** (`sonar-maven-plugin` with `-Dsonar.qualitygate.wait=true`, so a failed gate fails the build), **Package** (archives the jar).

The token is injected with `withCredentials`, so it never appears in the log or in Git.

## The quality gate in action

The gate was proven in both directions:

1. With no coverage tool, the project had 0% coverage. Under `lab-gate` the build went **red** at the SonarQube stage and Package never ran.
2. JaCoCo was added to `app/pom.xml` so coverage is measured. The same code then passed the gate and the build went **green**.

Note: my first two attempts to trigger a failure (a hard-coded password, then a null dereference) passed, because the default rule set did not flag them as gate-breaking. The coverage condition is the reliable one, so that is what the demo uses.

## Tear down (in this order)

1. **EKS:** run the Terraform pipeline with `ACTION = destroy`, `TF_DIR = 03-eks`, and approve.
2. **SonarQube:** `cd 04-sonarqube && terraform destroy`.
3. **Nodes:** `cd 02-nodes && terraform destroy`.
4. **State:** `cd 01-state && terraform destroy` (the bucket uses `force_destroy` for lab use).
5. Delete the IAM access key, the GitHub token, the SonarQube token, and the SSH key pair if you no longer need them.
6. In the AWS console, check for leftovers: EKS clusters, NAT gateways, Elastic IPs, load balancers, EC2 instances and volumes.

The nodes and state go last because the other modules keep their state in the bucket.

## Cost

While the EKS stack is up it costs roughly **$0.25 per hour** (EKS control plane, one NAT gateway, two `t3.medium` workers). The two Jenkins servers add about **$0.06 per hour** and the SonarQube server about **$0.04 per hour**. Create a monthly budget with email alerts, and destroy after every session. A budget only alerts; it does not stop spending.

## Design decisions

- **Remote state with locking**, so two runs can not corrupt state. S3 is versioned, encrypted, and blocks public access.
- **Separate Jenkins server and build node.** Jenkins orchestrates; the node does the builds and infrastructure changes.
- **IAM instance role** on the build node, so no AWS keys are stored on servers or in Jenkins.
- **Manual approval gate** before any `apply` or `destroy`.
- **Saved plan.** `apply` runs exactly the plan that was reviewed.
- **No builds on the Jenkins controller** (built-in node set to 0 executors).
- **Quality gate as a hard stop.** The scan waits for the gate result, and a failed gate fails the build before packaging.
- **SonarQube on its own server**, with PostgreSQL in a container instead of RDS, to keep the lab cheap. Scanning goes over the private network.
- **Secrets stay out of Git.** The `.gitignore` excludes state, plans, `*.tfvars`, and keys. The Sonar token lives only in Jenkins credentials, and the database password is generated on the server.
- **Network limits.** SSH, the Jenkins port and the SonarQube port accept only the operator's IP (and the build node for SonarQube). SSH between the Jenkins servers uses the private network. All servers require IMDSv2.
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
| Quality scan with no enforced result | Scan waits for the quality gate and fails the build |

## Known limitations

- The build node role has **AdministratorAccess**. That is fine for a lab; scope it down for real use.
- The EKS API endpoint is public. A private endpoint (or a restricted CIDR list) is better in production.
- The EKS add-ons are the defaults only (CoreDNS, kube-proxy, VPC CNI, Pod Identity agent). There is no monitoring or ingress yet.
- `kubectl` is installed by hand on the build node.
- Single environment, single region, one NAT gateway.
- The sample app is deliberately tiny (a few lines and three unit tests). It exists to exercise the pipeline, not to be a real application.
- SonarQube runs over plain HTTP with its default rule set, and the gate's coverage limit is a lab value.
- The SonarQube private IP is written into `app/Jenkinsfile`, so it must be updated if the server is recreated.
- The two Terraform folders for the servers read the same `terraform.tfvars` values, and your public IP in them must be refreshed if it changes.

## Roadmap

- [x] Maven build and SonarQube analysis with a quality gate in the pipeline
- [ ] Deploy a sample app to the cluster (nginx, then the Java app)
- [ ] Email notifications on failed builds
- [ ] Scoped-down IAM role for the build node
- [ ] Private EKS endpoint, monitoring and alerting
- [ ] Separate environments (dev and staging)

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| SSH, Jenkins or SonarQube page times out | Your public IP changed. Update `my_ip_cidr` in `terraform.tfvars` and apply the folder again. |
| Jenkins: "Invalid username or token" | The `github-pat` credential is missing or wrong. Check it exists and is selected on the job. |
| Jenkins: 403 "Write access not granted" | The token has no permissions. Give it **Contents: Read-only** on this repository. |
| "Unable to find Jenkinsfile" | `Jenkinsfile` is missing from the expected path, empty, or not pushed. |
| Pipeline "succeeds" with no stages | The `Jenkinsfile` was committed empty. Check `wc -l` on it and save the file before committing. |
| Agent offline | Use the build node's private IP, and check Java and Terraform installed (`cloud-init status`). |
| Sonar stage: connection refused | SonarQube is still starting (allow 4 minutes), or the private IP in `app/Jenkinsfile` is out of date. |
| Sonar stage: 401 | `sonar-token` credential is wrong or expired. Generate a new token and update it in Jenkins. |
| Quality gate never fails | The gate is not assigned to the project, or its conditions are on new code and no new code exists. Add an overall-code condition. |
| Red "swap 0 B" warning on nodes | Harmless for this lab. Ubuntu on EC2 has no swap by default. |
| SonarQube UI error "Unknown url ... get_ai_code_assurance" | Harmless. The Community edition lacks that API. Assign the gate from the Quality Gates page instead. |
| Terraform "permission denied" on Windows | Smart App Control blocked an unsigned launcher. Run the real `terraform.exe` or reinstall Terraform. |

## Screenshots

Account numbers and public IP addresses are blacked out in these images.

### Foundation

| Stage | Image |
|---|---|
| Nodes created (`terraform apply`) | `docs/screenshots/02-nodes-apply.png` |
| Build node connected as a Jenkins agent | `docs/screenshots/03-jenkins-agent-online.png` |

### EKS pipeline

| Stage | Image |
|---|---|
| Plan succeeded, approval pending | `docs/screenshots/04-eks-plan-green.png` |
| Manual approval gate | `docs/screenshots/05-eks-approval-gate.png` |
| Apply running | `docs/screenshots/06a-eks-apply-running.png` |
| Apply finished | `docs/screenshots/06-eks-apply-green.png` |
| `kubectl get nodes`, two nodes Ready | `docs/screenshots/07-kubectl-nodes.png` |
| EKS cluster Active | `docs/screenshots/08-eks-cluster-active.png` |
| Managed node group | `docs/screenshots/09-eks-node-group.png` |
| EC2 instances | `docs/screenshots/10-ec2-instances.png` |
| VPC resource map | `docs/screenshots/11-vpc-resource-map.png` |
| NAT gateway | `docs/screenshots/12-nat-gateway.png` |
| Destroy running | `docs/screenshots/13-destroy-running.png` |
| Destroy finished | `docs/screenshots/13a-destroy-green.png` |

### Maven, SonarQube and the quality gate

| Stage | Image |
|---|---|
| Maven build green | `docs/screenshots/14-maven-build-green.png` |
| Three unit tests passing | `docs/screenshots/15-maven-tests.png` |
| Stage view with the SonarQube stage | `docs/screenshots/16-jenkins-stage-view-sonar.png` |
| SonarQube project, gate passed | `docs/screenshots/17-sonarqube-dashboard-passed.png` |
| Gate failed, Jenkins view | `docs/screenshots/18-gate-failed-jenkins.png` |
| Gate failed, SonarQube view | `docs/screenshots/19-gate-failed-sonarqube.png` |
| Fixed, build green again | `docs/screenshots/20-gate-fixed-green.png` |
