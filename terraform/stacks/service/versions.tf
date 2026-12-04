terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }

  # bucket, key and region come from infra.sh (terraform init -backend-config=...)
  backend "s3" {}
}

provider "aws" {
  region  = var.region
  profile = var.aws_profile

  default_tags {
    tags = merge(
      { Project = var.project, Environment = var.env, ManagedBy = "terraform", Stack = "service" },
      { Service = var.service }
    )
  }
}

variable "project" {
  type    = string
  default = "factory"
}

variable "env" {
  description = "Environment (dev, prod, ...): one VPC and one set of state files each"
  type        = string
}

variable "region" {
  type    = string
  default = "eu-west-1"
}

variable "aws_profile" {
  type    = string
  default = "indirkaric"
}
