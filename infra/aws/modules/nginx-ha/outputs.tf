output "security_group_id" {
  value = aws_security_group.nginx.id
}

output "nlb_dns_name" {
  value = var.create_load_balancer ? aws_lb.this[0].dns_name : null
}

output "instances" {
  value = { for i in aws_instance.nginx : i.tags.Name => { public_ip = i.public_ip, private_ip = i.private_ip } }
}
