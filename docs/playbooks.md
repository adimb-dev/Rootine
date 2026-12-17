# Playbook Reference

This is a reference, not a tutorial — it lists every playbook, its tags, and usage examples. If
you're setting things up for the first time, start with
[`docs/bootstrap-setup.md`](bootstrap-setup.md) instead and come back here when you need the
details on tags or options.

## Overview

| Playbook | Purpose | When to run |
|---|---|---|
| `bootstrap.yml` | Full infrastructure provisioning | First run and all subsequent re-runs |
| `apps.yml` | Application management | After bootstrap, deploy/stop/restart/update apps |
| `users.yml` | User and SSH key management | When adding or removing users |
| `wireguard.yml` | WireGuard peer management | When adding or revoking VPN access |
| `monitoring.yml` | Monitoring stack management | To update monitoring config or images |
| `crowdsec.yml` | CrowdSec security stack | Already applied by `bootstrap.yml` — use this to update CrowdSec config without a full re-run |
| `ci_deploy.yml` | CI/CD deploy pipeline | After bootstrap, to let GitHub Actions deploy over WireGuard |
| `system.yml` | System maintenance | Package updates, config reloads, reboot |
| `audit.yml` | Security audit | Read-only, run at any time |

All playbooks print a summary at the end with relevant next steps.

---

## bootstrap.yml

Full infrastructure provisioning. Idempotent — safe to re-run at any time.

**First run:** set `inventory/hosts.yml` to the pre-bootstrap state (ubuntu user, port 22, password auth) — see `examples/hosts.yml`.  
**Subsequent runs:** update `inventory/hosts.yml` to the post-bootstrap state (WireGuard IP, admin user, custom port) and re-run normally.

```bash
# Full run
ansible-playbook -i inventory/ playbooks/bootstrap.yml

# Dry run
ansible-playbook -i inventory/ playbooks/bootstrap.yml --check --diff

# One role only
ansible-playbook -i inventory/ playbooks/bootstrap.yml --tags traefik
ansible-playbook -i inventory/ playbooks/bootstrap.yml --tags monitoring
ansible-playbook -i inventory/ playbooks/bootstrap.yml --tags hardening
```

Available tags: `common`, `wireguard`, `unbound`, `hardening`, `docker`, `users`, `crowdsec`, `traefik`, `monitoring`

> CrowdSec runs as part of every bootstrap (between `docker` and `traefik`) — Traefik's dynamic
> config reads the bouncer API key CrowdSec writes to disk, so it cannot be skipped on a VPS
> that has never had CrowdSec applied. `--skip-tags crowdsec` on a VPS that already has it set
> up is fine; skipping it on the very first run breaks the `traefik` tag in the same run.

---

## apps.yml

Application lifecycle management. Edit `vars/apps.yml` then run this playbook.

First-time setup, step by step: [`docs/apps-deploy-setup.md`](apps-deploy-setup.md). The reference
below covers tags and routing options.

```bash
# Deploy all apps
ansible-playbook -i inventory/ playbooks/apps.yml

# Deploy a specific app only
ansible-playbook -i inventory/ playbooks/apps.yml -e target_app=tetris

# Update — pull latest image or code, rebuild, recreate container
ansible-playbook -i inventory/ playbooks/apps.yml --tags update
ansible-playbook -i inventory/ playbooks/apps.yml --tags update -e target_app=tetris

# Stop a container
ansible-playbook -i inventory/ playbooks/apps.yml --tags stop -e target_app=tetris

# Restart a container
ansible-playbook -i inventory/ playbooks/apps.yml --tags restart -e target_app=tetris
```

App routing options (set in `vars/apps.yml`):

| Option | Result |
|---|---|
| `subdomain_prefix: true` | `app.env.example.com` |
| `subdomain_prefix: false` | `app.example.com` |
| `domain_override: "example.com"` | `example.com` (bare domain) |
| `private: true` | `app.env.private.example.com` — VPN only, resolved via Unbound |

---

## users.yml

User and SSH key management. Edit `vars/users.yml` then run this playbook.

```bash
ansible-playbook -i inventory/ playbooks/users.yml
```

To remove a user: set `state: absent`, run the playbook, then delete the entry from `vars/users.yml`.

---

## wireguard.yml

WireGuard peer management. Edit `vars/wireguard.yml` then run this playbook.

