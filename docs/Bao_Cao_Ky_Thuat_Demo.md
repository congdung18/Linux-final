# BÁO CÁO KỸ THUẬT ĐỒ ÁN THỰC HÀNH LINUX (BẢN DEMO TỔNG HỢP)

**Môn học:** Hệ điều hành Linux & Ứng dụng — ĐHQG-HCM, Trường ĐH Khoa học Tự nhiên  
**Kiến trúc:** Hệ thống Web hợp nhất (Nginx Reverse Proxy + TLS $\rightarrow$ Flask Systemd App $\rightarrow$ MariaDB + Backup/Automation) trên 2 máy ảo Ubuntu 22.04 LTS Server (KVM/QEMU).

> [!NOTE]
> Đây là **bản thảo báo cáo tổng hợp hoàn chỉnh** được dựng từ mã nguồn, cấu hình và ảnh chụp thực nghiệm của cả **5 thành viên** hiện đã hợp nhất trên nhánh `main`. Trước khi xuất ra `Bao_Cao_Ky_Thuat.pdf`, nhóm chỉ cần điền Họ tên & MSSV của 5 thành viên.

---

## 1. Tổng Quan Hệ Thống & Phân Công Công Việc

### 1.1 Môi trường & Sơ đồ kết nối 2 VM
* **Trình ảo hóa:** KVM/QEMU (`libvirtd`) chạy trên máy chủ host Arch Linux.
* **Hệ điều hành khách:** Ubuntu 22.04.5 LTS Server (non-GUI, tài khoản quản trị non-root `ubuntu` có `sudo`).
* **Mạng ảo (`virbr0`):** Dải mạng `192.168.122.0/24`:
  * **VM1 (`srv-main`):** `192.168.122.117` — Máy chủ dịch vụ chính (Nginx, TLS, Flask `myapp.service`, MariaDB, Fail2ban, Auditd, bộ script vận hành).
  * **VM2 (`srv-backup`):** Máy chủ lưu trữ bản sao lưu từ xa qua `rsync`/SSH.

```mermaid
flowchart TD
    Client["Client / Trình duyệt / curl<br/>(Host Arch Linux / Mạng nội bộ)"]
    UFW["Tường lửa UFW (srv-main)<br/>Mở: 2222 (SSH), 80 (HTTP), 443 (HTTPS)"]
    Nginx["Nginx Reverse Proxy + TLS<br/>• app.linux.local (proxy)<br/>• status.linux.local (static)"]
    App["Backend Flask App (myapp.service)<br/>127.0.0.1:5000 | systemd Restart=on-failure"]
    DB["MariaDB (127.0.0.1:3306)<br/>DB: appdb | User: appuser (SELECT, INSERT)"]
    Disk["Phân vùng phụ 10GB (/dev/vdb1)<br/>Mount /mnt/data_backup qua /etc/fstab"]
    VM2["VM2 (srv-backup)<br/>Kho lưu trữ từ xa qua rsync/SSH"]
    Scripts["Bộ công cụ Bash (scripts/)<br/>ops_menu.sh | deploy.sh | health_check.sh<br/>backup.sh | restore.sh | log_rotate.sh"]

    Client -->|"HTTPS :443 / HTTP :80 (301)"| UFW
    UFW --> Nginx
    Nginx -->|"proxy_pass 127.0.0.1:5000"| App
    App -->|"PyMySQL (app.env chmod 600)"| DB
    Scripts -->|"backup.sh (systemd timer)"| Disk
    Disk -->|"rsync qua SSH key :2222"| VM2
```

