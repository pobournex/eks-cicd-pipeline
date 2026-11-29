# EKS CI/CD with Terraform, Jenkins, Maven and SonarQube

Infrastructure as code for a small AWS delivery platform: remote Terraform state, a Jenkins server and a build agent, a SonarQube server, and two Jenkins pipelines. One pipeline (with a manual approval gate) creates and destroys an Amazon EKS cluster. The other builds and tests a Java app with Maven and blocks the build when it fails a SonarQube quality gate.

**Status:** working end to end. See the Roadmap for planned improvements.

The original was a team project (Jenkins + Terraform + EKS + Maven + SonarQube) where my part was the Terraform and the Jenkins configuration and builds. This repository is my own rebuild: I rebuilt it from scratch, replaced everything that had gone out of date, and extended it with Kubernetes deployments, monitoring and alerting. It is a **lab environment built to production practices**, not a production system.

**Status:** remote state, Jenkins and Terraform nodes, the EKS pipeline, the SonarQube server, and the Maven pipeline with a quality gate are working and tested end to end. The EKS cluster was built and destroyed through the pipeline. A second pipeline deploys a monitoring stack (Prometheus, Grafana, Alertmanager), a demo app and two alert rules to the cluster and removes them again; both alerts were triggered on purpose and seen firing. See [Monitoring and alerts](#monitoring-and-alerts) and [Roadmap](#roadmap).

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
5. A second pipeline (`k8s/Jenkinsfile`, job `eks-deploy`) runs on the build node and deploys to the cluster with `kubectl` and `helm`: an nginx demo, or the monitoring stack plus a demo app (podinfo). The same pipeline removes them again, so a destroy leaves nothing behind.

## Repository layout

```
.
├── 01-state/            S3 bucket for Terraform state (versioned, encrypted, private); locking uses S3 native lockfiles
├── 02-nodes/            Jenkins server + build node, security group, IAM role, key pair
├── 03-eks/              VPC and EKS cluster (community modules), EBS CSI driver, control-plane logs
├── 04-sonarqube/        SonarQube + PostgreSQL in Docker on one EC2 instance
├── app/                 Sample Java app, Maven build, tests, and its own Jenkinsfile
├── k8s/                 Kubernetes manifests, monitoring Helm values, and the deploy pipeline (Jenkinsfile)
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
| Worker nodes | 2 x t3.large |
| Monitoring | kube-prometheus-stack (Helm), podinfo 6.17.0 as the demo app |
| Storage | EBS CSI driver (EKS add-on, EKS Pod Identity), gp2 volumes |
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

### 10. Deploy to the cluster and monitor it

The `k8s/Jenkinsfile` pipeline runs on the build node, so install `kubectl` and `helm` there first (I did this by hand):

```bash
sudo snap install kubectl --classic
sudo snap install helm --classic
```

If the cluster was created by the pipeline on the build node, that node's role is already the cluster admin. If you created the cluster from your workstation instead, give the build node's role access (replace `ACCOUNT_ID`):

```bash
aws eks create-access-entry --cluster-name eks-cicd-lab \
  --principal-arn arn:aws:iam::ACCOUNT_ID:role/jenkins-lab-terraform-node
aws eks associate-access-policy --cluster-name eks-cicd-lab \
  --principal-arn arn:aws:iam::ACCOUNT_ID:role/jenkins-lab-terraform-node \
  --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy \
  --access-scope type=cluster
```

New Item, name `eks-deploy`, type Pipeline, *Pipeline script from SCM*, Git, this repository, credentials `github-pat`, branch `*/main`, script path `k8s/Jenkinsfile`.

| `ACTION` | What it does |
|---|---|
| `deploy` | Applies the nginx demo and prints its LoadBalancer URL |
| `remove` | Deletes the nginx demo (and its LoadBalancer) |
| `deploy-monitoring` | Installs kube-prometheus-stack with Helm, then deploys podinfo, its ServiceMonitor and alert rules, and prints the podinfo URL |
| `remove-monitoring` | Deletes podinfo, uninstalls the Helm release, and deletes the persistent volume claims and the namespace |

Run `remove` and `remove-monitoring` before every `terraform destroy` (see [Tear down](#tear-down-in-this-order)).

## The quality gate in action

The gate was proven in both directions:

1. With no coverage tool, the project had 0% coverage. Under `lab-gate` the build went **red** at the SonarQube stage and Package never ran.
2. JaCoCo was added to `app/pom.xml` so coverage is measured. The same code then passed the gate and the build went **green**.

Note: my first two attempts to trigger a failure (a hard-coded password, then a null dereference) passed, because the default rule set did not flag them as gate-breaking. The coverage condition is the reliable one, so that is what the demo uses.

## Monitoring and alerts

`ACTION = deploy-monitoring` installs these on the cluster:

- **kube-prometheus-stack** (Helm release `monitoring`): Prometheus (5 Gi gp2 volume, 2-day retention), Grafana (2 Gi volume, `ClusterIP` only, so it is never exposed to the internet) and Alertmanager. Values are in `k8s/monitoring/values.yaml`. The scrape targets for etcd, the scheduler, the controller manager and kube-proxy are switched off, because EKS manages the control plane and they are not reachable.
- **podinfo** (2 replicas, `LoadBalancer` service) as the demo app, with a `ServiceMonitor` so Prometheus scrapes it every 15 seconds.
- **Two alert rules** (`PrometheusRule` in `k8s/podinfo/podinfo.yaml`):

| Alert | Condition | For | Severity |
|---|---|---|---|
| `PodinfoDown` | Fewer than 1 available replica in the `podinfo` deployment | 1 minute | critical |
| `PodinfoHighErrorRate` | More than 5% of requests return 5xx | 2 minutes | warning |

**Persistent storage** comes from the EBS CSI driver, installed as an EKS add-on in `03-eks` with an IAM role for EKS Pod Identity (no node-wide permissions). Without it Prometheus and Grafana volumes stay in `Pending`.

**Control-plane logs** (`api`, `audit`, `authenticator`) go to CloudWatch with 7-day retention, set in `03-eks`.

### Reaching Grafana, Prometheus and Alertmanager

They are private. Open an SSH tunnel to the build node and port-forward from there:

```bash
# on your workstation
ssh -i ~/.ssh/jenkins-lab -L 3000:localhost:3000 -L 9090:localhost:9090 -L 9093:localhost:9093 ubuntu@BUILD_NODE_IP

# on the build node (one per terminal)
kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090:9090
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-alertmanager 9093:9093

# Grafana admin password (generated by the chart, not stored in Git)
kubectl -n monitoring get secret monitoring-grafana -o jsonpath='{.data.admin-password}' | base64 -d
```

Then open `http://localhost:3000` (Grafana), `:9090` (Prometheus, Alerts page) or `:9093` (Alertmanager).

### What was tested

- Prometheus showed the podinfo target as `up`, and the Grafana dashboards showed pod CPU, memory and restarts.
- `PodinfoDown` was triggered on purpose, went to **Firing**, and went back to normal once podinfo was healthy again.
- `PodinfoHighErrorRate` was triggered on purpose and went from **Pending** to **Firing**.
- `remove-monitoring` and `remove` deleted everything Kubernetes had created, and a check afterwards found no load balancers or volumes left before `terraform destroy`.

## Tear down (in this order)

1. **Kubernetes first:** run the `eks-deploy` job with `ACTION = remove-monitoring`, then `ACTION = remove`. The load balancers and EBS volumes that Kubernetes creates are not in Terraform state, so if they are left behind they keep billing and can block the VPC from deleting.
2. **EKS:** run the Terraform pipeline with `ACTION = destroy`, `TF_DIR = 03-eks`, and approve.
3. **SonarQube:** `cd 04-sonarqube && terraform destroy`.
4. **Nodes:** `cd 02-nodes && terraform destroy`.
5. **State:** `cd 01-state && terraform destroy` (the bucket uses `force_destroy` for lab use).
6. Delete the IAM access key, the GitHub tokens, the SonarQube token, and the SSH key pair if you no longer need them.
7. Check for leftovers (every command should print nothing):

```bash
aws ec2 describe-instances --query "Reservations[].Instances[?State.Name!='terminated'].InstanceId" --output text
aws eks list-clusters --query clusters --output text
aws ec2 describe-nat-gateways --filter Name=state,Values=available --query "NatGateways[].NatGatewayId" --output text
aws elbv2 describe-load-balancers --query "LoadBalancers[].LoadBalancerArn" --output text
aws ec2 describe-volumes --query "Volumes[].VolumeId" --output text
aws ec2 describe-addresses --query "Addresses[].PublicIp" --output text
aws s3 ls | grep tfstate
```

The nodes and state go last because the other modules keep their state in the bucket. Jenkins is configured by hand, so a rebuilt Jenkins starts empty and steps 3 and 4 of the setup have to be repeated.

## Cost

While the EKS stack is up it costs roughly **$0.40 to $0.50 per hour** (EKS control plane, one NAT gateway, two `t3.large` workers, plus the load balancers and EBS volumes while the monitoring stack and demo apps are running). The two Jenkins servers add about **$0.07 per hour** and stay on after the cluster is destroyed, so destroy them too. The SonarQube server adds about **$0.04 per hour**. These are estimates from list prices, not billed amounts. Create a monthly budget with email alerts, and destroy after every session. A budget only alerts; it does not stop spending.

## Design decisions

- **Remote state with locking**, so two runs can not corrupt state. S3 is versioned, encrypted, and blocks public access.
- **Separate Jenkins server and build node.** Jenkins orchestrates; the node does the builds and infrastructure changes.
- **IAM instance role** on the build node, so no AWS keys are stored on servers or in Jenkins.
- **Manual approval gate** before any `apply` or `destroy`.
- **Ephemeral by design.** The whole stack builds and destroys from Jenkins behind the approval gate. A documented teardown order (Kubernetes first, then EKS, nodes, state) avoids orphaned load balancers and volumes that keep billing, and the Cost section gives hourly estimates so the lab stays cheap.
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
- The EKS add-ons are CoreDNS, kube-proxy, VPC CNI, the Pod Identity agent and the EBS CSI driver. There is no ingress controller; the demo apps use a `Service` of type `LoadBalancer`.
- `kubectl` and `helm` are installed by hand on the build node, and Jenkins itself is configured by hand (credentials, agent, jobs).
- Single environment, single region, one NAT gateway.
- Alertmanager has no receiver (no email, Slack or paging), so alerts are visible only in the Prometheus and Alertmanager pages.
- Grafana and Prometheus are reachable only through an SSH tunnel and `kubectl port-forward`. Prometheus keeps 2 days of data, and the volumes are deleted with the cluster.
- When the cluster is created from a workstation instead of by the pipeline, the build node's access entry is created by hand (step 10) and is not in Terraform.
- Rollback is manual: redeploy the previous manifest or Helm release. There is no GitOps controller yet.
- The sample app is deliberately tiny (a few lines and three unit tests). It exists to exercise the pipeline, not to be a real application.
- SonarQube runs over plain HTTP with its default rule set, and the gate's coverage limit is a lab value.
- The SonarQube private IP is written into `app/Jenkinsfile`, so it must be updated if the server is recreated.
- The two Terraform folders for the servers read the same `terraform.tfvars` values, and your public IP in them must be refreshed if it changes.

## Roadmap

### Done

- Maven build and SonarQube analysis with a quality gate in the pipeline
- Deploy sample apps to the cluster (nginx, then podinfo)
- Monitoring and alerting: Prometheus, Grafana, two alert rules, EBS CSI for persistent volumes
- Control-plane logs to CloudWatch

### Next

**Delivery**
- Deploy the Java app from `app/` to the cluster
- GitOps deployment (Argo CD) with automatic rollback
- Separate environments (dev and staging)

**Security**
- Scoped-down IAM role for the build node
- Access entry for the build node in Terraform
- Private EKS endpoint and an ingress controller

**Operations**
- Alertmanager receiver (email or chat) so alerts are delivered
- Email notifications on failed builds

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
| `kubectl` says "Unauthorized" on the build node | The cluster was created from the workstation, so the node's role has no access entry. Create one (step 10). |
| `kubectl` says "no such host" on the workstation | The kubeconfig points at an old cluster. Run `kubectl` on the build node, or run `aws eks update-kubeconfig` again. |
| Prometheus or Grafana pod stuck in `Pending` | The EBS CSI driver is missing or has no IAM role. Check the `aws-ebs-csi-driver` add-on in `03-eks`. |
| Grafana panel says "No data" | The query was typed but not run (press Shift+Enter). If it is still empty, check Prometheus, Status, Targets. |
| Build node cloud-init fails with a mirror 503 | The Ubuntu mirror was down. Run `sudo apt-get update`, then run `/var/lib/cloud/instance/scripts/part-001` again. |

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

### Kubernetes deploy and monitoring

| Stage | Image |
|---|---|
| Jenkins nodes: build node connected | `docs/screenshots/24-jenkins-nodes.png` |
| Jenkins credentials (names only, no secrets) | `docs/screenshots/25-jenkins-credentials.png` |
| nginx deploy pipeline | `docs/screenshots/21-eks-deploy-pipeline.png` |
| nginx live behind a LoadBalancer | `docs/screenshots/22-nginx-live.png` |
| nginx removed through the pipeline | `docs/screenshots/23-eks-deploy-remove.png` |
| `eks-deploy` stage view (deploy and remove runs) | `docs/screenshots/26-eks-deploy-stage-view.png` |
| podinfo live behind a LoadBalancer | `docs/screenshots/27-podinfo-live.png` |
| Grafana, `up` query for the podinfo target | `docs/screenshots/28-grafana-up-query.png` |
| Grafana, namespace dashboard | `docs/screenshots/29-grafana-namespace-dashboard.png` |
| `PodinfoDown` firing | `docs/screenshots/30-alert-podinfodown-firing.png` |
| `PodinfoDown` back to normal | `docs/screenshots/31-alert-podinfodown-recovered.png` |
| `PodinfoHighErrorRate` pending, then firing | `docs/screenshots/32-alert-higherrorrate-pending.png`, `docs/screenshots/33-alert-higherrorrate-firing.png` |

## Note on demo commits

The `Demo:` commits deliberately add a hardcoded password and a null dereference to show the SonarQube quality gate failing the build. Both were removed in a later commit.
