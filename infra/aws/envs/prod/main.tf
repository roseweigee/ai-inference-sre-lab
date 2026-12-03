# prod: same modules as dev with production choices. NOT applied in this lab (cost);
# it exists to show how environments differ only in inputs, and is validated and planned in CI.
#
terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  # bucket comes from backend.hcl (terraform init -backend-config=backend.hcl)
  backend "s3" {
    key          = "envs/prod/terraform.tfstate"
    use_lockfile = true # S3 native state locking: a second apply waits instead of corrupting state
    encrypt      = true
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      Project     = local.project
      Environment = local.env
      Owner       = var.owner
      CostCenter  = "lab"
      ManagedBy   = "terraform"
    }
  }
}

locals {
  project = "ai-inference-sre-lab"
  env     = "prod"
  name    = "${local.project}-${local.env}"
}

data "aws_caller_identity" "current" {}

module "network" {
  source = "../../modules/network"
  name   = local.name
  region = var.region
  cidr   = "10.30.0.0/16" # no overlap with dev, so the two could be peered
}

module "backups" {
  source         = "../../modules/backup-bucket"
  bucket_name    = "${local.name}-backups-${data.aws_caller_identity.current.account_id}"
  retention_days = 180
  force_destroy  = false # never delete production backups with the stack
}

module "ingress" {
  source               = "../../modules/nginx-ha"
  name                 = local.name
  short_name           = "aisre-prod"
  vpc_id               = module.network.vpc_id
  vpc_cidr             = module.network.vpc_cidr
  subnet_ids           = module.network.public_subnet_ids
  key_name             = module.cluster.key_name # key pair is created by the cluster module
  admin_cidrs          = var.admin_cidrs
  allowed_client_cidrs = var.client_cidrs
  instance_count       = 2
  create_load_balancer = var.create_load_balancer
}

module "cluster" {
  source                       = "../../modules/k3s-cluster"
  name                         = local.name
  vpc_id                       = module.network.vpc_id
  subnet_ids                   = module.network.public_subnet_ids
  admin_cidrs                  = var.admin_cidrs
  ssh_public_key               = var.ssh_public_key
  agent_count                  = 2 # spare capacity: the node-down drill showed one agent is a single point of failure
  gpu_agent_count              = var.gpu_agent_count
  use_spot                     = false # on-demand for the API server and baseline capacity
  allow_nodeports_from_ingress = true
  ingress_security_group_id    = module.ingress.security_group_id
  backup_bucket_arn            = module.backups.arn
}

module "finops" {
  source             = "../../modules/finops"
  name               = local.name
  project_tag_value  = local.project
  monthly_budget_usd = var.monthly_budget_usd
  alert_emails       = var.alert_emails
  # account-wide settings (cost allocation tags, anomaly subscription) are owned by dev
}