### 1.2 Bảng phân công 5 thành viên
| Thành viên | Vai trò chính | Thành phần phụ trách & Sản phẩm trong repo |
| :---: | :--- | :--- |
| **TV 1** | Hạ tầng & Gia cố HĐH | 2 VM KVM, `/etc/fstab`, SSH port `2222`, UFW ([sshd_config](../configs/ssh/sshd_config), [fstab](../configs/storage/fstab), [setup_firewall.sh](../scripts/setup_firewall.sh)). |
| **TV 2** | CSDL & Sao lưu/Phục hồi | MariaDB `127.0.0.1`, `appuser`, `backup.sh`, `restore.sh`, `backup.timer` ([configs/database/](../configs/database), [backup.sh](../scripts/backup.sh), [restore.sh](../scripts/restore.sh), [docs/tv2/](./tv2)). |
| **TV 3** | Backend App & Systemd | Ứng dụng Flask (`GET/POST /api/items`, `/health`), `myapp.service`, `app.env` ([configs/backend/](../configs/backend)). |
| **TV 4** | Web Proxy, TLS & An ninh | Nginx 2 VHosts, OpenSSL TLS tự ký, HTTP 301 $\rightarrow$ HTTPS, Fail2ban, Auditd, Lynis ([configs/nginx/](../configs/nginx), [configs/fail2ban/](../configs/fail2ban), [configs/auditd/](../configs/auditd), [docs/tv4/](./tv4)). |
| **TV 5** | Tự động hóa & Vận hành | `ops_menu.sh`, `deploy.sh`, `health_check.sh`, `log_rotate.sh`, `ops_common.sh`, chuẩn `shellcheck` ([ops.conf.example](../configs/ops/ops.conf.example), [docs/tv5/](./tv5)). |

---

## 2. Các Bước Xây Dựng Cốt Lõi (Tái tạo hệ thống)

1. **Khởi tạo hạ tầng & phân vùng lưu trữ (TV 1):**
   * Dựng VM bằng Cloud-Init ([configs/cloud-init/user-data-main.yaml](../configs/cloud-init/user-data-main.yaml)).
   * Gắn đĩa QCOW2 10GB (`/dev/vdb`), định dạng `ext4` và mount bền vững vào `/mnt/data_backup` bằng UUID (`UUID=752f02e2-b8ee-4e01-a1e9-21c7786da006`) trong [configs/storage/fstab](../configs/storage/fstab) để tồn tại sau reboot.
   * ![UFW status](../screenshots/tv1/linuxFinal_ufw.png) ![Fstab mount](../screenshots/tv1/linuxFinal_fstab.png)
2. **Cơ sở dữ liệu MariaDB (TV 2):**
   * Ràng buộc lắng nghe nội bộ tại `bind-address = 127.0.0.1` trong [configs/database/50-server.cnf](../configs/database/50-server.cnf).
   * Chạy [configs/database/init_db.sql](../configs/database/init_db.sql) tạo database `appdb`, bảng `items`, và user `'appuser'@'localhost'` chỉ có quyền `SELECT, INSERT`.
3. **Ứng dụng Flask & Dịch vụ Systemd (TV 3):**
   * Mã nguồn [configs/backend/app.py](../configs/backend/app.py) cung cấp `GET /`, `GET /api/items`, `POST /api/items`, `GET /health` chạy tại `127.0.0.1:5000`.
   * Thông tin kết nối tách ra `/etc/myapp/app.env` (theo mẫu [app.env.example](../configs/backend/app.env.example)) với quyền hạn chế `chmod 600`.
   * Đóng gói bởi [configs/backend/myapp.service](../configs/backend/myapp.service) (`User=ubuntu`, `Restart=on-failure`, `RestartSec=3s`, `StandardOutput=journal`, `StandardError=journal`) cùng drop-in hardening [50-security.conf](../configs/systemd/myapp.service.d/50-security.conf).
   * **Bằng chứng thực nghiệm TV 3 (`screenshots/tv3/`):**
     * Quyền `chmod 600` của `/etc/myapp/app.env` và trạng thái `myapp.service`: ![app.env chmod 600](../screenshots/tv3/app_env_perm.png) ![myapp status](../screenshots/tv3/myapp_status.png)
     * Tự khởi động lại khi `kill -9` và kiểm thử API đầu-cuối qua Nginx: ![Auto restart](../screenshots/tv3/myapp_autorestart.png) ![API E2E](../screenshots/tv3/api_e2e.png)
4. **Reverse Proxy Nginx & TLS/HTTPS (TV 4):**
   * Phục vụ 2 Virtual Hosts trên cùng máy chủ Nginx (triển khai qua [setup_web.sh](../scripts/setup_web.sh) và [generate_tls.sh](../scripts/generate_tls.sh)):
     * `app.linux.local` ([app.conf.template](../configs/nginx/sites-available/app.conf.template)): Reverse proxy tới `http://127.0.0.1:5000` kèm các header `Host`, `X-Forwarded-For`, `X-Forwarded-Proto`.
     * `status.linux.local` ([status.conf.template](../configs/nginx/sites-available/status.conf.template)): Phục vụ trang trạng thái tĩnh ([index.html](../configs/nginx/html/status/index.html)).
     * Kết hợp [catch-all.conf.template](../configs/nginx/sites-available/catch-all.conf.template) và tự động chuyển hướng HTTP (80) $\rightarrow$ HTTPS (443) với mã `301`.
   * **Bằng chứng thực nghiệm Nginx & TLS (`screenshots/tv4/`):**
     * ![HTTPS app](../screenshots/tv4/01_https_app.png) ![HTTPS status](../screenshots/tv4/02_https_status.png) ![TLS redirect 301](../screenshots/tv4/03_tls_redirect.png)

