variable "region" {
  description = "AWS region"
  type        = string
  default     = "us-east-2"
}

variable "my_ip_cidr" {
  description = "Your public IP in CIDR form; only this IP can reach SSH and Jenkins"
  type        = string
}

variable "public_key" {
  description = "SSH public key for the servers"
  type        = string
}