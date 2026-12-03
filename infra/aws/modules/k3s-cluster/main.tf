# k3s nodes on AMD EPYC (m7a = 4th Gen EPYC "Genoa", the same CPU family as GCP C3D used before).
# Note for the CPU pinning experiment: on m7a/c7a each vCPU is a full physical core (no SMT siblings),
# unlike GCP C3D where vCPUs come in hyper-thread pairs.
data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical
  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
}

resource "aws_key_pair" "admin" {
  key_name   = "${var.name}-admin"
  public_key = var.ssh_public_key
}

# ---------- security groups ----------
resource "aws_security_group" "nodes" {
  name        = "${var.name}-k3s-nodes"
  description = "k3s nodes"
  vpc_id      = var.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "intra_cluster" {
  security_group_id            = aws_security_group.nodes.id
  referenced_security_group_id = aws_security_group.nodes.id
  ip_protocol                  = "-1"
  description                  = "all traffic between nodes (flannel VXLAN, kubelet, etcd)"
}

resource "aws_vpc_security_group_ingress_rule" "admin_ssh" {
  for_each          = toset(var.admin_cidrs)
  security_group_id = aws_security_group.nodes.id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
  description       = "SSH for Ansible"
}

resource "aws_vpc_security_group_ingress_rule" "admin_api" {
  for_each          = toset(var.admin_cidrs)
  security_group_id = aws_security_group.nodes.id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 6443
  to_port           = 6443
  description       = "Kubernetes API for kubectl"
}

resource "aws_vpc_security_group_ingress_rule" "from_ingress" {
  # count must be known at PLAN time; the SG id is only known after apply, so a separate bool decides
  count                        = var.allow_nodeports_from_ingress ? 1 : 0
  security_group_id            = aws_security_group.nodes.id
  referenced_security_group_id = var.ingress_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 30000
  to_port                      = 32767
  description                  = "NodePorts, only from the NGINX tier"
}

resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.nodes.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# ---------- IAM: SSM access (no SSH needed in an emergency) + backup bucket ----------
data "aws_iam_policy_document" "ec2_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "node" {
  name               = "${var.name}-k3s-node"
  assume_role_policy = data.aws_iam_policy_document.ec2_trust.json
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

data "aws_iam_policy_document" "backup" {
  statement {
    actions   = ["s3:ListBucket"]
    resources = [var.backup_bucket_arn]
  }
  statement {
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${var.backup_bucket_arn}/*"]
  }
}

resource "aws_iam_role_policy" "backup" {
  name   = "backup-bucket"
  role   = aws_iam_role.node.id
  policy = data.aws_iam_policy_document.backup.json
}

resource "aws_iam_instance_profile" "node" {
  name = "${var.name}-k3s-node"
  role = aws_iam_role.node.name
}

# ---------- instances ----------
locals {
  nodes = merge(
    { "k3s-server" = { type = var.server_instance_type, disk = 60, role = "server" } },
    { for i in range(var.agent_count) : "k3s-agent-${i + 1}" => { type = var.agent_instance_type, disk = 80, role = "agent" } },
    { for i in range(var.gpu_agent_count) : "k3s-agent-gpu-${i + 1}" => { type = var.gpu_instance_type, disk = 120, role = "gpu_agent" } },
  )
}

resource "aws_instance" "node" {
  for_each               = local.nodes
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = each.value.type
  subnet_id              = var.subnet_ids[0] # one AZ: k3s with a single server is not multi-AZ anyway
  vpc_security_group_ids = [aws_security_group.nodes.id]
  key_name               = aws_key_pair.admin.key_name
  iam_instance_profile   = aws_iam_instance_profile.node.name

  # Spot: up to ~60-70% cheaper. Persistent + stop = the VM comes back after an interruption with its disk,
  # like the GCP Spot setup this replaces (and like the node-down drill).
  dynamic "instance_market_options" {
    # the API server stays On-Demand unless asked: losing it to a Spot interruption stops the whole cluster
    for_each = var.use_spot && (each.value.role != "server" || var.server_use_spot) ? [1] : []
    content {
      market_type = "spot"
      spot_options {
        spot_instance_type             = "persistent"
        instance_interruption_behavior = "stop"
      }
    }
  }

  metadata_options {
    http_tokens                 = "required" # IMDSv2 only (blocks SSRF-style credential theft)
    http_put_response_hop_limit = 2          # containers on the node still reach IMDS
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = each.value.disk
    encrypted   = true
  }

  tags = { Name = each.key, Role = each.value.role }

  lifecycle {
    ignore_changes = [ami] # a newer Ubuntu AMI must not silently replace running nodes
  }
}

# Stable public IP for the API server: kubeconfig and --tls-san point at it
resource "aws_eip" "server" {
  domain   = "vpc"
  instance = aws_instance.node["k3s-server"].id
  tags     = { Name = "${var.name}-k3s-server" }
}
