# Deploy Localman (localman.hoandat.com)

> `<SERVER_65_IP>` là IPv4 công khai của server .65. Repo công khai nên không ghi IP thật; lấy từ tệp credential lab (`ALL_IN_ONE_STAGING_DEV`, entry `SSH_SERVER_STAGING`).

Localman chạy trên server dùng chung `<SERVER_65_IP>` theo quy ước của server đó, giống IdP `auth.hoandat.com`: một process pm2, nginx giữ TLS, không Docker Compose. MongoDB của Localman là một mongod **riêng** (single-node replica set để chạy transaction) ở `127.0.0.1:27018`; mongod chung cổng 27017 của các app khác không bị đụng tới. Quyết định này ghi ở Validation Log "Vòng 24" của `plans/dattqh/261008-1123-localman-core/plan.md`.

Mọi script nằm ở [`infra/localman/`](../infra/localman/); tài liệu này chỉ nêu thứ tự và cách kiểm tra, chi tiết nằm trong comment đầu mỗi script.

## Thành phần

| Thành phần | Vị trí |
|---|---|
| DNS (Cloudflare, zone `hoandat.com`) | `localman` → `<SERVER_65_IP>` proxied; `*.localman` → `<SERVER_65_IP>` DNS only (Universal SSL miễn phí không phủ wildcard hai cấp) |
| TLS | Let's Encrypt `localman.hoandat.com` + `*.localman.hoandat.com`, gia hạn bằng DNS-01 Cloudflare (`authenticator = dns-cloudflare`, `renew_hook = systemctl reload nginx`) qua [`issue-wildcard-cert.sh`](../infra/localman/issue-wildcard-cert.sh); dùng cho cả host proxied (SSL "full") lẫn wildcard |
| Release | `/opt/localman/releases/<id>/{api,web,nginx}` (id = giờ UTC + commit; CI upload vào `/opt/localman/ci-incoming/<id>`, `activate-incoming.sh` chuyển sang đây), symlink `/opt/localman/current` trỏ release đang chạy; giữ 5 release gần nhất. Lên release mới: [`activate-release.sh`](../infra/localman/activate-release.sh); đổi qua lại giữa các release: [`switch-release.sh`](../infra/localman/switch-release.sh) |
| nginx | `/etc/nginx/conf.d/localman-http.conf` (zone `limit_req`/`limit_conn`, log che secret), `/etc/nginx/conf.d/localman.hoandat.com.conf` (CSP mang hash của đúng bản build), `/etc/nginx/localman/localman-app.inc` (location của dashboard). Mỗi release có bản conf riêng trong `releases/<id>/nginx/`, do `activate-incoming.sh` dựng từ bản đã cài trong `/opt/localman/infra/nginx/` (không bao giờ lấy từ bản upload), chỉ điền hash CSP của script inline trong `web/*.html` của release (mỗi hash phải đúng dạng `'sha256-…'`) và IP công khai từ `/opt/localman/server-public-ip`; `switch-release.sh` cài bản đó cùng lúc với đổi symlink; bản gốc ở [`infra/localman/nginx/`](../infra/localman/nginx/), không chép tay |
| IP client thật | Host proxied dựa vào `set_real_ip_from` (dải Cloudflare) + `real_ip_header CF-Connecting-IP` đã có ở cấp `http` trên server, Localman không lặp lại (`activate-release.sh` cảnh báo nếu thiếu). Host DNS-only `*.localman` không tin header nào (`set_real_ip_from unix:;` trong server block), `$remote_addr` là IP kết nối thật. Site chỉ chuyển `X-Forwarded-For $remote_addr` và `X-Forwarded-Host $host`, API tin proxy `127.0.0.1` (`TRUST_PROXY=127.0.0.1`) |
| `/internal/` | Chỉ cho `<SERVER_65_IP>` (IdP trên chính server này, đi qua Cloudflare nên sau real-IP là IPv4 công khai của server), `127.0.0.1`, `::1`; nơi khác nhận 403 |
| `/mcp` | Localman MCP (Streamable HTTP, Bearer token của IdP): `proxy_buffering off` cho SSE, body tối đa 4 MB, `proxy_read_timeout 300s` (Cloudflare vẫn cắt kết nối im lặng sau 100 giây, client MCP tự nối lại). `/.well-known/oauth-protected-resource` (metadata RFC 9728) cũng tới API |
| Cổng nội bộ | API nghe `127.0.0.1` (`HOST=127.0.0.1`) ở 4000 và 4100, mongod-localman `127.0.0.1:27018`; tường lửa chung không mở ba cổng này. `setup-server.sh` chỉ **báo** nếu có cổng nghe ngoài loopback hay firewalld mở chúng, không tự đổi tường lửa |
| Log nginx | Access log format `localman`: che secret trong `/m/{secret}`, token trong `/invite/{token}`, bỏ mọi query string (`code`/`state` của `/auth/callback`, `returnTo` chứa link mời, `?token=`), không ghi host (secret mock) và Referer. Error log của host wildcard, cổng 80 và `location /m/` chỉ ghi mức `crit` vì mỗi dòng lỗi đều nêu host hoặc request; từ chối do `limit_req`/`limit_conn` ghi mức `warn` (không vào error log mức `error`), đếm 429 ở access log |
| Header của web | CSP (hash các script inline, Turnstile ở `script-src`/`frame-src`, `connect-src 'self'`, `form-action 'self' https://auth.hoandat.com` cho đăng xuất, `frame-ancestors 'none'`), `X-Frame-Options: DENY`, HSTS; chặn nhúng khung vì `*.tunnel.hoandat.com` cùng site chứa HTML tuỳ ý |
| Process | pm2 `localman-api` ([`ecosystem.config.cjs`](../infra/localman/ecosystem.config.cjs)), fork, **một instance** (rate limit, quota tháng và cache nằm trong bộ nhớ), chạy dưới user hệ thống `localman` với bản sao Node ở `/opt/localman/runtime/node`, mã ở `/opt/localman/current/api`; dashboard `127.0.0.1:4000`, mock runtime `127.0.0.1:4100` |
| Thư mục | `/opt/localman/{releases,current,infra,runtime,backups}`; `infra/` là bản đồng bộ của `infra/localman/` (script vận hành, ecosystem), chỉ ghi bằng `deploy.sh --infra-only` hoặc `deploy.sh` từ đăng nhập admin |
| Log | pm2 ghi `/var/log/localman/api.{out,err}.log`, chỉ module `pm2-logrotate` của server xoay (logrotate không đụng, để không xoay hai lần; `setup-server.sh` cảnh báo nếu thiếu module). logrotate chỉ xoay `/var/log/localman/backup.log` và log mongod (`maxsize 500M`) |
| Cấu hình | `/opt/localman/.env` (root:localman, 640), mẫu [`.env.production.example`](../infra/localman/.env.production.example); không bao giờ sync từ máy dev |
| Database | systemd `mongod-localman` (sandbox: `ProtectSystem=full`, `ProtectHome`, `PrivateDevices`, `UMask=0077`…), `/etc/mongod-localman.conf`, dữ liệu `/var/lib/mongodb-localman`, log `/var/log/mongodb-localman`, replica set `rs-localman`, cache WiredTiger 0,25 GB; user `localman` chỉ `readWrite` trên db `localman` ([`setup-mongo-localman.sh`](../infra/localman/setup-mongo-localman.sh)) |
| Backup | [`backup-localman-db.sh`](../infra/localman/backup-localman-db.sh), cron 02:45 (`/etc/cron.d/localman-backup`, sau backup IdP 02:30), giữ 14 bản trong `/opt/localman/backups`; lỗi thì bot Localman nhắn `OWNER_TELEGRAM_CHAT_ID` |

