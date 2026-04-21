variable "aws_region" {
  description = "AWS region to deploy all resources"
  type        = string
  default     = "us-east-1"

  validation {
    condition     = can(regex("^[a-z]{2}-[a-z]+-[0-9]$", var.aws_region))
    error_message = "aws_region must be a valid AWS region (e.g. us-east-1, eu-west-1)."
  }
}

variable "aws_profile" {
  description = "AWS CLI named profile to use"
  type        = string
  default     = "default"
}

variable "project_name" {
  description = "Project name used as a prefix for all resources (lowercase, hyphens only)"
  type        = string
  default     = "gitops-eks"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,20}[a-z0-9]$", var.project_name))
    error_message = "project_name must be 3-22 chars, lowercase letters, numbers and hyphens only."
  }
}

variable "environment" {
  description = "Deployment environment"
  type        = string
  default     = "dev"

  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "environment must be one of: dev, staging, prod."
  }
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC"
  type        = string
  default     = "10.0.0.0/16"

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 0))
    error_message = "vpc_cidr must be a valid IPv4 CIDR block."
  }
}

variable "private_subnet_cidrs" {
  description = "CIDR blocks for private subnets — one per AZ, count must match availability_zones"
  type        = list(string)
  default     = ["10.0.1.0/24", "10.0.2.0/24"]
}

variable "public_subnet_cidrs" {
  description = "CIDR blocks for public subnets — one per AZ, count must match availability_zones"
  type        = list(string)
  default     = ["10.0.101.0/24", "10.0.102.0/24"]
}

variable "availability_zones" {
  description = "Availability zones — must align with private/public subnet lists"
  type        = list(string)
  default     = ["us-east-1a", "us-east-1b"]

  validation {
    condition     = length(var.availability_zones) >= 2
    error_message = "At least 2 availability_zones are required for HA."
  }
}

variable "eks_cluster_version" {
  description = "Kubernetes version for the EKS cluster"
  type        = string
  default     = "1.31"

  validation {
    condition     = can(regex("^1\\.(2[8-9]|3[0-9])$", var.eks_cluster_version))
    error_message = "eks_cluster_version must be a supported EKS version such as '1.31'."
  }
}

variable "eks_public_access_cidrs" {
  description = "List of CIDR blocks allowed to reach the EKS public API endpoint. Use your office/VPN CIDR for production."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "node_group_instance_types" {
  description = "EC2 instance types for the EKS managed node group"
  type        = list(string)
  default     = ["t3.medium"]
}

variable "node_group_desired_size" {
  description = "Desired number of nodes in the EKS node group"
  type        = number
  default     = 2

  validation {
    condition     = var.node_group_desired_size >= 1
    error_message = "node_group_desired_size must be at least 1."
  }
}

variable "node_group_min_size" {
  description = "Minimum number of nodes in the EKS node group"
  type        = number
  default     = 1
}

variable "node_group_max_size" {
  description = "Maximum number of nodes in the EKS node group"
  type        = number
  default     = 4
}

variable "ecr_repo_name" {
  description = "Name of the ECR repository for the application image"
  type        = string
  default     = "myapp"
}

variable "github_org" {
  description = "GitHub organization or username owning the app repository"
  type        = string
}

variable "github_app_repo" {
  description = "GitHub repository name for application source code"
  type        = string
  default     = "app-repo"
}
# NOTE: github_gitops_repo removed — it was declared but never used in any resource (audit HIGH-08)
