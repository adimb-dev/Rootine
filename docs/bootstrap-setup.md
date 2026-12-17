# Tutorial: first-time bootstrap, step by step

Walks a brand-new VPS through `playbooks/bootstrap.yml`, from an empty machine to a running
WireGuard + hardened + Docker + Traefik + CrowdSec + monitoring stack, reachable only over the
VPN. The README's Quick Start is the condensed version of this; this tutorial explains the
*why* behind each step and the papercuts that only show up on a true first run.

This assumes you're comfortable with a terminal, SSH, and basic Docker — but new to this
project's stack. A few terms come up repeatedly, so here they are once, up front:

- **Playbook** — a YAML file describing a set of changes to apply to a server (`playbooks/*.yml`).
  You run one with `ansible-playbook`.
- **Inventory** — the list of servers Ansible manages and how to connect to them
  (`inventory/hosts.yml`).
- **Vault** — an encrypted file for secrets (passwords, API tokens) that Ansible decrypts on the
  fly when running a playbook (`inventory/group_vars/all/vault.yml`).
- **Idempotent** — running the same playbook twice produces the same end state. The second run
  should report "0 changed" if nothing in your config changed. This is what lets you re-run
  `bootstrap.yml` safely any time, instead of only once.
- **Pre-flight `assert`** — a check at the very start of a playbook that stops immediately if a
  required variable is missing or still a placeholder, instead of failing halfway through.

