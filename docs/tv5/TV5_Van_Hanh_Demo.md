# TV5 — Vận hành, tự động hóa, demo và vấn đáp

## 1. Cài đặt trên Ubuntu 22.04

Các script chỉ đọc cấu hình trung tâm; không sửa hằng số trong mã khi đổi Nginx sang
Apache hoặc đổi endpoint.

```bash
cd ~/linux-final
sudo apt update
sudo apt install -y shellcheck rsync curl gzip util-linux msmtp-mta bsd-mailx

sudo install -d -m 750 /opt/linux-final/scripts/lib /etc/linux-final-ops
sudo install -m 750 scripts/ops_menu.sh scripts/deploy.sh \
  scripts/health_check.sh scripts/log_rotate.sh /opt/linux-final/scripts/
sudo install -m 640 scripts/lib/ops_common.sh /opt/linux-final/scripts/lib/
sudo install -m 640 configs/ops/ops.conf.example /etc/linux-final-ops/ops.conf

# Sửa email, endpoint, WEB_SERVER và đường dẫn cho đúng VM.
sudoedit /etc/linux-final-ops/ops.conf
# Vì unit dùng ProtectHome=true, cấu hình msmtp dùng /etc/msmtprc (chmod 600),
# không đặt duy nhất ở /root/.msmtprc.

sudo install -m 644 configs/systemd/healthcheck.service \
  configs/systemd/healthcheck.timer configs/systemd/logrotate-ops.service \
  configs/systemd/logrotate-ops.timer /etc/systemd/system/
sudo install -d -m 750 /var/log/linux-final-ops /var/lib/linux-final-ops/alerts
sudo systemctl daemon-reload
sudo systemctl enable --now healthcheck.timer logrotate-ops.timer
systemctl list-timers healthcheck.timer logrotate-ops.timer
```

Nếu đặt cả repo tại `/opt/linux-final`, có thể dùng trực tiếp các script trong repo thay
vì chép riêng; `ExecStart` trong unit đã dùng bố cục này. Trên Ubuntu, cần bảo đảm
`www-data` tồn tại và `/etc/myapp/app.env` vẫn là `root:root 600`.

## 2. Quyết định thiết kế

- `ops.conf` là nguồn cấu hình duy nhất. Các cặp `nginx|apache2`, `mariadb|mysql`
  và `ssh|sshd` cho phép cùng mã chạy trên nhiều cách đặt tên unit.
- Log dùng một dòng `key=value`, timestamp ISO-8601 và đồng thời gọi `logger`, nên
  vừa grep được file vừa tra được bằng `journalctl -t linux-final-<component>`.
- Cảnh báo băm `subject` thành file trạng thái. Cùng một loại sự cố chỉ gửi lại sau
  cooldown; `-f`/`--force` chỉ dùng khi trình diễn hoặc kiểm thử.
- Deploy dùng lock độc quyền, snapshot trước thay đổi, kiểm tra cú pháp trước reload,
  rồi mới smoke test tiến trình, port và HTTP. Bất kỳ bước nào sau snapshot thất bại
  đều khôi phục cả nội dung lẫn owner/mode từ tar.
- Health-check thu thập tất cả lỗi trong một lượt, thay vì dừng tại lỗi đầu tiên. Email
  vì thế chứa đủ CPU, disk, unit, listener và endpoint cần xử lý.
- Log rotation nén bản sao xong mới truncate. Nếu gzip thất bại, file gốc chưa bị
  đụng tới. Tên có nanosecond tránh đè file khi demo liên tiếp.

## 3. Kịch bản demo thực chiến 3 phút

Chuẩn bị trước: mở hai terminal, cấu hình `ALERT_EMAIL_TO`, gửi thử bằng lựa chọn 6
của menu, và đặt biến sau:

```bash
cd ~/linux-final
export OPS=/etc/linux-final-ops/ops.conf
```

### Demo 1 — ShellCheck sạch (20 giây)

```bash
find scripts -type f -name '*.sh' -print0 \
  | xargs -0 shellcheck -x -S style
echo "ShellCheck exit=$? (0 = sạch)"
```

Giải thích: `-x` theo dõi file `source`; `-S style` bật cả mức style, nghiêm hơn mặc
định. Không lọc output và không thêm `|| true`, nên mã 0 là bằng chứng thật.

### Demo 2 — Cấu hình app lỗi và auto-rollback (55 giây)

```bash
DEMO_SRC=$(mktemp -d /tmp/tv5-bad-deploy.XXXXXX)
mkdir -p "$DEMO_SRC/configs"
cp -a configs/backend "$DEMO_SRC/configs/backend"
printf '\nthis is invalid python !!!\n' >> "$DEMO_SRC/configs/backend/app.py"

sudo bash scripts/deploy.sh -s "$DEMO_SRC" -t app -c "$OPS" || true
sudo systemctl is-active myapp.service
curl -f http://127.0.0.1:5000/api/items
sudo tail -n 12 /var/log/linux-final-ops/ops.log
rm -rf -- "$DEMO_SRC"
```

