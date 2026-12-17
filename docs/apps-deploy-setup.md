# Tutorial: deploying an app (normal mode)

Step-by-step guide to deploy a Docker app with `playbooks/apps.yml` — no CI/CD, no GitHub Actions,
just edit `vars/apps.yml` and run Ansible. Routing through Traefik (the reverse proxy that handles
TLS and sends traffic to the right container), per-environment Docker networks, and optional
VPN-only exposure all come for free from `roles/apps` — you don't configure any of that by hand.

Want GitHub Actions to deploy on every push instead? That's a separate, independent mechanism —
see [`docs/ci-deploy-setup.md`](ci-deploy-setup.md). `roles/ci_deploy` runs its own accounts,
compose stack and WireGuard peers per site; it doesn't read or extend `vars/apps.yml`, so pick one
path per app rather than running both for the same app.

See [`docs/playbooks.md`](playbooks.md#appsyml) for the full tag reference and
[`docs/tests.md`](tests.md#7-docker--apps) for the validation checklist.

## How it works

```
vars/apps.yml (one entry per app)
        │  playbooks/apps.yml
        ▼
roles/apps — one Docker network per environment (net_<env>), one dir per app
        │  image: pull, or git_repo: clone + build
        ▼
docker-compose.yml rendered (generic template, or vars/apps/<name>/docker-compose.yml.j2 override)
        │  docker compose up
        ▼
Container on the Traefik network, routed by labels — public, env-scoped, or VPN-only
```

## Prerequisites

- `bootstrap.yml` already applied at least once. `roles/apps` depends on Docker, the Traefik
  network, and — for `private: true` apps — Unbound (the internal DNS resolver), all of which are
  created during bootstrap.
- The app's image needs to be reachable from the VPS: public on a registry, or on GHCR/a private
  registry with credentials the server can use. For `git_repo:` sources, the server needs read
  access to the repo — add its SSH public key as a GitHub deploy key if the repo is private.
- A DNS record for the app's hostname (see Step 4).

## Step 1 — Copy the template (first app only)

```bash
cp examples/apps.yml vars/apps.yml
```

If you already deployed apps before, skip this — add a new entry to the existing `apps:` list
instead.

## Step 2 — Choose the image source

Two mutually exclusive options per app, documented inline in `examples/apps.yml`:

- **`image:`** — pull a pre-built image from a registry (Docker Hub, GHCR, ...). The simplest
  option; use this whenever the app is already published somewhere.
- **`git_repo:`** — clone a repo and build the image on the VPS itself. Use `git_branch`,
  `dockerfile_path`, `dockerfile_name` to override the defaults (`main`, `.`, `Dockerfile`).
  `image:` becomes optional in this case, defaulting to `<name>:latest`.

Building on the VPS costs CPU/RAM during the build and keeps a full git checkout on disk — fine
for a small app, but prefer `image:` with an image built in CI for anything heavier (that's what
[`docs/ci-deploy-setup.md`](ci-deploy-setup.md) sets up).

## Step 3 — Add the app entry

```yaml
apps:
  - name: tetris
    image: myrepo/tetris:latest
    environment: demo              # drives net_demo and /opt/services/demo/tetris/
    port: 3000                     # container port Traefik load-balances to
    subdomain_prefix: true         # → tetris.demo.<domain>
    state: started
    restart_policy: unless-stopped
    alert: warning                 # false | warning | true/critical — ContainerDown rule
    ports: []                      # leave empty behind Traefik — a published port bypasses UFW
    volumes:
      - /opt/services/demo/tetris/data:/data
    env:
      APP_ENV: demo
```

Routing options (pick one):

| Option | Result |
|---|---|
| `subdomain_prefix: true` (default) | `app.env.<domain>` |
| `subdomain_prefix: false` | `app.<domain>` |
| `domain_override: "example.com"` | `example.com` (bare domain, or any arbitrary hostname) |
| `private: true` | `app.env.private.<domain>` — VPN-only, resolved via Unbound |

`alert` controls whether `roles/monitoring` generates a Prometheus `ContainerDown` rule for this
app (`warning`/`true`/`critical`), or no rule at all (`false`/omitted) — see
[`docs/playbooks.md`](playbooks.md#monitoringyml).

## Step 4 — DNS

Point an A record at the VPS's public IP before deploying — unless one of the cases below already
covers it:
- `subdomain_prefix`/default → already covered by the `*.<domain>` wildcard record from bootstrap,
  nothing to add.
- `domain_override` with a hostname outside that wildcard → add its own A record.
- `private: true` → already covered by the `*.<internal_subdomain>.<domain>` wildcard, resolved
  only over the VPN via Unbound — no public record needed or wanted.

## Step 5 — Custom compose file (optional)

The generic template (`roles/apps/templates/docker-compose.yml.j2`) covers a single container with
its own volumes/env/labels. If the app needs sidecars (its own database, cache, ...), drop a
`docker-compose.yml.j2` at **`vars/apps/<name>/docker-compose.yml.j2`** instead — `roles/apps`
looks there first, by app name, before falling back to the generic template (the same pattern
`roles/ci_deploy/tasks/stack.yml` uses; see the compose file in
[`docs/ci-deploy-setup.md`](ci-deploy-setup.md#step-5--the-compose-file) for a worked example with
MySQL and Redis). `vars/` is gitignored, so an app-specific stack never ends up committed to this
public repo's generic role.

## Step 6 — Dry run, then deploy

```bash
ansible-playbook -i inventory/ playbooks/apps.yml --check --diff
ansible-playbook -i inventory/ playbooks/apps.yml
```

Add `-e target_app=tetris` to either command to limit the run to one app — useful once several
apps are already deployed and you only want to touch one.

## Step 7 — Verify

```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 "docker ps --filter name=tetris --format '{{.Status}}'"
# Expected: Up

curl -sI https://tetris.demo.<domain>
# Expected: HTTP 200
```

## Everyday usage, after setup

```bash
# Update — pull latest image or git, rebuild, recreate container
ansible-playbook -i inventory/ playbooks/apps.yml --tags update -e target_app=tetris

# Stop (container removed, compose stack kept — state: stopped keeps it in `docker ps -a`)
ansible-playbook -i inventory/ playbooks/apps.yml --tags stop -e target_app=tetris

# Restart
ansible-playbook -i inventory/ playbooks/apps.yml --tags restart -e target_app=tetris
```

To remove an app entirely: set `state: absent`, run the playbook, then delete its entry from
`vars/apps.yml`.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `docker_image` pull fails | Image private and the VPS has no registry credentials, or wrong tag/name |
| Git clone/build fails | Repo private without a deploy key, or wrong `git_branch`/`dockerfile_path` |
| `curl` to the app's hostname times out | DNS record missing (Step 4), or `--check` run was mistaken for a real one |
| `curl` returns a 404/error page from Traefik | Hostname doesn't match any router — typo in `environment`/`subdomain_prefix`/`domain_override` |
| App unreachable from outside the VPN while `private: true` is unset | Check `environment`/`domain_override` resolve to a public hostname, not the `private.<domain>` one |
| Alert email noise for an app you don't care about | `alert:` set to `warning`/`critical` — set `false` or omit it |
| `--tags update` recreated every app, not just one | `target_app` missing from the command |

## Next

- Want GitHub Actions to deploy this app automatically instead of running `apps.yml` by hand?
  [`docs/ci-deploy-setup.md`](ci-deploy-setup.md).
- Run through [`docs/tests.md`](tests.md#7-docker--apps) and
  [section 12](tests.md#12-configuration-customization) to validate routing, alerting, and app
  targeting end to end.