**Kết nối ra ngoài ưu tiên IPv4.** IPv6 đi ra từ .65 không chạy và kết nối IPv4 đôi khi mất hơn 2 giây, nên với mặc
định của Node 22 (happy eyeballs, 250 ms mỗi địa chỉ) lời gọi qua Cloudflare hay bên thứ ba (đổi mã đăng nhập ở
`auth.hoandat.com`) hỏng với `AggregateError [ETIMEDOUT]`. Process chạy với
`NODE_OPTIONS=--dns-result-order=ipv4first --network-family-autoselection-attempt-timeout=2500` (`env` trong `infra/localman/ecosystem.config.cjs`):
thử IPv4 trước, đợi mỗi địa chỉ 2,5 giây; release sau khi đổi file sẽ tạo lại process pm2. Kiểm:
\`tr '\0' '\n' < /proc/<pid>/environ | grep NODE_OPTIONS\`.

## Trạng thái hiện tại

- Chứng chỉ: đã chuyển sang `dns-cloudflare` bằng `certbot reconfigure` ngày 2026-10-09, hết hạn 2027-01-07 (certbot timer gia hạn trước 30 ngày). Token Cloudflare chỉ có quyền DNS Edit trên `hoandat.com`, giới hạn IP `<SERVER_65_IP>`, nằm ở `/etc/letsencrypt/cloudflare-localman.ini` (600).
- Kho secret (ADR-0009) bật từ 24/10/2026: `SECRET_VAULT_ENABLED=true` trong `/opt/localman/.env` (bản trước đó `.env.bak-20261024-131033`) và cờ web `secretVault` trong `released-features`, release `20261024-061038-ef90efbce6b0`, backup DB ngay trước `localman-20261024-131033`. Không tắt lại khi người dùng đã có giá trị `lmv1:`: thiếu kho, web hiện và gửi nguyên bản mã. Trang `/your-data` (dữ liệu nằm ở đâu, theo cờ `secretVault`) lên cùng release `20261024-074506-956db9dabb1b`. Bản sửa sau review cuối phase (lịch sử, script, Share all, agent hạ kiểu secret) và gợi ý `{{response …}}` lên release `20261024-084539-5db554794412`, backup DB trước đó `localman-20261024-154529`. Ba bản sửa mức Low (che secret trong host ở log proxy, hỏi trước khi qua proxy khi request chứa bản sao giá trị kho, đặt lại kho xoá bản mã không có cờ) lên release `20261024-100053-f607efdac146`, backup DB trước đó `localman-20261024-170047`.
- API công khai dữ liệu giả `GET /api/v1/public/fake-data` bật từ 27/10/2026: `PUBLIC_FAKE_DATA_ENABLED=true` trong `/opt/localman/.env` (bản trước đó `.env.bak-20261027-193713`), `pm2 reload localman-api`. Đo lúc bật: máy còn khoảng 3,2 GB RAM trống, `localman-api` khoảng 200 MB trước và sau 40 lượt gọi 50 bản ghi; giới hạn 30 lượt/phút mỗi IP trả 429 từ lượt 31. Tắt: xoá dòng đó rồi reload.
- **Việc còn mở:** backup chỉ nằm trên chính server `.65`. Chưa có đích lưu ngoài server (mất ổ hay mất server là mất cả dữ liệu lẫn backup); cần chọn đích (ví dụ object storage) rồi thêm bước đẩy bản dump.

## Chuẩn bị trước khi deploy

Secret (bản sao ngoài server để trong thư mục iCloud "ENV production" của chủ sở hữu, không vào repo):

- Mật khẩu MongoDB: admin `localman_admin` và app `localman` (chỉ ký tự URL-safe, ví dụ `openssl rand -hex 24`).
- API token Cloudflare chỉ có quyền DNS Edit trên zone `hoandat.com` (cho certbot cấp và gia hạn).
- `OIDC_CLIENT_SECRET` bằng `LOCALMAN_WEB_CLIENT_SECRET` trong `/var/www/hoandat-auth/.env` của IdP.
- Turnstile: site key và secret key của widget cho hostname `localman.hoandat.com`.
- Bot Telegram `@localman_hoandat_bot`: token; chat id của owner cho `OWNER_TELEGRAM_CHAT_ID`.
- VAPID: `npx web-push generate-vapid-keys` (cặp khoá) và `VAPID_SUBJECT` (ví dụ `mailto:admin@hoandat.com`).
- `OWNER_SUBS`: `sub` của tài khoản owner trên IdP.
- `AUDIT_CLIENT_ID`/`AUDIT_CLIENT_SECRET` (bắt buộc): cặp Basic mà IdP dùng để đẩy sự kiện audit (`email.reclaimed` gỡ email IdP đã cấp cho tài khoản khác, `method.unlinked` xoá chat Telegram). Đặt cùng giá trị ở `.env` của IdP kèm `AUDIT_EVENTS_URL=https://localman.hoandat.com/internal/audit-events`. IdP ở production chỉ nhận URL https công khai; đặt `http://127.0.0.1:4000/...` làm IdP không khởi động được.
- Xoá tài khoản (không biến env ở Localman): IdP khai `ACCOUNT_DELETED_URLS` có `https://localman.hoandat.com/internal/account-deleted`; endpoint kiểm chữ ký và `aud` của SET, không dùng Basic ([ADR-0012](decisions/0012-account-deletion-at-the-idp.md)).

