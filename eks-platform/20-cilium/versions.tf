terraform {
  required_version = ">= 1.9"
  required_providers {
    aws  = { source = "hashicorp/aws", version = "~> 6.56" }
    helm = { source = "hashicorp/helm", version = "~> 3.2" }
  }
}

provider "aws" {
  region = var.region
}

data "aws_eks_cluster" "this" { name = var.cluster_name }

# helm provider 3.x: kubernetes/exec are attribute objects, not blocks
provider "helm" {
  kubernetes = {
    host                   = data.aws_eks_cluster.this.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", var.cluster_name, "--region", var.region]
    }
  }
}
