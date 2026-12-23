# The OpenTofu this module needs, as a floor: it is called from other
# repositories at a commit, each on its own exact OpenTofu (their root
# versions.tf), and a module that named one version would refuse every caller
# on another. The root's block is the exact pin; see the root versions.tf.
language {
  compatible_with {
    opentofu = ">= 1.13"
  }
}

terraform {
  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "5.30.0"
    }
  }
}
