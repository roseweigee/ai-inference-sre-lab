output "endpoint" {
  description = "Inference endpoint through NLB → NGINX → vLLM"
  value       = "https://${module.ingress.nlb_dns_name}/v1/completions"
}

output "server_public_ip" {
  value = module.cluster.server_public_ip
}

output "backup_bucket" {
  value = module.backups.name
}

# `make inventory-aws` writes this to ansible/inventory/hosts.ini
output "ansible_inventory" {
  value = templatefile("${path.module}/../../templates/hosts.ini.tftpl", {
    nodes = module.cluster.nodes
    nginx = module.ingress.instances
  })
}
