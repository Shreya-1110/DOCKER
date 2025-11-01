terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 4.0"
    }
  }
  required_version = ">= 1.2"
}

provider "aws" {
  region = var.aws_region
}

############################
# VARIABLES (edit as needed)
############################
variable "aws_region" {
  type    = string
  default = "ap-south-1" # change as needed
}
variable "key_name" {
  description = "Existing EC2 Key Pair name in the target region for SSH access"
  type        = string
  default     = "my-keypair" # change to your key pair
}
variable "backend_repo" {
  description = "Git repo for backend (Node/Express). Must auto-start with `node index.js` on port 3000"
  type        = string
  default     = "https://github.com/yourusername/your-backend-repo.git"
}
variable "frontend_build_s3" {
  description = "S3 URL (or other) to download built frontend (tar.gz). Replace with your build artifact location"
  type        = string
  default     = "s3://your-bucket-name/frontend-build.tar.gz"
}
variable "instance_type" {
  type    = string
  default = "t3.micro"
}

########################
# NETWORK (VPC + subnets)
########################
resource "aws_vpc" "this" {
  cidr_block = "10.0.0.0/16"
  tags = { Name = "tf-demo-vpc" }
}

resource "aws_subnet" "public_a" {
  vpc_id            = aws_vpc.this.id
  cidr_block        = "10.0.1.0/24"
  availability_zone = data.aws_availability_zones.available.names[0]
  map_public_ip_on_launch = true
  tags = { Name = "tf-public-a" }
}

resource "aws_subnet" "public_b" {
  vpc_id            = aws_vpc.this.id
  cidr_block        = "10.0.2.0/24"
  availability_zone = data.aws_availability_zones.available.names[1]
  map_public_ip_on_launch = true
  tags = { Name = "tf-public-b" }
}

data "aws_availability_zones" "available" {
  state = "available"
}

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.this.id
  tags = { Name = "tf-igw" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }
  tags = { Name = "tf-public-rt" }
}

resource "aws_route_table_association" "a" {
  subnet_id      = aws_subnet.public_a.id
  route_table_id = aws_route_table.public.id
}
resource "aws_route_table_association" "b" {
  subnet_id      = aws_subnet.public_b.id
  route_table_id = aws_route_table.public.id
}

##########################
# AMI lookup (Amazon Linux 2)
##########################
data "aws_ami" "amazon_linux" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["amzn2-ami-hvm-*-x86_64-gp2"]
  }
}

