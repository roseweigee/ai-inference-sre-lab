output "security_group_id" {
  value = aws_security_group.nodes.id
}

output "server_public_ip" {
  value = aws_eip.server.public_ip
}

output "nodes" {
  description = "name => {role, public_ip, private_ip, type}"
  value = {
    for name, inst in aws_instance.node : name => {
      role       = local.nodes[name].role
      public_ip  = name == "k3s-server" ? aws_eip.server.public_ip : inst.public_ip
      private_ip = inst.private_ip
      type       = inst.instance_type
    }
  }
}

output "key_name" {
  value = aws_key_pair.admin.key_name
}
