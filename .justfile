# This file is the project's own.
# Add recipes leveraging provided `do` ready-made recipes, or create your own.
# The import must be kept: it mounts every shared limen task under `just do ...`.
import '.limen/just/main.just'

# The FIRST recipe defined here becomes `just`'s default.
lint: do::lint::default do::lint::go::default fmt-check validate
fix: do::fix::default do::fix::go::default fmt
test: do::test::go::default validate check
security: do::security::default do::security::go::default

# Every recipe below runs the tofu this repository pins through aqua, on the
# hermetic PATH main.just sets, never a host install; dnsctl is built from
# this module at the commit checked out.

# Initialise the backend. The endpoint carries the account id, so it comes
# from the environment rather than the tree; the rest is backend.hcl.
#
# tofu computes the encryption block before it opens a backend: without the
# passphrase it stops on "Unable to compute static value", which names
# neither the variable to set nor the state.
init:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${CLOUDFLARE_ACCOUNT_ID:?set CLOUDFLARE_ACCOUNT_ID to the account that owns the state bucket}"
    : "${TF_VAR_state_passphrase:?set TF_VAR_state_passphrase to the state encryption passphrase}"
    tofu init -input=false -backend-config=backend.hcl \
        -backend-config="endpoints={s3=\"https://${CLOUDFLARE_ACCOUNT_ID}.r2.cloudflarestorage.com\"}" \
        -lockfile=readonly

# What an apply would change: the Cloudflare plan written to a file, then
# the DNS and registrar diff. A plan with changes in it is the recipe doing
# its job, not a failure, so the 2 that tofu plan -detailed-exitcode and
# dnsctl plan exit with when something would change is accepted here;
# build/changes says true when either did, false when neither, and is what
# to gate on.
#
# The plan takes the state lock. Pull requests plan in parallel, one
# concurrency group per ref, and Renovate opens siblings together, so two
# plans meet on the lock routinely; tofu's default is to fail at once on a
# held lock, so the loser waits instead, well past the longest plan. The
# apply waits the same way: a push to main can meet a pull request's plan.
#
# _no-verdict comes first: a plan that fails, in a dependency as in the
# body, leaves no verdict from the one before.
plan: _no-verdict init dnsctl
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p build
    changes=false
    report() {
        local status=0
        "$@" || status=$?
        case "$status" in
            0) ;;
            2) changes=true ;;
            *) exit "$status" ;;
        esac
    }
    report tofu plan -input=false -lock-timeout=5m -detailed-exitcode -out=build/tofu.plan
    report build/dnsctl plan zones.yaml
    echo "$changes" > build/changes

_no-verdict:
    rm -f build/changes

# Apply takes only the saved Cloudflare plan, never a fresh one, so what
# was reviewed is what runs; then DNS and the registrar follow the file.
# Order matters once: the Pages custom domain validates against the CNAME,
# and Cloudflare retries that validation on its own.
apply: dnsctl
    #!/usr/bin/env bash
    set -euo pipefail
    : "${TF_VAR_state_passphrase:?set TF_VAR_state_passphrase to the state encryption passphrase}"
    test -f build/tofu.plan
    tofu apply -input=false -lock-timeout=5m build/tofu.plan
    build/dnsctl apply zones.yaml

dnsctl:
    mkdir -p build
    go build -o build/dnsctl ./cmd/dnsctl

# The zones file, loaded and validated by dnsctl; no token, no network.
check: dnsctl
    build/dnsctl check zones.yaml

# Validation needs the provider but not the backend or its credentials.
validate:
    tofu init -input=false -backend=false -lockfile=readonly
    tofu validate

fmt:
    tofu fmt -recursive

fmt-check:
    tofu fmt -check -diff -recursive

# Record provider hashes for every platform CI and a laptop run on, so the
# lock file verifies the download wherever it happens. Both inits above
# take -lockfile=readonly: without it an init rewrites the file with what
# it learns at install, in a lint as in a plan.
lock:
    tofu providers lock -platform=linux_amd64 -platform=linux_arm64 -platform=darwin_arm64