Trên máy deploy: pnpm 11.9, Node ≥ 22.12, ssh tới server qua alias (`SSH_TARGET`, thêm `SSH_OPTS="-F ssh_config"` nếu khoá để ngoài `~/.ssh`).

## Lần đầu

1. **DNS.** Cloudflare: `localman` (proxied) và `*.localman` (DNS only) trỏ `<SERVER_65_IP>`, zone SSL mode "full" (đã có cho IdP). Widget Turnstile cho `localman.hoandat.com`.
2. **Đồng bộ script lên server.** Từ repo: `SSH_TARGET=<alias> SERVER_PUBLIC_IP=<SERVER_65_IP> bash infra/localman/deploy.sh --infra-only` (chép `infra/localman/` vào `/opt/localman/infra`, ghi `/opt/localman/server-public-ip`, cài lệnh `/usr/local/sbin/localman-activate-incoming`).
3. **mongod-localman.** Trên server, với root (mật khẩu đi qua biến môi trường hoặc stdin, không qua argv):
   ```bash
   bash /opt/localman/infra/setup-mongo-localman.sh < /root/localman-mongo-passwords   # dòng 1 admin, dòng 2 app
   shred -u /root/localman-mongo-passwords
   ```
   Script cài unit, tạo keyFile, `rs.initiate` với `127.0.0.1:27018` qua localhost exception, tạo user admin rồi user `localman`. Chạy lại có mật khẩu thì đồng bộ cấu hình và **đặt lại** mật khẩu (dùng đúng mật khẩu cũ, nếu không phải sửa `MONGO_URI`); chỉ cần áp cấu hình hay unit mới thì dùng `--config-only` (không cần mật khẩu, mongod restart nếu có thay đổi). Kiểm: `systemctl status mongod-localman`, `ss -ltnp | grep 27018` chỉ thấy `127.0.0.1`.
