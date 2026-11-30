# Deploy – chạy mọi app trên một server production

Thư mục này là **toàn bộ cấu hình production** của server `devops-app` (EC2 tạo bằng [`../terraform/app`](../terraform/app)).
Server clone repo về `/opt/devops-lab`, rồi chạy compose trong `/opt/devops-lab/task_week1/deploy`.

> Mục tiêu file này: hiểu **một thay đổi đi từ `git push` tới trình duyệt như thế nào**, mỗi file ở đây làm gì,
> và **thêm một app mới** cần làm những bước nào (checklist ở mục 8).

Hiện đang chạy: `https://node.<domain>` (React + Express + MongoDB), `https://python.<domain>` (Angular + FastAPI + PostgreSQL), `https://go.<domain>` (React + Gin + PostgreSQL, Redis cache), `https://java.<domain>` (Angular + Spring Boot + MySQL) và `https://dotnet.<domain>` (React + ASP.NET Core + DynamoDB thật trên AWS, không có container DB); sơ đồ dưới chỉ vẽ hai app đầu.

## 1. Toàn cảnh

```
                              ┌──────────── EC2 devops-app (1 Elastic IP) ─────────────────────────────┐
node.<domain>   ─┐  DNS A     │  edge (nginx:1.27-alpine)  :80 :443   ← cổng DUY NHẤT mở ra Internet    │
python.<domain> ─┴─► cùng IP ─┼─► HTTPS + chọn app theo server_name                                     │
                              │     │                          │                                        │
                              │  network node              network python                               │
                              │     ▼                          ▼                                        │
                              │  node-frontend (nginx)      python-frontend (nginx)                     │
                              │     │ /api                     │ /api                                   │
                              │  node-backend :3000         python-backend :8000                        │
                              │     │                          │                                        │
                              │  node-mongo                 python-postgres                             │
                              └────────────────────────────────────────────────────────────────────────┘
```

- **1 server, 1 IP, nhiều tên miền.** Mọi bản ghi DNS trỏ cùng một IP. Trình duyệt luôn gửi header `Host: python.<domain>`,
  edge so header đó với `server_name` để biết chuyển tới app nào.
- **Mỗi app một network riêng.** Edge nối vào mọi network (nó phải gọi được mọi frontend); các app thì không thấy nhau
  (Python không vào được Mongo của Node).

## 2. File trong thư mục

| File | Vai trò |
|---|---|
| `docker-compose.yml` | Danh sách container production: edge + frontend/backend/DB mỗi app (.NET không có DB container). Dùng `image:` từ ECR, **không build** |
| `nginx/http/default.conf.template` | Cấu hình edge **trước khi có cert** (chỉ cổng 80) |
| `nginx/https/default.conf.template` | Cấu hình edge **sau khi có cert**: 80 chuyển sang 443, mỗi app một block 443. **Một file chung cho mọi app** |
| `deploy.sh` | Script chạy trên server mỗi lần deploy (mục 5) |
| `logs.sh` | Đọc access log của edge: đếm theo status/app/IP, IP nào gọi gì, log thô (mục 9) |
| `.env` *(chỉ có trên server, không commit)* | `REGISTRY`, `DOMAIN`, `NGINX_MODE`, các mật khẩu DB (`*_DB_PASSWORD`), version đang chạy (`*_TAG`) |
| `deploy-history.log` *(chỉ có trên server, không commit)* | Mỗi lần đổi version: thời gian, app, version cũ → mới |
| `.nginx-hash` *(chỉ có trên server, không commit)* | Mã băm cấu hình nginx lần deploy trước, để biết khi nào phải restart edge |

Ngoài thư mục này, deploy còn dùng: `../apps/*/db/` (file seed/tạo bảng, mount vào DB),
[`.github/actions/deploy-to-server`](../../.github/actions/deploy-to-server/action.yml) và các workflow trong `.github/workflows/`.

## 3. Hai thứ được giao lên server: `git pull` và `docker compose pull`

