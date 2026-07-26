terraform {
  backend "s3" {
    # bucket         = "tfstate-<org>"
    # key            = "eks/<cluster_name>/10-cluster/terraform.tfstate"
    # region         = "<region>"
    # dynamodb_table = "tfstate-lock"
  }
}