4. **Server.** `bash /opt/localman/infra/setup-server.sh`: tạo user `localman`, thư mục, bản sao Node cho user đó, logrotate, cron backup, `pm2 startup` nếu chưa có, và `/opt/localman/.env` từ mẫu với `SESSION_ENCRYPTION_KEY` và `VARIABLE_ENCRYPTION_KEY` mới (không ghi đè nếu đã có; tệp cũ chỉ được thêm `VARIABLE_ENCRYPTION_KEY`). Mỗi lần deploy, `activate-release.sh` chạy lại script này. `VARIABLE_ENCRYPTION_KEY` mã hoá biến secret của environment và globals: mất khoá là mất vĩnh viễn các giá trị đó, nên giữ một bản sao cùng bản backup DB; xoay khoá bằng cách thêm khoá mới lên đầu và giữ mọi khoá cũ.
5. **Chứng chỉ.** `bash /opt/localman/infra/issue-wildcard-cert.sh < /root/cloudflare-token` rồi `shred -u` file token. Chưa có chứng chỉ thì script cấp mới bằng `dns-cloudflare`. Đã có nhưng cấp cách khác thì script `certbot reconfigure` sang `dns-cloudflare` (có thử gia hạn với staging). Thiếu hook reload nginx thì script thêm vào. Kiểm: `certbot renew --dry-run --cert-name localman.hoandat.com`.
6. **nginx.** Không chép tay: mỗi lần deploy, `switch-release.sh` cài conf của release, chạy `nginx -t`, giữ bản cũ nếu lỗi, rồi reload. Trước lần deploy đầu, kiểm trên server:
   - `nginx -T 2>/dev/null | grep -E 'set_real_ip_from|real_ip_header'` có dải IP Cloudflare và `real_ip_header CF-Connecting-IP` ở cấp `http` (nếu không, mọi người dùng chung rate limit của một IP edge Cloudflare, và `/internal/` từ chối IdP). Nếu thiếu, thêm một lần ở cấp `http` cho cả server (dải IP lấy từ `https://www.cloudflare.com/ips-v4` và `ips-v6`); đây là cấu hình chung với IdP nên báo user trước.
   - SELinux enforcing: `getsebool httpd_can_network_connect` phải `on` (setup-server cảnh báo nếu tắt); `web/` của mọi release mang nhãn `httpd_sys_content_t` (setup-server khai, activate-release `restorecon`).
7. **Env.** `HOST=127.0.0.1` có sẵn trong mẫu (file cũ thiếu thì `setup-server.sh` thêm vào). Điền `/opt/localman/.env` theo mẫu: `MONGO_URI` (mật khẩu app ở bước 3), `OIDC_CLIENT_SECRET`, `TURNSTILE_SITE_KEY`, `TURNSTILE_SECRET_KEY`, `TELEGRAM_BOT_TOKEN`, `OWNER_TELEGRAM_CHAT_ID`, `OWNER_SUBS`, bộ VAPID, `AUDIT_CLIENT_ID`/`AUDIT_CLIENT_SECRET`. Biến thiếu hoặc sai thì API dừng ngay khi khởi động và log tên biến (không in giá trị).
8. **User deploy cho CI.** Chép `infra/localman/setup-deploy-user.sh` và `activate-incoming.sh` (từ checkout, không lấy từ bản upload) lên server, chạy
   `bash infra/localman/setup-deploy-user.sh < localman-deploy.pub` bằng root. Trên GitHub: secret `DEPLOY_HOST`,
   `DEPLOY_PORT`, `DEPLOY_SSH_KEY`, `DEPLOY_KNOWN_HOSTS`, `SERVER_PUBLIC_IP` và environment `production`.
9. **Telegram.** Bot của Localman chỉ **gửi** tin (API không có route webhook, nên không có `setWebhook` hay `TELEGRAM_WEBHOOK_SECRET`). Owner mở `@localman_hoandat_bot` và bấm Start để bot được phép nhắn; user nhận thông báo cũng phải Start bot (chat id lấy từ IdP). Kiểm token mà không để lộ qua argv:
   ```bash
   read -rs TOKEN && printf 'url = "https://api.telegram.org/bot%s/getMe"\n' "$TOKEN" | curl -s --config -; unset TOKEN
   ```
   Lấy chat id của owner: thay `getMe` bằng `getUpdates` sau khi owner nhắn bot, đọc `message.chat.id`.

   `curl` thành công chưa chứng minh Node gửi được. Trên .65, IPv6 tới `api.telegram.org` không đi được còn IPv4 mất khoảng 290 ms để kết nối (đo 09/10/2026). Ngưỡng happy-eyeballs mặc định của Node là 250 ms, nên với mặc định đó `fetch` báo `ETIMEDOUT` khoảng 2/3 số lần. Vì vậy `main.ts` của API (và `server.ts` của IdP) nâng ngưỡng lên 1000 ms. Để kiểm bằng chính Node của release, chạy `getMe` vài lần bằng `/opt/localman/runtime/node -e 'fetch(...)'`; mọi lần phải trả `ok`.
10. **Backup.** Cron đã cài ở bước 4. Chạy thử một lần: `bash /opt/localman/infra/backup-localman-db.sh` rồi `ls -l /opt/localman/backups`. Khi lỗi, script nhắn owner qua bot Localman (`TELEGRAM_BOT_TOKEN`, `OWNER_TELEGRAM_CHAT_ID` trong `.env`), nên bước 9 phải xong trước.

## Các lần sau