| | `git pull` | `docker compose pull` |
|---|---|---|
| Kéo từ | GitHub | ECR |
| Kéo cái gì | **Cấu hình**: compose, template nginx, `deploy.sh`, file seed | **Image app** (code đã build sẵn ở GitHub Actions) |
| Khi sửa | `deploy/**`, `apps/*/db/**` | Code trong `apps/*/frontend`, `apps/*/backend` |

Luôn chạy **`git pull` trước**: `docker compose pull` đọc `docker-compose.yml` để biết cần pull image nào,
nên file compose phải là bản mới nhất. Server **không bao giờ build** – chỉ tải image và chạy.

## 4. Hai loại nginx (dễ nhầm)

| | **edge** (thư mục này) | **nginx trong frontend** (`apps/*/frontend/nginx.conf`) |
|---|---|---|
| Số lượng | 1 container cho cả server | 1 cho mỗi app, nằm **trong image** frontend (stage 2 của Dockerfile) |
| Việc | **Reverse proxy**: HTTPS, chọn app theo tên miền, chuyển tiếp | **Web server**: gửi file `dist/` cho trình duyệt; chuyển `/api` sang backend |
| Có file của app? | Không | Có (`dist/` copy vào lúc build) |
| Image | `nginx:1.27-alpine` chính thức, **không Dockerfile**; cấu hình **mount** từ `nginx/` | Tự build từ Dockerfile của frontend |

Edge không biết `/api` là gì: nó chuyển **cả tên miền** sang frontend. Nhờ nginx trong frontend tự lo `/api`,
mỗi app vẫn chạy trọn vẹn **một mình** ở local và trong CI (`apps/*/docker-compose.yml`), không cần edge.

## 5. `docker-compose.yml` – các điểm chính

```yaml
edge:
  image: nginx:1.27-alpine
  container_name: edge                 # tên cố định: hook của certbot gọi "docker exec edge nginx -s reload"
  ports: ["80:80", "443:443"]          # container DUY NHẤT mở cổng ra ngoài
  environment:
    DOMAIN: ${DOMAIN}                  # thay vào ${DOMAIN} trong các file .template
  volumes:
    - ./nginx/${NGINX_MODE:-http}:/etc/nginx/templates:ro   # chọn bộ cấu hình http hoặc https
    - /var/www/certbot:/var/www/certbot:ro                  # nơi certbot đặt file xác minh tên miền
    - /etc/letsencrypt:/etc/letsencrypt:ro                  # cert do certbot tạo trên máy host
  networks: [node, python, go, java, dotnet]   # nối vào MỌI network app
```

- **`${VAR}`** lấy từ `.env` cùng thư mục (compose tự đọc). **`${VAR:-http}`** = dùng `http` nếu biến trống.
  **`${VAR:?thông báo}`** = biến thiếu thì **dừng hẳn** (dùng cho mật khẩu Postgres, để không bao giờ chạy với mật khẩu rỗng).
- **Template của image nginx:** lúc container **khởi động**, script có sẵn trong image đổi
  `/etc/nginx/templates/X.template` thành `/etc/nginx/conf.d/X`, thay `${DOMAIN}`. Biến của nginx như `$host` được giữ nguyên.
  → Sửa template thì phải **restart** edge (không phải `reload`), `deploy.sh` tự làm việc này.
- **`aliases: [backend]`** trên `node-backend` và `python-backend`: image frontend gọi `http://backend:<cổng>`.
  Alias chỉ có hiệu lực **trong network của app đó**, nên hai app cùng dùng tên `backend` mà không đụng nhau, và image không phải sửa.
- **`depends_on` + `condition: service_healthy`**: backend chỉ khởi động khi DB đã trả lời healthcheck.
- **`restart: unless-stopped`**: container tự chạy lại khi bị lỗi hoặc khi server khởi động lại.
- **Volume có tên** (`node-mongo-data`, `python-pg-data`): dữ liệu còn nguyên khi container bị tạo lại.
  File seed/`init.sql` **chỉ chạy lần đầu**, khi volume còn trống.

## 6. `deploy.sh` – chạy trên server mỗi lần deploy

