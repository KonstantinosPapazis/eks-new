variable "region" { type = string }
variable "cluster_name" { type = string }

variable "platform_repo_url" {
  type    = string
  default = "https://git.example.com/platform/eks-platform.git"
}

variable "platform_repo_revision" {
  type    = string
  default = "main"
}
