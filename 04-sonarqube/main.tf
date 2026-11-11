data "aws_vpc" "default" {
  default = true
}

# Existing SG from 02-nodes, so the build node can reach SonarQube over private IPs
data "aws_security_group" "nodes" {
  name   = "jenkins-lab-nodes"
  vpc_id = data.aws_vpc.default.id
}

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"]

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
}

resource "aws_key_pair" "sonarqube" {
  key_name   = "sonarqube-lab"
  public_key = var.public_key
}

resource "aws_security_group" "sonarqube" {
  name        = "sonarqube-lab"
  description = "SonarQube server"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description = "SonarQube UI from operator"
    from_port   = 9000
    to_port     = 9000
    protocol    = "tcp"
    cidr_blocks = [var.my_ip_cidr]
  }

  ingress {
    description     = "SonarQube from build node"
    from_port       = 9000
    to_port         = 9000
    protocol        = "tcp"
    security_groups = [data.aws_security_group.nodes.id]
  }

  ingress {
    description = "SSH from operator"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.my_ip_cidr]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_instance" "sonarqube" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = "t3.medium"
  key_name               = aws_key_pair.sonarqube.key_name
  vpc_security_group_ids = [aws_security_group.sonarqube.id]
  user_data              = file("${path.module}/sonarqube.sh")

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    volume_size = 20
    volume_type = "gp3"
  }

  tags = {
    Name = "sonarqube-server"
  }
}