```
deploy.sh                 áp cấu hình mới (compose, nginx); MỌI app giữ nguyên version đang chạy
deploy.sh go v1.2.0       đổi app go sang version v1.2.0 (phát hành, hoặc rollback về bản cũ)

0. (nếu có app + version) kiểm tra dạng → pull <app>-frontend/backend:v1.2.0 TRƯỚC (version sai = dừng, không đổi gì)
                          → ghi GO_TAG=v1.2.0 vào .env → thêm 1 dòng vào deploy-history.log
1. docker compose pull <mọi service *-frontend, *-backend>   theo version trong .env (DB và edge dùng tag cố định)
2. docker compose up -d --remove-orphans                       tạo container còn thiếu, tạo lại container có image/cấu hình đổi,
                                                               xóa container của service đã bị bỏ khỏi compose
3. nếu nội dung nginx/ khác lần trước (so mã băm .nginx-hash):
     docker compose run --rm --no-deps edge nginx -t           kiểm tra cấu hình mới trong một container edge TẠM
     docker compose restart edge                                đạt thì mới restart edge thật
4. docker image prune -f                                       xóa image cũ không còn dùng (ổ 20 GB)
```

**Version ở đâu:** compose có `image: .../go-backend:${GO_TAG:-latest}`, giá trị `GO_TAG` nằm trong `.env` trên server.
Ghi vào `.env` (không phải file riêng) vì compose **tự đọc `.env`**: gõ tay `docker compose up -d` vẫn giữ đúng version.
App chưa có `*_TAG` thì chạy `latest` = **bản phát hành mới nhất**.

Vì sao bước 3 cần thiết: compose chỉ so **các dòng trong `docker-compose.yml`**. Sửa **nội dung** file template
thì dòng `volumes:` của edge không đổi, nên `up -d` để yên edge, và edge vẫn chạy cấu hình cũ.
Nếu `nginx -t` báo lỗi, script dừng (`set -e`), edge đang chạy **giữ cấu hình cũ**: không app nào bị sập vì một lỗi gõ.

Chạy hai lần liên tiếp cũng vô hại.

## 7. CI/CD – version (semver), phát hành và rollback

**CI và CD tách nhau:** push lên `main` chỉ **kiểm tra + build**; production chỉ đổi khi **phát hành một version**.

| Việc | Cách | Workflow |
|---|---|---|
| Sửa code `apps/go/**` (hoặc `tests/**`, `API.md`) | push lên `main` | `go.yml`: test → build image **`:<commit sha>`** lên ECR. **Không deploy** |
| **Phát hành** go v1.2.0 | `git tag go-v1.2.0 && git push origin go-v1.2.0` | `release.yml`: gắn thêm tag **`v1.2.0`** + `latest` cho image **đã test** (không build lại) → `deploy.sh go v1.2.0` → smoke test |
| **Rollback** go về v1.1.0 | Actions → **release** → Run workflow → app `go`, version `v1.1.0` | `release.yml`: kiểm tra version có trên ECR → `deploy.sh go v1.1.0` → smoke test |
| Sửa `deploy/**` (compose, nginx, script) | push lên `main` | `deploy.yml` (`deploy-config`): `deploy.sh` không tham số, version giữ nguyên |

**Semver** `vMAJOR.MINOR.PATCH`: MAJOR = thay đổi phá tương thích, MINOR = thêm tính năng, PATCH = sửa lỗi.
Mỗi app version riêng (`go-v1.2.0`, `java-v1.0.0`) vì 5 app chung một repo.

Image được phát hành = image CI build cho **commit cuối cùng có đổi file của app đó** (cùng `paths` với `go.yml`),
nên gắn tag lên một commit chỉ sửa tài liệu vẫn tìm được. Một version **không bao giờ bị chuyển** sang code khác:
`release.yml` từ chối nếu `v1.2.0` đã tồn tại cho image khác → phải tăng số version.

Xem version đang chạy / lịch sử / version có thể rollback:
```bash
grep _TAG .env; cat deploy-history.log                               # trên server
aws ecr describe-images --repository-name devops-lab/go-backend   --query "imageDetails[].imageTags[?starts_with(@, 'v')][]" --output text   # trên bastion
```
ECR giữ **30 version** gần nhất (rollback được xa đến vậy) và 10 bản build theo commit (lifecycle trong [`../terraform/ci`](../terraform/ci)).