Điểm cần chỉ trên màn hình: `py_compile` phát hiện lỗi ở bước 3; log có
`auto-rollback`; unit trở lại `active`; API trả thành công; hộp thư nhận cảnh báo có
đường dẫn snapshot. `|| true` ở đây chỉ giữ terminal demo tiếp tục sau lỗi có chủ ý,
không nằm trong script production.

### Demo 3 — Dừng dịch vụ và cảnh báo thật (45 giây)

```bash
sudo systemctl stop myapp.service
sudo bash scripts/health_check.sh -f -c "$OPS" || true
sudo journalctl -t linux-final-health-check -n 12 --no-pager
# Mở hộp thư và chỉ email vừa nhận.
sudo systemctl start myapp.service
curl -f http://127.0.0.1:5000/api/items
```

Health-check phải báo cả unit `inactive`, port app không lắng nghe và backend URL lỗi.
`-f` bỏ cooldown để email đến ngay trong buổi demo.

### Demo 4 — Giữ đúng ba thế hệ log (45 giây)

```bash
sudo install -m 640 /dev/null /tmp/tv5-demo.log
for n in 1 2 3 4; do
  printf 'generation=%s payload=%0500d\n' "$n" 0 | sudo tee -a /tmp/tv5-demo.log >/dev/null
  sudo bash scripts/log_rotate.sh -f /tmp/tv5-demo.log -k 3 -m 0 -c "$OPS"
done
ls -lh /tmp/tv5-demo.log*
printf 'Số file gz: '
find /tmp -maxdepth 1 -type f -name 'tv5-demo.log.*.gz' | wc -l
```

Kết quả phải có file gốc (vẫn cùng inode/descriptor), đúng 3 file `.gz`; thế hệ thứ
tư cũ nhất đã bị xóa. Có thể `zcat` một bản để chứng minh nội dung thật.

## 4. Năm câu vấn đáp chuyên sâu

### 4.1 `set -euo pipefail` thay đổi Bash thế nào? Bẫy với `grep`, `diff`, `((count++))`?

`-e` yêu cầu shell thoát khi một *simple command* không được kiểm tra trả khác 0.
Nhờ vậy `rsync`, `tar`, `curl` hoặc `systemctl` lỗi không bị bỏ qua và deploy không
được báo thành công giả. Tuy nhiên `-e` có ngoại lệ ngữ cảnh: lệnh làm điều kiện của
`if`, `while`, phía trái `&&`/`||`, hoặc bị phủ định bởi `!` không làm shell thoát.
Vì vậy mã phải kiểm tra rõ `if command; then ... else ... fi` khi non-zero là kết quả
dữ liệu hợp lệ.

`-u` biến việc đọc biến chưa khai báo thành lỗi. Nó bắt lỗi gõ sai tên biến cấu hình,
nhưng phải dùng `${var:-}` cho biến tùy chọn và `${1:-}` trước khi chắc chắn có đối
số. `pipefail` làm pipeline nhận mã lỗi của lệnh lỗi ngoài cùng bên phải, thay vì chỉ
lấy mã của lệnh cuối. Do đó `mysqldump | gzip > file` sẽ thất bại nếu `mysqldump`
lỗi dù `gzip` vẫn kết thúc 0.

Ba bẫy kinh điển:

- `grep` trả 1 khi *không tìm thấy*, không nhất thiết là sự cố. Viết
  `if grep -q pattern file; then ... fi`, không gọi trần nếu “không thấy” là hợp lệ.
- `diff` trả 1 khi file khác nhau, 2 mới là lỗi. Phải bắt mã trả và phân loại 0/1/2.
- `((count++))` trả status 1 khi biểu thức có giá trị 0, nên dưới `-e` có thể làm
  script chết ở lần tăng đầu. Dùng `((count += 1))` (giá trị sau tăng khác 0), hoặc
  đặt phép tăng trong ngữ cảnh kiểm tra phù hợp.

### 4.2 Backup lúc 02:00 khi phân vùng đầy 100% sẽ xảy ra gì?

Với `backup.sh` hiện tại, `mysqldump` ghi vào staging dưới `/tmp`. Nếu root filesystem
còn chỗ, dump vẫn hoàn thành; nếu chính root filesystem đầy, shell không ghi tiếp
được, `mysqldump`/redirect trả non-zero và EXIT trap xóa staging. Sau dump, script
tính kích thước SQL + app rồi so với `df` của `BACKUP_DIR`. Phân vùng backup còn 0
byte sẽ bị chặn *trước* `tar`, nên không tạo archive dở.

