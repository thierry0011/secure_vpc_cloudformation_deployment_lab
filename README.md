# Secure VPC CloudFormation Lab

Highly available, multi-AZ VPC deployed as a **single, self-contained CloudFormation template**. Two Availability Zones, a public web tier and a private application tier, AZ-aligned NAT Gateways, and EC2 access exclusively through **SSM Session Manager** (no key pairs, no port 22 open anywhere). Deployed via **AWS CloudFormation Git sync** — pushing a change to `main.yaml` on the linked branch automatically updates the stack.

## Repository structure

```
secure-vpc-cloudformation-lab/
├── main.yaml                 # The entire stack: VPC, subnets, routing, NAT, IAM, security groups, EC2
├── userdata/
│   └── apache.sh              # Read-only copy of the User Data script for review (the real one lives inline in main.yaml)
└── README.md
```

`main.yaml` is organized into the same sections you'd get from a nested-stack design, just kept in one file so CloudFormation Git sync can deploy it with zero extra plumbing (no S3 bucket, no template upload step):

```
Parameters
VPC
Internet Gateway
Public Subnets
Private Subnets
Route Tables
NAT Gateways
IAM Role for SSM
Security Groups
EC2 Instances
Outputs
```

### Why one file instead of nested stacks

Nested stacks (`AWS::CloudFormation::Stack` + `TemplateURL`) require each nested template to live in S3. CloudFormation Git sync only watches **one file path** on one branch — it doesn't know about, upload, or re-trigger on changes to any other files in the repo. That means with nested stacks, editing `templates/network.yaml` and pushing would silently do nothing (git sync never saw a diff in the file it's watching), while editing `main.yaml` would deploy correctly. To keep every push to `main.yaml` fully self-sufficient and avoid that two-track gap, everything is inlined into the one file git sync tracks.

## Network layout

| Resource | AZ-a | AZ-b |
|---|---|---|
| Public subnet | 10.0.1.0/24 | 10.0.2.0/24 |
| Private subnet | 10.0.11.0/24 | 10.0.12.0/24 |
| NAT Gateway | NatGatewayA (in PublicSubnetA) | NatGatewayB (in PublicSubnetB) |
| Private route table | PrivateRouteTableA → NatGatewayA | PrivateRouteTableB → NatGatewayB |

Each private subnet has **its own route table pointing only at the NAT Gateway in the same AZ** — PrivateSubnetA never routes through NatGatewayB and vice versa. This removes cross-AZ NAT dependency: if AZ-b fails, AppServerA's egress path is unaffected.

## Security groups (least privilege)

- **WebServerSecurityGroup**: inbound TCP 80 from `0.0.0.0/0`, inbound ICMP from the VPC CIDR only (ping validation), no SSH.
- **AppServerSecurityGroup**: inbound ICMP **only from WebServerSecurityGroup** (security-group-to-security-group reference, not a CIDR) — the private tier doesn't even trust the whole VPC, only instances wearing the web tier's SG. No SSH, no HTTP.
- Both allow all outbound (private instances need egress via NAT for yum updates; SSM requires outbound HTTPS which this covers).

## SSM access

Every instance shares one IAM role (`SSMInstanceRole`) with `AmazonSSMManagedInstanceCore` attached via an instance profile. No key pair is created or referenced anywhere in the template, and no security group opens port 22.

## Deploy via CloudFormation Git sync

