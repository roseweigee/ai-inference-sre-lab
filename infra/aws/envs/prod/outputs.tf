output "endpoint" {
  description = "Inference endpoint: NLB → NGINX → vLLM, or nginx-1 directly when there is no NLB"
  value       = "https://${coalesce(module.ingress.nlb_dns_name, values(module.ingress.instances)[0].public_ip)}/v1/completions"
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
