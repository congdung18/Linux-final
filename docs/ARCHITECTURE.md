# System Architecture & Engineering Design

This document details the infrastructure topology, security boundaries, IaC-to-configuration handoff, and architectural trade-offs behind the **Hardened Linux & Azure Cloud Infrastructure Stack**.

---

## 1. End-to-End Infrastructure Flow

The system cleanly separates **cloud resource lifecycle (Terraform)** from **OS & workload configuration (Ansible + Docker)**:

```mermaid
flowchart TD
    Dev["Control Node (Operator / CI)"]
    Dev -->|"1. terraform apply (ARM HTTPS API)"| TF["Azure Resources: RG -> VNet -> Subnet -> NSG + Public IP -> VM"]
    TF -->|"2. local_file writes IP"| Inv["ansible/inventory/azure.ini"]
    Inv -->|"3. ansible-playbook (SSH :22)"| Common["Role: common (UFW, SSH, Fail2ban, Auditd, unattended-upgrades)"]
    Common --> DockerRole["Role: docker (2 GiB Swap, Docker Engine, .env 0600, Compose, Timer)"]
    DockerRole --> Runtime["Live 3-Tier Stack (nginx -> backend -> db)"]
```

### Terraform Dependency Graph (DAG)
Terraform infers resource creation order automatically from attribute references (and reverses the graph on `terraform destroy`):
1. **Wave 1:** `azurerm_resource_group.main`
2. **Wave 2 (parallel):** `azurerm_virtual_network.main` (`10.10.0.0/16`), `azurerm_public_ip.app` (`Static` `Standard` + FQDN), `azurerm_network_security_group.app`
3. **Wave 3 (parallel):** `azurerm_subnet.app` (`10.10.1.0/24`), `local_file.ansible_inventory`
4. **Wave 4:** `azurerm_network_interface.app`
5. **Wave 5 (parallel):** `azurerm_linux_virtual_machine.app` (Ubuntu 24.04 LTS), `azurerm_network_interface_security_group_association.app`

---

## 2. Network & Security Boundaries

### Layer 1 — Cloud Edge (Azure SDN & NSG)
- **1:1 Edge NAT:** Azure maps the Static Public IP to the VM's private subnet NIC (`10.10.1.x`) via its Software Load Balancer (DNAT inbound / SNAT outbound); the Public IP never binds directly inside the guest OS.
- **Stateful NSG (`nsg-linux-final-prod`):**
  - Priority `100`: Allow TCP `22` strictly from `var.allowed_ssh_cidr` (validated CIDR, e.g., admin `/32`).
  - Priority `110`: Allow TCP `80` from `Internet`.
  - Priority `120`: Allow TCP `443` from `Internet`.
  - Default catch-all (`65500`): Deny all other inbound traffic.

### Layer 2 — Linux Host Hardening (`ansible/roles/common` & `roles/docker`)
- **SSH Hardening:** `PermitRootLogin no`, `PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `AllowTcpForwarding no`, `AllowAgentForwarding no`, `MaxSessions 2`, `AllowUsers azureuser`, validated via `sshd -t` before reload.
- **Host Firewall & Intrusion Prevention:** UFW explicitly allows `common_ssh_port` *before* enabling default-deny (preventing SSH lockouts across KVM `2222` and Azure `22` environments). Fail2ban monitors `sshd` via `systemd` journal backend.
- **Kernel Auditing:** Auditd tracks writes/attribute changes on `/etc/passwd` and `/etc/shadow` ([configs/auditd/50-identity.rules](../configs/auditd/50-identity.rules)).
- **Memory Resilience:** Idempotent 2 GiB `/swapfile` (`0600`, persisted in `/etc/fstab`, `vm.swappiness=10`) prevents OOM kills during container builds on 1 GiB free-tier VMs (`Standard_B2ats_v2` / `Standard_B1s`).

### Layer 3 — Container Isolation (`docker-compose.yml`)
- **Two-Network Segmentation:**
  - `web-net` (`172.28.0.0/24`): connects `nginx` (`172.28.0.10`), `backend`, and optional BIND9 DNS containers.
  - `db-net` (`internal: true`): connects **only** `backend` and `db` (`mariadb:11.4`). `nginx` cannot open a socket to `db:3306`, verified automatically in CI.
- **Least-Privilege Runtime:**
  - Every service enforces `read_only: true` with explicit `noexec,nosuid` `tmpfs` mounts, `cap_drop: [ALL]`, `security_opt: [no-new-privileges:true]`, `ulimits.core: 0`, and CPU/memory/PID cgroup caps.
  - Backend builds via a 2-stage Dockerfile ([configs/backend/Dockerfile](../configs/backend/Dockerfile)) and executes Gunicorn as non-root `appuser` (`uid 10001`) with `CapEff: 0000000000000000`.

### Layer 4 — Opt-In Authoritative DNS Lab (`--profile dns`)
- **`dns-primary` (`172.28.0.53` → host `127.0.0.1:5353`):** Authoritative primary for `linux-lab.local` and `0.28.172.in-addr.arpa` with `acl "trusted"` (`127.0.0.0/8`, `172.28.0.0/24`) and `allow-transfer { 172.28.0.54; };`.
- **`dns-secondary` (`172.28.0.54` → host `127.0.0.1:5354`):** Mounts zero zone files; pulls both forward and reverse zones dynamically via AXFR into `uid=53,gid=53` tmpfs `/var/cache/bind`.

---

## 3. Key Design Decisions & Trade-Offs

| Decision | Why We Chose It | Trade-Off |
| :--- | :--- | :--- |
| **BIND9 behind `profiles: ["dns"]`** | Cloud prod uses external DNS (Azure DNS / registrar) and Docker's embedded DNS (`127.0.0.11`) handles internal service discovery. Keeping BIND9 opt-in saves ~256 MB RAM on 1 GiB VMs. | CI and local DNS demos must explicitly pass `--profile dns`. |
| **SSH port `22` + NSG `/32` lock on Azure (vs `2222` on KVM)** | Cloud NSG source-IP filtering is far stronger than port obscurity, and Ubuntu 24.04 uses `ssh.socket` activation where port overrides add fragility. | Requires updating `allowed_ssh_cidr` via `terraform apply` if your home ISP IP changes. |
| **Role variable prefixing (`common_*`, `docker_*`)** | Satisfies `ansible-lint` `production` profile and prevents silent variable collisions across roles while keeping KVM (`group_vars/all.yml`) and Azure (`group_vars/azure_prod.yml`) isolated. | Slightly more verbose variable names in templates. |
| **`Standard_B2ats_v2` + `Standard_LRS` + 2 GiB Swap** | Stays within Azure for Students 750h/mo free compute allowance and avoids Premium SSD charges while keeping Docker builds reliable. | Static Standard Public IP still uses ~$3.65/mo of student credit; run `terraform destroy` when idle. |
| **Local `terraform.tfstate` (gitignored)** | Simple zero-overhead workflow for solo portfolio deployments. | For multi-engineer teams, migrate to `backend "azurerm"` (Azure Blob Storage + Blob Lease locking). |