Nếu dung lượng thay đổi sau preflight (một tiến trình khác lấp đĩa), `tar -czf` sẽ
nhận `ENOSPC`, trả non-zero; EXIT trap xóa `PARTIAL_FILE` và checksum dở. `rsync` chỉ
chạy sau khi `tar -tzf` và SHA-256 thành công, nên không gửi file hỏng. Nếu đích VM2
đầy, `rsync` trả non-zero và giữ partial theo tùy chọn `--partial`; timer được systemd
đánh dấu failed.

Lớp TV5 bổ sung ba điểm: menu kiểm tra `MIN_BACKUP_FREE_MB` trước khi gọi TV2;
health-check cảnh báo `DISK_THRESHOLD` cho cả `/` và mount backup; ERR trap/cảnh báo
ghi rõ câu lệnh, dòng và exit code. Trong production nên thêm `OnFailure=` cho
`backup.service` hoặc nâng cấp script TV2 dùng chung `common.sh` để email phát ngay,
nhưng TV5 không tự ý sửa mã thuộc TV2.

### 4.3 Tại sao dùng `copytruncate` thay vì `mv`?

Tiến trình Python/Nginx giữ một file descriptor trỏ tới inode, không trỏ “theo tên”.
Nếu `mv ops.log ops.log.1`, descriptor cũ vẫn trỏ inode đã đổi tên; ứng dụng tiếp tục
ghi vào `.1` cho tới khi được signal/reopen. File `ops.log` mới có thể trống, làm quy
trình thu thập tưởng mất log.

`copytruncate` sao chép và nén nội dung, rồi dùng `: > "$LOG_FILE"`. Truncate giữ
nguyên inode và descriptor nên writer tự động ghi từ đầu file cũ. Đổi lại có một cửa
sổ rất nhỏ: dòng được ghi sau lúc copy nhưng trước truncate có thể mất. Giải pháp tốt
nhất nếu daemon hỗ trợ là `rename + signal reopen` (Nginx hỗ trợ), nhưng bộ công cụ
chung phải làm việc cả với app Python không có cơ chế reopen nên chọn copytruncate.

### 4.4 Luồng HTTPS 443 → proxy → app → MySQL và TV5 giám sát ở đâu?

1. UFW chỉ cho TCP 443 vào; Nginx/Apache accept và kết thúc TLS bằng certificate.
   Health-check xác nhận unit web active, port 443/80 đang listen và `curl -fsk` qua
   URL proxy. Deploy chạy `nginx -t`/`apache2ctl configtest` trước reload.
2. Proxy chuyển HTTP nội bộ và các header `Host`, `X-Forwarded-*` tới
   `127.0.0.1:5000`. TV5 kiểm tra `myapp.service`, listener app và gọi endpoint trực
   tiếp; nhờ đó phân biệt lỗi proxy với lỗi backend.
3. Flask đọc bí mật từ `/etc/myapp/app.env`, dùng tài khoản đặc quyền tối thiểu kết
   nối `127.0.0.1:3306`. Endpoint `/api/items` buộc request đi qua truy vấn thật; nếu
   DB chết hoặc credential sai, HTTP sẽ fail. Health-check còn kiểm tra unit MariaDB,
   bắt buộc listener loopback và báo động nếu thấy `0.0.0.0:3306` hoặc `[::]:3306`.
4. Log/audit/fail2ban cung cấp dấu vết và lớp phản ứng an ninh. TV5 giám sát hai unit,
   ghi sự kiện vào file + journald, rồi gửi email/Telegram có cooldown.

Nhờ gọi cả URL proxy và URL backend, người vận hành khoanh vùng nút chặn: 443 fail
nhưng 5000 tốt là proxy/TLS; cả hai fail nhưng DB tốt là app; endpoint truy vấn fail
kèm DB unit/3306 fail là tầng CSDL.

### 4.5 Xử lý race condition deploy/backup bằng `flock` như thế nào?

Script mở một lock file ổn định trên filesystem local rồi khóa descriptor suốt vòng
đời tiến trình:

```bash
exec 9>/run/lock/linux-final-deploy.lock
if ! flock -n 9; then
  echo "Một deploy khác đang chạy" >&2
  exit 1
fi
```

Lock gắn với file descriptor 9, tự nhả khi tiến trình thoát kể cả do lỗi/trap, nên
không có stale PID lock. `-n` fail-fast phù hợp timer/menu; có thể dùng `flock -w 30`
nếu muốn chờ tối đa 30 giây. Backup và deploy cần lock riêng nếu chúng chỉ chạm tài
nguyên khác nhau. Nếu deploy thay `/opt/myapp` đúng lúc backup đang tar thư mục này,
hai script nên lấy thêm **cùng một shared resource lock** (ví dụ
`/run/lock/linux-final-app-data.lock`) theo cùng thứ tự để tạo snapshot nhất quán và
tránh deadlock. `backup.sh` TV2 đã dùng `/var/lock/backup.lock`; `deploy.sh` TV5 dùng
`/run/lock/linux-final-deploy.lock`, nên từng loại không thể tự chạy chồng chính nó.

