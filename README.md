<div align="center">

<img src=".github/assets/logo.png" alt="rootine" width="120" />

# rootine

**Secure, automated VPS infrastructure. Self-hosted.**

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Ansible](https://img.shields.io/badge/ansible-%E2%89%A52.14-black.svg)](https://docs.ansible.com)
[![Status](https://img.shields.io/badge/status-active-brightgreen.svg)](#what-it-does)

</div>

---

## What is rootine?

rootine is an Ansible project that takes a fresh VPS to a hardened, monitored, production-ready
server — no manual configuration. One playbook provisions the VPN, firewall, SSH hardening,
Docker + Traefik, user management, and a full monitoring stack. A second set of playbooks deploys
applications and CI/CD pipelines on top of it.

Everything runs over WireGuard: once bootstrapped, SSH and every private service are reachable only
through the VPN — nothing but WireGuard and HTTPS is exposed to the internet.

## What it does

**Security & access**
- WireGuard VPN — SSH and private services reachable through the VPN only
- UFW firewall — blocks everything except WireGuard (51820/udp) and port 443
- SSH hardening — no root login, no password auth, configurable port
- Automatic security updates — `unattended-upgrades`, security origins only (no surprise
  dist-upgrade), optional scheduled reboot
- CrowdSec — brute-force detection with nftables firewall bouncer
- Unbound DNS — internal resolver over VPN, no public DNS exposure

**Infrastructure**
- Docker + Traefik with automatic TLS via Let's Encrypt
- User management — create, update, or delete users and SSH keys
- App deployments — any Docker image, flexible subdomain routing, per-environment isolation
- CI/CD — GitHub Actions deploys over WireGuard through a locked-down SSH command, no port
  exposed beyond the VPN; one isolated pipeline per site (own account, keys, GHCR token)

**Monitoring**
- Metrics: Prometheus, Node Exporter, cAdvisor, CrowdSec
- Logs: Loki, Promtail
- Dashboards: Grafana (system, containers, Traefik, logs)
- Alerts: Alertmanager — service down, container down, high CPU/RAM/disk, SSL expiry

## Requirements

- Ansible ≥ 2.14 on your local machine
- A fresh VPS running Debian or Ubuntu with root SSH access

```bash
pip install ansible
ansible-galaxy install -r requirements.yml
```

## Quick start

**1. Copy configuration templates**

```bash
cp examples/hosts.yml inventory/hosts.yml
cp examples/group_vars/all/vars.yml inventory/group_vars/all/vars.yml
cp examples/group_vars/all/vault.yml.example inventory/group_vars/all/vault.yml
cp examples/users.yml vars/users.yml
cp examples/wireguard.yml vars/wireguard.yml
cp examples/monitoring.yml vars/monitoring.yml
cp examples/apps.yml vars/apps.yml
```

Fill in each file — all options are documented inline.

**2. Generate a WireGuard keypair** (run on each client device)

```bash
bash scripts/gen-wireguard-peer.sh    # macOS / Linux
.\scripts\gen-wireguard-peer.ps1     # Windows
```

Add the output block to `vars/wireguard.yml`.

**3. Set up the Ansible vault**

```bash
echo "your_passphrase" > ~/.vault_pass && chmod 600 ~/.vault_pass
ansible-vault encrypt inventory/group_vars/all/vault.yml
```

**4. Bootstrap the server**

```bash
ansible-playbook -i inventory/ playbooks/bootstrap.yml
```

Connects as the default VPS user on port 22. Provisions the full infrastructure — no apps yet.
A checklist with next steps is printed at the end of the run.

**5. Connect via VPN** — SSH is now restricted to the WireGuard subnet.

**6. Update `inventory/hosts.yml`** — switch to the post-bootstrap state (WireGuard IP, admin user, custom SSH port). See comments in `examples/hosts.yml`.

**7. Re-run and deploy apps**

```bash
ansible-playbook -i inventory/ playbooks/bootstrap.yml   # idempotent re-run via VPN — this already includes CrowdSec
# → add GitHub deploy keys (printed in step 4 output)
ansible-playbook -i inventory/ playbooks/apps.yml        # deploy applications
ansible-playbook -i inventory/ playbooks/ci_deploy.yml   # optional: set up GitHub Actions CI/CD
```

## Documentation

New here? Start at the top and follow the links in order:

1. [First-time bootstrap tutorial](docs/bootstrap-setup.md) — step-by-step guide from a fresh VPS to a running stack
2. [Deploy an app](docs/apps-deploy-setup.md) — step-by-step guide to deploy a Docker app with `playbooks/apps.yml`
3. [CI/CD setup tutorial](docs/ci-deploy-setup.md) — optional, step-by-step guide to deploy an app via GitHub Actions instead
4. [Playbook reference](docs/playbooks.md) — all playbooks, tags, and usage examples
5. [Test plan](docs/tests.md) — commands to verify all features are operational

Configuration options are documented inline in the `examples/` files.

## Project layout

```
examples/          Configuration templates — copy to inventory/ and vars/
inventory/         Your inventory (git-ignored)
  hosts.yml
  group_vars/all/
    vars.yml       Non-sensitive global variables
    vault.yml      Secrets (ansible-vault encrypted)
vars/              Your variable files (git-ignored)
  users.yml        Users and SSH keys
  wireguard.yml    WireGuard peers
  apps.yml         Applications to deploy
  monitoring.yml   Monitoring stack configuration
  ci_deploy.yml    CI/CD deploy pipelines (optional)
playbooks/         Ansible playbooks
roles/             Ansible roles
scripts/           Helper scripts (WireGuard keypair generation)
```

## Security notes

- Never commit unencrypted secrets — use `ansible-vault encrypt` on `inventory/group_vars/all/vault.yml`
- After bootstrap, SSH is restricted to the WireGuard subnet — all subsequent Ansible runs require VPN
- Private apps (`private: true`) are blocked at the Traefik layer for any IP outside the VPN subnet
- Monitoring services are VPN-only by default (`monitoring_private: true`)

## License

MIT — see [`LICENSE`](LICENSE).

---

<div align="center">
<sub>Built for people who'd rather automate their VPS than babysit it.</sub>
</div>