1. Push this repo to GitHub.
2. In the CloudFormation console: **Stacks → Create stack → With existing resources / Sync from Git** (or from a stack's detail page: **Sync from Git**), connect the repo via CodeConnections, and select:
   - Repository: this repo
   - Branch: e.g. `main`
   - Deployment file: `main.yaml`
3. Approve the required capabilities (`CAPABILITY_NAMED_IAM`) when prompted — needed because the template creates a named `AWS::IAM::Role`.
4. From then on, every push that changes `main.yaml` on the linked branch automatically triggers a stack update. No manual `create-stack`/`update-stack`/`deploy` calls needed.

### One-time / manual deploy (no git sync)

If you want to test the template locally before wiring up git sync:

```bash
aws cloudformation deploy \
  --stack-name SecureVPCLab \
  --template-file main.yaml \
  --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides FullName="Thierry Kwizera" LabName="Secure VPC CloudFormation Lab"
```

### Validate template syntax

```bash
aws cloudformation validate-template --template-body file://main.yaml
```

## Validate

```bash
# Review outputs (public IPs, instance IDs, subnet IDs)
aws cloudformation describe-stacks --stack-name SecureVPCLab --query "Stacks[0].Outputs" --output table

# Confirm all 4 instances are running
aws ec2 describe-instances \
  --filters "Name=tag:Name,Values=SecureVPCLab-*" \
  --query "Reservations[].Instances[].{Name:Tags[?Key=='Name']|[0].Value,State:State.Name,IP:PublicIpAddress}" \
  --output table
```

### Browser check

Open `http://<WebServerAPublicIp>` and `http://<WebServerBPublicIp>` from the stack outputs — each should show your name and the lab name.

### Session Manager checks (no SSH, no key pair)

Connect via **EC2 Console → Instance → Connect → Session Manager**, or:

```bash
aws ssm start-session --target <WebServerA-instance-id>
```

From inside a **web server** session, ping a **private** app server (proves public→private reachability, allowed by the SG rule):

```bash
ping -c 4 <AppServerA-private-ip>
```

From inside an **app server** session, prove outbound-only internet access via its AZ's NAT Gateway:

```bash
ping -c 4 8.8.8.8
curl -I https://www.amazon.com
sudo yum install -y traceroute && traceroute 8.8.8.8
```

The app servers have no public IP and no inbound rule from the internet — only the NAT Gateway in their own AZ gives them egress, and nothing can reach them from outside the VPC.

## Regional NAT Gateway vs. AZ-scoped NAT Gateways

Every NAT Gateway you create today — including the two in this lab — is deployed **into a specific subnet, and therefore a specific AZ**. It is reachable only by route tables of subnets in that same AZ (or subnets that explicitly route cross-AZ, which is the anti-pattern this lab avoids). If that AZ has an outage, any private subnet whose route table points at that NAT Gateway loses egress, even though the NAT Gateway itself is a managed, highly-available *service* — the availability boundary is still the AZ it was launched in.

A **Regional NAT Gateway** (as opposed to today's AZ-scoped model) would instead be a single logical NAT resource that AWS operates across all AZs in the region, with any private subnet routing to it regardless of which AZ that subnet lives in. In that model:

- You would provision **one** NAT resource per VPC instead of one per AZ.
- `main.yaml` would shrink to a single `NatGateway` resource (no `NatGatewayAEIP`/`NatGatewayBEIP` pair) and a **single** private route table shared by both `PrivateSubnetA` and `PrivateSubnetB`, instead of the two AZ-pinned route tables (`PrivateRouteTableA` → `NatGatewayA`, `PrivateRouteTableB` → `NatGatewayB`) used here.
- You would lose the ability to deliberately isolate an AZ's egress failure domain from another AZ's — a regional NAT gateway is a shared fault domain for egress, trading the extra resource/cost of two AZ-scoped gateways for operational simplicity.

This lab intentionally uses **two AZ-scoped NAT Gateways** so that a NAT/AZ failure in `us-east-1a`, for example, has zero effect on `PrivateSubnetB`'s ability to reach the internet through `NatGatewayB` in `us-east-1b`.

## Tagging & naming conventions

Every resource is tagged `Name: <EnvironmentName>-<resource-role>` (e.g. `SecureVPCLab-public-subnet-a`, `SecureVPCLab-natgw-b`), where `EnvironmentName` is a single parameter — renaming an environment only requires changing one parameter.

## Teardown

```bash
aws cloudformation delete-stack --stack-name SecureVPCLab
```