```bash
# 1. Generate a keypair on the client device
bash scripts/gen-wireguard-peer.sh    # macOS / Linux
.\scripts\gen-wireguard-peer.ps1     # Windows

# 2. Add the output block to vars/wireguard.yml

# 3. Apply
ansible-playbook -i inventory/ playbooks/wireguard.yml
```

Three access tiers based on IP range:
- `10.0.1.x` — admin: SSH + private apps + monitoring
- `10.0.2.x` — guest: private apps only
- `10.0.3.x` — CI (see `ci_deploy.yml`): SSH to the VPS only, no routing to other peers

To revoke access: remove the peer block from `vars/wireguard.yml` and re-run.

---

## monitoring.yml

Monitoring stack management.

```bash
# Redeploy configuration
ansible-playbook -i inventory/ playbooks/monitoring.yml

# Pull latest images and recreate containers
ansible-playbook -i inventory/ playbooks/monitoring.yml --tags update
```

---

## crowdsec.yml

CrowdSec security stack — intrusion detection with nftables firewall bouncer. Already deployed
by `bootstrap.yml` (it must run before `traefik`, see the note above) — use this playbook to
redeploy or update CrowdSec on its own, without a full bootstrap re-run.

```bash
# Redeploy or update CrowdSec
ansible-playbook -i inventory/ playbooks/crowdsec.yml
```

---

## ci_deploy.yml

CI/CD deploy pipeline. GitHub Actions opens a WireGuard tunnel and triggers a locked-down,
digest-pinned deploy script over SSH — no port is ever exposed to the internet except WireGuard
itself. See `roles/ci_deploy` and `examples/ci_deploy.yml`.

First-time setup, step by step: [`docs/ci-deploy-setup.md`](ci-deploy-setup.md). The reference
below covers tags, what gets created, the validation checklist, and the operational runbook.

One pipeline per site (`ci_deploy_sites`) — each with its own image, GHCR token, GitHub repo and
environments. A leak or a bad deploy on one site cannot reach another: separate accounts, SSH
keys, WireGuard peers and GHCR credentials.

**Setup, once per site:**
1. Generate one SSH keypair and one WireGuard keypair + PSK per environment, plus one read-only
   GHCR token for the site, on your workstation (never on the VPS) — see the header of
   `examples/ci_deploy.yml`.
2. Store them in `inventory/group_vars/all/vault.yml` (`ansible-vault edit`) under
   `vault_ci_deploy_*` — see `examples/group_vars/all/vault.yml.example`.
3. Copy `examples/ci_deploy.yml` to `vars/ci_deploy.yml` (first site) or add an entry to the
   existing `ci_deploy_sites` list (next sites).
4. Add the site's CI peers to `vars/wireguard.yml` (see `examples/wireguard.yml`) and run
   `ansible-playbook -i inventory/ playbooks/wireguard.yml`.
5. Apply:

```bash
ansible-playbook -i inventory/ playbooks/ci_deploy.yml --check --diff   # dry run
ansible-playbook -i inventory/ playbooks/ci_deploy.yml
ansible-playbook -i inventory/ playbooks/ci_deploy.yml --tags github    # optional, needs `gh auth login`
```

> The full playbook (`hardening` then `ci_deploy`) only needs to run together once, the first
> time you set this up on a VPS — it creates the baseline UFW policy and the static
> `AllowGroups` line that `roles/ci_deploy` plugs into. After that, adding a site, rotating keys
> or re-running just `--tags ci_deploy` works on its own: new accounts join the existing
> `ci_deploy_ssh_group` (no sshd re-template needed), and new firewall rules are inserted above
> whatever already exists (`insert: 1`), so they land above `hardening`'s rules regardless of
> when it last ran. Still worth a `sudo ufw status numbered` check after adding a site, since the
> `ufw` module doesn't reorder an already-existing rule if one is somehow out of place.