### Vì sao dùng chứng chỉ TLS tự ký thay vì Let's Encrypt?
* Let's Encrypt cấp chứng chỉ qua giao thức ACME bằng cách yêu cầu máy chủ Let's Encrypt từ Internet truy cập ngược vào tên miền công khai của server trên cổng `80`/`443` để xác thực quyền sở hữu.
* Hệ thống lab chạy trên mạng ảo nội bộ (`192.168.122.0/24`) với tên miền cục bộ (`app.linux.local`, `status.linux.local`), không có IP công khai và không định tuyến từ Internet vào được, nên xác thực ACME chắc chắn thất bại.
* Do đó, nhóm sử dụng cặp khóa và chứng chỉ tự ký X.509 bằng `openssl` (hạn 365 ngày) cấu hình trong [linux-lab-tls.conf](../configs/nginx/snippets/linux-lab-tls.conf) để mã hóa toàn bộ lưu lượng HTTPS nội bộ.

---

## 3. Gia Cố Bảo Mật (Security Hardening)

### 3.1 Tường lửa UFW ([configs/firewall/ufw_status.txt](../configs/firewall/ufw_status.txt))
* Chính sách mặc định: `deny (incoming)`, `allow (outgoing)`.
* Chỉ mở 3 cổng tối thiểu:
  * **`2222/tcp`:** Cổng SSH quản trị (đã đổi khỏi cổng mặc định `22` để giảm nhiễu quét tự động).
  * **`80/tcp`:** Nhận kết nối HTTP để chuyển hướng `301` sang HTTPS.
  * **`443/tcp`:** Cổng phục vụ chính thức qua TLS/HTTPS.
* Cổng nội bộ `3306` (MariaDB) và `5000` (Flask) hoàn toàn không mở ra ngoài.

### 3.2 Gia cố SSH ([configs/ssh/sshd_config](../configs/ssh/sshd_config) & [50-tv4-hardening.conf](../configs/ssh/50-tv4-hardening.conf))
* Thiết lập `Port 2222`, `PermitRootLogin no`, `PubkeyAuthentication yes`, `AllowUsers ubuntu`.
* **Đánh đổi:** `PasswordAuthentication yes` được giữ lại có kiểm soát trong phạm vi lab để phục vụ mô phỏng kiểm thử tấn công dò mật khẩu cho `fail2ban` khi demo (trên môi trường production thực tế sẽ tắt hoàn toàn password auth).

### 3.3 Fail2ban, Auditd & Lynis (TV 1 & TV 4)
* **Fail2ban ([sshd.local.template](../configs/fail2ban/sshd.local.template)):** Jail SSH theo dõi nhật ký đăng nhập sai và tự động chặn IP nguồn sau 3 lần thất bại.
* **Auditd ([50-identity.rules](../configs/auditd/50-identity.rules)):** Theo dõi đọc/ghi/thay đổi trên `/etc/passwd` và `/etc/shadow` với khóa tìm kiếm `sensitive_auth_changes`, truy vết được `auid` gốc của người dùng kể cả khi dùng `sudo`.
* **Lynis ([run_lynis.sh](../scripts/run_lynis.sh)):** Cải thiện Hardening Index sau khi khắc phục các khuyến nghị bảo mật (`BANNER-7126`, `AUTH-9286`, `FILE-6310`).
* **Bằng chứng bảo mật (`screenshots/tv1/` & `screenshots/tv4/`):**
  * Fail2ban & Lynis (TV 1): ![Fail2ban SSH ban](../screenshots/tv1/linuxFinal_fail2ban.png) ![Lynis before](../screenshots/tv1/linuxFinal_lynis_before.png) ![Lynis after](../screenshots/tv1/linuxFinal_lynis_after.png)
  * Fail2ban, Auditd & Lynis comparison (TV 4): ![Fail2ban TV4](../screenshots/tv4/04_fail2ban.png) ![Auditd TV4](../screenshots/tv4/05_auditd.png) ![Lynis comparison](../screenshots/tv4/06_lynis_comparison.png)

