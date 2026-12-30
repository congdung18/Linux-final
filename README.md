# Hardened Linux & Azure Cloud Infrastructure Stack

**End-to-end automated Linux infrastructure project** demonstrating production-style cloud provisioning (**Terraform**), idempotent host hardening & deployment (**Ansible**), container security isolation (**Docker Compose**), authoritative primary/secondary DNS (**BIND9**), automated disaster recovery (**SHA-256 verified MariaDB backups**), and **GitHub Actions CI**.

> **Tech Stack:** Azure (ARM) · Terraform (`azurerm ~> 4.0`) · Ansible (`ansible-lint` production profile) · Docker Compose · Nginx 1.27 · Python 3.12 / Flask / Gunicorn · MariaDB 11.4 · BIND9 9.18 · UFW · Fail2ban · Auditd · GitHub Actions · Hadolint

---

## Key Engineering Highlights

- **Declarative Azure Provisioning (`terraform/`):** Provisions Resource Group, VNet/Subnet, IP-locked NSG (`22` restricted to admin `/32`; `80`/`443` public), Static Standard Public IP + Azure FQDN, and an Ubuntu 24.04 LTS VM (`Standard_B2ats_v2` / `Standard_B1s` free-tier eligible) — automatically generating `ansible/inventory/azure.ini` on `apply`.
- **Idempotent Host Hardening & Bootstrap (`ansible/`):** Passes `ansible-lint` at the strict **`production` profile (0 failures, 0 warnings)**. Configures key-only SSH, UFW default-deny, Fail2ban, Auditd identity watches, `unattended-upgrades`, a 2 GiB swapfile for 1 GiB cloud VMs, Docker Engine (`deb822` apt repo, `amd64`/`arm64`), Vault-backed `.env` rendering (`0600`, `no_log: true`), and a daily `systemd` backup timer.
- **Defense-in-Depth Container Stack (`docker-compose.yml`):** Multi-stage non-root Gunicorn/Flask runtime with `read_only: true`, `cap_drop: [ALL]`, `no-new-privileges:true`, cgroup CPU/RAM/PID ceilings, `json-file` log rotation, and two isolated bridge networks (`web-net` + `internal: true` `db-net` preventing Nginx from reaching MariaDB directly).
- **Opt-In Authoritative DNS Lab (`--profile dns`):** Primary/Secondary BIND9 (`172.28.0.53` / `.54`) with forward (`A`, `CNAME`, `TXT`, `SRV`) and reverse (`PTR`) zones, automatic AXFR zone replication, and strict `acl "trusted"` / `allow-transfer` lockdown — isolated behind a Compose profile so cloud deployments remain lean.
- **Verified Backup & Disaster Recovery (`docker/scripts/`):** `flock`-guarded compressed MariaDB dumps with SHA-256 checksums, 7-generation retention pruning, and checksum-verified restore scripts.
- **Automated CI Verification (`.github/workflows/docker-ci.yml`):** Lints the backend Dockerfile with Hadolint, validates Compose config, and runs live API round-trip, zero-capability (`/proc/1/status` `CapEff`), network isolation (`nginx` → `db:3306` blocked), and DNS checks.

---

## Architecture Overview

```mermaid
flowchart TD
    Control["Control Node (Terraform + Ansible)"]
    Control -->|"Azure REST API (azurerm)"| AzureEdge["Azure Edge: Static Public IP + 1:1 DNAT + NSG"]
    Control -->|"SSH :22 (Key-Only, Admin IP/32)"| Host["Ubuntu 24.04 VM (UFW · Fail2ban · Auditd · 2 GiB Swap)"]
    AzureEdge -->|"HTTP :80 / HTTPS :443"| Host

    subgraph DockerHost["Docker Compose Stack (Hardened read_only Containers)"]
        Nginx["nginx:1.27-alpine (web-net 172.28.0.10)"]
        Backend["Flask + Gunicorn (non-root, cap_drop: ALL)"]
        DB["mariadb:11.4 (db-net internal: true)"]
        Backup["systemd Timer (02:00 daily -> backup.sh + SHA-256)"]
    end

    Host --> Nginx
    Nginx -->|"proxy_pass :5000 (web-net)"| Backend
    Backend -->|"SQL :3306 (db-net only)"| DB
    Backup -->|"mariadb-dump + flock"| DB

    subgraph OptionalDNS["Opt-In Lab Profile (--profile dns)"]
        DNS1["BIND9 Primary (172.28.0.53 -> :5353)"]
        DNS2["BIND9 Secondary (172.28.0.54 -> :5354)"]
        DNS1 -->|"AXFR Zone Transfer"| DNS2
    end
```

