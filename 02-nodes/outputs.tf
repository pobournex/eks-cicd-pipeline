output "jenkins_public_ip" {
  value = aws_instance.jenkins.public_ip
}

output "terraform_node_public_ip" {
  value = aws_instance.terraform_node.public_ip
}

output "jenkins_url" {
  value = "http://${aws_instance.jenkins.public_ip}:8080"
}