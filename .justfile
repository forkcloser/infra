# This file is the project's own.
# Add recipes leveraging provided `do` ready-made recipes, or create your own.
# The import must be kept: it mounts every shared limen task under `just do ...`.
import '.limen/just/main.just'
import '.limen/just/lib.just'

# The FIRST recipe defined here becomes `just`'s default.
lint: do::lint::default fmt-check validate
fix: do::fix::default fmt
test: validate check
security: do::security::default

dnsctl := '"$LIMEN_BUILD/tools/dnsctl"'
tofu_plan := '"$LIMEN_BUILD/tofu.plan"'

# Initialise the backend. The endpoint carries the account id, so it comes
# from the environment rather than the tree; the rest is backend.hcl.
# Initialise OpenTofu with the state backend on R2.
init:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${CLOUDFLARE_ACCOUNT_ID:?set CLOUDFLARE_ACCOUNT_ID to the account that owns the state bucket}"
    : "${TF_VAR_state_passphrase:?set TF_VAR_state_passphrase to the state encryption passphrase}"
    tofu init -input=false -backend-config=backend.hcl \
        -backend-config="endpoints={s3=\"https://${CLOUDFLARE_ACCOUNT_ID}.r2.cloudflarestorage.com\"}" \
        -lockfile=readonly

# The zones file, loaded and validated by dnsctl; no token, no network.
check: (_go-tool "dnsctl" "github.com/farcloser/dnsctl/cmd/dnsctl")
    {{ dnsctl }} check zones.yaml

# $LIMEN_BUILD/changes says true when either half would change something, false when
# neither did, and is what to gate on; _no-verdict comes first, so a plan that fails
# leaves no verdict from the one before.
# What an apply would change, at Cloudflare, deSEC and the registrar.
plan: _no-verdict plan-sites plan-dns
    #!/usr/bin/env bash
    set -euo pipefail
    sites=$(< "$LIMEN_BUILD/changes-sites")
    dns=$(< "$LIMEN_BUILD/changes-dns")
    if [ "$sites" = false ] && [ "$dns" = false ]; then echo false; else echo true; fi > "$LIMEN_BUILD/changes"

_no-verdict:
    rm -f "$LIMEN_BUILD/changes" "$LIMEN_BUILD/changes-sites" "$LIMEN_BUILD/changes-dns"

# Apply the saved Cloudflare plan, then make deSEC and the registrar match the zones file.
apply: apply-sites apply-dns

# The state lock is waited for, not failed on: two runs can meet on it.
# The Cloudflare plan, written to a file apply-sites takes as it is; whether it
# changes anything is recorded, as plan-dns records its own.
plan-sites: init
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p "$LIMEN_BUILD"
    status=0
    tofu plan -input=false -lock-timeout=5m -detailed-exitcode -out={{ tofu_plan }} || status=$?
    case "$status" in
        0) echo false > "$LIMEN_BUILD/changes-sites" ;;
        2) echo true > "$LIMEN_BUILD/changes-sites" ;;
        *) exit "$status" ;;
    esac

# Takes only the saved plan, never a fresh one, so what was reviewed is what runs.
# Apply the saved Cloudflare plan.
apply-sites:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${TF_VAR_state_passphrase:?set TF_VAR_state_passphrase to the state encryption passphrase}"
    test -f {{ tofu_plan }}
    tofu apply -input=false -lock-timeout=5m {{ tofu_plan }}

# A plan with changes in it is the recipe doing its job, not a failure: the 2 dnsctl
# exits with when something would change is recorded, not returned.
# What an apply would change at deSEC and the registrar.
plan-dns: (_go-tool "dnsctl" "github.com/farcloser/dnsctl/cmd/dnsctl")
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p "$LIMEN_BUILD"
    status=0
    {{ dnsctl }} plan zones.yaml || status=$?
    case "$status" in
        0) echo false > "$LIMEN_BUILD/changes-dns" ;;
        2) echo true > "$LIMEN_BUILD/changes-dns" ;;
        *) exit "$status" ;;
    esac

# Make deSEC and the registrar match the zones file.
apply-dns: (_go-tool "dnsctl" "github.com/farcloser/dnsctl/cmd/dnsctl")
    {{ dnsctl }} apply zones.yaml

# Reads DESEC_ADMIN_TOKEN, which may manage every token of the account: never give it
# to a workflow.
# How the deSEC tokens zones.yaml names differ from the rights its zones imply.
tokens-plan: (_go-tool "dnsctl" "github.com/farcloser/dnsctl/cmd/dnsctl")
    {{ dnsctl }} tokens plan zones.yaml || [ $? -eq 2 ]

# A new token's secret is written once, to its own file under `secrets`, which must be
# outside every repository; move it where its runs read it, then delete the file.
# Give those tokens their rights, creating the ones the account lacks.
tokens-apply secrets: (_go-tool "dnsctl" "github.com/farcloser/dnsctl/cmd/dnsctl")
    {{ dnsctl }} tokens apply zones.yaml --secrets-dir={{ quote(secrets) }}

# Validation needs the provider and the module, not the backend or its credentials.
validate:
    tofu init -input=false -backend=false -lockfile=readonly
    tofu validate

fmt:
    tofu fmt -recursive

fmt-check:
    tofu fmt -check -diff -recursive

# Record provider hashes for every platform CI and a laptop run on, so the
# lock file verifies the download wherever it happens.
# Refresh the provider hashes in .terraform.lock.hcl.
lock:
    tofu providers lock -platform=linux_amd64 -platform=linux_arm64 -platform=darwin_arm64
