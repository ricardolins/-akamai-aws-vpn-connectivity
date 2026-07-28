terraform {
  required_version = ">= 1.5"

  required_providers {
    linode = {
      source  = "linode/linode"
      version = "~> 4.1"
    }
  }
}

provider "linode" {
  token = var.linode_token
  # v4beta is required for vpc_id/subnet_id on linode_lke_cluster and for tier = "enterprise".
  api_version = "v4beta"
}
