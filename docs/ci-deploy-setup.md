# Tutorial: setting up CI/CD for an app (single environment)

Step-by-step guide to let GitHub Actions deploy an app automatically, over WireGuard, through a
locked-down SSH command — no port other than WireGuard is ever exposed to the internet, no tag, no
approval gate: push to `main` and it deploys.

Worked example throughout: **myapp**, a small app with its own MySQL and Redis.

This is an alternative to deploying with `playbooks/apps.yml` and `vars/apps.yml` — `ci_deploy`
runs its own independent accounts, compose stack and WireGuard peers per site. It does not require
or build on an existing `apps.yml` entry. Deploying an app by hand first?
[`docs/apps-deploy-setup.md`](apps-deploy-setup.md).

This tutorial is more advanced than the other two: it touches GitHub Actions, SSH key
restrictions, and a second WireGuard tunnel used only by CI. If you're new to this project,
deploying your first app by hand is a gentler starting point.

See [`docs/playbooks.md`](playbooks.md#ci_deployyml) for the full validation checklist and the
operational runbook (rollback, key rotation, leak response).

## How it works

```
GitHub Actions ──WireGuard (UDP, encrypted + PSK)──► VPS (wg0)
                                                        │
                                                  SSH (restricted key)
                                                        │
                                       sudo deploy-myapp.sh production <digest>
                                                        │
                           docker login (myapp's token) → pull → compose up → healthcheck
```

Three independent layers of containment, each one narrower than the last:

1. **The VPN tunnel** — the only way in. Nothing about `ci_deploy` is reachable without it.
2. **The SSH key** — even once inside the tunnel, this key can run exactly one command: the
   deploy script for this one site and environment. It can't open a shell, forward a port, or run
   anything else.
3. **The script** — runs as root, but only ever acts on an image **digest** (a cryptographic hash
   that uniquely identifies one exact image build, e.g. `sha256:abc123...`) that it has itself
   validated. A digest, unlike a tag like `latest`, can't be silently swapped out later.

Nothing here forces a second environment, a tag, or an approval step — those are choices, not
requirements of `roles/ci_deploy`. See *Going further* at the end for what changes if you want
them later.

## Prerequisites

- `bootstrap.yml` already applied to the VPS at least once. `ci_deploy` extends it (new accounts,
  firewall rules, an sshd drop-in) but does not install Docker, create the Traefik network, or set
  up WireGuard itself — `playbooks/ci_deploy.yml` checks for these and fails with a clear message
  if `bootstrap.yml` never ran, rather than failing deep inside some later task.
- Your app builds into a Docker image and exposes an HTTP health endpoint — the URL the deploy
  script polls to decide whether to keep a deploy or roll it back automatically. MyApp already has
  one at `/api/health:3000`.
- `gh` CLI installed and `gh auth login` done on your workstation, if you want Ansible to push the
  GitHub secrets for you (Step 7 has a manual alternative).

## Step 1 — Generate the keys (on your workstation, never on the VPS)

Run `scripts/gen-wireguard-peer.sh` (`.ps1` on Windows), option 3, `ci_deploy`. It generates the
SSH keypair, the WireGuard keypair, and the pre-shared key (PSK — an extra shared secret layered
on top of WireGuard's own key exchange, for defense in depth). Together these are the only
identity the CI ever gets. The script writes two files to `scripts/result/<site>-<env>/`:

- `<site>-<env>.yml` — the `vault_ci_deploy_ssh_*` / `vault_ci_deploy_wg_*` entries for Step 3,
  plus the `wireguard_peers` block for Step 6.
- `<site>-<env>.conf` — the CI's WireGuard client config, pasted as-is into the `WG_CONFIG`
  GitHub secret in Step 7.

Keep the folder around until both the vault (Step 3) and the GitHub secrets (Step 7) are filled
in — it's the only copy of these private keys. Delete it once they are:
`rm -rf scripts/result/<site>-<env>/`.

## Step 2 — GHCR token

GitHub → **Settings → Developer settings → Personal access tokens (classic)** → scope
`read:packages` only, with an expiration (6–12 months is reasonable). This is the token the VPS
uses to *pull* the myapp image — read-only, specific to myapp, never shared with another app.

## Step 3 — Store secrets in the vault

```bash
ansible-vault edit inventory/group_vars/all/vault.yml
```

Paste the `vault_ci_deploy_ssh_*` / `vault_ci_deploy_wg_*` lines from Step 1's
`<site>-<env>.yml` as-is, then add the rest by hand:

```yaml
vault_ci_deploy_ghcr_user_myapp: "<your GitHub account>"
vault_ci_deploy_ghcr_token_myapp: "<token from step 2>"

# Generated once, referenced twice below — avoids the password drifting out of sync between
# MYSQL_PASSWORD and DATABASE_URL.
vault_ci_deploy_mysql_password_myapp_production: "<generate: openssl rand -base64 24>"

vault_ci_deploy_app_env_myapp_production:
  MYSQL_DATABASE: myapp
  MYSQL_USER: myapp
  MYSQL_PASSWORD: "{{ vault_ci_deploy_mysql_password_myapp_production }}"
  MYSQL_ROOT_PASSWORD: "<generate: openssl rand -base64 24>"
  DATABASE_URL: "mysql://myapp:{{ vault_ci_deploy_mysql_password_myapp_production }}@mysql:3306/myapp"
  REDIS_URL: "redis://redis:6379"
  ENCRYPTION_KEY: "<generate: openssl rand -base64 32>"
  JWT_SECRET: "<generate: openssl rand -base64 32>"
  LIBRARY_ROOT_PATH: /books
```

`vars/ci_deploy/myapp/compose.yml.j2` (Step 5) puts `env_file: app.env` on `app`, `mysql` and
`redis` alike — one file, loaded by all three, so this dict has to carry every variable any of
them need. Note that `mysql`/`redis` in `DATABASE_URL`/`REDIS_URL` are **service names**, not IPs
or `localhost` — Docker resolves them over the network the compose file declares, so the hostname
`mysql` just means "the `mysql` service in this same compose stack." Never reuse the placeholder
secret values from a dev `docker-compose.yml` here.

## Step 4 — Declare the site in `vars/ci_deploy.yml`

Copy `examples/ci_deploy.yml` to `vars/ci_deploy.yml` if this is your first site, otherwise add an
entry to the existing `ci_deploy_sites` list. One site, one environment:

```yaml
ci_deploy_sites:
  - name: myapp
    image: "ghcr.io/<account>/myapp"    # lowercase only
    github_repo: "<account>/myapp"      # only needed for --tags github
    ghcr_user: "{{ vault_ci_deploy_ghcr_user_myapp }}"
    ghcr_token: "{{ vault_ci_deploy_ghcr_token_myapp }}"
    envs:
      - name: production
        user: deploy-myapp-production
        host: "myapp.{{ domain }}"   # see the DNS note just below
        private: false
        alert: critical
        ci_peer_ip: "10.0.3.2"       # a free address in wireguard_ci_subnet
        ssh_pubkey: "{{ vault_ci_deploy_ssh_pubkey_myapp_production }}"
        ssh_privkey: "{{ vault_ci_deploy_ssh_privkey_myapp_production }}"
        wg_privkey: "{{ vault_ci_deploy_wg_privkey_myapp_production }}"
        wg_psk: "{{ vault_ci_deploy_wg_psk_myapp_production }}"
        app_env: "{{ vault_ci_deploy_app_env_myapp_production }}"
```

`alert` is optional — `warning`/`critical` adds a Prometheus `ContainerDown` rule for this
environment (see `roles/monitoring/templates/rules.yml.j2`); leave it out for no alert.

**DNS, for the `host:` value** — easy to miss, so called out on its own. The certresolver
(`letsencrypt`, DNS-01 via Cloudflare — see `roles/traefik/templates/traefik.yml.j2`) can issue a
certificate for any hostname without a DNS record pointing anywhere, since the challenge talks
directly to the Cloudflare API. But the record still has to exist for traffic to actually reach
Traefik once the certificate is issued. `myapp.{{ domain }}` above is a single-level subdomain,
already covered by the wildcard DNS record and ACME SAN `roles/traefik` registers for every app —
nothing to add. A different pattern (`app.myapp.{{ domain }}`) would need its own DNS record
instead.

## Step 5 — The compose file

MyApp needs its own compose file — it has its own MySQL and Redis, while the generic role
template only ships `app` + Postgres. It lives at **`vars/ci_deploy/myapp/compose.yml.j2`**, not
inside `roles/ci_deploy/`: `vars/` is gitignored (like `vars/ci_deploy.yml` itself), so myapp's own
stack never gets committed to this public repo's generic role. `roles/ci_deploy/tasks/stack.yml`
looks there first, by site name, before falling back to its generic template.

Copy `examples/ci_deploy/compose.yml.j2` to `vars/ci_deploy/myapp/compose.yml.j2` and adapt it to
your stack:

```yaml
# vars/ci_deploy/myapp/compose.yml.j2
name: ci-deploy-{{ site.name }}-{{ env.name }}

services:
  app:
    container_name: ci-deploy-{{ site.name }}-{{ env.name }}-app
    image: ${IMAGE:?IMAGE missing — deploy from the CI first}
    restart: unless-stopped
    env_file: app.env
    depends_on:
      mysql: { condition: service_healthy }
      redis: { condition: service_healthy }
    volumes:
      - books:/books
      - server-data:/app/data
    networks: [{{ traefik_network }}, internal]
    healthcheck:
      test: ["CMD", "node", "-e", "fetch('http://127.0.0.1:3000/api/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"]
      interval: 10s
      timeout: 5s
      retries: 3
      start_period: 60s
    labels:
      traefik.enable: "true"
      traefik.docker.network: {{ traefik_network }}
      traefik.http.routers.ci-deploy-{{ site.name }}-{{ env.name }}.rule: "Host(`{{ env.host }}`)"
      traefik.http.routers.ci-deploy-{{ site.name }}-{{ env.name }}.entrypoints: websecure
      traefik.http.routers.ci-deploy-{{ site.name }}-{{ env.name }}.tls: "true"
      traefik.http.services.ci-deploy-{{ site.name }}-{{ env.name }}.loadbalancer.server.port: "3000"
{% if traefik_acme_enabled %}
      traefik.http.routers.ci-deploy-{{ site.name }}-{{ env.name }}.tls.certresolver: letsencrypt
{% endif %}
{% if env.private | default(false) %}
      traefik.http.routers.ci-deploy-{{ site.name }}-{{ env.name }}.middlewares: private-only@file
{% endif %}

  mysql:
    image: mysql:8
    restart: unless-stopped
    env_file: app.env
    volumes: [mysql-data:/var/lib/mysql]
    networks: [internal]
    healthcheck:
      test: ["CMD", "mysqladmin", "ping", "-h", "localhost"]
      interval: 10s
      timeout: 5s
      retries: 10

  redis:
    image: redis:7-alpine
    restart: unless-stopped
    volumes: [redis-data:/data]
    networks: [internal]
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 10s
      timeout: 5s
      retries: 10

volumes:
  books: {}
  server-data: {}
  mysql-data: {}
  redis-data: {}

networks:
  {{ traefik_network }}:
    external: true
  internal:
    internal: true
```

What changed compared to myapp's dev `docker-compose.yml`, and why:

| Dev file | This file | Why |
|---|---|---|
| service named `server` | renamed `app` | `deploy.sh` always targets a service literally named `app`, whatever the site |
| `build: .` | `image: ${IMAGE:?...}` | the CI builds and pushes the image; the VPS only ever pulls a digest, it never builds |
| published port `3000:3000` | removed | Traefik reaches `app` through the `{{ traefik_network }}` network via labels — a published port would bypass both Traefik and UFW |
| `environment:` block | `env_file: app.env` | real values live in the vault (Step 3), not in a file checked into any repo |
| `./:/books` bind mount | named volume | there is no source checkout on the VPS, only the pulled image |
| no `HEALTHCHECK` on `app` | `healthcheck:` added | `deploy.sh` decides whether to keep a deploy or roll it back by reading `docker inspect --format '{{.State.Health.Status}}'` on this exact service — without one, it can never see "healthy" and every deploy looks like a failure |

## Step 6 — WireGuard peer and apply

Add the peer to `vars/wireguard.yml` (see `examples/wireguard.yml`):

```yaml
  - name: ci-myapp-production
    public_key: "{{ vault_ci_deploy_wg_pubkey_myapp_production }}"
    psk: "{{ vault_ci_deploy_wg_psk_myapp_production }}"
    allowed_ip: "10.0.3.2/32"
```

```bash
ansible-playbook -i inventory/ playbooks/wireguard.yml
ansible-playbook -i inventory/ playbooks/ci_deploy.yml --check --diff   # review the diff first
ansible-playbook -i inventory/ playbooks/ci_deploy.yml
```

The first run of `ci_deploy.yml` on a given VPS always goes through `hardening` too — it creates
the baseline UFW policy and the static `AllowGroups` line in `sshd_config` that `ci_deploy`
accounts need. Adding a site later, or rotating keys, only needs `playbooks/ci_deploy.yml` again —
see the note in [`docs/playbooks.md`](playbooks.md#ci_deployyml).

## Step 7 — GitHub repository configuration (manual, once per app repo)

- **Settings → Environments**: create `production`. No required reviewers needed — leave it
  unchecked for now; it's a checkbox you can tick later if you ever want a manual approval step,
  with no code change required.
- **Secrets**: `WG_CONFIG`, `SSH_PRIVATE_KEY`, `SSH_KNOWN_HOSTS`.
  **Variables**: `DEPLOY_HOST` (the VPS's WireGuard IP), `DEPLOY_USER` (`deploy-myapp-production`).

  Push them automatically instead of typing them by hand:
  ```bash
  ansible-playbook -i inventory/ playbooks/ci_deploy.yml --tags github
  ```
  Setting them by hand instead — every value is already sitting in
  `scripts/result/<site>-<env>/` from Step 1, nothing to reconstruct:
  - `WG_CONFIG` — the full contents of `<site>-<env>.conf`.
  - `SSH_PRIVATE_KEY` — the `vault_ci_deploy_ssh_privkey_...` block in `<site>-<env>.yml`,
    unindented (same key already pasted into the vault — CI and server must use the identical
    keypair, not a regenerated one).
  - `SSH_KNOWN_HOSTS` — not produced by the script: `ssh-keyscan -p 22 <vps-vpn-ip>` over the
    WireGuard tunnel.

  Only delete `scripts/result/<site>-<env>/` (`rm -rf`) once both the vault **and** these GitHub
  secrets are set — the `.conf` file and the private key it holds cannot be regenerated
  afterwards.
- **Settings → Rules → Rulesets**: branch `main` — require a PR, require the `checks` status
  check, block force-pushes. No tag ruleset needed, nothing here uses tags.
- **Settings → Actions → General**: workflow permissions read-only by default, no auto-approval
  of PRs opened by Actions.

**If the repo is public** — the above still works as-is (it doesn't depend on visibility), plus:
- **Settings → Actions → General → Fork pull request workflows**: tick "Require approval for all
  external contributors". Anyone can now open a PR and trigger `checks` on it; `build`/`deploy`
  never run for a PR (`if: github.event_name != 'pull_request'` in `deploy.yml`) and can only be
  triggered by someone with push access to this repo, not a fork — but without this setting, a
  first-time contributor's `checks` run would start without your review first.
- **GHCR package → Package settings → Change visibility**: keep it **Private**. A public repo does
  not make its container images public — check this explicitly the first time an image is pushed,
  since the read-only `read:packages` token is what the whole access model relies on.

## Step 8 — Workflow files in myapp's own repository

These live in myapp's repo, not in `rootine`. Two files — the reusable tunnel action, and one
workflow that checks, builds and deploys in sequence on every push to `main`.

**`.github/actions/vpn-deploy/action.yml`**
```yaml
name: VPN deploy
description: Opens the WireGuard tunnel, triggers deploy.sh over SSH, closes the tunnel
inputs:
  wg-config:       { required: true }
  ssh-private-key: { required: true }
  ssh-known-hosts: { required: true }
  host:            { required: true }
  user:            { required: true }
  digest:          { required: true }
runs:
  using: composite
  steps:
    - name: Install WireGuard
      shell: bash
      run: sudo apt-get update -qq && sudo apt-get install -y -qq wireguard-tools

    - name: Open the tunnel
      shell: bash
      env:
        WG_CONFIG: ${{ "{{ inputs.wg-config }}" }}
      run: |
        printf '%s\n' "$WG_CONFIG" | sudo install -m 600 /dev/stdin /etc/wireguard/wg0.conf
        sudo wg-quick up wg0

    - name: Deploy
      shell: bash
      env:
        SSH_KEY: ${{ "{{ inputs.ssh-private-key }}" }}
        KNOWN_HOSTS: ${{ "{{ inputs.ssh-known-hosts }}" }}
        TARGET: ${{ "{{ inputs.user }}" }}@${{ "{{ inputs.host }}" }}
        DIGEST: ${{ "{{ inputs.digest }}" }}
      run: |
        install -m 700 -d ~/.ssh
        printf '%s\n' "$SSH_KEY" > ~/.ssh/deploy_key && chmod 600 ~/.ssh/deploy_key
        printf '%s\n' "$KNOWN_HOSTS" > ~/.ssh/known_hosts
        ssh -i ~/.ssh/deploy_key -o IdentitiesOnly=yes -o BatchMode=yes \
            -o StrictHostKeyChecking=yes -o ConnectTimeout=20 \
            "$TARGET" "$DIGEST"

    - name: Close the tunnel and wipe the key
      if: always()
      shell: bash
      run: |
        sudo wg-quick down wg0 || true
        rm -f ~/.ssh/deploy_key
```

**`.github/workflows/deploy.yml`**
```yaml
name: Deploy

on:
  pull_request:
  push:
    branches: [main]
  workflow_dispatch:   # lets you re-run it manually from the Actions tab

permissions:
  contents: read

env:
  IMAGE: ghcr.io/<account>/myapp   # lowercase

jobs:
  checks:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v5
      # Using pnpm or yarn instead of npm? Swap this job's steps for the matching package
      # manager (pnpm: add pnpm/action-setup before setup-node, cache: pnpm,
      # pnpm install --frozen-lockfile; yarn: cache: yarn, yarn install --frozen-lockfile) —
      # setup-node's cache needs the matching lockfile (package-lock.json / pnpm-lock.yaml /
      # yarn.lock) to actually exist, or this step fails outright.
      - uses: actions/setup-node@v5
        with: { node-version: 22, cache: npm }
      - run: npm ci
      - run: npm run lint
      - run: npm run typecheck
      - run: npm run test

  build:
    if: github.event_name != 'pull_request'
    needs: checks
    runs-on: ubuntu-latest
    permissions:
      contents: read
      packages: write
      id-token: write
      attestations: write
    outputs:
      digest: ${{ "{{ steps.push.outputs.digest }}" }}
    steps:
      - uses: actions/checkout@v5
      - uses: docker/setup-buildx-action@v3
      - uses: docker/login-action@v3
        with:
          registry: ghcr.io
          username: ${{ "{{ github.actor }}" }}
          password: ${{ "{{ secrets.GITHUB_TOKEN }}" }}
      - id: push
        uses: docker/build-push-action@v6
        with:
          push: true
          tags: ${{ "{{ env.IMAGE }}" }}:sha-${{ "{{ github.sha }}" }}
          cache-from: type=gha
          cache-to: type=gha,mode=max
      - name: Scan the image (blocking on HIGH and CRITICAL)
        uses: aquasecurity/trivy-action@<pin-to-sha>   # pin to a commit SHA
        with:
          image-ref: ${{ "{{ env.IMAGE }}" }}@${{ "{{ steps.push.outputs.digest }}" }}
          severity: HIGH,CRITICAL
          ignore-unfixed: true
          exit-code: "1"
      - name: Build provenance attestation
        uses: actions/attest-build-provenance@v2
        with:
          subject-name: ${{ "{{ env.IMAGE }}" }}
          subject-digest: ${{ "{{ steps.push.outputs.digest }}" }}
          push-to-registry: true

  deploy:
    needs: build
    runs-on: ubuntu-latest
    environment:
      name: production
      url: https://myapp.example.com
    concurrency: { group: deploy-production, cancel-in-progress: false }
    steps:
      - uses: actions/checkout@v5
        with: { sparse-checkout: .github/actions }
      - uses: ./.github/actions/vpn-deploy
        with:
          wg-config: ${{ "{{ secrets.WG_CONFIG }}" }}
          ssh-private-key: ${{ "{{ secrets.SSH_PRIVATE_KEY }}" }}
          ssh-known-hosts: ${{ "{{ secrets.SSH_KNOWN_HOSTS }}" }}
          host: ${{ "{{ vars.DEPLOY_HOST }}" }}
          user: ${{ "{{ vars.DEPLOY_USER }}" }}
          digest: ${{ "{{ needs.build.outputs.digest }}" }}
```

On a pull request, only `checks` runs — no image is built, no environment is touched, so no
deploy secret is ever accessible to a PR. `build` and `deploy` only run on a push to `main` (or a
manual `workflow_dispatch`).

Before relying on this, replace every pinned `@vN` action reference with a commit SHA (`pinact` is
a good tool for this), and let Dependabot (`.github/dependabot.yml`, ecosystem `github-actions`)
keep them current.

## Step 9 — First deployment

1. Push to `main` — `checks`, then `build`, then `deploy` should run.
2. Watch the log on the VPS: `ssh <admin>@10.0.0.1 "tail -f /var/log/ci-deploy.log"` — expect
   `success <digest>`.
3. `curl -sI https://myapp.<domain>` → `200`.
4. Push a broken commit on purpose (e.g. make `/api/health` return 500) — expect
   `healthcheck failed` then `rollback OK to <previous digest>` in the log, and the site still
   serving the previous version.

Run through the full validation checklist in
[`docs/playbooks.md`](playbooks.md#ci_deployyml) before trusting this with real traffic —
it specifically checks that the key can only run the one script, and that a forced healthcheck
failure triggers an automatic rollback.

## Everyday usage, after setup

- **Merge to `main`** → automatic build, scan, and deploy. No tag, no manual step.
- **Add another app** → repeat Steps 1–8 with a different site name; nothing above is shared
  between sites except the VPS itself.
- **Rollback, key rotation, suspected leak** → see the *Operations* section of
  [`docs/playbooks.md`](playbooks.md#ci_deployyml).

## Going further

Nothing above is a ceiling — these are all additive, not rewrites:

- **A manual approval gate before deploy, with no second environment**: tick "Required reviewers"
  on the `production` Environment in GitHub. The `deploy` job in `deploy.yml` will then wait for
  you every time, with zero changes to any file.
- **A second environment (e.g. staging), managed entirely by hand**: add a second entry to
  `envs:` in `vars/ci_deploy.yml` with its own account, keys and WireGuard peer (Steps 1–6 again
  for that one), apply, and deploy to it yourself with
  `ssh deploy-myapp-<env>@<vps-vpn-ip> "sha256:<digest>"` over the VPN — no GitHub workflow
  required for it at all if you don't want one.
- **A second environment wired into GitHub Actions, gated by a release tag, verified against
  what's already live**: add a `resolve` job that checks the tag is on `main` and that the commit
  already deployed successfully elsewhere, then a `deploy` job scoped to that environment, the
  same shape as `deploy` above — just pointed at the other environment's secrets/variables and
  triggered `on: push: tags: ["v*.*.*"]` instead of a branch push.
