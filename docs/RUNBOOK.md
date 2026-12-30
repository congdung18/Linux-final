# Operations & Disaster Recovery Runbook

Practical operator procedures for deploying, verifying, backing up, restoring, and troubleshooting this stack locally and on Azure.

---

## 1. Local Development & DNS Lab

### Start Core 3-Tier Stack (`nginx` + `backend` + `db`)
```bash
cp .env.example .env
docker compose up -d --build --wait
docker compose ps
```

### Smoke-Test API & Security Boundaries
```bash
# 1. Health & CRUD round-trip
curl -fsS http://localhost/health
curl -fsS -X POST http://localhost/api/items \
  -H "Content-Type: application/json" \
  -d '{"name":"smoke-item"}'
curl -fsS http://localhost/api/items

# 2. Virtual host routing (status page)
curl -fsS -H "Host: status.linux-lab.local" http://localhost/

# 3. Verify backend runs with zero effective Linux capabilities
docker compose exec -T backend grep -E '^CapEff:' /proc/1/status

# 4. Verify Nginx cannot reach MariaDB (must fail)
docker compose exec -T nginx nc -zv -w 2 db 3306
```

### Start & Verify BIND9 DNS Lab (`--profile dns`)
```bash
docker compose --profile dns up -d
dig @127.0.0.1 -p 5353 app.linux-lab.local +noall +answer       # Primary
dig @127.0.0.1 -p 5354 status.linux-lab.local +noall +answer    # Secondary (AXFR)
dig @127.0.0.1 -p 5353 -x 172.28.0.10 +noall +answer            # Reverse PTR
dig @127.0.0.1 -p 5353 linux-lab.local AXFR                     # Must return REFUSED

# Stop only DNS containers when finished
docker compose --profile dns stop dns-primary dns-secondary
```

---

## 2. Azure Cloud Provisioning & Deployment

### Prerequisites
- CLI tools installed: `az`, `terraform`, `ansible-playbook`, `ansible-lint`
- Local SSH keypair present (default: `~/.ssh/id_ed25519` & `~/.ssh/id_ed25519.pub`)
- Target branch (`v2/azure-prod`) pushed to GitHub so the VM can clone it

### Step 1 — Provision Infrastructure with Terraform
```bash
az login
az account show --query id -o tsv          # copy Subscription ID
curl -s https://ifconfig.me                # copy your public IP for /32 SSH rule

cd terraform
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars with subscription_id, allowed_ssh_cidr (<IP>/32), and unique dns_label

terraform init
terraform plan -out=tfplan                 # review every + / ~ / -/+ before applying
terraform apply tfplan                     # creates Azure resources + writes ../ansible/inventory/azure.ini
```

### Step 2 — Create Encrypted Ansible Vault Secrets
```bash
cd ../ansible
ansible-vault create inventory/group_vars/azure_prod_vault.yml
```
Populate the vault file with strong generated passwords (matching [vault.yml.example](../ansible/inventory/group_vars/vault.yml.example)):
```yaml
---
docker_db_name: "appdb"
docker_db_user: "appuser"
docker_db_pass: "<strong-app-password>"
docker_db_root_pass: "<strong-root-password>"
```

### Step 3 — Bootstrap & Deploy with Ansible
```bash
# Test SSH connectivity first
ansible -i inventory/azure.ini azure_prod -m ping

# Run full provisioning (common hardening + swap + Docker + Compose + backup timer)
ansible-playbook -i inventory/azure.ini playbooks/azure.yml \
  -e @inventory/group_vars/azure_prod_vault.yml --ask-vault-pass

# Re-run to verify idempotency (tasks should report ok, changed=0)
ansible-playbook -i inventory/azure.ini playbooks/azure.yml \
  -e @inventory/group_vars/azure_prod_vault.yml --ask-vault-pass
```

### Step 4 — Verify Live Azure VM
```bash
FQDN=$(terraform -chdir=../terraform output -raw fqdn)
curl -fsS "http://${FQDN}/health"
curl -fsS "http://${FQDN}/api/items"
```
SSH into the VM and inspect host controls:
```bash
ip a                          # confirms private NIC IP (10.10.1.x) behind Azure 1:1 DNAT
free -h                       # confirms 2 GiB /swapfile active
sudo ufw status verbose       # confirms default deny + 22/80/443
sudo fail2ban-client status sshd
systemctl list-timers linux-final-backup.timer
```

### Step 5 — Clean Teardown (Stop All Azure Billing)
```bash
cd terraform
terraform destroy
```

---

## 3. Backup & Disaster Recovery Drill

Backups run automatically at `02:00` daily via `linux-final-backup.timer`, or manually at any time:

```bash
# 1. Create a compressed, SHA-256 checksummed MariaDB dump (retains newest 7)
./docker/scripts/backup.sh
ls -lh backups/

# 2. Simulate catastrophic data loss (destructive test — lab/staging only!)
set -a && source .env && set +a
docker compose exec -T -e MYSQL_PWD="${DB_ROOT_PASS}" db \
  mariadb -u root "${DB_NAME}" -e "TRUNCATE TABLE items;"

# 3. Restore latest verified backup (aborts if SHA-256 check fails)
./docker/scripts/restore.sh

# 4. Confirm data recovery via API
curl -fsS http://localhost/api/items
```

---

## 4. Common Troubleshooting

| Symptom | Likely Cause | Fix |
| :--- | :--- | :--- |
| `RequestDisallowedByPolicy` on `terraform apply` | Azure for Students subscription restricts allowed regions. | Check Azure Portal → **Policy → Assignments → Allowed locations**, then update `location` in `terraform.tfvars`. |
| `Ansible is being run in a world writable directory` | `ansible/` has `0777` permissions so `ansible.cfg` is ignored for security. | Run `find ansible -type d -exec chmod 755 {} +`. |
| SSH timeout to Azure VM after IP change | Home ISP public IP changed; NSG rule `100` blocks the new IP. | Update `allowed_ssh_cidr` in `terraform.tfvars` and run `terraform apply` (updates NSG in-place `~`). |
| `502 Bad Gateway` from Nginx | `backend` container crashed or `db` isn't healthy yet. | Check `docker compose ps` and `docker compose logs --tail=50 backend db`. |
| `Error acquiring the state lock` in Terraform | Previous apply crashed or another terminal is running `apply`. | Confirm no process is running, then run `terraform force-unlock <LOCK_ID>`. |
| `git` task fails on Azure VM during Ansible run | `v2/azure-prod` branch not pushed to GitHub yet. | Push local commits (`git push -u origin v2/azure-prod`) and re-run `ansible-playbook`. |