Mọi deploy dùng chung [composite action `deploy-to-server`](../../.github/actions/deploy-to-server/action.yml) (input `app`, `tag` tùy chọn):
1. Kiểm tra dạng `app` / `tag` (sẽ nằm trong lệnh chạy bằng root trên server).
2. Tìm EC2 có tag `Name=devops-app` đang chạy (không có thì bỏ qua, báo `notice`).
3. Gửi lệnh qua **SSM Run Command** (không SSH, không mở cổng 22, không lưu key): `git pull --ff-only` rồi `bash deploy.sh [app tag]`.
4. Chờ lệnh xong, in log của server vào log GitHub Actions; lệnh lỗi thì job đỏ.

**`concurrency: group: deploy-app-server`** chung cho `release.yml` và `deploy.yml`: mỗi lúc chỉ một deploy chạm vào server.
GitHub chỉ giữ **một** job chờ mỗi nhóm; job chờ cũ hơn bị **huỷ**. Với release, job bị huỷ = version đó **chưa** lên server
→ **đẩy tag lần lượt** (đợi xong mới đẩy tag tiếp), hoặc bấm **Re-run** job bị huỷ.

Quyền của GitHub Actions trên AWS (OIDC, không có access key): xem [`../terraform/ci`](../terraform/ci).
Role chỉ nhận được từ nhánh `main` và tag `<app>-v*` của repo này; chỉ push/đọc repo ECR của dự án,
và chỉ gửi lệnh SSM tới instance có tag `Name=devops-app`.

## 8. Checklist thêm một app mới (ví dụ `go`)

**Thứ tự quan trọng: DNS → cert → block 443.** Nếu block 443 trỏ tới cert chưa có, nginx không khởi động được
và **mọi app sập**. (`deploy.sh` sẽ chặn lại ở bước `nginx -t`, nhưng tốt nhất đừng để xảy ra.)

1. **App chạy ở local**: `apps/go/` có Dockerfile + `docker-compose.yml` riêng (cổng 1808x), `api-test.sh` 18/18.
   Frontend gọi backend qua `http://backend:<cổng>` như hai app kia.
2. **ECR**: thêm `go-frontend`, `go-backend` vào `repositories` trong [`../terraform/ci/variables.tf`](../terraform/ci/variables.tf) → `terraform apply`.
   Quyền push tự cập nhật (policy lặp qua mọi repo).
3. **Workflow**: copy `python.yml` → `go.yml`, đổi `APP_DIR`, `IMAGE_PREFIX`, `BASE_URL`, `scope=` cache.
   Thêm `go` vào: danh sách app trong `release.yml` (tags, options, `case`), action `deploy-to-server`, `deploy.sh`,
   `release_apps` trong `../terraform/ci/variables.tf` (→ `terraform apply`). Tạo repo variable `GO_URL` = `https://go.<domain>`.
4. **DNS**: thêm `aws_route53_record "go"` trong [`../terraform/app/main.tf`](../terraform/app/main.tf) → `terraform plan`
   phải là `1 to add, 0 to destroy` → apply → `dig +short go.<domain>` ra đúng IP.
5. **Cert** (trên server, edge hiện tại đủ dùng vì block cổng 80 phục vụ xác minh cho mọi tên miền):
   ```bash
   sudo certbot certonly --webroot -w /var/www/certbot -d go.<domain> --dry-run
   sudo certbot certonly --webroot -w /var/www/certbot -d go.<domain> --deploy-hook "docker exec edge nginx -s reload"
   sudo certbot certificates
   ```
6. **Compose + edge** (thư mục này):
   - Mật khẩu DB (nếu có) → thêm vào `.env` trên server **trước khi push**: `echo "GO_DB_PASSWORD=$(openssl rand -hex 16)" >> .env`.
   - `docker-compose.yml`: thêm `go-frontend`, `go-backend` (alias `backend`), DB; network `go`; volume; edge thêm `go` vào `networks` và `depends_on`.
   - Thêm block `go.${DOMAIN}` vào **cả** `nginx/https/` và `nginx/http/` (copy block python, đổi 3 chỗ: `server_name`, thư mục cert, `proxy_pass`).
   - Compose: `image: ${REGISTRY}/devops-lab/go-backend:${GO_TAG:-latest}`.
   - Push → `deploy-config` chạy. Rồi phát hành bản đầu: `git tag go-v1.0.0 && git push origin go-v1.0.0`
     → kiểm tra `curl -s https://go.<domain>/api/health`.