For design rationale, network ACLs, and security trade-offs, see [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

---

## Repository Structure

```text
.
├── terraform/                 # Azure IaC (RG, VNet, NSG, Public IP, Ubuntu VM + Ansible inventory handoff)
├── ansible/                   # Config management (roles: common, docker + legacy KVM database/backend/nginx)
│   ├── inventory/             # KVM hosts.ini, Azure azure.ini.example, group_vars/, vault.yml.example
│   ├── playbooks/             # azure.yml (Azure Docker prod) and site.yml (legacy 2-VM bare-metal lab)
│   └── roles/                 # common (OS hardening) & docker (swap, Docker Engine, Compose, backup timer)
├── docker/                    # Container assets: Nginx vhosts, DB init.sql, BIND9 zones, backup/restore scripts
├── configs/                   # Backend Flask app, multi-stage Dockerfile, SSH/Fail2ban/Auditd/Nginx configs
├── scripts/                   # Standalone Bash ops toolkit (deploy w/ rollback, health_check, log_rotate, CLI menu)
├── .github/workflows/         # GitHub Actions CI (Hadolint + Compose integration & security smoke tests)
├── docs/                      # ARCHITECTURE.md (system design) & RUNBOOK.md (deploy, DR, troubleshooting)
└── docker-compose.yml         # Hardened 3-tier stack + opt-in BIND9 DNS profile
```

---

## Quick Start

### 1. Run Locally (3-Tier Stack)
```bash
cp .env.example .env
docker compose up -d --build --wait

# Verify health and DB write/read round-trip
curl -fsS http://localhost/health
curl -fsS -X POST http://localhost/api/items -H "Content-Type: application/json" -d '{"name":"hello-prod"}'
curl -fsS http://localhost/api/items
```

### 2. Run with Optional BIND9 Primary/Secondary DNS Lab
```bash
docker compose --profile dns up -d
dig @127.0.0.1 -p 5353 app.linux-lab.local +short        # Primary (CNAME -> 172.28.0.10)
dig @127.0.0.1 -p 5354 status.linux-lab.local +short     # Secondary (synced via AXFR)
dig @127.0.0.1 -p 5353 -x 172.28.0.10 +short             # Reverse PTR -> nginx.linux-lab.local.
```

### 3. Provision & Deploy to an Azure VM (Terraform → Ansible)
```bash
# Step 1: Provision Azure VM + NSG + auto-generate ansible/inventory/azure.ini
az login
cd terraform
cp terraform.tfvars.example terraform.tfvars   # set subscription_id, allowed_ssh_cidr, dns_label
terraform init && terraform plan && terraform apply

# Step 2: Harden OS, create 2 GiB swap, install Docker, and deploy stack
cd ../ansible
ansible-vault create inventory/group_vars/azure_prod_vault.yml   # see group_vars/vault.yml.example
ansible-playbook -i inventory/azure.ini playbooks/azure.yml \
  -e @inventory/group_vars/azure_prod_vault.yml --ask-vault-pass

# Step 3: Tear down cleanly when finished (prevents residual IP/disk billing)
cd ../terraform && terraform destroy
```

Full step-by-step operations, DR drills, and troubleshooting are documented in [docs/RUNBOOK.md](docs/RUNBOOK.md).

---

## Security & Operations Controls

| Layer | Implemented Controls | Source |
| :--- | :--- | :--- |
| **Cloud Edge** | Azure NSG default-deny; SSH (`22`) locked to admin `/32`; password auth disabled at cloud-init | [terraform/network.tf](terraform/network.tf), [terraform/compute.tf](terraform/compute.tf) |
| **Linux Host** | UFW default-deny (`22`, `80`, `443`), key-only SSH, Fail2ban `sshd` jail, Auditd `/etc/passwd` & `/etc/shadow` watches, `unattended-upgrades` | [ansible/roles/common/](ansible/roles/common/) |
| **Containers** | Non-root user (`uid 10001`), `read_only: true`, `cap_drop: [ALL]`, `no-new-privileges`, `ulimits.core: 0`, CPU/RAM/PID limits | [docker-compose.yml](docker-compose.yml), [configs/backend/Dockerfile](configs/backend/Dockerfile) |
| **Network Isolation** | `db-net` marked `internal: true`; Nginx has zero network path to `db:3306` | [docker-compose.yml](docker-compose.yml) |
| **Secrets** | Gitignored `.env` (`0600`), `ansible-vault` AES-256 encryption, `no_log: true`, gitignored `terraform.tfvars` & `*.tfstate*` | [.gitignore](.gitignore), [ansible/roles/docker/](ansible/roles/docker/) |
| **Backup & DR** | Daily `systemd` timer, `flock` concurrency lock, `mariadb-dump --single-transaction`, SHA-256 verification, 7-copy retention | [docker/scripts/backup.sh](docker/scripts/backup.sh), [docker/scripts/restore.sh](docker/scripts/restore.sh) |

---

## Verification & Quality Gates

```bash
# Validate Terraform HCL formatting and schema
terraform -chdir=terraform fmt -check -diff && terraform -chdir=terraform validate

# Validate Ansible syntax and strict production lint rules
(cd ansible && ansible-playbook -i inventory/azure.ini.example playbooks/azure.yml --syntax-check)
(cd ansible && ansible-lint playbooks/azure.yml roles/common roles/docker)

# Validate Docker Compose manifest and Docker DR scripts
docker compose config -q
shellcheck -S warning docker/scripts/*.sh
```

---

## Documentation & Roadmap

- **[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)** — Network topology, defense-in-depth design, Terraform/Ansible handoff, and engineering trade-offs.
- **[docs/RUNBOOK.md](docs/RUNBOOK.md)** — Azure deployment guide, Ansible Vault setup, backup/restore DR drill, and troubleshooting.
- **Planned Enhancements:** Automated Let's Encrypt TLS termination on Docker Nginx port `443`, DB connectivity probe inside `/health`, and expanding GitHub Actions CI with `--profile dns`, `ansible-lint`, `terraform validate`, and Trivy scanning.

*Origin note: Originally built as a 2-VM Linux systems administration project (KVM, UFW, Nginx TLS, systemd, Bash ops tooling), then evolved into a containerized, IaC-provisioned Azure deployment stack.*
