# Test Plan

This is a reference checklist, not a tutorial — work through it after following
[`docs/bootstrap-setup.md`](bootstrap-setup.md) and the other setup guides, to verify every
feature is actually operational. Each test includes the command to run and the expected result.

---

## Table of contents

- [1. Infrastructure & Idempotence](#1-infrastructure--idempotence)
- [2. SSH & Hardening](#2-ssh--hardening)
- [3. WireGuard](#3-wireguard)
- [4. DNS (Unbound)](#4-dns-unbound)
- [5. Traefik & TLS](#5-traefik--tls)
- [6. CrowdSec](#6-crowdsec)
- [7. Docker & Apps](#7-docker--apps)
- [8. Users](#8-users)
- [9. Monitoring](#9-monitoring)
- [10. System playbook](#10-system-playbook)
- [11. Audit](#11-audit)
- [12. Configuration customization](#12-configuration-customization)
- [13. CI/CD Deploy Pipeline](#13-cicd-deploy-pipeline)

---

## 1. Infrastructure & Idempotence

**Bootstrap completes without error**
```bash
ansible-playbook -i inventory/ playbooks/bootstrap.yml
# Expected: no failed tasks, post-bootstrap summary printed
```

**Bootstrap is idempotent**
```bash
ansible-playbook -i inventory/ playbooks/bootstrap.yml
ansible-playbook -i inventory/ playbooks/bootstrap.yml   # second run
# Expected: second run shows 0 changed, 0 failed
```

**Apps deploy is idempotent**
```bash
ansible-playbook -i inventory/ playbooks/apps.yml
ansible-playbook -i inventory/ playbooks/apps.yml   # second run
# Expected: second run shows 0 changed, 0 failed
```

---

## 2. SSH & Hardening

**SSH is only accessible via WireGuard**
```bash
# From outside VPN (disconnect WireGuard first)
ssh -p <ssh_port> <admin_user>@<server_public_ip>
# Expected: connection refused or timeout

# From inside VPN
ssh -p <ssh_port> <admin_user>@10.0.0.1
# Expected: successful login
```

**Root login is disabled**
```bash
ssh -p <ssh_port> root@10.0.0.1
# Expected: Permission denied (publickey)
```

**Password authentication is disabled**
```bash
ssh -p <ssh_port> -o PreferredAuthentications=password <admin_user>@10.0.0.1
# Expected: Permission denied
```

**SSH port matches config**
```bash
# Should succeed on configured port, fail on 22
ssh -p 22 <admin_user>@10.0.0.1
# Expected: Connection refused

ssh -p <ssh_port> <admin_user>@10.0.0.1
# Expected: successful login
```

**UFW rules**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 "sudo ufw status verbose"
# Expected:
#   80/tcp    ALLOW
#   443/tcp   ALLOW
#   51820/udp ALLOW
#   <ssh_port>/tcp ALLOW IN from 10.0.0.0/16
```

**Automatic security updates are configured**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 "systemctl is-enabled unattended-upgrades && sudo unattended-upgrade --dry-run -d"
# Expected: "enabled", then a dry-run log listing security-origin packages (or none pending)
```

---

## 3. WireGuard

**Tunnel is up**
```bash
ping -c 3 10.0.0.1
# Expected: 3 packets received, 0% packet loss
```

**SSH over VPN**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1
# Expected: successful login
```

**Admin peer — SSH access**
```bash
# Connect with an admin peer (10.0.1.x)
ssh -p <ssh_port> <admin_user>@10.0.0.1
# Expected: successful login

# Connect with a guest peer (10.0.2.x)
ssh -p <ssh_port> <admin_user>@10.0.0.1
# Expected: connection refused (UFW blocks 10.0.2.x from SSH)
```

**Peer revocation**
```bash
# Remove peer from vars/wireguard.yml, then:
ansible-playbook -i inventory/ playbooks/wireguard.yml
# Expected: peer can no longer connect (handshake fails)
```

---

## 4. DNS (Unbound)

**Internal resolution works over VPN**
```bash
# From a connected VPN client
dig @10.0.0.1 grafana.private.<domain>
# Expected: returns 10.0.0.1 (server VPN IP)

dig @10.0.0.1 <domain>
# Expected: returns the server's public IP
```

**No DNS leak**
```bash
# WireGuard config sets DNS = 10.0.0.1
# Verify via https://dnsleaktest.com while connected
# Expected: only your VPS IP appears in results
```

---

## 5. Traefik & TLS

**HTTP redirects to HTTPS**
```bash
curl -sI http://<domain>
# Expected: 301 or 308, Location: https://...
```

**HTTPS works on each app**
```bash
curl -sI https://<domain>
curl -sI https://tetris.demo.<domain>
curl -sI https://excalidraw.prod.private.<domain>   # from VPN only
# Expected: HTTP 200
```

**TLS certificate is valid**
```bash
curl -sv https://<domain> 2>&1 | grep -E "subject|issuer|expire"
# Expected: Let's Encrypt issuer, valid expiry > 14 days
```

**Custom error page (L7 theme)**
```bash
# Stop an app container
docker stop tetris
curl -si https://tetris.demo.<domain>
# Expected: HTTP response with L7-themed HTML, not "404 page not found"
docker start tetris

# Unknown route
curl -si https://<domain>/this-does-not-exist
# Expected: L7-themed error page
```

**Security headers — A+ score**
```bash
curl -sI https://<domain> | grep -iE "strict-transport|x-frame|x-content-type|referrer|permissions|content-security"
# Expected: all 6 headers present

# Full score check: https://securityheaders.com/?q=<domain>
# Expected: A or A+
```

**Server header removed**
```bash
curl -sI https://<domain> | grep -i "^server:"
# Expected: empty — no output
```

---

## 6. CrowdSec

**Container is running**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 "docker exec crowdsec cscli version"
# Expected: CrowdSec version output
```

**Firewall bouncer is active**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 "sudo systemctl status crowdsec-firewall-bouncer"
# Expected: active (running)
```

**Bouncer is registered**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 "docker exec crowdsec cscli bouncers list"
# Expected: firewall-bouncer listed
```

**Bouncer applies bans via nftables**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 \
  "docker exec crowdsec cscli decisions add --ip 1.2.3.4 --duration 1m --reason test && \
   sudo nft list ruleset | grep 1.2.3.4"
# Expected: IP visible in crowdsec nftables set
```

**Ban on repeated SSH failures**
```bash
# Attempt 5+ failed logins from any IP inside VPN
for i in $(seq 1 6); do
  ssh -p <ssh_port> -o StrictHostKeyChecking=no wronguser@10.0.0.1 2>/dev/null || true
done

ssh -p <ssh_port> <admin_user>@10.0.0.1 "docker exec crowdsec cscli decisions list"
# Expected: your IP listed with action=ban

# To unban:
ssh -p <ssh_port> <admin_user>@10.0.0.1 "docker exec crowdsec cscli decisions delete --ip <your_ip>"
```

---

## 7. Docker & Apps

**All containers are running**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 "docker ps --format 'table {{.Names}}\t{{.Status}}'"
# Expected: all app and infra containers show "Up"
```

**Deploy a specific app**
```bash
ansible-playbook -i inventory/ playbooks/apps.yml -e target_app=tetris
# Expected: only tetris tasks run
```

**Stop and restart an app**
```bash
ansible-playbook -i inventory/ playbooks/apps.yml --tags stop -e target_app=tetris
curl -si https://tetris.demo.<domain>
# Expected: L7 error page

ansible-playbook -i inventory/ playbooks/apps.yml --tags restart -e target_app=tetris
curl -si https://tetris.demo.<domain>
# Expected: HTTP 200
```

**Update an app (image-based)**
```bash
ansible-playbook -i inventory/ playbooks/apps.yml --tags update -e target_app=excalidraw
# Expected: image pulled, container recreated
```

**Update an app (git-based)**
```bash
ansible-playbook -i inventory/ playbooks/apps.yml --tags update -e target_app=adimb.dev
# Expected: git pull forced, image rebuilt, container recreated
```

**Private app is VPN-only**
```bash
# From outside VPN
curl -si https://excalidraw.prod.private.<domain>
# Expected: 403 Forbidden (or connection refused)

# From inside VPN
curl -si https://excalidraw.prod.private.<domain>
# Expected: HTTP 200
```

---

## 8. Users

**Create a user**
```bash
# Add user to vars/users.yml, then:
ansible-playbook -i inventory/ playbooks/users.yml

ssh -p <ssh_port> <admin_user>@10.0.0.1 "id newuser"
# Expected: uid=...(newuser) groups=...
```

**SSH key injection**
```bash
ssh -p <ssh_port> newuser@10.0.0.1
# Expected: login without password prompt
```

**Delete a user**
```bash
# Set state: absent in vars/users.yml, then:
ansible-playbook -i inventory/ playbooks/users.yml

ssh -p <ssh_port> <admin_user>@10.0.0.1 "id newuser"
# Expected: no such user
```

**sudo access**
```bash
# User with nopasswd_sudo: true
ssh -p <ssh_port> <admin_user>@10.0.0.1 "sudo whoami"
# Expected: root (no password prompt)
```

---

## 9. Monitoring

**All Prometheus targets are up**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 \
  "docker exec prometheus wget -qO- 'http://localhost:9090/api/v1/targets' | python3 -m json.tool | grep -E '\"health\"'"
# Expected: all targets show "health": "up"
#   alertmanager, cadvisor, crowdsec, node, prometheus, traefik
```

**Grafana is accessible**
```bash
curl -si https://grafana.private.<domain>
# Expected: HTTP 200 (from VPN)
```

**Loki receives logs**
```bash
# In Grafana: Explore → Loki → run query {job="docker"}
# Expected: container logs visible

# Or via API from the server
ssh -p <ssh_port> <admin_user>@10.0.0.1 \
  "docker exec prometheus wget -qO- 'http://loki:3100/loki/api/v1/labels' | grep -o '\"status\":\"success\"'"
# Expected: "status":"success"
```

**Prometheus scrapes Traefik metrics**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 \
  "docker exec prometheus wget -qO- 'http://traefik:8082/metrics' | head -3"
# Expected: Prometheus metric lines (# HELP ...)
```

**Alertmanager sends email**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 \
  "docker exec alertmanager amtool alert add alertname='TestAlert' severity='warning' \
   --alertmanager.url=http://localhost:9093"
# Expected: email received within ~30 seconds
```

**ContainerDown alert fires**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 "docker stop tetris"
# Wait ~6 minutes (5m Prometheus staleness + 1m for: duration)
# Expected: email with subject "[FIRING] ContainerDown"

ssh -p <ssh_port> <admin_user>@10.0.0.1 "docker start tetris"
# Expected: email with subject "[RESOLVED] ContainerDown"
```

**SSL expiry alert — verify metric exists**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 \
  "docker exec prometheus wget -qO- 'http://traefik:8082/metrics' | grep tls_certs_not_after"
# Expected: metric line with expiry timestamp
```

---

## 10. System playbook

**Package update**
```bash
ansible-playbook -i inventory/ playbooks/system.yml --tags update
# Expected: apt dist-upgrade runs, no errors
```

---

## 11. Audit

**No ghost users or orphan containers on clean setup**
```bash
ansible-playbook -i inventory/ playbooks/audit.yml
# Expected:
#   Ghost users: None detected.
#   Orphan containers: None detected.
```

---

## 12. Configuration customization

Tests to verify that changing configuration variables produces the expected behavior.

### App routing

**`subdomain_prefix: true` → `app.env.<domain>`**
```bash
# In vars/apps.yml: subdomain_prefix: true, environment: demo
curl -sI https://tetris.demo.<domain>
# Expected: HTTP 200
```

**`subdomain_prefix: false` → `app.<domain>`**
```bash
# In vars/apps.yml: subdomain_prefix: false
# After: ansible-playbook -i inventory/ playbooks/apps.yml
curl -sI https://tetris.<domain>
# Expected: HTTP 200

curl -sI https://tetris.demo.<domain>
# Expected: 404 error page (route no longer exists)
```

**`domain_override` → arbitrary domain**
```bash
# In vars/apps.yml: domain_override: "staging.adimb.dev"
curl -sI https://staging.adimb.dev
# Expected: HTTP 200, routes to that app
```

**`private: true` → VPN-only**
```bash
# From outside VPN
curl -sI https://excalidraw.prod.private.<domain>
# Expected: 403 Forbidden

# From inside VPN
curl -sI https://excalidraw.prod.private.<domain>
# Expected: HTTP 200
```

**`state: stopped` → container stopped, not removed**
```bash
# In vars/apps.yml: state: stopped
ansible-playbook -i inventory/ playbooks/apps.yml -e target_app=tetris
ssh -p <ssh_port> <admin_user>@10.0.0.1 "docker ps -a --filter name=tetris --format '{{.Status}}'"
# Expected: Exited (not running, but still exists)
```

**`state: absent` → container and compose removed**
```bash
# In vars/apps.yml: state: absent
ansible-playbook -i inventory/ playbooks/apps.yml -e target_app=tetris
ssh -p <ssh_port> <admin_user>@10.0.0.1 "docker ps -a --filter name=tetris"
# Expected: empty — container does not exist
```

### App targeting

**`target_app` only affects the targeted app**
```bash
ansible-playbook -i inventory/ playbooks/apps.yml --tags update -e target_app=tetris
# Expected:
#   - tetris: git pull / image pull + recreate
#   - adimb.dev, excalidraw: no tasks run (skipped)
```

### App alerting

**`alert: true` → ContainerDown fires**
```bash
# In vars/apps.yml: alert: true on tetris
ssh -p <ssh_port> <admin_user>@10.0.0.1 "docker stop tetris"
# Wait ~2 minutes
# Expected: email alert "[FIRING] ContainerDown" with container=tetris
ssh -p <ssh_port> <admin_user>@10.0.0.1 "docker start tetris"
```

**`alert: false` → no ContainerDown alert**
```bash
# In vars/apps.yml: alert: false on excalidraw
ssh -p <ssh_port> <admin_user>@10.0.0.1 "docker stop excalidraw"
# Wait 5 minutes
# Expected: no email alert for excalidraw
ssh -p <ssh_port> <admin_user>@10.0.0.1 "docker start excalidraw"
```

### WireGuard access tiers

**Admin peer (`10.0.1.x`) — full access**
```bash
# Connect with admin peer
ping -c 2 10.0.0.1                              # VPN reachable
ssh -p <ssh_port> <admin_user>@10.0.0.1        # SSH allowed
curl -sI https://grafana.private.<domain>       # monitoring accessible
```

**Guest peer (`10.0.2.x`) — private apps only**
```bash
# Connect with guest peer
ping -c 2 10.0.0.1                              # VPN reachable
ssh -p <ssh_port> <admin_user>@10.0.0.1        # Expected: connection refused
curl -sI https://grafana.private.<domain>       # Expected: 403 Forbidden
curl -sI https://excalidraw.prod.private.<domain>   # Expected: 200 (private app allowed)
```

### Monitoring access

**`monitoring_private: true` → VPN-only**
```bash
# From outside VPN
curl -sI https://grafana.private.<domain>
# Expected: 403 or connection refused

# From inside VPN
curl -sI https://grafana.private.<domain>
# Expected: HTTP 200
```

**`monitoring_private: false` → publicly accessible**
```bash
# After setting monitoring_private: false and redeploying
# From outside VPN
curl -sI https://grafana.<domain>
# Expected: HTTP 200
```

### Alert thresholds

**Custom threshold triggers alert**
```bash
# In vars/monitoring.yml: monitoring_alert_memory_threshold: 1
ansible-playbook -i inventory/ playbooks/monitoring.yml
# Wait ~5 minutes
# Expected: email "[FIRING] HighMemoryUsage" (threshold is 1%, always exceeded)

# Restore: monitoring_alert_memory_threshold: 85
ansible-playbook -i inventory/ playbooks/monitoring.yml
```

### Users configuration

**`nopasswd_sudo: false` → password required for sudo**
```bash
# In vars/users.yml: nopasswd_sudo: false
ansible-playbook -i inventory/ playbooks/users.yml
ssh -p <ssh_port> <user>@10.0.0.1 "sudo whoami"
# Expected: password prompt (or Permission denied if no password set)
```

**`groups: [docker]` without sudo → Docker access only**
```bash
# User with groups: [docker], nopasswd_sudo: false
ssh -p <ssh_port> deployuser@10.0.0.1 "docker ps"
# Expected: lists containers (docker group access)

ssh -p <ssh_port> deployuser@10.0.0.1 "sudo whoami"
# Expected: permission denied
```

**`generate_ssh_key: true` → keypair generated locally**
```bash
# After running playbooks/users.yml
ls ~/.ssh/<ssh_key_name>.pub
# Expected: file exists

ssh -p <ssh_port> <user>@10.0.0.1
# Expected: login without password
```

### Hardening customization

**`unattended_upgrades_reboot: true` → reboot timer configured**
```bash
# In roles/hardening/defaults/main.yml (or a host/group var override): unattended_upgrades_reboot: true
ansible-playbook -i inventory/ playbooks/bootstrap.yml --tags hardening
ssh -p <ssh_port> <admin_user>@10.0.0.1 "grep Automatic-Reboot /etc/apt/apt.conf.d/50unattended-upgrades"
# Expected: Automatic-Reboot "true"; Automatic-Reboot-Time "04:00"
```

### Traefik customization

**Error pages theme**
```bash
# In roles/traefik/defaults/main.yml: traefik_error_pages_theme: ghost
ansible-playbook -i inventory/ playbooks/bootstrap.yml --tags traefik
curl -s https://<domain>/nonexistent | grep -i "ghost\|l7\|theme"
# Expected: page reflects the configured theme
```

**`traefik_dashboard_enabled: true`**
```bash
# After enabling dashboard and redeploying traefik
curl -sI https://traefik.<domain>/dashboard/
# Expected: HTTP 200 (if router configured) or accessible via VPN
```

---

## 13. CI/CD Deploy Pipeline

Full validation matrix (14 tests, including rollback and leak-isolation checks) lives in
[docs/playbooks.md](playbooks.md#ci_deployyml). Quick sanity checks:

**Restricted key only runs the deploy script**
```bash
ssh -i ci_<site>_<env> deploy-<site>-<env>@10.0.0.1 "sha256:$(printf '0%.0s' {1..64})"
# Expected: fails at docker pull (image doesn't exist), nothing else executes
```

**A site's key does not work on another site's account**
```bash
ssh -i ci_site_a_staging deploy-site_b-production@10.0.0.1 x
# Expected: Permission denied
```

**sudo is scoped to exactly one script and one environment**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 "sudo -l -U deploy-site_a-staging"
# Expected: one line — /opt/deploy/deploy-site_a.sh staging *
```

**Deploy account is gated only by ci_deploy_ssh_group**
```bash
ssh -p <ssh_port> <admin_user>@10.0.0.1 "id deploy-site_a-staging"
# Expected: groups include ssh-ci-deploy, not docker
```

**Real deploy and automatic rollback**
```bash
# Merge to main → staging deploys
ssh -p <ssh_port> <admin_user>@10.0.0.1 "tail -5 /var/log/ci-deploy.log"
# Expected: "success <digest>"

# Deploy an image whose /api/health responds 500
# Expected: "healthcheck failed", then "rollback OK to <previous digest>"
```
