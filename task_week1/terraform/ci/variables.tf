# Inputs. All have defaults, so no terraform.tfvars is needed; override with -var or a tfvars file.

variable "region" {
  description = "AWS region for ECR"
  type        = string
  default     = "us-east-1"
}

variable "project" {
  description = "Prefix for resource names (ECR repos become <project>/<name>)"
  type        = string
  default     = "devops-lab"
}

variable "repositories" {
  description = "One ECR repository per image. Add the next app's images here (e.g. python-backend)."
  type        = list(string)
  default     = ["node-frontend", "node-backend", "python-frontend", "python-backend", "go-frontend", "go-backend", "java-frontend", "java-backend", "dotnet-frontend", "dotnet-backend"]
}

variable "keep_images" {
  description = "How many commit builds (images without a v1.2.3 tag) to keep per repository"
  type        = number
  default     = 10
}

variable "github_repo" {
  description = "GitHub repository allowed to assume the role, as owner/name"
  type        = string
  default     = "MortimerN4h/devops-lab"
}

variable "github_repo_with_ids" {
  description = <<-EOT
    The same repo in GitHub's newer OIDC "sub" format: owner@ownerID/name@repoID.
    GitHub adds the numeric IDs so a deleted or renamed repo cannot be re-created by someone else
    under the same name and inherit our AWS access. Read the real value from CloudTrail
    (AssumeRoleWithWebIdentity event -> userName).
  EOT
  type        = string
  default     = "MortimerN4h@159760215/devops-lab@1462580632"
}

variable "app_instance_name" {
  description = "Name tag of the app server (terraform/app). The deploy job may run commands ONLY there."
  type        = string
  default     = "devops-app"
}

variable "github_branch" {
  description = "Only workflows running on this branch may assume the role"
  type        = string
  default     = "main"
}

variable "keep_releases" {
  description = "How many released versions (tags v1.2.3) to keep per repository = how far back a rollback can go"
  type        = number
  default     = 30
}

variable "release_apps" {
  description = "Apps that may be released with a git tag <app>-v<x.y.z> (see .github/workflows/release.yml)"
  type        = list(string)
  default     = ["node", "python", "go", "java", "dotnet"]
}