Tên service **phải** kết thúc bằng `-frontend` / `-backend` thì `deploy.sh` mới tự pull image của nó.

**App dùng dịch vụ AWS thay vì container DB** (như `.NET` + DynamoDB): thêm vào giữa bước 4 và 6:
Terraform tạo tài nguyên (bảng), cấp quyền IAM cho `devops-app-role` **chỉ trên tài nguyên đó**,
EC2 cần `metadata_options` hop limit 2 (container lấy key qua IMDS), seed 1 lần từ bastion.
Compose server **không** có container DB và không có key: chỉ tên bảng + region.

## 9. Vận hành trên server

```bash
cd /opt/devops-lab/task_week1/deploy
docker compose ps                                   # trạng thái mọi container
docker compose logs edge --tail 50                  # log edge (lỗi cert, lỗi cấu hình…)
docker compose logs python-backend -f               # theo dõi log trực tiếp (Ctrl+C để thoát)
sudo bash deploy.sh                                 # deploy bằng tay (sau khi git pull)
docker compose exec edge nginx -T | less            # xem cấu hình edge ĐANG chạy (đã thay ${DOMAIN})
sudo certbot certificates                           # danh sách cert + ngày hết hạn
sudo certbot renew --dry-run                        # thử gia hạn (certbot tự gia hạn bằng systemd timer)
```

### Đọc log truy cập: `logs.sh`

Mọi request vào **mọi app** đều đi qua edge → log của edge là nguồn đầy đủ nhất. Mỗi dòng có dạng "combined" của nginx
cộng thêm `host=` (app nào) và `rt=` (giây xử lý), định nghĩa bằng `log_format edge` trong 2 file template:

```
1.2.3.4 - - [25/Nov/2026:09:05:02 +0000] "GET /api/notes/99 HTTP/2.0" 404 60 "-" "curl/8.5.0" host=go.<domain> rt=0.002
  IP              thời gian (UTC)          method + path           status bytes referer user-agent  app          thời gian xử lý
```

```bash
./logs.sh                          # 5 giờ gần nhất: tổng, theo status, theo app, top IP, top request, theo giờ, chậm nhất, 10 dòng cuối
./logs.sh -i 1.2.3.4               # một IP: gọi bao nhiêu lần, gọi gì, user-agent, TOÀN BỘ log thô của IP đó
./logs.sh -s 24h -a go -p /api/    # chỉ API của app go trong 24 giờ
./logs.sh -c 5xx -r                # chỉ in log thô của lỗi server
./logs.sh -s 2026-11-25T00:00:00 -u 2026-11-26T00:00:00   # trọn một ngày
./logs.sh -h                       # mọi tùy chọn
```

Cách hoạt động: `docker logs edge --since/--until` lấy log thô → `awk` tách cột (theo dấu `"` vì user-agent có dấu cách)
và lọc → `cut`/`sort`/`uniq -c`/`sort -rn` đếm. Có thể đọc file đã lưu: `docker logs edge > edge.log` rồi `./logs.sh -f edge.log`.

Giới hạn: log nằm trong container → **mất khi edge bị tạo lại** (đổi cấu hình compose của edge), không có cảnh báo.
Production thật: gửi log về một chỗ tập trung (CloudWatch Logs, ELK, Loki) để truy vấn, vẽ biểu đồ, cảnh báo.

## 10. Dựng lại server từ đầu

1. [`../terraform/app`](../terraform/app) `terraform apply`. `user_data` cài Docker + certbot, clone repo,
   ghi `.env` (`REGISTRY`, `DOMAIN`, `NGINX_MODE=http`) rồi `docker compose up -d`.
