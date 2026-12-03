# Ingress tier: Internet → NLB (2 AZs) → 2 NGINX instances (one per AZ) → k3s NodePort.
# NGINX terminates TLS, rate-limits and health-checks the upstream; the NLB removes an NGINX that
# fails its /healthz check. Drill: chaos/infra/nginx-failover.sh stops one NGINX and measures errors.
data "aws_ami" "ubuntu_arm" {
  most_recent = true
  owners      = ["099720109477"]
  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-arm64-server-*"]
  }
}

# ---------- NLB security group: who may call the service ----------
resource "aws_security_group" "nlb" {
  name        = "${var.name}-nlb"
  description = "public entry point"
  vpc_id      = var.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "nlb_in" {
  for_each          = { for pair in setproduct(var.allowed_client_cidrs, [80, 443]) : "${pair[0]}-${pair[1]}" => pair }
  security_group_id = aws_security_group.nlb.id
  cidr_ipv4         = each.value[0]
  ip_protocol       = "tcp"
  from_port         = each.value[1]
  to_port           = each.value[1]
}

resource "aws_vpc_security_group_egress_rule" "nlb_out" {
  security_group_id = aws_security_group.nlb.id
  cidr_ipv4         = var.vpc_cidr
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 443
}

# ---------- NGINX security group: only the NLB, plus SSH for Ansible ----------
resource "aws_security_group" "nginx" {
  name        = "${var.name}-nginx"
  description = "NGINX reverse proxies"
  vpc_id      = var.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "nginx_from_nlb" {
  for_each                     = toset(["80", "443"])
  security_group_id            = aws_security_group.nginx.id
  referenced_security_group_id = aws_security_group.nlb.id
  ip_protocol                  = "tcp"
  from_port                    = tonumber(each.value)
  to_port                      = tonumber(each.value)
}

# Without an NLB, clients reach the NGINX instances directly
resource "aws_vpc_security_group_ingress_rule" "nginx_direct" {
  for_each          = var.create_load_balancer ? {} : { for pair in setproduct(var.allowed_client_cidrs, [80, 443]) : "${pair[0]}-${pair[1]}" => pair }
  security_group_id = aws_security_group.nginx.id
  cidr_ipv4         = each.value[0]
  ip_protocol       = "tcp"
  from_port         = each.value[1]
  to_port           = each.value[1]
}

resource "aws_vpc_security_group_ingress_rule" "nginx_ssh" {
  for_each          = toset(var.admin_cidrs)
  security_group_id = aws_security_group.nginx.id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_vpc_security_group_egress_rule" "nginx_out" {
  security_group_id = aws_security_group.nginx.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# ---------- instances: one per AZ ----------
resource "aws_instance" "nginx" {
  count                  = var.instance_count
  ami                    = data.aws_ami.ubuntu_arm.id
  instance_type          = var.instance_type
  subnet_id              = var.subnet_ids[count.index % length(var.subnet_ids)]
  vpc_security_group_ids = [aws_security_group.nginx.id]
  key_name               = var.key_name

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 10
    encrypted   = true
  }

  tags = { Name = "nginx-${count.index + 1}", Role = "nginx" }

  lifecycle {
    ignore_changes = [ami]
  }
}

# ---------- NLB ----------
resource "aws_lb" "this" {
  count                            = var.create_load_balancer ? 1 : 0
  name                             = "${var.short_name}-nlb" # AWS limit: 32 characters
  load_balancer_type               = "network"
  internal                         = false
  subnets                          = var.subnet_ids
  security_groups                  = [aws_security_group.nlb.id]
  enable_cross_zone_load_balancing = true # an AZ with a dead NGINX still gets served by the other one
}

resource "aws_lb_target_group" "tcp" {
  for_each             = var.create_load_balancer ? toset(["80", "443"]) : toset([])
  name                 = "${var.short_name}-tg-${each.value}" # AWS limit: 32 characters
  port                 = tonumber(each.value)
  protocol             = "TCP" # TLS passes through; NGINX terminates it
  vpc_id               = var.vpc_id
  deregistration_delay = 15 # default 300 s makes the failover drill slow

  health_check {
    protocol            = "HTTP"
    port                = "80"
    path                = "/healthz"
    interval            = 10
    healthy_threshold   = 2
    unhealthy_threshold = 2 # ~20 s to take a dead NGINX out of rotation
  }
}

resource "aws_lb_target_group_attachment" "nginx" {
  for_each         = var.create_load_balancer ? { for pair in setproduct(["80", "443"], range(var.instance_count)) : "${pair[0]}-${pair[1]}" => pair } : {}
  target_group_arn = aws_lb_target_group.tcp[each.value[0]].arn
  target_id        = aws_instance.nginx[each.value[1]].id
  port             = tonumber(each.value[0])
}

resource "aws_lb_listener" "tcp" {
  for_each          = var.create_load_balancer ? toset(["80", "443"]) : toset([])
  load_balancer_arn = aws_lb.this[0].arn
  port              = tonumber(each.value)
  protocol          = "TCP"
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.tcp[each.value].arn
  }
}