---

## 4. Sao Lưu & Khôi Phục Thảm Họa (TV 2)

### 4.1 Kiến trúc sao lưu & chính sách lưu giữ
* **Script sao lưu:** [scripts/backup.sh](../scripts/backup.sh) đọc cấu hình từ `/etc/backup.conf` ([backup.conf.example](../configs/backup/backup.conf.example)).
* **Quy trình thực hiện:**
  1. Kiểm tra `mountpoint -q /mnt/data_backup` để tránh ghi tràn vào phân vùng gốc `/`.
  2. Dùng khóa `flock -n` (`/var/lock/backup.lock`) ngăn chạy chồng chéo giữa lịch tự động và chạy tay.
  3. Dump CSDL `appdb` (`mysqldump --single-transaction --routines --triggers`) và đóng gói cùng mã nguồn `/opt/myapp` thành `backup_YYYYmmdd_HHMMSS.tar.gz`, đồng thời sinh file kiểm tra toàn vẹn `.sha256`.
  4. Áp dụng **retention policy** (`RETENTION_DAYS=7`, hỗ trợ cờ `-d`) tự động xóa bản sao lưu cũ hơn ngưỡng trên cả `srv-main` và `srv-backup`.
  5. Đồng bộ sang `srv-backup` bằng `rsync` qua SSH key (`/root/.ssh/id_backup`, cổng `2222`).
* **Lập lịch tự động:** Sử dụng [backup.service](../configs/systemd/backup.service) và [backup.timer](../configs/systemd/backup.timer) chạy lúc `02:00:00` hằng ngày (`Persistent=true`).

### 4.2 Quy trình khôi phục & Bằng chứng kiểm thử
* **Script khôi phục:** [scripts/restore.sh](../scripts/restore.sh) hỗ trợ `-d` (chỉ CSDL), `-y` (bỏ qua hỏi xác nhận). Kiểm tra checksum `sha256sum -c` và `tar -tzf` trước khi giải nén, nạp lại SQL vào `mariadb`, đếm số bản ghi `items`, khôi phục mã nguồn và khởi động lại `myapp`.
* **Bằng chứng thực nghiệm (`screenshots/tv2/`):**
  * MariaDB chỉ nghe trên `127.0.0.1` và chặn `appuser` thực hiện `DELETE`: ![Bind 127.0.0.1](../screenshots/tv2/01_bind_127.0.0.1.png) ![Appuser denied](../screenshots/tv2/08_appuser_bi_tu_choi_delete.png)
  * Chạy `backup.sh`, đồng bộ sang `srv-backup`, retention & `backup.timer`: ![Backup run](../screenshots/tv2/02_backup_chay.png) ![Srv-backup](../screenshots/tv2/03_file_tren_srv-backup.png) ![Retention](../screenshots/tv2/04_retention.png) ![Timer](../screenshots/tv2/07_backup_timer.png)
  * Diễn tập thảm họa (`DROP TABLE` $\rightarrow$ `restore.sh` phục hồi nguyên vẹn): ![Drop table](../screenshots/tv2/05_drop_table.png) ![Restore success](../screenshots/tv2/06_restore_thanh_cong.png)

---

## 5. Bộ Công Cụ Vận Hành & Tự Động Hóa (TV 5)

Toàn bộ script dùng chuẩn `#!/usr/bin/env bash`, `set -euo pipefail`, bẫy lỗi chuẩn trong [ops_common.sh](../scripts/lib/ops_common.sh), đọc cấu hình tập trung từ `/etc/linux-final-ops/ops.conf` ([ops.conf.example](../configs/ops/ops.conf.example)), hỗ trợ `getopts` / `--help`, ghi log `key=value` đồng thời đẩy vào `journald` qua `logger`, và vượt qua `shellcheck` sạch 0 lỗi.