2. Thêm tay vào `.env`: `PYTHON_DB_PASSWORD`, `GO_DB_PASSWORD`, `JAVA_DB_PASSWORD`, `JAVA_DB_ROOT_PASSWORD` (user_data **chưa** ghi các biến này – xem mục 11).
3. Xin cert cho từng tên miền (mục 8 bước 5).
4. Đổi `NGINX_MODE=https` trong `.env` → `docker compose up -d edge` (dòng `volumes:` đổi nên compose tạo lại edge).

Dữ liệu DB nằm trên ổ của server: dựng lại server = **mất dữ liệu** (chỉ còn dữ liệu seed).
Ngoại lệ: **.NET** dùng bảng DynamoDB thật trên AWS → dữ liệu còn nguyên, không cần seed lại.

### Destroy rồi dựng lại (chạy trên bastion)

Thứ tự **destroy**: `app` → `ci`, giữ `dns`, `bastion` để cuối cùng.
- **Không destroy `dns`**: zone mới có NS khác → phải sửa NS ở nhà cung cấp domain, chờ tới 48 giờ.
- **Bastion phải là máy cuối cùng**: `terraform.tfstate` của các thư mục nằm trên đĩa bastion. Mất bastion thì Terraform không còn
  biết resource nào để xoá, phải xoá tay trên console.

```bash
cd ~/devops-tma/task_week1/terraform/app && terraform destroy   # server, EIP, DNS record, bảng DynamoDB (mất dữ liệu)
cd ../ci && terraform destroy                                   # (tùy chọn) ECR + mọi image, OIDC role
```

**Dựng lại** (khoảng 30–40 phút):
```bash
# 1. ECR + OIDC role. `init` chỉ cần khi chưa có thư mục .terraform (máy mới / clone mới)
cd ~/devops-tma/task_week1/terraform/ci && terraform init && terraform plan && terraform apply
#    Role cùng tên → ARN không đổi. Tài khoản AWS khác thì:
#    gh variable set AWS_ROLE_ARN --body "$(terraform output -raw github_actions_role_arn)"

# 2. Build lại image (ECR rỗng): re-run lần CI xanh gần nhất của mỗi app
#    = build lại ĐÚNG commit cũ → release tìm thấy :<sha>. Không cần git push.
for a in node python go java dotnet; do
  gh run rerun "$(gh run list --workflow $a.yml --status success --limit 1 --json databaseId -q '.[0].databaseId')"
done
#    GitHub chỉ cho re-run trong 30 ngày. Quá hạn: sửa nhỏ app → git push → CI build mới → release version mới.
gh run list --limit 5                 # chờ 5 workflow app xanh

# 3. Server
cd ../app && terraform init && terraform plan && terraform apply
```
4. Vào server: thêm mật khẩu DB vào `.env`, xin cert, bật `NGINX_MODE=https` (bước 2–4 ở trên).
5. Gắn lại version + deploy: re-run lần chạy `release` của từng tag. **Làm từng app**, chờ xanh mới làm app tiếp (concurrency):
   ```bash
   gh run rerun "$(gh run list --workflow release.yml --branch go-v1.0.0 --limit 1 --json databaseId -q '.[0].databaseId')"
   ```

Bẫy đã gặp: `terraform plan` đòi **tạo lại server** dù chỉ thêm bản ghi DNS. Nguyên nhân: AMI lấy từ tham số SSM "current"
(luôn là bản Ubuntu mới nhất). Đã sửa bằng `lifecycle { ignore_changes = [ami] }`.

## 11. Còn thiếu so với production (làm dần)

- **Backup DB** (dump định kỳ lên S3) – hiện mất server là mất dữ liệu.
- **`user_data` ghi đủ mật khẩu** (hoặc lấy từ SSM Parameter Store / Secrets Manager thay vì `.env`).
- ~~Deploy theo tag commit thay vì `latest`~~ → **đã làm**: version semver + rollback (mục 7).
- **`mem_limit`** cho từng container: nhiều app trên một máy nhỏ, một app ngốn RAM có thể làm sập các app khác.
- **Repo chỉ cần `deploy/`** trên server (`git sparse-checkout`) thay vì clone cả repo.
- **Giám sát**: uptime check bên ngoài, log tập trung (CloudWatch), cảnh báo khi cert sắp hết hạn.
