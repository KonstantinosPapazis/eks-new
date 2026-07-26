variable "region" { type = string }
variable "cluster_name" { type = string }
variable "private_subnet_ids" { type = list(string) }

variable "system_instance_types" {
  type    = list(string)
  default = ["m6i.large"]
}