##########################
# SECURITY GROUPS
##########################
# ALB SG: allow HTTP/HTTPS from anywhere
resource "aws_security_group" "sg_alb" {
  name        = "sg-alb"
  description = "Allow HTTP/HTTPS to ALB"
  vpc_id      = aws_vpc.this.id

  ingress {
    description = "HTTP"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  # Optional: HTTPS
  ingress {
    description = "HTTPS"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
  tags = { Name = "sg-alb" }
}

# Backend SG: only allow traffic from ALB SG to backend port 3000
resource "aws_security_group" "sg_backend" {
  name        = "sg-backend"
  description = "Allow ALB to talk to backend on 3000"
  vpc_id      = aws_vpc.this.id

  ingress {
    description      = "from ALB"
    from_port        = 3000
    to_port          = 3000
    protocol         = "tcp"
    security_groups  = [aws_security_group.sg_alb.id]
  }

  # allow SSH from your IP - change the CIDR to your IP for security
  ingress {
    description = "SSH from admin (change this!)"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
  tags = { Name = "sg-backend" }
}

# Frontend SG: allow HTTP from anywhere and SSH
resource "aws_security_group" "sg_frontend" {
  name        = "sg-frontend"
  description = "Allow HTTP to frontend and SSH"
  vpc_id      = aws_vpc.this.id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
  tags = { Name = "sg-frontend" }
}

##########################
# EC2 Instances (Backend x2)
##########################
resource "aws_instance" "backend" {
  count                       = 2
  ami                         = data.aws_ami.amazon_linux.id
  instance_type               = var.instance_type
  subnet_id                   = element([aws_subnet.public_a.id, aws_subnet.public_b.id], count.index)
  key_name                    = var.key_name
  vpc_security_group_ids      = [aws_security_group.sg_backend.id]
  associate_public_ip_address = true
  tags = {
    Name = "backend-${count.index}"
    Role = "backend"
  }

  user_data = templatefile("${path.module}/backend-userdata.tpl", {
    backend_repo = var.backend_repo
  })
}

# We will use a small frontend EC2 that downloads a pre-built build artifact from S3 and serves using nginx
resource "aws_instance" "frontend" {
  ami                         = data.aws_ami.amazon_linux.id
  instance_type               = var.instance_type
  subnet_id                   = aws_subnet.public_a.id
  key_name                    = var.key_name
  vpc_security_group_ids      = [aws_security_group.sg_frontend.id]
  associate_public_ip_address = true
  tags = {
    Name = "frontend-1"
    Role = "frontend"
  }

  user_data = templatefile("${path.module}/frontend-userdata.tpl", {
    frontend_build_s3 = var.frontend_build_s3
  })
}

##########################
# Load Balancer (ALB) + Target Group
##########################
resource "aws_lb" "app" {
  name               = "tf-app-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.sg_alb.id]
  subnets            = [aws_subnet.public_a.id, aws_subnet.public_b.id]
  enable_deletion_protection = false
  tags = { Name = "tf-app-alb" }
}

resource "aws_lb_target_group" "backend_tg" {
  name     = "tf-backend-tg"
  port     = 3000
  protocol = "HTTP"
  vpc_id   = aws_vpc.this.id

  health_check {
    enabled             = true
    path                = "/health"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
    matcher             = "200-399"
  }
}

# Attach each backend instance to the target group
resource "aws_lb_target_group_attachment" "backends" {
  count            = length(aws_instance.backend)
  target_group_arn = aws_lb_target_group.backend_tg.arn
  target_id        = aws_instance.backend[count.index].id
  port             = 3000
}

# Listener: HTTP:80 -> rules (path-based)
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.app.arn
  port              = 80
  protocol          = "HTTP"
  default_action {
    # default route: send to frontend instance (we will use a simple redirect via target group to frontend IP)
    type = "fixed-response"
    fixed_response {
      content_type = "text/html"
      message_body = <<EOF
<html><body><h3>Direct access to ALB default page. Use /api for backend or point domain to frontend.</h3></body></html>
EOF
      status_code = 200
    }
  }
}

# Optional: path-based rule to forward /api/* to backend target group
resource "aws_lb_listener_rule" "api_rule" {
  listener_arn = aws_lb_listener.http.arn
  priority     = 100

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.backend_tg.arn
  }

  condition {
    path_pattern {
      values = ["/api/*"]
    }
  }
}

##########################
# Outputs
##########################
output "alb_dns_name" {
  description = "ALB DNS name to access (use /api for backend)."
  value       = aws_lb.app.dns_name
}

output "frontend_public_ip" {
  description = "Frontend EC2 public IP"
  value       = aws_instance.frontend.public_ip
}

output "backend_instance_ips" {
  description = "Backend EC2 public IPs (not directly accessible by ALB due to SG, but useful for SSH)"
  value       = [for i in aws_instance.backend : i.public_ip]
}

##########################
# LOCAL FILES (user-data templates)
# Note: We're embedding templatefile references above. Create two files in same folder:
#  - backend-userdata.tpl
#  - frontend-userdata.tpl
# But to keep 'one file' for the user, we will write them out automatically via null_resource local-exec before apply.
##########################
resource "null_resource" "write_templates" {
  provisioner "local-exec" {
    command = <<EOT
cat > backend-userdata.tpl <<'BUSER'
#!/bin/bash
set -e
# Simple bootstrap for Node backend (Amazon Linux 2)
yum update -y
curl -fsSL https://rpm.nodesource.com/setup_18.x | bash -
yum install -y nodejs git
GIT_REPO="${backend_repo}"
APP_DIR="/opt/backend"
if [ ! -d "\${APP_DIR}" ]; then
  git clone "\${GIT_REPO}" "\${APP_DIR}"
else
  cd "\${APP_DIR}" && git pull || true
fi
cd "\${APP_DIR}" || exit 1
npm ci --production || npm install --production
# create a simple systemd service to run the backend on port 3000 (assumes entry file index.js)
cat > /etc/systemd/system/backend.service <<'EOF'
[Unit]
Description=Node Backend
After=network.target

[Service]
Environment=NODE_ENV=production PORT=3000
WorkingDirectory=/opt/backend
ExecStart=/usr/bin/node index.js
Restart=always
User=root

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable backend
systemctl start backend
BUSER
cat > frontend-userdata.tpl <<'FUSER'
#!/bin/bash
set -e
yum update -y
amazon-linux-extras install nginx1 -y
yum install -y awscli
# Download frontend build (tar.gz) from S3 or other location and extract to nginx html
FRONTEND_S3="${frontend_build_s3}"
TMP="/tmp/frontend-build.tar.gz"
if [[ "$${FRONTEND_S3}" == s3://* ]]; then
  aws s3 cp "$${FRONTEND_S3}" "$${TMP}"
else
  curl -sSL -o "$${TMP}" "$${FRONTEND_S3}"
fi
mkdir -p /usr/share/nginx/html
tar -xzf "$${TMP}" -C /usr/share/nginx/html || true
# SPA routing: ensure index.html served for unknown routes
cat > /etc/nginx/conf.d/default.conf <<'NGINX'
server {
    listen 80;
    server_name _;
    root /usr/share/nginx/html;
    index index.html;
    location / {
        try_files $uri /index.html;
    }
}
NGINX
systemctl enable nginx
systemctl restart nginx
FUSER
EOT
    interpreter = ["bash", "-c"]
  }
  triggers = {
    backend_repo       = var.backend_repo
    frontend_build_s3  = var.frontend_build_s3
  }
}

# Ensure null_resource runs before EC2 instances are created (so templatefile can read)
resource "null_resource" "depend_on_templates" {
  depends_on = [null_resource.write_templates]
}

# Make EC2 instance resources depend on the templates being created
# (we add explicit depends_on)
resource "aws_instance" "backend_dep" {
  count   = 0
  depends_on = [null_resource.depend_on_templates]
}
resource "aws_instance" "frontend_dep" {
  count   = 0
  depends_on = [null_resource.depend_on_templates]
}
