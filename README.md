# infra

The infrastructure behind forkcloser's websites, as code. One zone per domain the
organisation owns, one block per site; a pull request adds a site, and the apply on `main`
creates it. Nothing is configured by hand except what no API in this repository's reach
offers: the Cloudflare Pages GitHub App installed on the organisation, once, the two
environments on this repository, and the accounts and tokens themselves.

Two tools do the work, and both are run by the same recipes. OpenTofu holds what lives at
Cloudflare: the Pages project pulling a site's repository, and its custom domain.
[`dnsctl`](https://github.com/farcloser/dnsctl) holds DNS and the registrar: it makes deSEC
and Gandi match `zones.yaml`, the zone, its record sets, the delegation, and the DNSSEC key
published at the registrar. It is a tool directive in `.limen/tools/go.mod`, built by the
pinned toolchain. No third-party provider stands between us and either API; the Cloudflare
provider is Cloudflare's own.

This is the pilot. The `static-site` module lives here as a local directory while godolint
goes through it; once it stops moving it is extracted to a module repository referenced by
tag, and the recipes below to limen, leaving this repository its declarations.

## Layout

| Path | What |
|------|------|
| `zones.yaml` | Every domain and every record set. The file is the whole zone: a record set in DNS and not here is deleted on apply. A zone being moved to deSEC also carries a `phase`. |
| `versions.tf` | The OpenTofu and provider pins, the S3 backend on R2, and state encryption. |
| `backend.hcl` | The backend's bucket, key and R2 flags. The endpoint, which carries the account id, comes from the environment at `just init`. |
| `sites.tf` | One `static-site` module block per site. |
| `modules/static-site` | A Cloudflare Pages project pulling a GitHub repository on push, and its custom domain. |
| `.github/workflows/infra.yaml` | On push to `main`: plan in the `plan` environment, then, when the plan has changes, apply in `production` after the owner's approval. A pull request runs no plan. |

## Working on it

```bash
just lint         # the shared limen baseline, plus tofu fmt and validate
just test         # tofu validate without the backend, and dnsctl check on zones.yaml
just plan         # plan-sites, then plan-dns
just apply        # apply-sites, then apply-dns
just plan-sites   # the Cloudflare plan, to .build/tofu.plan
just apply-sites  # apply .build/tofu.plan, and only that
just plan-dns     # what dnsctl would change at deSEC and Gandi
just apply-dns    # make deSEC and Gandi match zones.yaml
just tokens-plan               # how the deSEC tokens zones.yaml names differ from what its zones imply
just tokens-apply <directory>  # set them; a new token's secret goes to a file there
just lock         # refresh provider hashes for every platform in the lock file
```

Plan and apply read every credential from the environment and nothing from the tree:

| Variable | What |
|----------|------|
| `CLOUDFLARE_ACCOUNT_ID`, `TF_VAR_cloudflare_account_id` | The account that owns the Pages projects and the state bucket. |
| `CLOUDFLARE_API_TOKEN` | Pages on that account, nothing else: Cloudflare Pages Read for a plan, Cloudflare Pages Edit for an apply. |
| `DESEC_API_TOKEN` | A deSEC token on this organisation's zones that may not create any. A plan's has `perm_write` false on its default policy. |
| `DESEC_CREATE_TOKEN` | A deSEC token whose only right is to create domains. Apply reads it when a zone in the file does not exist yet and refuses up front, before writing anything, when it is needed and absent; plan reports the creation without it. |
| `GANDI_PERSONAL_ACCESS_TOKEN` | A Gandi personal access token on this organisation's domains, nothing else: one that sees them for a plan, one that manages them for an apply. |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | An R2 token scoped to the state bucket: Object Read only for a plan, which then runs with `-lock=false` since the lock is a write; Object Read & Write for an apply. |
| `TF_VAR_state_passphrase` | The passphrase the state encryption key derives from. Every recipe that opens the backend needs it, `just init` included: OpenTofu computes the encryption settings before it opens the backend. `just lint` and `just test` do not. |

Both Cloudflare tokens are account API tokens, owned by the account rather than by whoever
made them; account API tokens verify at `/accounts/<id>/tokens/verify`, never at
`/user/tokens/verify`, which answers "Invalid API Token" for them:

- The bucket and its token come from the R2 page: **R2 → Create bucket**, named
  `forkcloser-tofu-state` as `backend.hcl` has it, with no jurisdiction, since a bucket in
  one answers at another endpoint than the one `just init` passes; then **R2 → Overview →
  Account Details → API Tokens → Manage → Create Account API token**, scoped to that
  bucket, which gives the access key id and the secret above. The secret is shown once.
- `CLOUDFLARE_API_TOKEN` comes from the account's settings, **Account settings → Access
  management → Account API tokens** (the older dashboard's **Manage account → Account API
  tokens**), never from the user's own **API tokens** page, which lists only tokens the
  user owns: Cloudflare Pages Read for `plan`, Cloudflare Pages Edit for `production`,
  nothing else.

In the workflow every secret is an environment's, and the repository level holds none. The
`plan` environment holds the read-only tokens, the account id and the passphrase; it admits
`main` alone and has no reviewer, so the plan is printed as soon as `main` moves. The
`production` environment holds the write tokens, the creation token, the account id and the
passphrase; it admits `main` alone and waits for the owner's approval, given with the plan
job's output in view. A push whose plan is empty, at Cloudflare and in DNS and at the
registrar, skips the apply job: the skip is there so that a push with nothing to apply
asks for no approval. Both jobs name the same secrets; the environment decides which value
a job gets. A pull request runs no plan: GitHub hands a secret a job names to any run in
the repository's own context, a pull request with a modified workflow included, so a token
every pull request reads is one any write account prints, whatever its scope. Pull requests
verify the tree: `just lint` and `just test`, which validate the OpenTofu configuration
without the backend and load and validate `zones.yaml`. What a merge changes at the
providers is shown by the plan on `main`, before the apply waits for approval.

The state is ciphertext in the bucket and the plan file is ciphertext on disk; OpenTofu is
set to refuse either unencrypted. Locking is the bucket's own conditional write.

`dnsctl` keeps no state: the file and the two services are compared on every run. Two deSEC
tokens keep creation apart from routine writes: the creation token is used for one call,
creating a zone, and nothing else ever carries that right. `dnsctl plan`
exits 2 when something would change, 0 when nothing would, as
`tofu plan -detailed-exitcode` does; the `plan` recipe accepts both from each, since a
plan with changes in it is the point of running one before an apply, and writes `true` to
`.build/changes` when either reported a change, `false` when neither did. `dnsctl plan`
exits 1 on a plan apply would refuse, as on any failure, and a plan that fails leaves no
`.build/changes`. Apply runs in the order the
DNSSEC chain needs: the zone, its record sets, the delegation, and only then the key at the
registrar, so a resolver never sees a signed delegation to a zone still served unsigned. A
zone whose delegation is already deSEC's is reconciled whole in one run, and one created
in that run has its key published in it; deSEC returns the keys on creation. A zone whose
delegation is not deSEC's yet does not take the delegation and the key in one run: it
moves by phases, below.

`just tokens-plan` and `just tokens-apply` act on the deSEC tokens `zones.yaml` names. It
names none, and both stop there.

## Adding a site

One block in `sites.tf`:

```hcl
module "example" {
  source = "./modules/static-site"

  account_id = var.cloudflare_account_id
  name       = "website-example"   # the Pages project, and its pages.dev hostname
  repository = "website-example"   # pulled from github.com/forkcloser on push
  zone       = "forkcloser.org"
  subname    = "example"           # example.forkcloser.org
}
```

And one record set in `zones.yaml`, the CNAME to the project's pages.dev name, absolute:

```yaml
      - subname: example
        type: CNAME
        ttl: 3600
        records: ["website-example.pages.dev."]
```

The content repository needs nothing from this one: Cloudflare pulls it on every push,
production from `main`, a preview per branch, serving its `site/` directory as committed.
One thing comes first: the Cloudflare Pages App on the organisation must have access to
the repository before the apply, because Cloudflare binds the repository to the project at
creation and never again; a project created before the access existed builds nothing, on
any push, and its hostname answers 522. The way back is to replace the project: bump the
block's `connection` (1 by default) and the apply destroys the project and its domain and
creates them again, with the connection made under the access that exists now.

## Adding a domain

One zone in `zones.yaml`, registrar `gandi`. When the domain's delegation is already
deSEC's, the first apply creates the zone at deSEC, writes its record sets, and publishes
the zone's signing key at Gandi.

A domain delegated elsewhere moves by its `phase` in the file, one apply a phase, with a
wait between them that is yours to keep: `dnsctl` holds no state and cannot time it.

| `phase` | What apply does |
|---------|-----------------|
| `staged` | Creates the zone at deSEC and writes its record sets. The registrar is not touched. |
| `unsigned` | Also withdraws every key at the registrar that deSEC does not have. |
| `delegated` | Also moves the delegation to deSEC's nameservers. |
| none | Also publishes deSEC's key. The zone is reconciled whole from here. |

A zone signed by another provider takes all four. A domain that was never signed starts
at `delegated` and loses the phase after the wait. A plan that would move the delegation
and publish or withdraw a key in one run is refused: `plan` prints a `! refused:` line and
exits 1, and `apply` writes nothing, for that zone or any other in the file. The waits,
and what to check before each step, are in dnsctl's
[moving a zone to deSEC](https://github.com/farcloser/dnsctl#moving-a-zone-to-desec).