**Deploy khi gọi (từ 25/11/2026):** push lên `main` chỉ chạy `ci`. Xong một việc thì chạy `tools/deploy-prod.sh` của workspace `hoandat-app` (hoặc `gh workflow run deploy.yml`); mỗi tối 22:05 workflow tự chạy nếu `main` đi trước lần deploy thành công gần nhất. Workflow lấy đầu `main` (không chờ `ci`) rồi `.github/workflows/deploy.yml` build bằng
[`build-release.sh`](../infra/localman/build-release.sh) (bước 1-3 dưới đây, cộng `infra/localman` đi kèm), upload bằng
user `localman-deploy` vào `/opt/localman/ci-incoming/<id>` rồi chạy `sudo /usr/local/sbin/localman-activate-incoming <id>`
([`activate-incoming.sh`](../infra/localman/activate-incoming.sh): `flock` trên `/run/localman-activate.lock`, kiểm bản
upload, dựng conf nginx của release từ bản đã cài, rồi bước 5 dưới đây bằng script đã cài). Cuối cùng kiểm từ ngoài: trang chủ 200
và `/RELEASE` trả đúng mã release. Quy tắc chung: `docs/deploy-standard.md` của workspace
`hoandat-app`.

Bản upload **không đổi được máy chủ**: script trong `/opt/localman/infra` (`activate-release.sh`, `switch-release.sh`,
`setup-server.sh`, `ecosystem.config.cjs`, nguồn conf nginx), `/opt/localman/server-public-ip` và chính lệnh activate
chỉ cài bằng `deploy.sh --infra-only` (hoặc `deploy.sh`) từ máy dev qua SSH admin; `pnpm install` chạy bằng user
`localman`, không bao giờ bằng root. Activate chỉ so sánh: `infra/` của bản upload khác bản đang cài thì in cảnh báo
và vẫn kích hoạt code bằng script đã cài. Lý do: khoá deploy nằm trên GitHub; nếu lộ, bản upload không được là đường
lên root. Đổi gì trong `infra/localman/` thì sau khi push chạy `deploy.sh --infra-only`, rồi mới deploy.

**Dự phòng khi CI hỏng:**

```bash
SSH_TARGET=<alias> SERVER_PUBLIC_IP=<SERVER_65_IP> [SSH_OPTS="-F ssh_config"] [VITE_FEATURES=...] bash infra/localman/deploy.sh
```

Script từ chối cây làm việc có sửa đổi và commit chưa lên `origin/main`, cài script server như `--infra-only`, build
bằng cùng `build-release.sh`, upload vào `ci-incoming` rồi chạy đúng bước activate như CI.

Các bước của một lần deploy:

1. Build `@localman/api` và `@localman/web`; cố định `VITE_*` để `.env.local` của dev không lọt vào bản production.
2. Dựng `package.json` và `pnpm-lock.yaml` runtime: `pnpm --filter @localman/api deploy --prod` cho phiên bản đã khoá theo lockfile của workspace, [`runtime-manifest.mjs`](../infra/localman/runtime-manifest.mjs) bỏ package `@localman/*` (đã bundle), `pnpm install --lockfile-only` tỉa lockfile mà giữ nguyên mọi phiên bản, rồi kiểm lại bằng `--frozen-lockfile`.
3. Điền vào CSP hash các script inline của `apps/web/dist/*.html` (`index.html`, trang prerender duy nhất, [`csp-hashes.mjs`](../infra/localman/csp-hashes.mjs)).
4. Upload release (kèm `infra/localman`, chỉ để so) vào `ci-incoming/<id>` bằng user `localman-deploy` (cả `deploy.sh` dự phòng, qua `runuser`: root không ghi vào `ci-incoming`); `activate-incoming.sh` **chép** bản upload (đọc bằng `localman-deploy`, `tar`) vào thư mục `mktemp -d` chỉ root vào được rồi xoá bản upload, chỉ ghi `web/RELEASE`, `chmod`, so `infra/` trên bản chép, thay `nginx/` bằng bản dựng từ nguồn đã cài (hash CSP tính lại trên server), kiểm mọi thứ thuộc root và không ai khác ghi được, rồi chuyển bản chép sang `releases/<id>`.
5. `activate-release.sh` trên server:
   - `setup-server.sh`;
   - `pnpm install --prod --frozen-lockfile` bằng user `localman` qua `systemd-run`, trong thư mục scratch của user đó (không phải trong release; `npx` của `/opt/node22`, `node` là bản sao runtime); chỉ `node_modules` được chép về release của root và kiểm (không file đặc biệt, không symlink ra ngoài);
   - mang asset web của release trước sang bằng hard link (asset quá 14 ngày bị bỏ), để tab mở trước khi deploy vẫn tải được chunk cũ; chỉ khi asset cũ toàn file thường thuộc root, không thì bỏ qua kèm cảnh báo; cả release phải thuộc root và không ai khác ghi được, không thì dừng trước khi đổi;
   - kiểm real-IP;
   - `switch-release.sh`: cài nginx conf của release và `nginx -t`, đổi symlink nguyên tử, reload nginx, `pm2 reload`, đợi `/healthz` của `:4000` và `:4100` báo `"db":"connected"` rồi gọi thử qua nginx;
   - lỗi ở bước nào thì tự trỏ lại release trước (conf nginx, symlink, pm2) và thoát 1;
   - xoá release cũ, giữ 5 bản.

`ecosystem.config.cjs` đổi thì `switch-release.sh` tự `pm2 delete` + `pm2 start` (reload không áp dụng `script`/`args` mới); nó nhận ra nhờ hash lưu ở `/opt/localman/.ecosystem.sha256`.

