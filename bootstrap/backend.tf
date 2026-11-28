# The bootstrap stores its own state in the bucket it creates. On the very
# first run bootstrap.sh sets this file aside, creates the bucket with local
# state, restores this file and migrates the state into the bucket.
terraform {
  backend "s3" {
    key          = "bootstrap/terraform.tfstate"
    use_lockfile = true
    encrypt      = true
    # bucket and region are passed with -backend-config by bootstrap.sh
  }
}