See [`docs/playbooks.md`](playbooks.md#bootstrapyml) for the tag reference and
[`docs/tests.md`](tests.md) for the full post-deploy validation checklist.

## How it works

```
Fresh VPS (root/password, port 22)
        │  bootstrap.yml, run #1 — over the public IP
        ▼
common → wireguard → hardening → docker → unbound → users
        → traefik network → crowdsec → traefik → monitoring
        │
        │  SSH is now VPN-only — public port 22/<ssh_port> no longer answers
        ▼
Switch inventory/hosts.yml to the WireGuard IP
        │  bootstrap.yml, run #2+ — idempotent, over the VPN
        ▼
Stack fully up — add apps (playbooks/apps.yml) and CI/CD (playbooks/ci_deploy.yml)
```

The first run happens over the VPS's public IP, because nothing else exists yet. Partway through
that run, the `hardening` role locks SSH down to the VPN only — so every run after that has to go
over WireGuard instead. There's no going back to the public IP once `hardening` has applied: that
is the point of the role, not a bug to work around.

## Prerequisites

- A fresh VPS, Debian or Ubuntu, with root (or sudo) SSH access over its public IP.
- Ansible ≥ 2.14 installed locally, and `ansible-galaxy install -r requirements.yml` run once in
  this repo (installs the Ansible collections the roles depend on).
- A domain you control, with API access at your DNS provider. This is needed for Let's Encrypt to
  issue certificates via the DNS-01 challenge — a way of proving you own the domain by creating a
  DNS record, rather than by serving a file over HTTP. See `traefik_dns_provider` in
  `examples/group_vars/all/vars.yml` for the full list of supported providers.
- `wireguard-tools` installed locally (`brew install wireguard-tools` on macOS, `apt install
  wireguard-tools` on Debian/Ubuntu). You need it to generate your own VPN keypair *before*
  bootstrapping — without a VPN connection, you'd have no way back into the server once SSH
  locks down to VPN-only.

## Step 1 — Copy configuration templates

```bash
cp examples/hosts.yml inventory/hosts.yml
cp examples/group_vars/all/vars.yml inventory/group_vars/all/vars.yml
cp examples/group_vars/all/vault.yml.example inventory/group_vars/all/vault.yml
cp examples/users.yml vars/users.yml
cp examples/wireguard.yml vars/wireguard.yml
cp examples/monitoring.yml vars/monitoring.yml
cp examples/apps.yml vars/apps.yml
```

`bootstrap.yml` loads all four `vars/*.yml` files unconditionally. It will refuse to start if any
of them is missing — even on a first run with no real users or apps defined yet.

**Trim `vars/apps.yml` to `apps: []` for this first run.** `bootstrap.yml` doesn't deploy apps
itself (that's `playbooks/apps.yml`, run later in Step 12) — but it does read `vars/apps.yml` to
generate monitoring alert rules for any app that has `alert:` set. The example file ships with six
apps that don't exist as containers yet, so left as-is you'd get alert emails from minute one. Add
real entries back once you actually deploy with `playbooks/apps.yml`.

## Step 2 — Fill `inventory/group_vars/all/vars.yml`

Open the file you just copied and fill in the values. Five of them block the pre-flight check if
left empty or at their placeholder default: `domain`, `timezone`, `acme_email`, `ssh_port`,
`wireguard_port`.

Pick `ssh_port` now rather than later — `hardening` applies it on run #1, and changing it
afterwards means doing so without the VPN access you'd normally use to fix a mistake.

## Step 3 — Generate your own WireGuard keypair

This step has to happen *before* the first bootstrap run, for two reasons:

- `wireguard_peers` can't be empty — the pre-flight check rejects an empty list.
- Once `hardening` applies, SSH only accepts connections from the VPN. Your own peer needs to
  already be in the server's config at that moment, or you'd be locked out on the public IP with
  no VPN to fall back on.

```bash
bash scripts/gen-wireguard-peer.sh    # macOS / Linux
.\scripts\gen-wireguard-peer.ps1     # Windows
```

Answer: peer name `laptop`, role `1) admin`, peer IP `10.0.1.2`. The script then asks for the
**server's** public key and endpoint — but the server doesn't exist yet, so just type a
placeholder (e.g. `TBD`) for both. You'll come back and fix those two lines in Step 9, once the
server's real public key exists. Everything else the script generates (your own private key, the
`laptop.conf` file) is already correct and needs no changes later.

Add the peer block the script prints to `vars/wireguard.yml`:

```yaml
wireguard_peers:
  - name: laptop
    public_key: "<the PublicKey the script printed>"
    allowed_ip: "10.0.1.2/32"
```

(`/32` here just means "this one exact address" — the standard CIDR notation for a single IP.)

Keep `laptop.conf` — you'll patch two lines in it once the server's own public key exists, in
Step 9.

## Step 4 — Fill `vars/users.yml`

At minimum, define one admin user with `nopasswd_sudo: true` and `generate_ssh_key: true`. This is
the account you'll use for every subsequent Ansible run and manual SSH session. See
`examples/users.yml` for the deploy-user pattern (Docker group only, no sudo) if you're setting up
CI/CD later.

## Step 5 — Encrypt the vault

```bash
echo "your_passphrase" > ~/.vault_pass && chmod 600 ~/.vault_pass
```

Open `inventory/group_vars/all/vault.yml` and fill in: `vault_bootstrap_password` (the VPS's
actual root/sudo password — leave it unused if you're authenticating with a key instead, see Step
6), `vault_grafana_admin_password`, and the Traefik DNS provider credentials.

```bash
ansible-vault encrypt inventory/group_vars/all/vault.yml
```

Leaving this file unencrypted works fine locally — Ansible reads plain YAML just as well — but it
holds real credentials. Encrypt it before it sits on disk any longer than it takes to fill in, and
certainly before adding more secrets to it later (e.g. for CI/CD).

## Step 6 — Set `inventory/hosts.yml` to the pre-bootstrap state

```yaml
all:
  hosts:
    vps:
      ansible_host: YOUR_SERVER_PUBLIC_IP
      ansible_user: root            # or your provider's default sudo user
      ansible_port: 22
      ansible_password: "{{ vault_bootstrap_password }}"
      ansible_become_password: "{{ vault_bootstrap_password }}"
```

If your provider already installed your SSH key for this user instead of a password, drop the two
password lines and add `ansible_ssh_private_key_file: ~/.ssh/<your_key>` instead. Either way works
— the playbook doesn't care how the very first connection authenticates.

## Step 7 — DNS records

Before running the playbook, create these A records pointing at the VPS's public IP:
- `<domain>` and `*.<domain>`
- `*.<internal_subdomain>.<domain>` (default `internal_subdomain: private`)

The certificate itself doesn't need these records to exist yet — the DNS-01 challenge talks
directly to your DNS provider's API to prove ownership. But Traefik still needs the record to
exist afterwards, for real traffic to actually reach the server once the certificate is issued. So
it's simplest to just create them now, before running anything.

## Step 8 — Dry run, then real run

```bash
ansible-playbook -i inventory/ playbooks/bootstrap.yml --check --diff
```

`--check --diff` is a dry run: Ansible reports what it *would* change without actually changing
anything. A clean dry run here means every variable resolved and every template rendered — it
does **not** guarantee the real run won't hit something a dry run can't predict, like a package
temporarily missing from a mirror or a Docker Hub rate limit. Read the diff before going further,
then run it for real:

```bash
ansible-playbook -i inventory/ playbooks/bootstrap.yml
```

This takes several minutes — installing Docker, pulling images for CrowdSec/Traefik/the monitoring
stack, issuing the TLS certificate. If a required variable is still a placeholder, the pre-flight
`assert` fails immediately at the start, rather than deep inside some later step — so an early
failure here is expected behavior, not a bug.

At the end, a **Bootstrap summary** block prints: the server's WireGuard public key
(`wg_server_pubkey`), the local SSH key paths generated for your admin users, and any GitHub
deploy keys. Save the WireGuard public key — you need it right now for Step 9.

## Step 9 — Fix your WireGuard client config

Open `laptop.conf` (saved by the script in Step 3) and replace the two placeholders under
`[Peer]`:

```ini
PublicKey = <wg_server_pubkey from the bootstrap summary>
Endpoint = YOUR_SERVER_PUBLIC_IP:51820   # wireguard_port
```

Everything else in the file (`PrivateKey`, `Address`, `AllowedIPs`) was already correct — the
script only needed the server's identity, which didn't exist until now. Import the file into your
WireGuard client and connect.

Any *future* peer you add after this point already knows the server's real public key, so adding
one later is a single interactive run of the script with no manual patching needed — this
two-step dance is a one-time consequence of the server not existing yet in Step 3.

## Step 10 — Switch `inventory/hosts.yml` to the post-bootstrap state

```yaml
all:
  hosts:
    vps:
      ansible_host: 10.0.0.1              # the VPS's WireGuard address, not its public IP
      ansible_user: admin                 # the admin user from vars/users.yml
      ansible_port: 2222                  # your chosen ssh_port
      ansible_ssh_private_key_file: ~/.ssh/admin@example.com   # generated in Step 4
```

From here on, the public IP no longer accepts SSH on any port — every future run goes over the
VPN.

## Step 11 — Re-run, over the VPN

```bash
ansible-playbook -i inventory/ playbooks/bootstrap.yml
# Expected: 0 failed, most tasks "ok" (idempotent) — this is also the standard way to
# apply any later change to group_vars, vars/*.yml, or role defaults.
```

This re-run is also what the troubleshooting table below assumes when it says "fix and re-run" —
`bootstrap.yml` is safe to run as many times as needed.

## Step 12 — Next

Deploy your first app: [`docs/apps-deploy-setup.md`](apps-deploy-setup.md). Want GitHub Actions to
deploy it automatically instead? [`docs/ci-deploy-setup.md`](ci-deploy-setup.md).

Then work through [`docs/tests.md`](tests.md) end to end — section 1 (idempotence) and section 2
(SSH/hardening) matter most right after a first bootstrap.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| Pre-flight `assert` fails immediately | A required var (`domain`, `ssh_port`, `wireguard_peers`, ...) is still a placeholder |
| `ansible-vault` errors decrypting | `~/.vault_pass` missing/wrong, or the file was never encrypted (Step 5) |
| SSH to the public IP times out *after* bootstrap | Expected — hardening made SSH VPN-only. Connect WireGuard first (Step 9), then use the post-bootstrap inventory (Step 10) |
| SSH over the VPN times out | WireGuard tunnel not actually up locally (`ping 10.0.0.1` first), or `inventory/hosts.yml` still has the pre-bootstrap port/address |
| ACME/certificate errors | DNS provider API credentials wrong in the vault, or the DNS-01 propagation window hasn't passed yet — retry with `--tags traefik` |
| Alert emails firing for apps that don't exist | `vars/apps.yml` wasn't trimmed to `apps: []` before the first run (Step 1) |