**Chuyển từ bố cục cũ** (`/opt/localman/{api,web}`): lần deploy đầu theo bố cục release không có release trước để quay về. Nếu lần đó lỗi, sửa rồi deploy lại. Sau khi chạy ổn, xoá `/opt/localman/api` và `/opt/localman/web`. Nếu SELinux enforcing, xoá thêm luật nhãn cũ: `semanage fcontext -d '/opt/localman/web(/.*)?'`.

## Kiểm tra sau deploy

```bash
curl -fsS https://localman.hoandat.com/ -o /dev/null -w '%{http_code}\n'           # 200
curl -sI https://localman.hoandat.com/ | grep -i content-security-policy            # 1 sha256 cho mỗi script inline của dist/*.html (5 ở 10/2026)
curl -fsS "https://{secret}.localman.hoandat.com{prefix}/users"                     # dữ liệu mock
curl -fsS "https://localman.hoandat.com/m/{secret}{prefix}/users"                   # cùng dữ liệu qua /m/
curl -s -o /dev/null -w '%{http_code}\n' https://www.localman.hoandat.com/          # 404 (tên dành riêng)
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://localman.hoandat.com/internal/audit-events   # 403 từ máy ngoài
MOCK_URL="https://{secret}.localman.hoandat.com{prefix}/users"
seq 1 100 | xargs -P 20 -I % curl -s -o /dev/null -w '%{http_code}\n' "$MOCK_URL" | sort | uniq -c   # có 429
```

- Release: `readlink /opt/localman/current`, `ls /opt/localman/releases`.
- Cổng nội bộ đóng từ ngoài (chạy ở máy khác, phải báo lỗi hoặc timeout): `for p in 4000 4100 27018; do nc -vz -w 3 <SERVER_65_IP> $p; done`. Trên server: `ss -ltnp | grep -E ':(4000|4100|27018) '` chỉ thấy `127.0.0.1`.
- Log không lộ token hay secret (cả access và error log; secret mock nằm trong host nên cũng tìm theo tên miền):
  ```bash
  grep -E '/invite/[^\[]|\?[^\[]' /var/log/nginx/localman*.access.log          # không ra dòng nào
  grep -cE '[a-z0-9-]+\.localman\.hoandat\.com|/m/[^\[ ]|/invite/' /var/log/nginx/localman*.error.log   # 0 với dòng ghi sau deploy
  ```
  Dòng ghi trước khi bật `crit` vẫn còn trong `localman-mock.error.log` cũ; xoá file đó (`truncate -s 0`) sau khi chuyển.
- Trình duyệt: mở `/`, `/docs` và form góp ý (Turnstile hiện), console không có lỗi CSP; đăng nhập và đăng xuất qua IdP.
- Server: `pm2 status localman-api`, `pm2 logs localman-api --lines 50 --nostream`, `tail /var/log/nginx/localman-mock.access.log` (đường dẫn `/m/` hiện `[secret]`).
- 429 `RATE_LIMITED` của form công khai sau khi mở form: theo dõi để chỉnh `feedbackRateLimit.perIp` nếu người dùng sau CGNAT bị chặn nhầm.

## Chỉ một domain (đơn tenant)

Từ 24/10/2026 Localman chỉ phục vụ `hoandat.com` (ADR-0003 đã superseded). Process chỉ trả lời Host thuộc `PUBLIC_URL`, `MOCK_BASE_DOMAIN` cùng subdomain và `TUNNEL_DOMAINS` cùng subdomain. Host khác nhận 421, kể cả `127.0.0.1` trên production; riêng `/healthz` vẫn trả lời trên loopback. Kiểm sau deploy:

```bash
curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: evil.example' http://127.0.0.1:4000/api/v1/tenant   # 421
curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: evil.example' http://127.0.0.1:4100/                # 421
curl -s http://127.0.0.1:4000/healthz                                                                    # 200
```

`/opt/localman/.env` không còn đọc `IDP_INTERNAL_URL`, `IDP_INTERNAL_SECRET`, `IDP_LOOPBACK_URL`, `LOCALMAN_CLIENT_KEY`; biến thừa bị bỏ qua, nên deploy code trước rồi mới xoá biến. `/etc/nginx/conf.d/localman-tenants.conf` không còn được `switch-release.sh` cài hay gỡ: xoá tay sau khi code mới chạy.

## Index theo tenant

Bundle có `api/create-tenant-indexes.mjs`; `activate-release.sh` chạy nó (user `localman`, env `/opt/localman/.env`) trước khi switch, lúc release cũ còn phục vụ: dựng mọi index của model (index có `tenantId` đứng đầu). Chạy lại được. Lỗi thì release mới không được kích hoạt. Mọi document đều đã mang `tenantId: "primary"`; code không còn gắn tenant cho document cũ, cũng không gỡ index nào. Xem `docs/decisions/0003-tenant-scoped-data.md`.

## Dọn project bỏ hoang

Bundle có thêm `api/cleanup-abandoned-projects.mjs`: project (của mọi chủ, không phân gói: ADR-0011) không có hoạt động trong N ngày (mặc định 90). Chạy bằng cùng Node, cùng user và cùng env file với pm2, **luôn dry-run trước**, đọc danh sách trong log, rồi mới `--apply`. Không có cron tự xoá.

