# TFLint configuration shared by both root modules.
# Usage (from terraform/): tflint --init && tflint --recursive --config "$(pwd)/.tflint.hcl"
config {
  call_module_type = "none"
}

plugin "terraform" {
  enabled = true
  preset  = "recommended"
}

plugin "aws" {
  enabled = true
  version = "0.50.0"
  source  = "github.com/terraform-linters/tflint-ruleset-aws"
}
