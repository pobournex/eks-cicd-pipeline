variable "region" {
  type    = string
  default = "us-east-2"
}

variable "my_ip_cidr" {
  type        = string
  description = "Your public IP as /32, allowed to reach SonarQube and SSH"
}

variable "public_key" {
  type        = string
  description = "SSH public key for the SonarQube server"
}