```bash
cd /opt/localman/current/api
runuser -u localman -- /opt/localman/runtime/node --env-file=/opt/localman/.env cleanup-abandoned-projects.mjs --days 90          # dry-run
runuser -u localman -- /opt/localman/runtime/node --env-file=/opt/localman/.env cleanup-abandoned-projects.mjs --days 90 --apply  # xoá
```

Lệnh chạy trên dữ liệu của tenant `primary`. Mã thoát: 0 xong, 1 có project xoá lỗi hoặc lỗi chạy, 2 sai tham số hoặc env. Nên chạy backup ngay trước `--apply`.

## Xoay token Cloudflare

1. Tạo token mới trên Cloudflare: quyền Zone:DNS:Edit, chỉ zone `hoandat.com`, giới hạn IP `<SERVER_65_IP>`.
2. Trên server: `bash /opt/localman/infra/issue-wildcard-cert.sh --replace-token < /root/cloudflare-token`, rồi `shred -u /root/cloudflare-token`.
3. `certbot renew --dry-run --cert-name localman.hoandat.com` phải thành công với token mới.
4. Xoá token cũ trên Cloudflare, cập nhật bản sao trong iCloud.

## Chia sẻ công khai (`PUBLIC_SHARING_ENABLED`)

Public link, guest link, access key và nút Run chạy khi **cả hai** cùng bật: cờ web `publicSharing` (dòng trong [`released-features`](../infra/localman/released-features), có hiệu lực ở bản build kế tiếp) và cổng server `PUBLIC_SHARING_ENABLED=true` trong `/opt/localman/.env`. Cổng tắt thì API không route và MCP không có tool nào của tính năng này (path trả 404), nên bản deploy của working tree chưa phát hành được gì.

- **Bật:** thêm `publicSharing` vào `released-features` và deploy; trên server đặt `PUBLIC_SHARING_ENABLED=true` trong `/opt/localman/.env` rồi `pm2 reload localman-api` (`--env-file` đọc lại khi process khởi động lại).
- **Kiểm sau khi bật:** `GET /api/v1/public/links/x` trả 404 `PUBLIC_LINK_NOT_FOUND` (JSON của API, không phải 404 của router), `/run-button.svg` trả `image/svg+xml`, access log nginx ghi `/public/c/[redacted]`.
- **Tắt khẩn (rollback):** đặt `PUBLIC_SHARING_ENABLED=false`, `pm2 reload localman-api`. Mọi link, key, nút ngừng ngay; dữ liệu giữ nguyên, bật lại thì chạy tiếp. Chỉ đổi release khi lỗi nằm ngoài tính năng này.

## Comment và watch (`COMMENTS_ENABLED`)

Comment trên collection và watch chạy khi **cả hai** cùng bật: cờ web `comments` trong [`released-features`](../infra/localman/released-features) và cổng server `COMMENTS_ENABLED=true` trong `/opt/localman/.env`. Cổng tắt thì API không route, MCP không có tool của comment và watch (path trả 404), và job tổng hợp watch không chạy.

- **Bật:** thêm `comments` vào `released-features` và deploy; trên server đặt `COMMENTS_ENABLED=true` rồi `pm2 reload localman-api`.
- **Kiểm sau khi bật:** `GET /api/v1/collections/x/comments` trả 401 khi chưa đăng nhập (route của API, không phải 404), log có lượt `Watch digest` không lỗi sau một phút.
- **Tắt khẩn (rollback):** đặt `COMMENTS_ENABLED=false`, `pm2 reload localman-api`. Comment và danh sách theo dõi giữ nguyên; bật lại thì job báo các thay đổi kể từ lần báo trước, gộp làm một.

## Fork, pull và merge (`FORKS_ENABLED`)

Fork, pull changes, merge của collection và environment, cùng pull request của collection, chạy khi **cả hai** cùng bật: cờ web `forks` trong [`released-features`](../infra/localman/released-features) và cổng server `FORKS_ENABLED=true` trong `/opt/localman/.env`. Cổng tắt thì API không route và MCP không có tool của tính năng này (path trả 404).

- **Bật:** thêm `forks` vào `released-features` và deploy; trên server đặt `FORKS_ENABLED=true` rồi `pm2 reload localman-api`.
- **Kiểm sau khi bật:** `GET /api/v1/collections/x/fork-status` trả 401 khi chưa đăng nhập (route của API, không phải 404).
- **Tắt khẩn (rollback):** đặt `FORKS_ENABLED=false`, `pm2 reload localman-api`. Liên kết fork và snapshot giữ nguyên; bật lại thì pull và merge tiếp được.

## Tunnel theo tài khoản Tunelo (`TUNELO_ACCOUNTS_ENABLED`)

API client tự tìm tunnel Tunelo của user (cùng tài khoản; máy tự liên kết sau `tunelo login`) khi **cả hai** cùng bật: cờ web `tuneloAccounts` trong [`released-features`](../infra/localman/released-features) và cổng server `TUNELO_ACCOUNTS_ENABLED=true`. Server gọi `https://tunnel.hoandat.com`, nên Tunelo đó phải có `GET /api/tunnels` và `/api/links/self` (liệt kê, thu hồi; luồng mã liên kết đã bỏ, xem [ADR-0007](decisions/tunelo/0007-retire-code-linking.md)); `TUNELO_API_URL` chỉ dùng cho dev/E2E. Link token niêm phong bằng `SESSION_ENCRYPTION_KEY`.