| Script | Mục đích & Tham số | Cơ chế xử lý lỗi, Khóa & Cảnh báo |
| :--- | :--- | :--- |
| **[ops_menu.sh](../scripts/ops_menu.sh)** | Giao diện CLI tương tác (`-c CONFIG`, `--help`) điều phối toàn bộ công cụ TV5 + backup/restore TV2. | Bắt `SIGINT` (`Ctrl+C`) quay lại menu không làm thoát chương trình; kiểm tra `mountpoint` & dung lượng trống trước khi backup. |
| **[deploy.sh](../scripts/deploy.sh)** | Triển khai web/app (`-s SOURCE_DIR`, `-t web\|app\|all`), chuẩn hóa quyền sở hữu. | Khóa `flock`, kiểm tra đường dẫn an toàn (`assert_safe_target`), chụp snapshot trước deploy; kiểm tra cú pháp & smoke test HTTP $\rightarrow$ **tự động rollback** nguyên trạng nếu lỗi. |
| **[health_check.sh](../scripts/health_check.sh)** | Giám sát CPU (`/proc/stat`), RAM (`/proc/meminfo`), Disk (`/` & `/mnt/data_backup`), service, port & HTTP (`-q`, `-f`). | Chủ động từ chối nếu DB nghe `0.0.0.0`/`[::]:3306`; gom tất cả lỗi rồi gửi cảnh báo qua **`msmtp`/`mail` hoặc Telegram** kèm cooldown chống spam. Lập lịch bởi [healthcheck.timer](../configs/systemd/healthcheck.timer). |
| **[log_rotate.sh](../scripts/log_rotate.sh)** | Xoay vòng và nén `.gz` log (`-f LOG_FILE`, `-k SỐ_BẢN`, `-m KB`). | Khóa `flock`, dùng cơ chế `copytruncate` an toàn (nén xong mới làm rỗng file gốc), đặt tên kèm nanosecond và dọn bản cũ vượt ngưỡng. Lập lịch bởi [logrotate-ops.timer](../configs/systemd/logrotate-ops.timer). |

* **Bằng chứng thực nghiệm TV 5 (`screenshots/tv5/`):**
  * Giao diện menu & Deploy auto-rollback: ![Ops menu](../screenshots/tv5/ops_menu.PNG) ![Deploy rollback](../screenshots/tv5/deploy_rollback.png)
  * Health-check cảnh báo, Log rotate & ShellCheck sạch 100%: ![Health check alert](../screenshots/tv5/health_check_alert.png) ![Log rotate](../screenshots/tv5/log_rotate.png) ![ShellCheck clean](../screenshots/tv5/shellcheck_clean.png)

---

## 6. Kịch Bản Demo Trực Tiếp (12–15 Phút)

1. **Khởi động & Hạ tầng (TV 1 — 2 phút):** Show 2 VM, `lsblk` & `mount | grep data_backup`, `sudo ufw status verbose`, giải thích cấu hình `sshd_config` cổng `2222`.
2. **CSDL & Backend (TV 2 & TV 3 — 3 phút):** `ss -tulpn | grep 3306` chứng minh `127.0.0.1`; test `POST` và `GET /api/items` qua Nginx; `ls -l /etc/myapp/app.env` (`600`); chạy `kill -9 <PID>` và xem `journalctl -u myapp.service` chứng minh tự khởi động lại.
3. **Web Proxy, TLS & Bảo mật (TV 4 — 3 phút):** Trình diễn theo [docs/tv4/demo.md](./tv4/demo.md): `curl -k -I` cả `app.linux.local` và `status.linux.local` (chứng minh 301 HTTP $\rightarrow$ HTTPS); mô phỏng SSH sai mật khẩu để `fail2ban` ban IP trực tiếp; xem `ausearch -k sensitive_auth_changes -i` và báo cáo Lynis.
4. **Sao lưu & Phục hồi (TV 2 — 3 phút):** Thực hiện theo [TV2_huong_dan_demo.md](./tv2/TV2_huong_dan_demo.md): chạy `backup.sh`, show file & `.sha256` trên `srv-backup`, xóa bảng `items` rồi chạy `restore.sh` khôi phục trực tiếp.
5. **Tự động hóa (TV 5 — 3 phút):** Thực hiện theo [TV5_Van_Hanh_Demo.md](./tv5/TV5_Van_Hanh_Demo.md): mở `ops_menu.sh`, demo `deploy.sh` tự động rollback khi cấu hình lỗi, mô phỏng lỗi để `health_check.sh -f` kích hoạt cảnh báo, xoay vòng log với `log_rotate.sh`, và chạy `shellcheck` tại chỗ.