**What gets created, per site+environment:** one system account (no password, member of
`ci_deploy_ssh_group` only — never `docker`), a root-owned `authorized_keys` entry (`from=`,
`command=`, `restrict`), sudoers scoped to that site's script and that one environment, one
compose stack under `/opt/ci-deploy/<site>/<env>/`, and three UFW rules per CI peer (allow SSH
to the VPS, deny everything else, deny routing to other peers). Per site:
`/opt/deploy/deploy-<site>.sh` (digest-pinned pull, healthcheck, automatic rollback — root-only,
0700, since it embeds that site's GHCR token and logs in to `ghcr.io` right before pulling, using
its own `--config` dir so a concurrent deploy on another site can't overwrite its credentials).

**Global, created once:** the `ssh-users`/`ci_deploy_ssh_group` groups and the `AllowGroups` line
in `sshd_config` (see `roles/hardening`) — static, never retemplated when a site or user is
added. One `Match User` sshd drop-in lists every `ci_deploy` account across every site, denying
PTY/forwarding regardless of what the key itself allows.

**What stays out of this repo:** the GitHub Actions workflows (`.github/actions/vpn-deploy`,
`ci.yml`, `production.yml`) and GitHub repo settings (Environments, Rulesets, Actions
permissions) live in the application's own repository, not here.

**Validation checklist** (run once after setup, and after every key rotation, from an admin
workstation with the CI's WireGuard config and SSH key — remove the temporary key afterwards):

| # | Test | Expected result |
|---|---|---|
| 1 | Malicious argument (`ssh ... 'staging; id'`) | `refused: invalid digest`, nothing executed |
| 2 | Non-existent digest | Fails at `docker pull`, `.env` unchanged |
| 3 | `ssh -t` (request a PTY) | No PTY, command refused |
| 4 | `ssh -N -L 5432:localhost:5432 ...` | `administratively prohibited` |
| 5 | A site's staging key against its production account | `Permission denied` |
| 6 | A site's key against another site's account | `Permission denied` |
| 7 | CI key from a different source IP | `Permission denied` (`from=`) |
| 8 | Other port or peer (`nc -zv`, ping) | Timeout |
| 9 | `sudo -l -U <account>` | One line: `deploy-<site>.sh <env> *` |
| 10 | `id <account>` | In `ci_deploy_ssh_group` only — no `docker` group |
| 11 | `sudo sshd -T -C user=...,addr=<peer>` | `permittty no`, `allowtcpforwarding no`, correct `authorizedkeysfile` |
| 12 | Real staging deploy (merge to `main`) | Deployed, `success` logged in `/var/log/ci-deploy.log` |
| 13 | Forced healthcheck failure | Automatic rollback, `rollback OK` logged |
| 14 | `sudo ufw status numbered` | Allow-22 and deny-all for each CI peer, above the admin-subnet rules |

**Operations:**
- **Rollback** — normal: re-run the GitHub Actions deploy job. Emergency (GitHub down), on the
  VPS: `sudo /opt/deploy/deploy-<site>.sh <env> "$(cat /opt/ci-deploy/<site>/<env>/.previous)"`.
- **Planned key rotation** (every 6–12 months, or when a GHCR token expires): regenerate that
  site's keys, update the vault, re-run `ci_deploy.yml` — `authorized_keys` and the WireGuard peer
  block are rewritten whole, so old keys vanish on their own. Re-run tests 1, 5, 6 and 12.
- **Suspected leak**: remove the WireGuard peer and truncate the account's `authorized_keys` on
  the VPS immediately, revoke the GitHub secrets and that site's GHCR token, investigate via
  `/var/log/ci-deploy.log` and `journalctl -u ssh`, then do a full rotation for that site — other
  sites are unaffected, each has its own accounts, keys and GHCR token.
- **Monitoring**: feed `/var/log/ci-deploy.log` into the existing Loki setup and alert on
  `failed`/`ALERT` lines, alongside GitHub's own job-failure notifications.

---

## system.yml

System-level maintenance. Tags are required — the playbook does nothing without one.

```bash
# Update system packages (apt dist-upgrade)
ansible-playbook -i inventory/ playbooks/system.yml --tags update

# Redeploy hardening configuration (SSH, UFW)
ansible-playbook -i inventory/ playbooks/system.yml --tags hardening

# Reboot the server
ansible-playbook -i inventory/ playbooks/system.yml --tags reboot
```

---

## audit.yml

Read-only security audit. Detects:
- **Ghost users** — accounts present on the server but not in `vars/users.yml`
- **Orphan containers** — running containers not declared in `vars/apps.yml`

Ghost users only checks UID ≥ 1000, so `ci_deploy` accounts (`system: true`, UID < 1000) are out
of scope by design — cross-check those against `vars/ci_deploy.yml` by hand if needed. Orphan
containers does account for `ci_deploy` (loads `vars/ci_deploy.yml` if present, excludes any
container name prefixed `ci-deploy-<site>`).

Makes no changes to the server.

```bash
ansible-playbook -i inventory/ playbooks/audit.yml
```