- **Bật:** thêm `tuneloAccounts` vào `released-features` và deploy; trên server đặt `TUNELO_ACCOUNTS_ENABLED=true` rồi `pm2 reload localman-api`.
- **Kiểm sau khi bật:** `GET /api/v1/client/local-tunnels` trả 401 khi chưa đăng nhập (không phải 404); đăng nhập, chạy `tunelo http <port>` cùng tài khoản rồi gửi tới `http://localhost:<port>` thì badge "Qua Tunelo · <máy>".
- **Tắt khẩn (rollback):** đặt `TUNELO_ACCOUNTS_ENABLED=false`, `pm2 reload localman-api`. Server không gọi Tunelo nữa (runtime không được cấu hình): `send_request` tới `localhost` chỉ còn đi qua ánh xạ dán tay. Máy đã liên kết (`tunelo_links`) giữ nguyên.

## Đăng nhập app native (`MOBILE_IOS_TEAM_ID`, `MOBILE_ANDROID_CERT_SHA256`)

App iOS/Android đăng nhập qua trình duyệt hệ thống rồi nhận mã ở `https://<host>/m/auth/callback` (Universal Links / App Links), xem [ADR-0005](decisions/0005-mobile-session-handoff.md). Hệ điều hành chỉ mở app khi host phục vụ tệp liên kết, nên luồng này tắt cho tới khi có ít nhất một biến:

- `MOBILE_IOS_TEAM_ID`: Apple Team ID 10 ký tự (công khai; app id là `<team>.` + `appIds.ios` của `brand.config.json`). Có biến này thì `/.well-known/apple-app-site-association` trả `applinks` (chỉ `/m/auth/callback`) và `webcredentials`.
- `MOBILE_ANDROID_CERT_SHA256`: SHA-256 của cert ký Android dạng `AA:BB:…`, nhiều giá trị cách nhau bằng dấu phẩy (upload key và khoá Play App Signing). Có biến này thì `/.well-known/assetlinks.json` trả Digital Asset Links cho `appIds.android`.
- **nginx:** `localman-app.inc` có `location =` cho `/m/auth/callback` và hai tệp `.well-known`, proxy tới API; thiếu chúng thì `/m/` rơi vào mock runtime và `.well-known` rơi vào SPA. Không có redirect: Apple tải tệp qua CDN của họ và không theo redirect.
- **Bật:** đặt biến trong `/opt/localman/.env`, `pm2 reload localman-api`. **Kiểm:** `curl -sI https://localman.hoandat.com/.well-known/apple-app-site-association` trả 200 `application/json` (chưa cấu hình: 404); `GET /m/auth/callback` trả trang HTML dự phòng; preflight `OPTIONS /api/v1/users/me` với `Origin: capacitor://localhost` trả 204 có `Access-Control-Allow-Origin: capacitor://localhost` và không có `Access-Control-Allow-Credentials`.
- **Tắt khẩn:** xoá hai biến, `pm2 reload localman-api`. Phiên mobile đã cấp vẫn chạy tới khi hết hạn hoặc bị đăng xuất; muốn chấm dứt ngay thì xoá trong Mongo các document `sessions` có `client: "mobile"`.

## Rollback

- Code: đổi symlink về một release còn giữ (tối đa 5 bản). Script cài lại nginx conf của release đó (CSP khớp `index.html` của nó), đổi symlink, reload nginx và pm2, kiểm health:
  ```bash
  ls /opt/localman/releases
  bash /opt/localman/infra/switch-release.sh <release-id>
  ```
  Release cũ hơn 5 bản: checkout commit đó rồi chạy lại `deploy.sh`. Rollback code không đảo ngược thay đổi dữ liệu; nếu cần, khôi phục database (dưới đây).
- Gỡ site: `pm2 delete localman-api && pm2 save`, xoá hai file `localman*.conf` trong `/etc/nginx/conf.d/`, `nginx -t`, `systemctl reload nginx`.
- Database: `mongod-localman` độc lập với mongod chung. Khôi phục từ backup bằng user `localman`. Dừng API trước để không có lượt ghi xen giữa, đọc URI như `backup-localman-db.sh` (bỏ dấu nháy kép bao quanh; URI nằm trong file cấu hình, không qua argv):
  ```bash
  pm2 stop localman-api
  cd /opt/localman && umask 077
  URI="$(sed -n 's/^MONGO_URI=//p' .env | tail -n 1)"; URI="${URI#\"}"; URI="${URI%\"}"
  printf 'uri: "%s"\n' "$URI" > /root/localman-restore.yaml; unset URI
  mongorestore --config=/root/localman-restore.yaml --gzip --archive=backups/localman-<stamp>.archive.gz --nsInclude='localman.*' --drop
  rm -f /root/localman-restore.yaml
  pm2 start localman-api
  ```
- Dừng hẳn database: `systemctl disable --now mongod-localman` (dữ liệu vẫn ở `/var/lib/mongodb-localman`).
