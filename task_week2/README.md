# Tuần 2 – Cluster RKE2 (1 master + 2 worker) + Longhorn trên EC2

```
bastion ──SSH / kubectl :6443──► rke2-master (RKE2 server: API server, etcd, scheduler + chạy pod)
                                      ▲ :9345 join (token)
                        rke2-worker, rke2-worker-2 (RKE2 agent: kubelet + containerd, chỉ chạy pod)
         Longhorn: biến ổ đĩa của các node thành volume Kubernetes (PVC), có bản sao trên nhiều node
```

Phiên bản (kiểm tra 2026-11-25): RKE2 **v1.36.6+rke2r1** (kênh stable), Longhorn **v1.13.0** (cần Kubernetes ≥ 1.34).

## 1. Máy – Terraform

[`terraform/rke2`](terraform/rke2): 3 × m7i-flex.large (2 vCPU, 8 GB), Ubuntu 24.04, đĩa 30/40/40 GB,
hostname `rke2-master` / `rke2-worker` / `rke2-worker-2`. Security group: mọi cổng giữa các node, SSH + 6443 chỉ từ bastion.
(Mục 1–7 làm với 2 node × c7i-flex.large (4 GB); mục 8 mở rộng lên 3 node × 8 GB.)

```bash
ssh-keygen -t ed25519 -f ~/.ssh/devops-rke2 -N ""
cd task_week2/terraform/rke2 && terraform init && terraform apply
terraform output            # IP private + lệnh ssh
```

## 2. RKE2 server trên master

```bash
$(terraform output -raw ssh_master)
curl -sfL https://get.rke2.io | sudo INSTALL_RKE2_VERSION=v1.36.6+rke2r1 sh -   # cài, CHƯA chạy
sudo systemctl enable --now rke2-server                                          # chạy ngay + tự chạy khi boot
sudo journalctl -u rke2-server -f                                                # xem quá trình khởi động (2-3 phút)
```

| Đường dẫn trên master | Là gì |
|---|---|
| `/etc/rancher/rke2/config.yaml` | Cấu hình tùy chọn (tên giống cờ dòng lệnh). Master ở đây không cần |
| `/etc/rancher/rke2/rke2.yaml` | **kubeconfig** = quyền admin cluster (địa chỉ API + chứng chỉ) |
| `/var/lib/rancher/rke2/bin/` | `kubectl`, `crictl`, `ctr` đi kèm RKE2 (chưa có trong PATH) |
| `/var/lib/rancher/rke2/server/node-token` | Mật khẩu để node khác join |
| `/var/lib/rancher/rke2/server/manifests/` | Add-on RKE2 tự cài: Canal (mạng pod), CoreDNS, Traefik (ingress), metrics-server |

```bash
echo 'export PATH=$PATH:/var/lib/rancher/rke2/bin' >> ~/.bashrc && source ~/.bashrc
mkdir -p ~/.kube && sudo cp /etc/rancher/rke2/rke2.yaml ~/.kube/config && sudo chown ubuntu: ~/.kube/config
kubectl get nodes -o wide     # rke2-master  Ready  control-plane,etcd
kubectl get pods -A           # pod hệ thống: Running hoặc Completed
```

Master **không bị taint**: vẫn chạy pod thường, nên Longhorn có 2 node để đặt bản sao.
(Production: 3 master có `node-taint: CriticalAddonsOnly=true:NoExecute`, app chỉ chạy trên worker.)

## 3. RKE2 agent trên worker (join cluster)

Worker cần biết **master ở đâu** + **token** → ghi vào `/etc/rancher/rke2/config.yaml` của worker. Làm từ bastion,
token đi thẳng từ master sang worker qua SSH (không hiện ra màn hình, không lưu file trên bastion):

```bash
cd task_week2/terraform/rke2
MASTER=$(terraform output -raw master_private_ip); WORKER=$(terraform output -raw worker_private_ip)
TOKEN=$(ssh -i ~/.ssh/devops-rke2 ubuntu@$MASTER sudo cat /var/lib/rancher/rke2/server/node-token)
printf 'server: https://%s:9345\ntoken: %s\n' "$MASTER" "$TOKEN" \
  | ssh -i ~/.ssh/devops-rke2 ubuntu@$WORKER 'sudo install -D -m 600 /dev/stdin /etc/rancher/rke2/config.yaml'
unset TOKEN
```

Trên worker:
```bash
curl -sfL https://get.rke2.io | sudo INSTALL_RKE2_VERSION=v1.36.6+rke2r1 INSTALL_RKE2_TYPE=agent sh -
sudo systemctl enable --now rke2-agent
sudo journalctl -u rke2-agent -f
```

Trên master:
```bash
kubectl get nodes -o wide            # rke2-master + rke2-worker đều Ready
kubectl label node rke2-worker node-role.kubernetes.io/worker=true   # chỉ để cột ROLES hiện "worker"
kubectl get pods -A -o wide          # canal, kube-proxy chạy trên CẢ 2 node
```

## 4. `kubectl` từ bastion

Bastion cần: (1) chương trình `kubectl` (cùng phiên bản Kubernetes của cluster), (2) kubeconfig của master
với địa chỉ `127.0.0.1` đổi thành IP private của master. Security group đã mở 6443 cho bastion.

```bash
cd /tmp
curl -LO https://dl.k8s.io/release/v1.36.6/bin/linux/amd64/kubectl
curl -LO https://dl.k8s.io/release/v1.36.6/bin/linux/amd64/kubectl.sha256
echo "$(cat kubectl.sha256)  kubectl" | sha256sum --check          # phải in: kubectl: OK
sudo install -m 755 kubectl /usr/local/bin/kubectl && rm kubectl kubectl.sha256
kubectl version --client

cd ~/devops-tma/task_week2/terraform/rke2
MASTER=$(terraform output -raw master_private_ip)
mkdir -p ~/.kube
ssh -i ~/.ssh/devops-rke2 ubuntu@$MASTER 'sudo cat /etc/rancher/rke2/rke2.yaml' \
  | sed "s/127.0.0.1/$MASTER/" > ~/.kube/config
chmod 600 ~/.kube/config
kubectl get nodes -o wide
```

kubeconfig = quyền **admin** cluster: chỉ để ở `~/.kube/config` (ngoài repo), quyền 600, không commit.

## 5. Chuẩn bị node cho Longhorn

Longhorn gắn mỗi volume vào node dưới dạng **ổ đĩa iSCSI** → node cần `open-iscsi` + `iscsid` chạy;
`nfs-common` cho volume dùng chung (ReadWriteMany). Script [`longhorn/node-prep.sh`](longhorn/node-prep.sh)
cài gói, bật `iscsid`, nạp module kernel (`iscsi_tcp`, `dm_crypt`), và cấm `multipathd` chiếm ổ `/dev/sd*` của Longhorn.

```bash
cd task_week2/terraform/rke2
for ip in $(terraform output -raw master_private_ip) $(terraform output -raw worker_private_ip); do
  ssh -i ~/.ssh/devops-rke2 ubuntu@$ip 'sudo bash -s' < ../../longhorn/node-prep.sh
done
```

Kiểm tra bằng công cụ của Longhorn (`longhornctl`, chạy từ bastion qua kubeconfig: tạo DaemonSet tạm trên mọi node, xem rồi dọn):
```bash
cd /tmp
curl -LO https://github.com/longhorn/cli/releases/download/v1.13.0/longhornctl-linux-amd64
curl -LO https://github.com/longhorn/cli/releases/download/v1.13.0/longhornctl-linux-amd64.sha256
sha256sum --check longhornctl-linux-amd64.sha256                      # longhornctl-linux-amd64: OK
sudo install -m 755 longhornctl-linux-amd64 /usr/local/bin/longhornctl && rm longhornctl-linux-amd64*
kubectl create namespace longhorn-system                              # longhornctl chạy pod kiểm tra trong namespace này, KHÔNG tự tạo
longhornctl check preflight --kubeconfig ~/.kube/config              # mỗi node: info, không có error
# longhornctl KHÔNG tự đọc ~/.kube/config như kubectl/helm: phải đưa --kubeconfig hoặc biến KUBECONFIG
#   echo 'export KUBECONFIG=$HOME/.kube/config' >> ~/.bashrc && source ~/.bashrc
```

## 6. Cài Longhorn bằng Helm

**Helm** = trình quản lý gói của Kubernetes: một **chart** (gói) chứa hàng chục file YAML có biến;
`helm install` điền biến (từ `values.yaml`) rồi gửi tất cả lên cluster, và nhớ lại thành một **release** để nâng cấp / gỡ.

```bash
cd /tmp
curl -LO https://get.helm.sh/helm-v4.3.2-linux-amd64.tar.gz
curl -LO https://get.helm.sh/helm-v4.3.2-linux-amd64.tar.gz.sha256sum
sha256sum --check helm-v4.3.2-linux-amd64.tar.gz.sha256sum
tar -xzf helm-v4.3.2-linux-amd64.tar.gz && sudo install -m 755 linux-amd64/helm /usr/local/bin/helm
rm -rf linux-amd64 helm-v4.3.2-linux-amd64.tar.gz*
helm version

helm repo add longhorn https://charts.longhorn.io && helm repo update
cd ~/devops-tma/task_week2/longhorn
helm upgrade --install longhorn longhorn/longhorn --namespace longhorn-system --create-namespace \
  --version 1.13.0 -f values.yaml
kubectl -n longhorn-system get pods -o wide -w        # chờ mọi pod Running (3-5 phút)
```

[`longhorn/values.yaml`](longhorn/values.yaml): **số bản sao = 2** (mặc định 3, cluster chỉ có 2 node) và
**node chết thì Longhorn xoá hộ pod kẹt** để volume chuyển sang node khác (mục 7).

Kiểm tra:
```bash
kubectl get storageclass                               # longhorn (default)  driver.longhorn.io
kubectl -n longhorn-system get nodes.longhorn.io       # 2 node, READY + SCHEDULABLE = True
helm list -n longhorn-system                           # release longhorn, chart longhorn-1.13.0, deployed
```

Giao diện web Longhorn (không mật khẩu → không mở ra Internet, chuyển cổng qua bastion):
```bash
kubectl -n longhorn-system port-forward svc/longhorn-frontend 18090:80
# IDE: tab Ports → forward 18090 → mở http://localhost:18090
```

## 7. Thử Longhorn: PVC, giữ dữ liệu, node chết

Bật lại 2 máy (khi đã stop để tiết kiệm), chờ khoảng 2 phút:
```bash
IDS=$(aws ec2 describe-instances --filters "Name=tag:Name,Values=devops-rke2-*" \
  --query "Reservations[].Instances[].InstanceId" --output text)
aws ec2 start-instances --instance-ids $IDS
kubectl get nodes                      # 2 node Ready (IP private không đổi khi stop/start)
```

Áp dụng setting mới trong `values.yaml` (`nodeDownPodDeletionPolicy`):
```bash
cd ~/devops-tma/task_week2/longhorn
helm upgrade longhorn longhorn/longhorn -n longhorn-system --version 1.13.0 -f values.yaml
kubectl -n longhorn-system get settings.longhorn.io node-down-pod-deletion-policy   # delete-both-statefulset-and-deployment-pod
```

**7a. Tạo volume + pod.** [`test/pvc.yaml`](longhorn/test/pvc.yaml) xin 2 GiB, [`test/deployment.yaml`](longhorn/test/deployment.yaml)
chạy 1 pod ghi `giờ + tên node` vào `/data/log.txt` mỗi 5 giây (ưu tiên chạy trên worker).
```bash
kubectl apply -f test/
kubectl get pvc longhorn-test                          # STATUS Bound, STORAGECLASS longhorn
kubectl get pod -l app=longhorn-test -o wide           # Running trên rke2-worker
kubectl -n longhorn-system get volumes.longhorn.io     # attached, healthy, NODE = rke2-worker
kubectl -n longhorn-system get replicas.longhorn.io -o wide   # 2 bản sao: 1 trên master, 1 trên worker
kubectl exec deploy/longhorn-test -- tail -3 /data/log.txt
```

**7b. Xoá pod → dữ liệu còn.** Deployment tạo pod mới, gắn lại đúng volume cũ:
```bash
kubectl delete pod -l app=longhorn-test
kubectl get pod -l app=longhorn-test -o wide -w        # pod mới Running (Ctrl+C)
kubectl exec deploy/longhorn-test -- head -3 /data/log.txt   # vẫn còn các dòng CŨ
```

**7c. Node chết.** Tắt "rút điện" worker (`--force` = không shutdown hệ điều hành):
```bash
WORKER_ID=$(aws ec2 describe-instances --filters "Name=tag:Name,Values=devops-rke2-worker" \
  --query "Reservations[0].Instances[0].InstanceId" --output text)
aws ec2 stop-instances --force --instance-ids $WORKER_ID
# Terminal khác: theo dõi (kubectl -w chỉ theo dõi được 1 loại resource -> dùng watch, chạy lại mỗi 2 s)
watch -n 2 'kubectl get nodes; echo; kubectl get pod -l app=longhorn-test -o wide; echo; kubectl -n longhorn-system get volumes.longhorn.io'
# ~40 s: rke2-worker NotReady · +30 s: pod cũ bị xoá · 1-2 phút: pod mới Running trên rke2-master
kubectl exec deploy/longhorn-test -- sh -c 'tail -4 /data/log.txt'   # dòng rke2-worker, khoảng trống, rồi rke2-master
kubectl -n longhorn-system get volumes.longhorn.io      # healthy -> degraded (chỉ còn 1 bản sao, trên master)
```
Dữ liệu còn vì bản sao trên master có đủ mọi dòng đến lúc worker chết.

Bật worker lại → Longhorn **chép lại** bản sao lên worker (rebuild) → volume `healthy`. Pod vẫn ở master (Kubernetes không tự dời về):
```bash
aws ec2 start-instances --instance-ids $WORKER_ID
kubectl -n longhorn-system get volumes.longhorn.io -w   # degraded -> healthy (Ctrl+C)
```

Chỉ thử với **worker**: master là etcd duy nhất, master chết = cả cluster dừng (production: 3 master).

Dọn: `kubectl delete -f test/` (xoá PVC thì Longhorn xoá luôn volume, vì `reclaimPolicy: Delete`).

## 8. Mở rộng lên 3 node (chuẩn bị cho database HA)

Database HA (Postgres, MongoDB) chạy **3 member**, mỗi node một member. Mất 1 node thì vẫn còn 2/3, tức vẫn đủ
đa số để bầu primary mới. Với 2 node, mất 1 node là mất đa số, nên HA không có thật.
Cả 3 node cũng được nâng lên **m7i-flex.large (2 vCPU, 8 GB)**, vì 4 GB không đủ chỗ cho DB và app.

Mô hình: **1 master + 2 worker**. Master không bị taint nên cũng nhận một member DB.
Giới hạn: control plane chưa HA. Master chết thì pod đang chạy vẫn chạy, nhưng Kubernetes và operator của DB
không xử lý được gì cho đến khi master sống lại. Production dùng 3 master.

**8a. Terraform**: đổi cỡ 2 máy cũ và tạo `rke2-worker-2`.
```bash
cd task_week2/terraform/rke2
terraform plan     # 1 to add, 2 to change, 0 to destroy. Không được có "destroy"
terraform apply
```
Muốn đổi cỡ máy, AWS phải tắt máy trước. Terraform tự làm: stop → đổi `instance_type` → start, khoảng 1–2 phút mỗi máy.
Lúc master tắt thì `kubectl` báo lỗi, đó là bình thường. RKE2 đã `enable` nên tự chạy lại khi máy bật.
IP private không đổi khi stop/start, nên kubeconfig trên bastion vẫn dùng được.
```bash
watch -n 5 kubectl get nodes          # chờ rke2-master và rke2-worker Ready lại (Ctrl+C)
```

**8b. Chuẩn bị node mới cho Longhorn** (giống mục 5):
```bash
WORKER2=$(terraform output -raw worker_2_private_ip)
ssh -i ~/.ssh/devops-rke2 ubuntu@$WORKER2 'sudo bash -s' < ../../longhorn/node-prep.sh
```

**8c. Join `rke2-worker-2`** (giống mục 3, chỉ đổi IP). Chạy trong `task_week2/terraform/rke2`, **cùng một terminal**
(biến `$MASTER`, `$WORKER2` chỉ sống trong terminal đã tạo ra chúng):
```bash
cd ~/devops-tma/task_week2/terraform/rke2
MASTER=$(terraform output -raw master_private_ip); WORKER2=$(terraform output -raw worker_2_private_ip)
echo "master=$MASTER worker2=$WORKER2"                  # cả 2 phải có IP, không được trống
TOKEN=$(ssh -i ~/.ssh/devops-rke2 ubuntu@$MASTER sudo cat /var/lib/rancher/rke2/server/node-token)
printf 'server: https://%s:9345\ntoken: %s\n' "$MASTER" "$TOKEN" \
  | ssh -i ~/.ssh/devops-rke2 ubuntu@$WORKER2 'sudo install -D -m 600 /dev/stdin /etc/rancher/rke2/config.yaml'
unset TOKEN
ssh -i ~/.ssh/devops-rke2 ubuntu@$WORKER2 'sudo test -s /etc/rancher/rke2/config.yaml && echo config OK'   # phải in: config OK
ssh -i ~/.ssh/devops-rke2 ubuntu@$WORKER2 \
  'curl -sfL https://get.rke2.io | sudo INSTALL_RKE2_VERSION=v1.36.6+rke2r1 INSTALL_RKE2_TYPE=agent sh - && sudo systemctl enable --now rke2-agent'
watch -n 5 kubectl get nodes          # rke2-worker-2 Ready sau 1-2 phút
kubectl label node rke2-worker-2 node-role.kubernetes.io/worker=true
```
Node không lên thì xem log agent: `ssh … ubuntu@$WORKER2 'sudo journalctl -u rke2-agent -n 20 --no-pager'`.
`Error: --token is required` nghĩa là thiếu `config.yaml`: chạy lại lệnh `printf … | ssh … install` ở trên, rồi `sudo systemctl restart rke2-agent`.

**8d. Longhorn 3 bản sao.** `values.yaml` đổi từ 2 lên 3. `helm upgrade` chỉ áp dụng cho volume **tạo mới**;
volume cũ giữ số bản sao cũ (lúc này chưa có volume nào).
```bash
cd ~/devops-tma/task_week2/longhorn
helm upgrade longhorn longhorn/longhorn -n longhorn-system --version 1.13.0 -f values.yaml
kubectl -n longhorn-system get nodes.longhorn.io                          # 3 node, READY True, SCHEDULABLE True
kubectl get sc longhorn -o jsonpath='{.parameters.numberOfReplicas}'; echo   # 3
kubectl top nodes                                                         # mỗi node ~8 GB
```

## 9. StatefulSet: nền tảng của mọi database trên Kubernetes

Mọi database chart hay operator ở các bước sau đều tạo **StatefulSet**. Phần này tự viết một cái nhỏ để thấy tận mắt
nó khác Deployment ở đâu. Thư mục [`statefulset/`](statefulset):

| File | Là gì |
|---|---|
| `namespace.yaml` | Namespace `sts-lab`, để dọn một lệnh là xong |
| `headless-service.yaml` | Service **headless** (`clusterIP: None`): không có IP ảo, DNS trả về **từng pod**: `web-0.web`, `web-1.web`… |
| `statefulset.yaml` | 3 pod nginx, **mỗi pod một volume Longhorn riêng**. Mỗi lần khởi động, pod ghi thêm 1 dòng `<giờ> started on node <node> as <pod>` vào volume của nó |

| | Deployment | StatefulSet |
|---|---|---|
| Tên pod | ngẫu nhiên (`web-7d9f…`) | cố định, có thứ tự: `web-0`, `web-1`, `web-2` |
| Volume | mọi pod dùng **chung** 1 PVC (hoặc không có) | mỗi pod **một PVC riêng** (`volumeClaimTemplates`): `data-web-0`… |
| Pod bị tạo lại | tên mới, pod nào cũng như nhau | **cùng tên, cùng PVC**: dữ liệu đi theo pod sang node khác |
| Thứ tự | tạo/xoá cùng lúc | tạo 0 → 1 → 2 (chờ Ready), xoá 2 → 1 → 0 |
| DNS | 1 tên cho cả nhóm | thêm 1 tên **riêng cho từng pod** (qua headless Service) |

Database cần đúng những điều này: `postgres-1` phải biết `postgres-0` là ai, và dữ liệu của nó không được lẫn với pod khác.

Trong file có viết rõ cả các giá trị mặc định, mỗi giá trị kèm comment. Đáng chú ý:
- `podManagementPolicy: OrderedReady`: tạo lần lượt từng pod.
- `persistentVolumeClaimRetentionPolicy: Retain`: xoá StatefulSet hay scale xuống đều **giữ** PVC.
- `podAntiAffinity` loại **preferred**: *muốn* mỗi pod một node, nhưng thiếu node thì vẫn cho 2 pod chung một node.

**9a. Tạo và xem thứ tự**
```bash
cd ~/devops-tma/task_week2/statefulset
kubectl apply -f namespace.yaml -f headless-service.yaml -f statefulset.yaml
kubectl -n sts-lab get pod -w            # web-0 Running+Ready, RỒI mới có web-1, rồi web-2 (Ctrl+C)
kubectl -n sts-lab get pod -o wide       # 3 pod trên 3 node khác nhau (nhờ podAntiAffinity)
kubectl -n sts-lab get pvc               # data-web-0, data-web-1, data-web-2: mỗi pod một volume
kubectl -n longhorn-system get volumes.longhorn.io   # 3 volume, mỗi cái 3 bản sao -> healthy
```

**9b. DNS riêng từng pod.** Chạy một pod tạm (`--rm`: tự xoá khi thoát) để hỏi từ bên trong cluster:
```bash
kubectl -n sts-lab run t --rm -it --restart=Never --image=busybox:1.37 -- sh
  nslookup web                   # 3 IP: headless Service trả về IP của từng pod, không có IP ảo
  wget -qO- web-0.web:8080       # "... started on node X as web-0"
  wget -qO- web-2.web:8080       # pod khác, volume khác, nội dung khác
  exit
```

**9c. Xoá pod: tên và dữ liệu quay lại**
```bash
kubectl -n sts-lab delete pod web-1
kubectl -n sts-lab get pod -w            # web-1 được tạo lại, CÙNG TÊN (Ctrl+C khi Running)
kubectl -n sts-lab exec web-1 -- cat /usr/share/nginx/html/index.html   # 2 dòng: lần chạy cũ + lần mới
```
Deployment cũng tạo lại pod, nhưng với tên mới. Ở StatefulSet, `web-1` gắn lại đúng PVC `data-web-1`.

**9d. Scale xuống rồi lên: PVC được giữ**
```bash
kubectl -n sts-lab scale sts web --replicas=2    # chỉ xoá web-2 (pod số lớn nhất)
kubectl -n sts-lab get pvc                       # data-web-2 VẪN CÒN (whenScaled: Retain)
kubectl -n sts-lab scale sts web --replicas=3    # web-2 quay lại, gắn lại data-web-2
kubectl -n sts-lab exec web-2 -- cat /usr/share/nginx/html/index.html   # có dòng cũ
```

**9e. Drain node (bảo trì có kế hoạch)**: dời mọi pod khỏi một node, kiểu trước khi nâng cấp hoặc reboot:
```bash
kubectl -n sts-lab get pod web-0 -o wide           # xem web-0 đang ở node nào, ví dụ rke2-worker-2
kubectl drain rke2-worker-2 --ignore-daemonsets --delete-emptydir-data
#   cordon  = đánh dấu node "không nhận pod mới"
#   drain   = cordon + đuổi (evict) các pod đang chạy ở đó
#   --ignore-daemonsets: pod của DaemonSet (canal, longhorn-manager…) phải ở lại, không đuổi
#   --delete-emptydir-data: cho phép đuổi pod có thư mục tạm emptyDir (dữ liệu tạm đó bị mất)
kubectl -n sts-lab get pod -o wide                 # web-0 chạy lại trên node khác
kubectl -n sts-lab exec web-0 -- cat /usr/share/nginx/html/index.html   # dòng cũ (node cũ) + dòng mới (node mới)
kubectl uncordon rke2-worker-2                     # cho node nhận pod lại
```
Volume Longhorn được **tháo khỏi node cũ và gắn vào node mới** (detach/attach), dữ liệu đi theo pod.
Lúc này 2 pod chung một node, vì anti-affinity chỉ là *preferred*. Uncordon xong, Kubernetes **không** tự dời pod về.

**9f. Dọn**
```bash
kubectl delete namespace sts-lab   # xoá pod, Service, StatefulSet VÀ PVC -> Longhorn xoá luôn volume
kubectl -n longhorn-system get volumes.longhorn.io   # sau ~30 s: No resources found
```
Chỉ `kubectl delete sts web` thì **PVC vẫn còn** (`whenDeleted: Retain`): đây là cách để không mất dữ liệu khi xoá nhầm.

**Database khác bài lab này ở đâu:**
- **Ai là chính?** Mỗi pod ở đây độc lập. Database có một pod **primary** (ghi) và các pod **replica** (chép lại từ primary).
  Phải có thứ quyết định ai là primary và bầu primary mới khi nó chết. Đó là việc của **operator** (giai đoạn 2, 3).
- **Hai bản sao chồng nhau.** Database đã tự chép dữ liệu sang 3 pod, Longhorn lại chép mỗi volume 3 lần, thành 9 bản.
  Giai đoạn 2 sẽ dùng StorageClass Longhorn **1 bản sao** cho database.
- **Anti-affinity `required`.** Hai member database không bao giờ được nằm chung một node:
  mất node đó là mất 2 member cùng lúc, mất luôn đa số.

## 10. PostgreSQL HA với CloudNativePG

**Operator** = một pod làm thay việc của DBA. Ta chỉ khai báo "muốn 1 cluster Postgres 3 instance" (object `Cluster`,
một loại object mới do **CRD** của operator thêm vào Kubernetes). Operator tự làm phần còn lại: tạo pod và volume,
cài streaming replication, **bầu primary mới khi primary chết**, đưa instance cũ về làm replica.

Vì sao không dùng chart Bitnami quen thuộc: từ 2025 Bitnami ngừng cập nhật image miễn phí (chuyển sang `bitnamilegacy`).
CloudNativePG là dự án CNCF, mã nguồn mở, cài bằng Helm.

### Helm và operator: ai làm gì (đọc trước khi cài, dùng cho cả mục 10 và 11)

Mỗi database cài bằng **2 lần `helm install`**, mỗi lần một chart. Mình không viết chart, chỉ viết file values
(những giá trị muốn khác mặc định). Ví dụ với MongoDB:

```
 LẦN 1: cài operator (1 lần cho cả namespace/cluster)
 operator-values.yaml + chart percona/psmdb-operator ──helm install──► CRD "PerconaServerMongoDB" (dạy K8s loại object mới)
                                                                     ► ServiceAccount + Role (quyền tạo pod, sts, secret...)
                                                                     ► Deployment psmdb-operator
                                                                         └─ pod chạy image percona-server-mongodb-operator
                                                                            (chương trình Go, chỉ biết quản lý MongoDB)
 LẦN 2: cài cluster
 cluster-values.yaml + chart percona/psmdb-db ──helm install──► 1 object kind: PerconaServerMongoDB, tên "mongo"
                                                                   (chỉ là bản mô tả: size 3, image, 3Gi longhorn-db...)
                                                                          │ operator thấy object mới (watch API server)
                                                                          ▼
                                       StatefulSet mongo-rs0 → pod mongo-rs0-0/1/2 → PVC, Service, Secret, TLS, rs.initiate()
```

- **CRD do ai tạo?** Chart operator, không phải mình. Percona để file `crds/crd.yaml` (~32.000 dòng, sinh tự động từ
  code Go của operator) trong thư mục đặc biệt `crds/` của chart: Helm apply thư mục này **trước** các template, chỉ ở
  lần `install` đầu, và **không** quản lý nó (không có trong `helm get manifest`, `helm upgrade` không sửa,
  `helm uninstall` không xoá). CNPG thì để CRD trong `templates/` (bật/tắt bằng `crds.create`), nên Helm quản lý như
  mọi object khác. Xem chart: `helm pull percona/psmdb-operator --version 1.23.2 --untar`; xem CRD: `kubectl explain psmdb.spec.replsets`.
- **"Operator này là của Mongo" nằm ở đâu?** Không nằm trong `operator-values.yaml` (file đó chỉ chỉnh vài tuỳ chọn).
  Nó nằm ở **chart** mình chọn (`percona/psmdb-operator`): chart đó có sẵn template Deployment với
  `image: percona/percona-server-mongodb-operator`. Xem: `helm get manifest psmdb-operator -n mongodb | grep image:`.
- **Operator tìm việc thế nào?** Nó hỏi API server: "có object `PerconaServerMongoDB` nào trong namespace của tôi không?"
  (`watchAllNamespaces: false` → chỉ namespace `mongodb`). Có object mới / object bị sửa → nó tạo/sửa StatefulSet, pod...
  cho khớp mô tả. Pod bị xoá → nó tạo lại. Vòng lặp này gọi là **reconcile**, chạy mãi.
- **Hai file values liên quan nhau ra sao?** Không file nào nhắc tới file kia. Chúng nối với nhau qua **kind**: chart
  cluster tạo object `kind: PerconaServerMongoDB`, và operator là chương trình duy nhất theo dõi kind đó.
  Cài cluster mà chưa có operator → lỗi `no matches for kind "PerconaServerMongoDB"` (K8s chưa biết loại này);
  có CRD mà operator chết → object nằm im, không ai tạo pod.
- **Postgres giống hệt:** `cnpg/cloudnative-pg` (operator, theo dõi `kind: Cluster` của `postgresql.cnpg.io`)
  + `cnpg/cluster` (tạo object `Cluster` tên `pg`). Khác ở chỗ CNPG tự tạo pod, không qua StatefulSet.

Tự xem từng lớp:
```bash
kubectl get crd | grep -E 'cnpg|psmdb'                 # các loại object operator đã thêm
kubectl -n mongodb get psmdb mongo -o yaml | less       # object mô tả (Helm tạo) + status (operator ghi vào)
kubectl -n mongodb get sts mongo-rs0 -o yaml | grep -A3 ownerReferences   # sts này "thuộc về" object mongo
kubectl -n mongodb logs deploy/psmdb-operator --tail=20 # operator đang reconcile gì
```

```
              app ──► Service pg-rw ──► primary (đọc + ghi)
                                            │ streaming replication (WAL)
              app ──► Service pg-ro ──► replica, replica (chỉ đọc)
 pg-1 / pg-2 / pg-3: mỗi pod một node (anti-affinity required), mỗi pod một PVC longhorn-db (1 bản sao)
```

**CloudNativePG KHÔNG dùng StatefulSet**: operator tự tạo từng pod và PVC (`pg-1`, `pg-2`…).
StatefulSet chỉ biết "pod số N"; operator cần biết **pod nào là primary** để chọn đúng pod mà restart, promote
hay nâng cấp. Ý tưởng vẫn giống mục 9: tên cố định, mỗi pod một volume riêng. (MongoDB ở bước sau thì dùng StatefulSet.)

Thư mục [`postgres/`](postgres):

| File | Là gì |
|---|---|
| `operator-values.yaml` | Values cho chart **operator** `cnpg/cloudnative-pg` 0.29.2 (operator 1.30.2). Toàn giá trị mặc định, viết ra để biết cài gì |
| `storageclass-db.yaml` | StorageClass `longhorn-db`: **1 bản sao**, đặt ở node của pod (`dataLocality: best-effort`) |
| `cluster-values.yaml` | Values cho chart `cnpg/cluster` 0.9.0: cluster `pg`, 3 instance, Postgres 17, 5 Gi mỗi instance |
| `psql-client.yaml` | Pod có `psql`, kết nối **như một app thật**: host `pg-rw`, mật khẩu lấy từ Secret `pg-app` |

Vì sao Longhorn chỉ 1 bản sao: Postgres đã tự giữ 3 bản (mỗi instance một bản, mỗi node một instance).
Để Longhorn 3 bản thì mỗi byte nằm 9 nơi và mỗi lần ghi phải đi qua mạng 2 lớp. Mất một node thì mất một instance;
2 instance còn lại vẫn đủ dữ liệu.

Hai giá trị quan trọng trong `cluster-values.yaml`:
- `topologyKey: kubernetes.io/hostname`: mặc định của chart là nhãn **zone**, mà node EC2 của mình không có nhãn đó,
  nên anti-affinity sẽ không có tác dụng.
- `podAntiAffinityType: required`: 2 instance **không bao giờ** nằm chung một node.

**10a. Plugin `kubectl cnpg`**: lệnh xem trạng thái và promote. Trên bastion:
```bash
cd /tmp
curl -LO https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.30.2/kubectl-cnpg_1.30.2_linux_x86_64.tar.gz
curl -LO https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.30.2/cnpg-1.30.2-checksums.txt
grep kubectl-cnpg_1.30.2_linux_x86_64.tar.gz cnpg-1.30.2-checksums.txt | sha256sum --check   # ...: OK
tar -xzf kubectl-cnpg_1.30.2_linux_x86_64.tar.gz kubectl-cnpg && sudo install -m 755 kubectl-cnpg /usr/local/bin/
rm kubectl-cnpg*  cnpg-1.30.2-checksums.txt
kubectl cnpg version      # kubectl tự tìm chương trình tên kubectl-<x> trong PATH -> "kubectl <x>"
```

**10b. Operator**
```bash
cd ~/devops-tma/task_week2/postgres
helm repo add cnpg https://cloudnative-pg.github.io/charts && helm repo update cnpg
helm install cnpg cnpg/cloudnative-pg -n cnpg-system --create-namespace --version 0.29.2 -f operator-values.yaml --wait
kubectl -n cnpg-system get pod              # cnpg-cloudnative-pg-... Running
kubectl get crd | grep cnpg                 # clusters, backups, poolers, databases...: các loại object mới
```

**10c. StorageClass và cluster**
```bash
kubectl apply -f storageclass-db.yaml
helm install pg cnpg/cluster -n databases --create-namespace --version 0.9.0 -f cluster-values.yaml
kubectl -n databases get pod -o wide -w     # pg-1 (initdb) rồi pg-2, pg-3 (chép từ pg-1); mỗi pod một node. Ctrl+C
kubectl cnpg status pg -n databases         # Primary, 2 replica "streaming", độ trễ replication
kubectl -n databases get svc                # pg-rw (primary), pg-ro (replica), pg-r (bất kỳ)
kubectl -n databases get secret             # pg-app (user app), pg-superuser (postgres): operator tự sinh mật khẩu
kubectl -n longhorn-system get volumes.longhorn.io   # 3 volume, mỗi cái 1 bản sao, nằm đúng node của pod
```

**10d. Ghi và đọc như một app**
```bash
kubectl apply -f psql-client.yaml
kubectl -n databases exec -it psql-client -- psql          # vào pg-rw = primary
  create table notes(id serial primary key, body text, at timestamptz default now());
  insert into notes(body) values ('first row');
  select inet_server_addr(), pg_is_in_recovery();          -- IP của primary, false = không phải replica
  \q
kubectl -n databases exec psql-client -- env PGHOST=pg-ro psql -c "select inet_server_addr(), pg_is_in_recovery(), count(*) from notes"
#   IP của một replica, true, 1: dòng vừa ghi đã được chép sang
```

**10e. Primary chết (xoá pod)**
```bash
kubectl cnpg status pg -n databases | grep -i primary      # ví dụ pg-1
kubectl -n databases delete pod pg-1
kubectl -n databases get cluster pg -w      # PRIMARY đổi sang pg-2 hoặc pg-3 sau ~2-5 giây. Ctrl+C
kubectl -n databases exec psql-client -- psql -c "insert into notes(body) values ('after failover'); select * from notes"
kubectl cnpg status pg -n databases         # pg-1 quay lại làm REPLICA (không giành lại vai primary)
```
App luôn gọi `pg-rw`. Service này tự trỏ sang primary mới, nên app không cần sửa cấu hình gì.

**10f. Mất cả node đang chạy primary**
```bash
kubectl -n databases get pod -l cnpg.io/instanceRole=primary -o wide   # primary ở node nào, ví dụ rke2-worker
ID=$(aws ec2 describe-instances --filters "Name=tag:Name,Values=devops-rke2-worker" "Name=instance-state-name,Values=running" \
  --query "Reservations[0].Instances[0].InstanceId" --output text)
aws ec2 stop-instances --force --instance-ids $ID
watch -n 2 'kubectl get nodes; kubectl -n databases get cluster pg'
```
Kết quả khi chạy thử: khoảng **80–100 giây** sau mới ghi được lại, và **không mất dòng nào**.
Lâu hơn 10e vì Kubernetes cần ~40 giây mới đánh dấu node `NotReady`, rồi operator mới bầu primary mới.
Ngay sau khi đổi primary, `psql` có thể báo `Connection refused` vài giây trong lúc instance mới nhận vai primary.

Trong lúc node còn tắt:
- **`kubectl cnpg status` bị treo, không in gì.** Lệnh hỏi trực tiếp từng instance, mà instance trên node chết không trả lời.
  Dùng `kubectl -n databases get cluster pg` (chỉ đọc object `Cluster`).
- **Instance trên node chết kẹt `Terminating`, cluster chạy 2/3.** Volume `longhorn-db` của nó chỉ có 1 bản sao,
  nằm trên chính node đó, nên instance này không chạy được ở node khác. Bật node lại là nó tự về.
```bash
kubectl -n databases exec psql-client -- psql -c "insert into notes(body) values ('after node loss'); select * from notes"
aws ec2 start-instances --instance-ids $ID
kubectl -n databases get cluster pg -w      # 3/3, "Cluster in healthy state"; instance cũ tự chép bù và làm replica
```

**10g. Đổi primary có kế hoạch (switchover)**, ví dụ trước khi bảo trì node:
```bash
kubectl cnpg promote pg pg-3 -n databases   # pg-3 lên primary, primary cũ xuống replica, không mất dữ liệu
kubectl cnpg status pg -n databases
```
`enablePDB: true` tạo **PodDisruptionBudget**: giới hạn số instance mà `kubectl drain` được đuổi cùng lúc.
Nên trước khi drain node đang chạy primary, promote một replica ở node khác như trên rồi mới drain
(mình chưa thử drain node primary trên cluster này).

**10h. Replica hỏng: xây lại từ primary.** Đã gặp thật: sau khi force-stop `rke2-worker` (bài thử Mongo ở mục 11),
replica `pg-1` trên node đó `CrashLoopBackOff`, log báo `PANIC: could not locate a valid checkpoint record`
(file WAL trên volume của nó bị hỏng sau lần tắt đột ngột). Primary và replica còn lại vẫn bình thường, không mất dữ liệu.
Không sửa tay volume hỏng: xoá instance đó, operator tạo lại và **chép toàn bộ dữ liệu từ primary** (`pg_basebackup`):
```bash
kubectl -n databases get cluster pg                     # READY 2/3
kubectl -n databases logs pg-1 -c postgres --previous | grep -E 'PANIC|FATAL'   # xem lý do
kubectl cnpg destroy pg 1 -n databases                  # xoá pod + PVC của instance 1 (chỉ của nó)
kubectl -n databases get cluster pg -w                  # pg-1 mới, volume mới, 3/3 healthy (~1-2 phút)
```
Đây là cái giá của Longhorn 1 bản sao: volume hỏng thì không còn bản nào khác để Longhorn sửa.
Bù lại, Postgres vẫn còn 2 bản đầy đủ trên 2 node kia. Chỉ được `destroy` **replica**, không bao giờ destroy primary.

**Gỡ** (khi cần làm lại từ đầu):
```bash
kubectl delete -f psql-client.yaml; helm uninstall pg -n databases; kubectl delete ns databases
helm uninstall cnpg -n cnpg-system; kubectl delete ns cnpg-system
kubectl get crd -o name | grep postgresql.cnpg.io | xargs kubectl delete   # helm cố tình giữ lại CRD
kubectl delete -f storageclass-db.yaml
```

## 11. MongoDB replica set với Percona Operator

Cùng ý tưởng như mục 10, nhưng cho MongoDB: **Percona Operator for MongoDB** (mã nguồn mở, cài bằng Helm).
Replica set **`rs0` có 3 member**: 1 PRIMARY (ghi) + 2 SECONDARY (chép lại qua oplog). Khác Postgres ở 3 điểm:

| | Postgres (CloudNativePG) | MongoDB (Percona) |
|---|---|---|
| Pod | operator tự tạo từng pod | **StatefulSet** `mongo-rs0`: `mongo-rs0-0`, `-1`, `-2` (như mục 9) |
| Ai bầu primary mới | **operator** (cần Kubernetes báo node chết) | **các member tự bầu** (heartbeat 2 giây, cần đa số 2/3) |
| App tìm primary | Service `pg-rw` luôn trỏ vào primary | driver tự hỏi replica set ai là primary (`replicaSet=rs0` trong URI), không cần Service riêng |

Thư mục [`mongodb/`](mongodb):

| File | Là gì |
|---|---|
| `operator-values.yaml` | Chart `percona/psmdb-operator` 1.23.2 (operator 1.23.1). Operator chỉ quản lý cluster trong namespace của nó |
| `cluster-values.yaml` | Chart `percona/psmdb-db` 1.23.4: replica set 3 member, MongoDB 8.0, 3 Gi `longhorn-db` mỗi member, user `app` |
| `mongo-client.yaml` | Pod có `mongosh`, mật khẩu lấy từ Secret; biến `$APP_URI` (user app) và `$ADMIN_URI` (clusterAdmin) |

Những chỗ khác mặc định của chart, đều có comment giải thích trong file:
- **`sharding.enabled: false`**: mặc định chart **bật** sharding, tức thêm 3 config server và 3 router `mongos` (6 pod nữa).
  Một replica set là đủ cho bài này.
- **`backup.enabled: false`, `logcollector.enabled: false`**: mặc định mỗi pod có thêm 2 sidecar (backup agent, Fluent Bit).
- **Image `8.0.38-16` thay vì `8.0.32-14` (mặc định)**: bản mặc định **không chạy được** trên node của mình.
  Ubuntu 24.04 trên AWS dùng kernel **7.0**, mà MongoDB bản đó từ chối kernel ≥ 6.19
  (`MongoDB cannot start: Linux kernel versions 6.19 and newer has a known incompatibility`, SERVER-121912).
  Pod `CrashLoopBackOff` **không in log nào** (do cờ `--quiet`). Tìm ra bằng cách chạy `mongod` thử trong một pod tạm.
- **CPU `requests: 50m`** (chart: 300m): `requests` là phần scheduler **đặt chỗ trước** trên node, không phải mức dùng thật.
  Master đã đặt chỗ ~1.9/2 vCPU cho control plane, Longhorn và `pg-3`, nên member thứ 3 bị `Pending: Insufficient cpu`.
  Xem: `kubectl describe node rke2-master | grep -A8 "Allocated resources"`.

**11a. Operator**
```bash
cd ~/devops-tma/task_week2/mongodb
helm repo add percona https://percona.github.io/percona-helm-charts/ && helm repo update percona
helm install psmdb-operator percona/psmdb-operator -n mongodb --create-namespace --version 1.23.2 -f operator-values.yaml --wait
kubectl -n mongodb get pod                  # psmdb-operator-... Running
```

**11b. Mật khẩu cho user `app`**: tạo thẳng trong cluster, không qua file, không hiện ra màn hình:
```bash
kubectl -n mongodb create secret generic mongo-app-password --from-literal=password="$(openssl rand -hex 16)"
#   openssl rand -hex 16 = 32 ký tự ngẫu nhiên; $( ) đưa thẳng vào lệnh, không in ra
```

**11c. Replica set**
```bash
helm install mongo percona/psmdb-db -n mongodb --version 1.23.4 -f cluster-values.yaml
kubectl -n mongodb get psmdb mongo -w       # initializing -> ready (3-5 phút). Ctrl+C
kubectl -n mongodb get sts,pod,pvc -o wide  # StatefulSet mongo-rs0, 3 pod trên 3 node, PVC mongod-data-mongo-rs0-N
kubectl -n mongodb get secret               # mongo-secrets (5 user quản trị, operator tự sinh), mongo-ssl (chứng chỉ TLS)
```
Pod kẹt `Pending` hay `CrashLoopBackOff` thì `kubectl -n mongodb describe pod <tên>` (phần Events) và
`kubectl -n mongodb logs <tên> -c mongod --previous`. Sửa values xong `helm upgrade` rồi **xoá pod hỏng**:
StatefulSet này cập nhật kiểu `OnDelete` (operator quyết định lúc restart), pod cũ không tự nhận cấu hình mới.

**11d. Kết nối như một app**
```bash
kubectl apply -f mongo-client.yaml
kubectl -n mongodb exec -it mongo-client -- sh -c 'mongosh "$ADMIN_URI"'
  rs.status().members.forEach(m => print(m.name, m.stateStr))   // 1 PRIMARY, 2 SECONDARY
  exit
kubectl -n mongodb exec -it mongo-client -- sh -c 'mongosh "$APP_URI"'
  db.notes.insertOne({body: "first doc", at: new Date()})
  db.notes.find()
  db.hello().primary          // member nào đang nhận lệnh ghi
  db.getSiblingDB("admin").system.users.find()   // lỗi "not authorized": user app chỉ có readWrite trên db app
  exit
```

**11e. Primary chết (xoá pod)**
```bash
kubectl -n mongodb exec mongo-client -- sh -c 'mongosh "$ADMIN_URI" --quiet --eval "db.hello().primary"'   # ví dụ mongo-rs0-2
kubectl -n mongodb delete pod mongo-rs0-2
kubectl -n mongodb exec mongo-client -- sh -c 'mongosh "$ADMIN_URI" --quiet --eval "db.hello().primary"'   # member khác, ~1 giây
kubectl -n mongodb exec mongo-client -- sh -c 'mongosh "$APP_URI" --quiet --eval "db.notes.insertOne({body: \"after failover\"}); db.notes.countDocuments()"'
```
Pod bị xoá mất ~60 giây mới chạy lại (MongoDB được 60 giây để tắt cho sạch), rồi vào lại làm SECONDARY.

**11f. Đổi primary có kế hoạch (stepDown)**
```bash
kubectl -n mongodb exec mongo-client -- sh -c 'mongosh "$ADMIN_URI" --quiet --eval "rs.stepDown(60)"'
#   primary nhường vai, 60 giây không được ứng cử lại; báo lỗi mất kết nối là bình thường (primary cũ đóng kết nối)
kubectl -n mongodb exec mongo-client -- sh -c 'mongosh "$ADMIN_URI" --quiet --eval "rs.status().members.forEach(m => print(m.name, m.stateStr))"'
```

**11g. Mất cả node đang chạy primary.** Không tắt **master** (tắt master = mất cả control plane): nếu primary đang ở
`rke2-master` thì `stepDown` (11f) cho nó sang worker trước.
```bash
kubectl -n mongodb get pod -o wide          # primary ở node nào (theo 11e), ví dụ rke2-worker
ID=$(aws ec2 describe-instances --filters "Name=tag:Name,Values=devops-rke2-worker" "Name=instance-state-name,Values=running" \
  --query "Reservations[0].Instances[0].InstanceId" --output text)
aws ec2 stop-instances --force --instance-ids $ID
kubectl -n mongodb exec mongo-client -- sh -c 'mongosh "$APP_URI" --quiet --eval "db.notes.insertOne({body: \"after node loss\"}); db.notes.countDocuments()"'
kubectl -n mongodb exec mongo-client -- sh -c 'mongosh "$ADMIN_URI" --quiet --eval "rs.status().members.forEach(m => print(m.name, m.stateStr, m.electionDate || \"\"))"'
#   member trên node chết: (not reachable/healthy); electionDate của primary mới ~1-2 giây sau lúc tắt máy
aws ec2 describe-instances --instance-ids $ID --query "Reservations[0].Instances[0].StateTransitionReason" --output text   # giờ tắt
aws ec2 start-instances --instance-ids $ID
kubectl -n mongodb get psmdb mongo -w       # ready, member cũ tự chép bù và làm SECONDARY
```
`kubectl exec` báo `error dialing backend ... :10250, code 502: 502 Bad Gateway` nghĩa là **pod client nằm trên node vừa tắt**.
`exec` đi qua kubelet của node chạy pod, mà kubelet đã chết. Pod đơn lẻ không được dời đi, nên tạo lại nó ở node còn sống
(cũng áp dụng cho `psql-client` ở 10f):
```bash
kubectl -n mongodb delete pod mongo-client --force --grace-period=0   # chỉ với pod KHÔNG giữ dữ liệu
kubectl apply -f mongo-client.yaml && kubectl -n mongodb wait pod/mongo-client --for=condition=Ready --timeout=120s
```
Muốn tránh thì trước khi tắt, xem `kubectl -n mongodb get pod -o wide` và chọn node không có `mongo-client`.

Kết quả khi chạy thử: AWS ghi tắt máy lúc 08:27:31, MongoDB bầu primary mới lúc 08:27:32.
Nhanh hơn Postgres (~90 giây) vì các member tự bầu, không phải chờ Kubernetes đánh dấu node `NotReady`.
Bài này tắt cùng node với một instance Postgres: sau đó kiểm tra `kubectl -n databases get cluster pg` (xem 10h).

**Gỡ**
```bash
kubectl delete -f mongo-client.yaml; helm uninstall mongo -n mongodb
kubectl -n mongodb delete pvc --all         # chart KHÔNG xoá PVC (an toàn dữ liệu), phải xoá tay
helm uninstall psmdb-operator -n mongodb; kubectl delete ns mongodb
kubectl get crd -o name | grep psmdb.percona.com | xargs kubectl delete
```

## 12. So sánh CloudNativePG và Percona: ai tạo pod, ai bầu primary

Hai câu hỏi **riêng biệt**, dễ bị gộp làm một: (A) ai tạo pod, (B) primary chết thì ai quyết định ai lên thay.

| | CNPG (Postgres) | Percona (Mongo) |
|---|---|---|
| (A) Tạo pod | Operator tạo thẳng pod `pg-1..3` + PVC, **không StatefulSet** | Operator → StatefulSet `mongo-rs0` → pod `mongo-rs0-0..2` |
| (B) Bầu primary | **Operator** chọn replica mới nhất, promote, đổi Service `pg-rw` | **Các `mongod` tự bầu** nhau (đa số phiếu, không cần K8s) |
| Operator chết | Không failover được tới khi operator sống lại | Vẫn failover bình thường |
| App tìm primary | Qua Service `pg-rw` | Driver tự hỏi các member (`replicaSet=rs0` trong URI) |
| Xem trạng thái | `kubectl cnpg status pg -n databases` | `rs.status()` trong mongosh |

```bash
kubectl get sts -A                                    # có mongo-rs0, KHÔNG có pg
kubectl -n databases get pod pg-1 -o jsonpath='{.metadata.ownerReferences[0].kind}'; echo        # Cluster
kubectl -n mongodb get pod mongo-rs0-0 -o jsonpath='{.metadata.ownerReferences[0].kind}'; echo   # StatefulSet
```

### (A) Vì sao CNPG không dùng StatefulSet

StatefulSet coi các pod **ngang hàng**, chỉ biết số thứ tự 0, 1, 2, không biết pod nào là primary:

| Việc | StatefulSet | CNPG tự làm |
|---|---|---|
| Cập nhật image/cấu hình | Restart theo số **từ cao xuống thấp**; primary là pod số cao nhất thì bị restart **đầu tiên** | Replica trước, rồi **switchover**, primary cũ sau cùng |
| Bớt 1 instance | Chỉ xoá được pod số lớn nhất | Xoá đúng instance hỏng |
| Dựng lại instance hỏng (10h) | Pod mới gắn lại **PVC cũ đã hỏng** cùng tên → lỗi lặp lại | Xoá pod + PVC đúng instance đó, chép lại từ primary (`kubectl cnpg destroy`) |
| Tăng dung lượng đĩa | `volumeClaimTemplates` không sửa được, phải tạo lại StatefulSet | Sửa `storage.size`, operator mở rộng từng PVC |

Percona gặp vấn đề hàng 1 nhưng giải cách khác: `updateStrategy: SmartUpdate` đặt StatefulSet ở chế độ **`OnDelete`**
(StatefulSet không tự restart pod), rồi **operator tự xoá từng pod**: secondary trước, primary sau cùng
(trước đó bảo primary nhường vai). Vì vậy ở 11 phải xoá tay `mongo-rs0-2` sau khi đổi CPU request.
Tóm lại: CNPG **bỏ** StatefulSet; Percona **giữ** StatefulSet nhưng giành quyền restart về operator.

### (B) Bầu primary: Mongo có sẵn, Postgres thì không

- **MongoDB**: bầu chọn nằm trong chính `mongod`. Các member gửi heartbeat cho nhau mỗi 2 s; primary im lặng ~10 s thì
  các member còn lại bỏ phiếu, bên được **đa số** (2/3) lên primary. Chạy trên 3 VM thường cũng tự failover như vậy.
- **PostgreSQL**: replica chỉ chép WAL từ primary. Primary chết thì replica **đứng chờ mãi**, không tự lên.
  Phải có một thành phần bên ngoài quyết định. Với CNPG, đó là operator + "instance manager" (tiến trình chính trong mỗi pod).

**Patroni** là công cụ phổ biến nhất (Python, của Zalando) thêm khả năng tự bầu cho Postgres ngoài Kubernetes
hoặc trong các operator khác. Mỗi máy chạy Patroni cạnh Postgres; tất cả dùng chung một kho (etcd, Consul, hoặc K8s API)
để giành **"chìa khoá leader" có hạn dùng**:

```
            etcd / Consul / K8s API
            ┌──────────────────────────┐
            │ leader = node1 (TTL 30s) │
            └──────────────────────────┘
               ▲ gia hạn mỗi 10s      ▲ đọc: ai đang giữ?
   node1: Patroni + Postgres     node2, node3: Patroni + Postgres (replica)
          (PRIMARY)
```
1. Giữ chìa khoá = primary, phải gia hạn đều.
2. Primary chết → không ai gia hạn → chìa khoá hết hạn.
3. Các replica tranh chìa khoá, node có dữ liệu **mới nhất** thắng và tự promote.
4. Kho chỉ cho **một** node giữ chìa khoá → không bao giờ có 2 primary cùng lúc (**split-brain**).

| Cách chạy Postgres HA trên K8s | Ai bầu primary |
|---|---|
| Zalando Postgres Operator, Crunchy PGO | Patroni trong mỗi pod (thường kèm StatefulSet) |
| Bitnami `postgresql-ha` | repmgr (tương tự Patroni) + Pgpool |
| **CloudNativePG** (bài này) | Operator + instance manager, dùng Kubernetes API làm nguồn sự thật, **không Patroni** |

Điểm chung của mọi cách: quyết định primary dựa trên **đa số** hoặc **một khoá duy nhất**, để một node bị cô lập
không tự xưng primary. Đó cũng là lý do database HA cần **3** member chứ không phải 2.

## 13. Odoo trên cluster (dùng PostgreSQL `pg` có sẵn)

**Odoo** là phần mềm ERP mã nguồn mở: bán hàng, kho, mua hàng, kế toán, nhân sự, website... mỗi chức năng là một
**module** cài thêm từ giao diện. Về mặt kỹ thuật Odoo là **một web app viết bằng Python**, nhưng khác app tuần 1:

| | App tuần 1 | Odoo |
|---|---|---|
| Frontend | Container riêng (React/Angular + nginx) | **Nằm chung** trong tiến trình Odoo: server Python trả cả HTML/JS lẫn dữ liệu |
| Backend | Mình tự viết | Có sẵn, mình **không viết code**, chỉ cấu hình (`odoo.conf`) và chọn module |
| Database | Mỗi app 1 container DB | **Chỉ PostgreSQL**; Odoo tự tạo bảng khi cài module |
| File đính kèm | Không có | **filestore** trên đĩa (ảnh sản phẩm, PDF...), DB chỉ lưu đường dẫn → cần PVC |

```
trình duyệt ──port-forward──► Service odoo :8069 ──► pod Odoo (image chính thức odoo:20.0)
                                                      ├─ /var/lib/odoo (filestore) → PVC Longhorn (3 bản sao)
                                                      └─ SQL → Service pg-rw → primary của cluster pg
```

**Khi nào app cần PVC?** Ổ đĩa trong container là tạm thời: xoá pod là mất file. Nên **chương trình nào tự ghi file
cần giữ thì cần PVC**. Postgres ghi file dữ liệu → có PVC (`pg-1..3`). Odoo luôn ghi filestore → cần PVC `odoo-data`;
mất filestore thì DB vẫn trỏ tới file nhưng file không còn → ảnh vỡ, PDF lỗi. App cất **mọi thứ** vào DB (như
Fineract ở mục 14, gọi là *stateless*) thì không cần PVC riêng, nhưng DB của nó vẫn cần. Longhorn **không phải
database**, nó là ổ đĩa ảo cấp PVC và chép sang nhiều node.

Việc của DevOps ở đây giống deploy bất kỳ web app có sẵn nào: chọn image, cấu hình, cấp DB + volume + Secret,
khởi tạo lần đầu, cho truy cập, và kiểm tra nó sống sót khi pod/node/DB gặp sự cố.

Kế hoạch: 13a kiểm tra cluster · 13b user + database `odoo` trong cluster `pg` · 13c tự viết Helm chart ·
13d cài, khởi tạo DB, dùng thử · 13e thử HA · 13f (tuỳ chọn) chạy 2 replica.

### 13a. Kiểm tra cluster trước khi thêm app

Sau khi bật lại 3 node (`aws ec2 start-instances`), xác nhận mọi thứ đã lên và còn đủ tài nguyên cho Odoo.

```bash
kubectl get nodes                                        # 3 node Ready
kubectl get pods -A | grep -vE 'Running|Completed'       # chỉ còn dòng tiêu đề = không pod nào lỗi
kubectl get cluster -n databases                         # pg: "Cluster in healthy state", 3/3
kubectl get psmdb -n mongodb                             # mongo: ready
kubectl -n longhorn-system get volumes.longhorn.io       # mọi volume attached + healthy
```

**Còn bao nhiêu chỗ?** Nhớ lại bài học ở mục 11: scheduler xếp pod theo **request**, không theo mức dùng thật.
```bash
kubectl describe nodes | grep -E '^Name:|^  cpu  |^  memory  '   # cột 1 = tổng request, cột 2 = tổng limit
kubectl top nodes                                                 # mức dùng THẬT (metrics-server)
```
Kết quả khi chạy thử (mỗi node allocatable 2 CPU, ~7.6 Gi RAM):

| Node | CPU request | RAM request | CPU dùng thật | Còn trống (request) |
|---|---|---|---|---|
| rke2-master | 1865m (93%) | 3.3 Gi | 269m | ~135m CPU → **không đặt Odoo ở đây** |
| rke2-worker | 1000m (50%) | 1.3 Gi | 142m | ~1 CPU, ~6 Gi |
| rke2-worker-2 | 1000m (50%) | 1.3 Gi | 123m | ~1 CPU, ~6 Gi |

Odoo sẽ xin khoảng **250m CPU / 1 Gi RAM** (limit 1 CPU / 2 Gi): vừa với mỗi worker, còn chỗ cho Fineract sau này.

```bash
kubectl get sc             # longhorn (default, 3 bản sao) → dùng cho filestore Odoo
                           # longhorn-db (1 bản sao) → chỉ cho database tự nhân bản, KHÔNG dùng cho filestore
kubectl get ingressclass   # traefik có sẵn trong RKE2 (dùng sau nếu cần Ingress)
```
Vì sao filestore dùng `longhorn` 3 bản sao: Odoo chỉ có **một** bản filestore. Nếu mất volume thì mất file đính kèm,
không có member nào khác giữ bản sao như Postgres/Mongo.

### 13b. User + database `odoo` trong cluster `pg`

Nhiều app **dùng chung một cluster Postgres** (đỡ tốn 3 pod + 3 volume cho mỗi app), nhưng mỗi app có **user và database
riêng**: Odoo không đọc được dữ liệu của Fineract và ngược lại. Không vào `psql` gõ `CREATE USER` bằng tay: khai báo trong
[`postgres/cluster-values.yaml`](postgres/cluster-values.yaml) để operator tạo và **giữ đúng như khai báo** (giống mọi thứ khác
trong Kubernetes):

| Khai báo trong values | Chart tạo ra | Operator làm |
|---|---|---|
| `cluster.roles: [odoo]` | Khối `spec.managed.roles` trong object `Cluster` `pg` | `CREATE ROLE odoo LOGIN ...`, đặt mật khẩu lấy từ Secret `odoo-db` |
| `databases: [odoo]` | Object riêng `kind: Database`, tên `pg-odoo` | `CREATE DATABASE odoo OWNER odoo` trên primary |

Vài lựa chọn trong file (xem comment từng dòng):
- `createdb: false`: Odoo chỉ được dùng database đã cấp, không tự tạo database khác (ở 13c sẽ tắt luôn trang quản lý DB của Odoo).
- `connectionLimit: 40`: cluster chỉ có `max_connections` 100 cho mọi app. Odoo mặc định mở tới 64 kết nối mỗi tiến trình,
  nên giới hạn ở phía DB để một app không chiếm hết.
- `databaseReclaimPolicy: retain`: xoá khai báo (hoặc `helm uninstall`) thì object `Database` mất nhưng **dữ liệu vẫn còn**.

**1. Namespace + Secret mật khẩu.** Secret không đọc được từ namespace khác, nên tạo **cùng một mật khẩu** ở 2 nơi:
`databases` (cho operator đặt mật khẩu) và `odoo` (cho Odoo đăng nhập). Mật khẩu chỉ nằm trong biến shell, không in ra.
```bash
kubectl create namespace odoo
PW=$(openssl rand -hex 16)
for NS in databases odoo; do
  kubectl -n $NS create secret generic odoo-db --type=kubernetes.io/basic-auth \
    --from-literal=username=odoo --from-literal=password="$PW"
done
unset PW                                                   # xoá biến khỏi shell
kubectl -n databases label secret odoo-db cnpg.io/reload=true   # đổi mật khẩu trong Secret sau này → operator tự cập nhật
kubectl get secret odoo-db -n databases; kubectl get secret odoo-db -n odoo   # chỉ xem tên + số key, không xem nội dung
```
- `--type=kubernetes.io/basic-auth`: loại Secret chuẩn cho cặp `username` + `password`; CNPG yêu cầu đúng 2 key này.
- `for NS in databases odoo; do ... done`: vòng lặp shell, chạy lệnh 2 lần với `$NS` lần lượt là `databases`, `odoo`.

**2. Xem trước thay đổi, rồi upgrade.** `helm upgrade` trên cluster database đang chạy thì nên biết trước nó sẽ đổi gì:
```bash
cd ~/devops-tma/task_week2/postgres
helm get manifest pg -n databases > /tmp/pg-old.yaml                 # YAML đang chạy
helm template pg cnpg/cluster --version 0.9.0 -n databases -f cluster-values.yaml > /tmp/pg-new.yaml   # YAML sắp gửi
diff /tmp/pg-old.yaml /tmp/pg-new.yaml                               # dòng ">" = thêm mới
```
Phải chỉ thấy: khối `managed: roles:` trong `Cluster` và một object `kind: Database` (`pg-odoo`). Ngoài ra có thể thấy job
`pg-ping-test` (đó là `helm test`, không được cài). **Không có gì đổi ở pod/storage → không instance nào restart.**
```bash
helm upgrade pg cnpg/cluster --version 0.9.0 -n databases -f cluster-values.yaml
helm history pg -n databases          # revision 2 = lần upgrade này (helm rollback pg 1 để quay lại)
```

**3. Kiểm tra.**
```bash
kubectl -n databases get database                      # pg-odoo  CLUSTER pg  APPLIED true
kubectl cnpg status pg -n databases | grep -i -A4 role   # phần trạng thái các role do operator quản lý
kubectl cnpg psql pg -n databases -- -c '\du odoo'     # role odoo: thuộc tính (connection limit 40)
kubectl cnpg psql pg -n databases -- -c '\l odoo'      # database odoo, owner odoo, UTF8
```
`kubectl cnpg psql` mở `psql` **trên pod primary** bằng user `postgres` qua socket nội bộ (không cần mật khẩu, chỉ ai có
quyền `kubectl exec` mới dùng được). Phần sau `--` là tham số chuyển thẳng cho `psql`.

**4. Đăng nhập thử như Odoo sẽ làm**: từ namespace `odoo`, qua DNS đầy đủ của Service, bằng mật khẩu trong Secret:
```bash
kubectl -n odoo run pgcheck --rm -i --restart=Never --image=ghcr.io/cloudnative-pg/postgresql:17 \
  --env=PGPASSWORD="$(kubectl -n odoo get secret odoo-db -o jsonpath='{.data.password}' | base64 -d)" \
  -- psql -h pg-rw.databases.svc.cluster.local -U odoo -d odoo -c 'select current_user, current_database(), pg_is_in_recovery()'
#  current_user | current_database | pg_is_in_recovery
#  odoo         | odoo             | f         ← f = đang nói chuyện với primary
```
- `kubectl run ... --rm -i --restart=Never`: tạo một pod tạm, chạy lệnh, in kết quả, xong thì **tự xoá** pod.
- `$(kubectl get secret ... | base64 -d)`: Secret lưu dạng base64, giải mã rồi đưa thẳng vào biến môi trường của pod,
  không hiện ra màn hình.
- `pg-rw.databases.svc.cluster.local`: `<service>.<namespace>.svc.cluster.local`. Khác namespace thì **phải** ghi
  `.databases`, chỉ `pg-rw` sẽ không tìm thấy.
- Thử `-d app -c 'select * from notes'` (bảng của mục 10): `permission denied for table notes`. Lưu ý: Postgres mặc định
  cho mọi user quyền **kết nối** vào mọi database (quyền `CONNECT` của `PUBLIC`), chỉ là không đọc được bảng của người khác.
  Muốn chặn hẳn: `REVOKE CONNECT ON DATABASE app FROM PUBLIC;` (làm sau, khi có nhiều app).

**Gỡ** (khi không dùng Odoo nữa): đặt `ensure: absent` cho database rồi cho role, `helm upgrade`, sau đó mới xoá 2 khối khai báo;
`kubectl -n databases delete secret odoo-db; kubectl -n odoo delete secret odoo-db`.

> **Sự cố khi bật lại cluster (15/12).** Master được bật trước, 2 worker vẫn tắt suốt 2 giờ. Volume `longhorn-db` chỉ có
> **1 bản sao**, nằm trên worker đang tắt → Longhorn đánh dấu `faulted`, pod database kẹt `Init:0/1`
> (`AttachVolume.Attach failed ... volume is faulted`). Bật worker lên thì Longhorn **tự cứu** (auto-salvage) bản sao,
> volume về `healthy`, pod chạy lại trên đúng node giữ dữ liệu; vài phút sau pg 3/3, mongo ready. Đây là cái giá của
> 1 bản sao. **Bật/tắt cả 3 node cùng lúc.** Pod đơn lẻ không có controller (`psql-client`, `mongo-client`) bị xoá
> theo node và không tự tạo lại → `kubectl apply` lại khi cần.

### 13c. Tự viết Helm chart cho Odoo

Odoo không có chart chính thức (chart Bitnami đã ngừng cập nhật image miễn phí). Mục 10-11 mình chỉ **dùng** chart
của người khác; ở đây mình **viết** chart: một thư mục có cấu trúc cố định mà Helm hiểu.

```
odoo/chart/
├── Chart.yaml             tên chart, version chart (0.1.0), version app (20.0)
├── values.yaml            giá trị mặc định: image, DB, tài nguyên, probe... (đọc file này trước)
└── templates/             mỗi file = 1 object Kubernetes, có chỗ trống {{ .Values... }}
    ├── _helpers.tpl       đoạn mẫu dùng chung: tên, labels, biến PG* (file bắt đầu "_" không tạo object)
    ├── configmap.yaml     odoo.conf (KHÔNG có mật khẩu)
    ├── pvc.yaml           volume filestore 5Gi, StorageClass longhorn
    ├── deployment.yaml    pod Odoo: 2 init container + container chính, probes, securityContext, affinity
    ├── service.yaml       ClusterIP :8069
    └── NOTES.txt          lời nhắn Helm in ra sau khi cài
```

**Cú pháp template cần biết** (Go template):

| Viết | Nghĩa |
|---|---|
| `{{ .Values.image.tag }}` | Lấy giá trị từ `values.yaml` (hoặc `-f` / `--set` lúc cài) |
| `{{ .Release.Name }}`, `{{ .Release.Namespace }}` | Tên release và namespace trong lệnh `helm install odoo ... -n odoo` |
| `{{ .Chart.AppVersion }}` | Lấy từ `Chart.yaml` |
| `{{ include "odoo.labels" . \| nindent 4 }}` | Chèn đoạn mẫu trong `_helpers.tpl`, thụt vào 4 dấu cách (YAML nhạy thụt lề) |
| `{{- ... }}` | Dấu `-` xoá khoảng trắng/xuống dòng bên trái, để YAML không bị dòng trống |
| `{{ if .Values.avoidControlPlane }} ... {{ end }}` | Chỉ sinh đoạn này khi giá trị là true |
| `{{ ternary "True" "False" .Values.config.listDb }}` | Đổi `true/false` của YAML thành `True/False` mà Odoo hiểu |
| `{{ toYaml .Values.resources \| nindent 12 }}` | Chép nguyên một khối từ values sang |

**Thiết kế (mỗi lựa chọn có comment trong file):**

```
pod odoo (chỉ trên worker)
 ├─ init 1 "config":  ConfigMap odoo.conf + admin_passwd (Secret odoo-admin) → emptyDir /etc/odoo/odoo.conf
 ├─ init 2 "init-db": DB trống? → odoo -i base --stop-after-init   |   đã có bảng → bỏ qua
 └─ odoo:             /entrypoint.sh → chờ Postgres → odoo :8069  (probes /web/health)
       env PGHOST=pg-rw.databases..., PGUSER/PGPASSWORD ← Secret odoo-db (13b)
       /var/lib/odoo ← PVC odoo-data (longhorn, 3 bản sao)
```

- **Mật khẩu không nằm trong chart.** DB: biến `PGUSER`/`PGPASSWORD` lấy từ Secret `odoo-db` (Odoo 20 tự đọc biến `PG*`).
  Master password (`admin_passwd`) Odoo chỉ đọc từ file cấu hình, nên init container `config` ghép nó vào `odoo.conf`
  trong một `emptyDir` (thư mục tạm, mất khi pod mất). ConfigMap chỉ giữ phần không bí mật.
- **`list_db = False`, `dbfilter = ^odoo$`**: tắt trang `/web/database` (trang đó xoá/tải về được cả database),
  chỉ phục vụ database `odoo`.
- **`http_interface = 0.0.0.0`**: Odoo 20 mặc định chỉ nghe `127.0.0.1`, Service và probe sẽ không gọi vào được.
- **Khởi tạo DB bằng init container, không dùng Job.** Lần cài `base` đầu tiên ghi cả vào filestore. Volume là
  `ReadWriteOnce` (gắn vào 1 node một lúc): Job là pod khác, có thể rơi vào node khác và không gắn được volume.
  Init container chạy **trong cùng pod**, trước Odoo; lần sau thấy bảng `ir_module_module` đã có thì bỏ qua.
- **`strategy: Recreate`**: mặc định `RollingUpdate` tạo pod mới trước rồi mới xoá pod cũ; với volume RWO pod mới
  có thể chờ volume mãi. `Recreate` xoá pod cũ trước (Odoo gián đoạn vài chục giây khi upgrade).
- **Probes** trên `/web/health` (Odoo trả `{"status": "pass"}`, không chạm DB):
  `startupProbe` cho tối đa 5 phút để khởi động; sau đó `readinessProbe` (lỗi → rút khỏi Service, không restart) và
  `livenessProbe` (lỗi 3 lần → restart container). Probe không hỏi DB, nên Postgres đổi primary không làm Odoo bị restart.
- **`securityContext`**: chạy user `odoo` (uid 100, gid 101, xem bằng `id` trong image), `fsGroup: 101` để user đó ghi
  được vào volume.
- **`nodeAffinity` `DoesNotExist` `node-role.kubernetes.io/control-plane`**: chỉ đặt lên worker (master gần hết CPU request,
  và giữ etcd duy nhất).
- **`checksum/config`**: hash của ConfigMap gắn vào pod. Sửa `odoo.conf` → hash đổi → `helm upgrade` tạo pod mới
  (nếu không, pod cũ vẫn chạy cấu hình cũ).
- **`helm.sh/resource-policy: keep`** trên PVC: `helm uninstall` không xoá file đính kèm.
- Chưa có PodDisruptionBudget/topologySpreadConstraints: chỉ 1 pod nên chưa có gì để chia (13f).

**Kiểm tra chart trước khi cài** (không thay đổi gì trên cluster):
```bash
cd ~/devops-tma/task_week2/odoo
helm lint chart                                     # lỗi cú pháp/cấu trúc chart ("icon is recommended" = chỉ gợi ý)
helm template odoo chart -n odoo | less             # YAML sẽ được tạo; tìm chỗ {{ }} đã được điền
helm template odoo chart -n odoo | kubectl apply --dry-run=server -n odoo -f -
#   API server kiểm tra từng object như thật (đúng schema, đúng kiểu) nhưng không lưu: "created (server dry run)"
helm template odoo chart -n odoo --set config.workers=2 | grep workers   # thử ghi đè 1 giá trị
```

### 13d. Cài Odoo, khởi tạo database, dùng thử

**1. Secret master password** (`admin_passwd`, dùng cho các thao tác quản trị database của Odoo; trang đó đã bị tắt
nhưng vẫn đặt mật khẩu mạnh thay vì mặc định `admin`):
```bash
kubectl -n odoo create secret generic odoo-admin --from-literal=password="$(openssl rand -hex 16)"
kubectl -n odoo get secret        # odoo-admin (1 key), odoo-db (2 key, từ 13b)
```

**2. Cài chart** (chart nằm trong thư mục, không cần `helm repo add`):
```bash
cd ~/devops-tma/task_week2/odoo
helm install odoo ./chart -n odoo     # "odoo" = tên release; ./chart = đường dẫn chart thay cho repo/chart
helm list -n odoo                     # CHART odoo-0.1.0, APP VERSION 20.0
```
Helm in nội dung `NOTES.txt` sau khi cài. Theo dõi pod đi qua từng giai đoạn:
```bash
kubectl -n odoo get pods -o wide -w
#  Init:0/2  → init "config" đang chạy (vài giây; lần đầu node phải kéo image ~ 600 MB)
#  Init:1/2  → init "init-db" đang cài module base (1-3 phút)
#  PodInitializing → Running 0/1 (startupProbe chờ Odoo lên) → Running 1/1
kubectl -n odoo logs deploy/odoo -c init-db -f   # log cài base: "loading 1 modules...", "Modules loaded."
kubectl -n odoo logs deploy/odoo -c odoo -f      # log Odoo: "HTTP service (werkzeug) running on 0.0.0.0:8069"
```
- `-c <tên container>`: pod có nhiều container (2 init + 1 chính) → phải chọn container muốn xem log.
- Pod chạy trên `rke2-worker` hoặc `rke2-worker-2`, không bao giờ trên master (nodeAffinity).

Nếu kẹt: `kubectl -n odoo describe pod -l app.kubernetes.io/name=odoo | sed -n '/Events:/,$p'`
(`-l` = chọn pod theo label, không cần gõ tên pod có đuôi ngẫu nhiên).

**3. Mở giao diện web.** Service là ClusterIP (chỉ trong cluster), nên mở đường hầm từ bastion:
```bash
kubectl -n odoo port-forward svc/odoo 18069:8069
#  bastion:18069 → Service odoo:8069 → pod. Giữ terminal này mở; Ctrl+C để đóng.
```
IDE tự chuyển tiếp cổng 18069 về laptop (tab PORTS) → mở `http://localhost:18069`.
Cổng 18069 thay vì 8069 để không trùng dịch vụ trên laptop (giống quy ước tuần 1).

- Đăng nhập `admin` / `admin` (tài khoản do module base tạo) → **đổi mật khẩu ngay**:
  ảnh đại diện góc phải → *My Preferences* (hoặc *My Profile*) → *Security* → *Change Password*.
- Lần mở đầu tiên chậm vài giây: Odoo biên dịch CSS/JS (assets) rồi lưu vào database + filestore.

**4. Cài module và nhập dữ liệu** (mỗi module = thêm bảng vào database + file vào filestore):
- *Apps* → **Sales** → *Activate*; rồi **Inventory** → *Activate* (mỗi cái 30-90 giây).
- *Sales* → *Products* → *New*: tạo 1-2 sản phẩm, **gắn ảnh** (ảnh nằm trong filestore trên PVC).
- *Sales* → *New*: tạo báo giá (quotation) cho một khách hàng mới, *Confirm*; *Print* → tạo PDF.

**5. Nhìn từ phía cluster**: dữ liệu nằm ở đâu.
```bash
# Database (13b): module đã cài, số bảng, số kết nối của Odoo (giới hạn: db_maxconn 16, role 40)
kubectl cnpg psql pg -n databases -- -d odoo -c "select name from ir_module_module where state='installed' and application"
kubectl cnpg psql pg -n databases -- -d odoo -c "select count(*) as tables from pg_tables where schemaname='public'"
kubectl cnpg psql pg -n databases -- -c "select count(*) from pg_stat_activity where usename='odoo'"

# Filestore trên PVC: ảnh, PDF, assets (thư mục con theo tên database)
kubectl -n odoo exec deploy/odoo -c odoo -- du -sh /var/lib/odoo/filestore/odoo
kubectl -n odoo get pvc odoo-data                  # Bound, 5Gi, longhorn
kubectl -n longhorn-system get volumes.longhorn.io -o custom-columns=PVC:.status.kubernetesStatus.pvcName,NODE:.status.currentNodeID,ROBUST:.status.robustness | grep odoo
#   gắn vào node đang chạy pod; healthy = đủ 3 bản sao

# Release Helm
helm status odoo -n odoo
helm get values odoo -n odoo --all | less       # mọi giá trị đang dùng (values.yaml của chart)
```
- `select ... where application`: chỉ liệt kê module dạng "app" (Sales, Inventory...), không liệt kê ~100 module phụ.
- `kubectl exec deploy/odoo`: vào pod của Deployment `odoo` mà không cần tên pod.

**Gỡ** (giữ lại database và filestore để cài lại không mất dữ liệu):
```bash
helm uninstall odoo -n odoo                        # PVC odoo-data còn lại (resource-policy: keep)
# xoá hẳn: kubectl -n odoo delete pvc odoo-data; xoá database/role xem cuối 13b
```

### 13e. Thử HA: Odoo sống sót qua sự cố thế nào

Ba bài, từ nhẹ đến nặng. Mỗi bài: ghi lại **thời gian gián đoạn**, **dữ liệu còn không** (sản phẩm + ảnh ở 13d),
**pod có bị restart không**.

**0. Chuẩn bị**

Chart lên **0.2.0**: thêm `tolerations` với `nodeDownTolerationSeconds` (mặc định 300 = giống hệt Kubernetes tự thêm),
để bài 4 chỉnh được thời gian pod chờ trên node chết.
```bash
cd ~/devops-tma/task_week2/odoo
helm upgrade odoo ./chart -n odoo --dry-run | grep -A3 tolerations   # xem trước
helm upgrade odoo ./chart -n odoo
kubectl -n odoo get pods -w          # pod cũ Terminating HẾT rồi pod mới mới tạo = strategy Recreate (13c)
helm history odoo -n odoo            # revision 2, chart odoo-0.2.0
```
Pod bị tạo lại vì **pod template** của Deployment đổi (thêm `tolerations`). Upgrade chart nào đổi template cũng vậy.

**Pod theo dõi** (đặt trên master, vì master không bao giờ bị tắt trong các bài này): cứ 2 giây gọi Odoo qua Service
từ bên trong cluster và in mã HTTP.
```bash
kubectl apply -f watcher.yaml        # file odoo/watcher.yaml (đang đứng trong thư mục odoo/)
kubectl -n odoo get pod watcher      # Running
kubectl -n odoo logs -f watcher      # để chạy ở 1 terminal riêng suốt 13e
```

| Mã | Nghĩa |
|---|---|
| `health+db=200 login=200` | Odoo sống, kết nối được Postgres, trang đăng nhập (đọc DB `odoo`) hiện bình thường |
| `000` | Không ai trả lời: không có pod nào **Ready** sau Service (pod chết, đang khởi động) |
| `500` | Odoo sống nhưng lỗi khi nói chuyện với database |

- `nodeName: rke2-master` trong [`watcher.yaml`](odoo/watcher.yaml): đặt thẳng pod lên node đó (bỏ qua scheduler).
  Viết thành file thay vì `kubectl run` nhiều dòng: dán lệnh nhiều dòng vào terminal dễ hỏng dấu nháy.
- `?db_server_status=1`: tham số của `/web/health` (Odoo 20) bắt Odoo thử kết nối Postgres; probe của chart thì **không** dùng
  tham số này (xem bài 2).
- Vì sao không dùng port-forward để đo: `port-forward svc/odoo` thật ra nối vào **một pod cụ thể**. Pod đó chết là
  đường hầm đứt (`lost connection to pod`), phải chạy lại lệnh. Sau mỗi bài, chạy lại port-forward để xem web.

**Bài 1. Xoá pod Odoo**
```bash
kubectl -n odoo delete pod -l app.kubernetes.io/name=odoo
kubectl -n odoo get pods -o wide -w
kubectl -n odoo logs deploy/odoo -c init-db          # "database odoo already initialized, skipping"
```
ReplicaSet thấy thiếu pod → tạo pod mới (có thể sang worker kia; Longhorn gắn volume theo). Watcher: `000` khoảng
30-60 giây (init + startupProbe) rồi `200`. Web: sản phẩm, ảnh, báo giá còn đủ.

**Bài 2. Đổi primary Postgres trong lúc Odoo đang chạy**
```bash
kubectl get cluster pg -n databases                  # cột PRIMARY
kubectl get pods -n databases -o wide                # chọn một instance KHÁC primary
kubectl cnpg promote pg pg-1 -n databases            # thay pg-1 bằng instance đã chọn
kubectl -n odoo get pods                             # RESTARTS vẫn 0
```
Service `pg-rw` chuyển sang primary mới; kết nối cũ của Odoo tới primary cũ bị cắt. Mong đợi: watcher vài lần `500`
(Odoo vứt kết nối hỏng, mở kết nối mới) rồi `200`, **Odoo không bị restart**.
Đây là lý do probe không kiểm tra DB: restart Odoo không sửa được lỗi của Postgres; nếu liveness hỏi DB, mỗi lần
Postgres đổi primary Kubernetes sẽ restart Odoo vô ích (và nếu nhiều app cùng làm vậy, cả hệ thống khởi động lại dây chuyền).

**Bài 3. Tắt node đang chạy Odoo**
```bash
NODE=$(kubectl -n odoo get pod -l app.kubernetes.io/name=odoo -o jsonpath='{.items[0].spec.nodeName}'); echo $NODE
kubectl get pods -n databases -o wide | grep $NODE   # có instance Postgres nào (primary?) trên node này không
ID=$(aws ec2 describe-instances --filters "Name=tag:Name,Values=devops-$NODE" "Name=instance-state-name,Values=running" \
  --query "Reservations[0].Instances[0].InstanceId" --output text)
aws ec2 stop-instances --force --instance-ids $ID; date
watch -n 5 'kubectl get nodes; kubectl -n odoo get pods -o wide; kubectl get cluster -n databases'
```
- `-o jsonpath='{.items[0].spec.nodeName}'`: lấy đúng một trường (node của pod) thay vì cả bảng.
- Tên EC2 = `devops-` + tên node (đặt trong Terraform), nên lọc theo tag `Name`.

Diễn biến mong đợi (ghi lại giờ thật):

| Khoảng | Chuyện gì xảy ra |
|---|---|
| 0 s | Watcher `000`. Nếu primary Postgres cũng ở node này: CNPG failover sang instance khác (~1-2 phút, mục 10f) |
| ~40-60 s | Node `NotReady`; pod Odoo vẫn ghi `Running` (Kubernetes chưa biết chắc node chết hay chỉ mất mạng) |
| +300 s | Hết `tolerationSeconds` → pod bị đuổi (`Terminating`); Longhorn xoá hẳn pod kẹt (`nodeDownPodDeletionPolicy`, mục 6) → tháo volume |
| +1-2 phút | Pod mới trên **worker còn lại** (master bị loại bởi nodeAffinity), gắn volume (bản sao còn lại), init bỏ qua → `200` |

Tổng cộng khoảng **6-8 phút** gián đoạn, gần hết là thời gian **chờ**: đây là giá của một pod + volume RWO.
Volume Odoo `degraded` (mất 1 trong 3 bản sao) nhưng vẫn dùng được.
```bash
aws ec2 start-instances --instance-ids $ID
kubectl get cluster pg -n databases                  # về 3/3; nếu instance kẹt lỗi xem 10h
kubectl -n longhorn-system get volumes.longhorn.io -o custom-columns=PVC:.status.kubernetesStatus.pvcName,ROBUST:.status.robustness | grep odoo
#   degraded → healthy sau khi Longhorn chép bù bản sao
```

**Bài 4. Rút ngắn thời gian chờ** (làm lại bài 3 với 30 giây):
```bash
helm upgrade odoo ./chart -n odoo --set nodeDownTolerationSeconds=30
kubectl -n odoo get pod -l app.kubernetes.io/name=odoo -o jsonpath='{.items[0].spec.tolerations}'; echo
```
Lặp lại bài 3 → gián đoạn còn khoảng **2-3 phút**. Đánh đổi: thời gian ngắn thì node chỉ chập chờn mạng 30 giây cũng
làm pod bị chuyển đi (tháo/gắn volume, Odoo khởi động lại). `--set` chỉ áp dụng cho lần upgrade đó: lần sau
`helm upgrade` không có `--set` sẽ quay về 300 (muốn giữ thì sửa `values.yaml`).

**Dọn**
```bash
kubectl -n odoo delete -f watcher.yaml
```

**Ghi kết quả** (điền khi chạy):

| Bài | Gián đoạn (watcher) | Dữ liệu còn | Odoo restart |
|---|---|---|---|
| 1. Xoá pod | **34 s** `000` (04:21:04 → 04:21:38) | Có | Pod mới (đúng ý đồ) |
| 2. Switchover Postgres | **~7 s**: `health+db=500`, `login=302/303` (04:35:06 → 04:35:13) | Có | **Không** (RESTARTS 0) |
| 3. Tắt node (300 s) | **7 phút 7 giây** `000` (04:40:30 → 04:47:37) | Có (volume `degraded`, 2/3 bản sao) | Pod mới trên worker còn lại |
| 4. Tắt node (30 s) | chưa làm | | |

Nhận xét: bài 2 cho thấy probe không hỏi DB là đúng: Postgres đổi primary chỉ làm vài request lỗi trong ~7 s, Odoo tự
mở kết nối mới, không bị restart. Bài 3: 7 phút gần hết là **chờ** (300 s toleration + tháo/gắn volume), đúng giới hạn
của 1 pod + volume RWO; muốn nhanh hơn phải giảm toleration (bài 4) hoặc chạy 2 pod (13f).

## 14. Fineract trên cluster (dùng chung PostgreSQL `pg`)

**Apache Fineract** là phần mềm **lõi ngân hàng** (core banking) mã nguồn mở, dành cho tài chính vi mô, quỹ tín dụng,
ngân hàng nhỏ: quản lý khách hàng, khoản vay, sổ tiết kiệm, kế toán. Fineract viết bằng **Java (Spring Boot)**. Bản thân
nó **chỉ là API** (REST/JSON), không có giao diện. Giao diện là một app riêng: **Mifos X web-app** (Angular, chạy trên nginx).

So với Odoo (mục 13):

| | Odoo | Fineract |
|---|---|---|
| Ngôn ngữ | Python | Java (Spring Boot), RAM khởi điểm lớn hơn (JVM) |
| Giao diện | Nằm chung trong tiến trình Odoo | **Pod riêng** (web-app); trình duyệt tải web-app rồi **tự gọi API** Fineract |
| Database | 1 database `odoo` | **2 database**: `fineract_tenants` + `fineract_default` (xem "tenant" bên dưới) |
| Tạo bảng | Mình chạy `odoo -i base` (init container) | **Tự chạy Liquibase** mỗi lần khởi động: thấy bảng nào thiếu thì tạo, lần đầu mất vài phút |
| File trên đĩa | Filestore luôn có → cần PVC | Không ghi file cần giữ (trừ khi dùng tính năng upload tài liệu) → **không cần PVC** |
| Cổng | 8069 (HTTP) | 8443 HTTPS mặc định; mình **tắt SSL** → 8080 HTTP |

**Tenant là gì?** Fineract được thiết kế để **một server phục vụ nhiều tổ chức** (mỗi tổ chức = 1 *tenant*), dữ liệu
mỗi tổ chức nằm ở database riêng:

```
fineract_tenants   = "danh bạ": bảng tenants + tenant_server_connections
                     (tenant "default" → host pg-rw, database fineract_default, user fineract)
fineract_default   = dữ liệu thật của tenant "default": khách hàng, khoản vay, kế toán...
```
Mỗi request API gửi kèm header `Fineract-Platform-TenantId: default` để Fineract biết dùng database nào. Lab chỉ dùng
1 tenant `default`.

```
trình duyệt ─port-forward 18080─► Service fineract-web :80 ──► pod web-app (nginx, file HTML/JS Angular)
     │
     └─port-forward 18443─► Service fineract :8080 ──► pod fineract (Java)
                                                        └─ JDBC → Service pg-rw → fineract_tenants, fineract_default
```
Trình duyệt gọi API **trực tiếp** (không đi qua pod web-app), nên cần 2 port-forward và Fineract phải cho phép
CORS (trang ở cổng 18080 gọi API ở cổng 18443).

Vài khái niệm nghiệp vụ sẽ gặp ở 14d (đủ để thao tác, không đi sâu): **Office** (chi nhánh, có sẵn "Head Office") →
**Client** (khách hàng, thuộc 1 office) → **Loan product** (mẫu khoản vay: lãi suất, kỳ hạn) → **Loan** (khoản vay cụ
thể của 1 client: tạo → duyệt → giải ngân → trả nợ).

Kế hoạch: 14a kiểm tra cluster, chọn version · 14b user + 2 database trong `pg` · 14c tự viết Helm chart (theo khuôn
chart Odoo) · 14d cài, chờ Liquibase, dùng thử · 14e thử HA.

### 14a. Kiểm tra cluster, chọn version

**1. Cluster khỏe chưa** (sau khi bật lại worker-2 ở 13e bài 3). Dùng lại các lệnh ở 13a:
```bash
kubectl get nodes                                        # 3 node Ready
kubectl get pods -A | grep -vE 'Running|Completed'       # chỉ còn dòng tiêu đề
kubectl get cluster pg -n databases                      # 3/3, "Cluster in healthy state"
kubectl -n longhorn-system get volumes.longhorn.io       # mọi volume healthy (pg-3, mongo-rs0-0 đã tự lành)
```

**2. Còn bao nhiêu chỗ** (request, vì scheduler xếp theo request):
```bash
kubectl describe nodes | grep -E '^Name:|^  cpu  |^  memory  '
kubectl top nodes
kubectl get pods -A -o wide | grep -E 'odoo|pg-|mongo-rs0'   # pod nặng nằm ở node nào
```
Kết quả khi chạy thử (16/12, đã có Odoo):

| Node | CPU request | RAM request | Còn trống (request) |
|---|---|---|---|
| rke2-master | 1965m (98%) | 3.5 Gi | gần 0 → không đặt Fineract (chart cũng cấm như Odoo) |
| rke2-worker | 1240m (62%) | 2.3 Gi | ~760m CPU, ~5 Gi (Odoo đang ở đây) |
| rke2-worker-2 | 890m (44%) | 1.1 Gi | ~1.1 CPU, ~6 Gi |

**Ngân sách cho Fineract** (dựa trên ví dụ Kubernetes chính thức của Fineract: 200m/1Gi request, 1 CPU/2Gi limit):

| Pod | Request | Limit | Ghi chú |
|---|---|---|---|
| fineract | 500m CPU / 1.5 Gi | 1 CPU / 2 Gi | JVM `-Xmx1G` (heap) + phần ngoài heap ~0.5 Gi. CPU request cao hơn ví dụ vì Liquibase lần đầu nặng |
| web-app | 50m / 64 Mi | 200m / 128 Mi | nginx chỉ trả file tĩnh |

Vừa trên cả 2 worker. Nếu sau này cần thêm chỗ cho app thứ 3 thì có thể giảm request (sau khi đo mức dùng thật bằng
`kubectl top pod`).

**3. Ngân sách kết nối Postgres.** Cluster `pg` có `max_connections: 100`. Mỗi app một role với `connectionLimit` riêng
để không app nào chiếm hết:
```bash
kubectl -n databases exec pg-1 -c postgres -- psql -tAc \
  "select usename, count(*) from pg_stat_activity where usename is not null group by 1"
# lúc chạy thử: postgres 2, odoo 2, streaming_replica 2
```
Fineract có **2 pool kết nối** (Hikari): 1 cho `fineract_tenants`, 1 cho `fineract_default`. Mình sẽ đặt mỗi pool
tối đa 10 → role `fineract` giới hạn `connectionLimit: 30` (dư cho lúc pod cũ chưa tắt hẳn). Tổng: odoo 40 + fineract
30 + superuser/replication ~10 = 80 < 100, còn ~20 cho app thứ 3 (hoặc tăng `max_connections` khi cần).

**4. Chọn version** (ghim tag cố định, không dùng `latest`, giống Odoo):

| Thành phần | Image | Lý do |
|---|---|---|
| Fineract | `apache/fineract:1.16.1` | Bản phát hành mới nhất (10/2026) trên Docker Hub |
| web-app | `openmf/web-app:<tag cụ thể>` | web-app không ra tag theo từng bản Fineract (chỉ có `1.14` và `dev-<commit>`). Ở 14c chọn 1 tag `dev-<commit>` gần ngày phát hành 1.16.1 và thử đăng nhập; nếu lỗi thì lùi cả cặp về Fineract `1.14.0` + web-app `1.14` |

Xem tag có sẵn trên Docker Hub (không cần đăng nhập):
```bash
curl -s "https://hub.docker.com/v2/repositories/apache/fineract/tags?page_size=10" | grep -o '"name":"[^"]*"'
curl -s "https://hub.docker.com/v2/repositories/openmf/web-app/tags?page_size=10" | grep -o '"name":"[^"]*"'
```
- `curl -s`: tải trang web, `-s` = im lặng (không in thanh tiến trình). Docker Hub trả JSON danh sách tag.
- `grep -o '"name":"[^"]*"'`: chỉ in phần khớp mẫu (`-o`), tức các cặp `"name":"<tag>"`.

**Không cần** kiểm tra StorageClass lần này: Fineract không có PVC, dữ liệu nằm trong volume của `pg` (đã có).

### 14b. User + 2 database cho Fineract trong cluster `pg`

Cách làm **y hệt 13b** (xem lại 13b nếu quên ý nghĩa từng lệnh), chỉ khác: 1 role nhưng **2 database**. Đã thêm vào
[`postgres/cluster-values.yaml`](postgres/cluster-values.yaml):

| Khai báo | Object chart tạo | Operator làm |
|---|---|---|
| `cluster.roles: [..., fineract]` | thêm vào `spec.managed.roles` của `Cluster` `pg` | `CREATE ROLE fineract LOGIN CONNECTION LIMIT 30`, mật khẩu từ Secret `fineract-db` |
| `databases: [..., fineract_tenants]` | `kind: Database` tên `pg-fineract-tenants` | `CREATE DATABASE fineract_tenants OWNER fineract` |
| `databases: [..., fineract_default]` | `kind: Database` tên `pg-fineract-default` | `CREATE DATABASE fineract_default OWNER fineract` |

Tên object Kubernetes không được có dấu `_`, nên chart đổi thành `-`: `fineract_tenants` → `pg-fineract-tenants`.
Tên database **bên trong Postgres** vẫn giữ `_`.

**Vì sao chỉ cần `owner`, không cần superuser?** Script khởi tạo mẫu của Fineract (docker compose) chỉ làm: tạo user,
tạo 2 database, `GRANT ALL` trên database và schema `public`. Từ Postgres 15, schema `public` thuộc về **chủ database**,
nên đặt `owner: fineract` đã bao gồm hết các quyền đó: Liquibase của Fineract tự tạo bảng được.

**1. Namespace + Secret mật khẩu** (cùng mật khẩu ở `databases` và `fineract`, không in ra):
```bash
kubectl create namespace fineract
PW=$(openssl rand -hex 16)
for NS in databases fineract; do
  kubectl -n $NS create secret generic fineract-db --type=kubernetes.io/basic-auth \
    --from-literal=username=fineract --from-literal=password="$PW"
done
unset PW
kubectl -n databases label secret fineract-db cnpg.io/reload=true
kubectl get secret fineract-db -n databases; kubectl get secret fineract-db -n fineract   # DATA = 2
```

**2. Xem trước rồi upgrade:**
```bash
cd ~/devops-tma/task_week2/postgres
helm get manifest pg -n databases > /tmp/pg-old.yaml
helm template pg cnpg/cluster --version 0.9.0 -n databases -f cluster-values.yaml > /tmp/pg-new.yaml
diff /tmp/pg-old.yaml /tmp/pg-new.yaml
```
Phải chỉ thấy: thêm role `fineract` (khối `name: fineract`, `connectionLimit: 30`) và 2 object `kind: Database`
(`pg-fineract-tenants`, `pg-fineract-default`), cộng job `pg-ping-test` như lần trước (là `helm test`, không được cài).
Không có gì đổi ở pod/storage → không instance nào restart.
```bash
helm upgrade pg cnpg/cluster --version 0.9.0 -n databases -f cluster-values.yaml
helm history pg -n databases          # thêm 1 revision mới
```

**3. Kiểm tra:**
```bash
kubectl -n databases get database                              # 3 dòng, APPLIED true: pg-odoo, pg-fineract-tenants, pg-fineract-default
kubectl cnpg psql pg -n databases -- -c '\du fineract'         # Connection limit 30
kubectl cnpg psql pg -n databases -- -c '\l fineract*'         # 2 database, owner fineract, UTF8
```

**4. Đăng nhập thử như Fineract sẽ làm** (từ namespace `fineract`, vào **cả 2** database):
```bash
for DB in fineract_tenants fineract_default; do
  kubectl -n fineract run pgcheck --rm -i --restart=Never --image=ghcr.io/cloudnative-pg/postgresql:17 \
    --env=PGPASSWORD="$(kubectl -n fineract get secret fineract-db -o jsonpath='{.data.password}' | base64 -d)" \
    -- psql -h pg-rw.databases.svc.cluster.local -U fineract -d $DB \
       -c 'select current_user, current_database(), pg_is_in_recovery()' \
       -c 'create table t(x int); drop table t'
done
#  fineract | fineract_tenants | f      + CREATE TABLE / DROP TABLE
#  fineract | fineract_default | f      + CREATE TABLE / DROP TABLE
```
- Hai `-c` liên tiếp: `psql` chạy lần lượt từng câu. Câu thứ 2 **tạo rồi xoá một bảng thử** để chắc user `fineract`
  có quyền tạo bảng (đúng việc Liquibase sẽ làm ở 14d). Thấy `CREATE TABLE` và `DROP TABLE` là đủ quyền.
- Vòng `for DB in ...`: chạy pod tạm 2 lần, mỗi lần một database. Pod tên `pgcheck` dùng lại được vì `--rm` đã xoá pod
  lần trước.

Kiểm tra số kết nối vẫn như cũ (Fineract chưa chạy nên chưa có kết nối nào của `fineract`):
```bash
kubectl -n databases exec pg-1 -c postgres -- psql -tAc \
  "select usename, count(*) from pg_stat_activity where usename is not null group by 1"
```
(`pg-1` là primary lúc viết; nếu đã switchover thì xem primary bằng `kubectl get cluster pg -n databases`.)

**Gỡ** (khi không dùng Fineract nữa): `ensure: absent` cho 2 database rồi role, `helm upgrade`, sau đó xoá khai báo;
`kubectl -n databases delete secret fineract-db; kubectl -n fineract delete secret fineract-db`.

### 14c. Tự viết Helm chart cho Fineract

Fineract không có chart chính thức trên Artifact Hub; repo Fineract chỉ có vài manifest mẫu trong thư mục `kubernetes/`
(dùng MySQL, image `latest`). Mình viết chart theo **khuôn chart Odoo** (13c), đọc cấu hình thật của bản 1.16.1
(`application.properties`, ví dụ Kubernetes, image config) để chọn giá trị.

```
task_week2/fineract/chart/
├── Chart.yaml              tên, version chart 0.1.0, appVersion 1.16.1
├── values.yaml             mọi giá trị chỉnh được (image, DB, pool, tenant, tài nguyên, probes, web-app)
└── templates/
    ├── _helpers.tpl        tên, label, tolerations + affinity dùng chung cho 2 Deployment
    ├── deployment.yaml     Fineract API (Java), cấu hình 100% bằng biến môi trường
    ├── service.yaml        fineract :8080
    ├── web-configmap.yaml  file nginx default.conf cho pod web-app (phục vụ UI + chuyển tiếp API)
    ├── web-deployment.yaml Mifos X web-app (nginx)
    ├── web-service.yaml    fineract-web :80
    └── NOTES.txt           hướng dẫn in ra sau khi cài
```

**Khác chart Odoo ở đâu, vì sao:**

| | Odoo (13c) | Fineract (14c) | Lý do |
|---|---|---|---|
| Số thành phần | 1 Deployment | **2 Deployment** (API + web) | UI là app riêng |
| Phân biệt pod | label `name` + `instance` | thêm label **`app.kubernetes.io/component: api` / `web`** | Thiếu label này thì Service `fineract` sẽ chọn cả pod web (cùng `name`, `instance`) |
| Cấu hình | File `odoo.conf` (ConfigMap + init container chèn mật khẩu) | **Biến môi trường** `FINERACT_*` | Spring Boot đọc `${BIẾN:mặc định}` trong `application.properties` |
| Tạo bảng | Init container `odoo -i base` | **Không cần gì**: Liquibase tự chạy khi app khởi động | Lần sau Liquibase thấy bảng đã đủ thì bỏ qua |
| Volume | PVC filestore | **Không có** | Stateless (xem đầu mục 13) |
| Strategy | `Recreate` (bắt buộc vì volume RWO) | **`RollingUpdate`**, `maxUnavailable: 0` | Không có volume → khởi động pod mới, chờ Ready rồi mới tắt pod cũ: nâng cấp **không gián đoạn** |
| User trong container | uid 100 (`odoo`) | uid 65534 (`nobody`, xem cấu hình image) | `runAsNonRoot: true` như Odoo |

**Những quyết định quan trọng trong `values.yaml`:**

1. **Tắt SSL trong pod** (`FINERACT_SERVER_SSL_ENABLED=false`, cổng 8080). Mặc định Fineract chạy HTTPS cổng 8443 với
   chứng chỉ tự ký (`keystore.jks` có sẵn trong image, mật khẩu công khai) → không có giá trị bảo mật thật, lại làm
   probe và nginx phải bỏ qua kiểm tra chứng chỉ. HTTPS thật sẽ đặt ở Ingress sau này.
2. **Giới hạn pool kết nối.** Đọc mã nguồn mới thấy: pool của tenant mặc định lấy cấu hình từ bảng
   `tenant_server_connections` = **tối đa 40, luôn giữ sẵn 20** kết nối, vượt `connectionLimit: 30` của role (14b) →
   lỗi `too many connections for role "fineract"`. Chart ghi đè bằng `FINERACT_CONFIG_MAX_POOL_SIZE=10`,
   `FINERACT_CONFIG_MIN_POOL_SIZE=2`. Cộng pool `fineract_tenants` (10) = tối đa 20 < 30.
3. **Master password** (`FINERACT_DEFAULT_TENANTDB_MASTER_PASSWORD`, mặc định `fineract`): Fineract lưu mật khẩu DB
   của tenant vào bảng trong `fineract_tenants`, **mã hoá** bằng master password này. Lấy từ Secret `fineract-master`
   (tạo ở 14d). **Không đổi sau lần chạy đầu**, nếu không Fineract không giải mã được, không mở được DB tenant.
4. **Tenant `default`** với timezone `Asia/Ho_Chi_Minh` (mặc định `Asia/Kolkata`). Chỉ được ghi vào DB **ở lần khởi
   động đầu tiên**; đổi values sau đó không có tác dụng (phải sửa trong DB).
5. **JVM**: `JAVA_TOOL_OPTIONS=-Xmx1G -XX:MaxMetaspaceSize=256m` (giống ví dụ chính thức). Biến `JAVA_TOOL_OPTIONS`
   được mọi lệnh `java` tự đọc, không cần sửa lệnh khởi động của image. Heap 1 GiB + metaspace + thread ≈ 1.5 GiB →
   request 1536Mi, limit 2Gi.
6. **Probes**: `/fineract-provider/actuator/health/liveness` và `/readiness` (Spring Boot actuator). Hai nhóm này mặc
   định **chỉ** báo trạng thái của chính app, không hỏi Postgres → switchover Postgres không làm restart Fineract (cùng
   ý đồ với `/web/health` của Odoo). `startupProbe` cho tới 60 × 10 s = 10 phút vì lần đầu Liquibase tạo rất nhiều bảng.

**Thay đổi so với plan ban đầu: chỉ 1 port-forward, không cần CORS.** Ví dụ Kubernetes chính thức của Fineract cho
nginx của web-app làm luôn **reverse proxy**: đường dẫn `/fineract-provider/...` được nginx chuyển sang Service
`fineract`. Mình làm theo:

```
trình duyệt ─pf 18080─► Service fineract-web :80 ─► nginx (pod web)
                                                      ├─ /                    → file HTML/JS của Angular
                                                      └─ /fineract-provider/  → Service fineract :8080 → pod Fineract
```
- Trong `web-deployment.yaml`, `FINERACT_API_URL=""`: khi để trống, web-app dùng **chính địa chỉ đang mở trang**
  (`http://localhost:18080`) làm địa chỉ API → gọi `http://localhost:18080/fineract-provider/api/v1/...` → nginx chuyển
  tiếp. Đổi cổng port-forward cũng không phải sửa gì.
- Image web-app khi khởi động chạy `envsubst` để ghi các biến `FINERACT_*`, `MIFOS_*` vào file `assets/env.js` mà
  Angular đọc. Đó là cách cấu hình một app frontend **đã build sẵn** mà không phải build lại.
- `MIFOS_ALLOW_SERVER_SWITCH_SELECTOR=false`: mặc định trang login cho chọn server demo công khai của Mifos; tắt để
  chỉ dùng server của mình.
- `subPath: default.conf`: gắn **một file** từ ConfigMap đè lên `/etc/nginx/conf.d/default.conf` của image, các file
  khác trong thư mục giữ nguyên.

**Version web-app:** ghim `openmf/web-app:dev-0afda14` (bản build mới nhất lúc viết). Web-app không ra tag theo từng
bản Fineract nên đây là điểm cần **thử** ở 14d: đăng nhập được, mở được danh sách khách hàng/khoản vay là ổn. Nếu lỗi
thì lùi cả cặp về Fineract `1.14.0` + web-app `1.14` (2 dòng `tag` trong values).

**Kiểm tra chart** (không cài gì, như 13c):
```bash
cd ~/devops-tma/task_week2/fineract/chart
helm lint .                                                    # 0 chart(s) failed (INFO icon là gợi ý, bỏ qua)
helm template fineract . -n fineract | less                   # xem YAML sinh ra (q để thoát)
helm template fineract . -n fineract | kubectl apply --dry-run=server -n fineract -f -
# configmap/fineract-web, service/fineract, service/fineract-web, deployment.apps/fineract, deployment.apps/fineract-web
#   created (server dry run)  → API server chấp nhận cả 5 object
helm template fineract . -n fineract | grep -E '^kind:|component:'   # mỗi object (kind) mang đúng label api hoặc web
```

### 14d. Cài Fineract, chờ Liquibase, dùng thử

**1. Secret master password** (namespace `fineract` đã có từ 14b). Giống `odoo-admin` ở 13d: tạo ngẫu nhiên, không in ra.
```bash
kubectl -n fineract create secret generic fineract-master --from-literal=password="$(openssl rand -hex 16)"
kubectl -n fineract get secret                     # fineract-db (2 key), fineract-master (1 key)
```
Secret này **không được xoá/đổi** khi còn dùng dữ liệu hiện tại (xem 14c, quyết định 3).

**2. Cài:**
```bash
cd ~/devops-tma/task_week2/fineract
helm install fineract ./chart -n fineract
helm list -n fineract                              # fineract  deployed  fineract-0.1.0  1.16.1
```

**3. Theo dõi lần khởi động đầu** (mở 2 terminal):
```bash
watch -n 5 'kubectl -n fineract get pods -o wide; kubectl top pod -n fineract 2>/dev/null'   # terminal 1
kubectl -n fineract logs deploy/fineract -f                                                  # terminal 2
```
Thứ tự sẽ thấy trong log:
1. Kéo image (~300 MB, lần đầu 1-2 phút, pod ở `ContainerCreating`).
2. Spring Boot khởi động, `HikariPool ... Start completed` = đã kết nối `fineract_tenants`.
3. **Liquibase** chạy changelog cho tenant store, rồi cho tenant `default` (log chứa `liquibase`, `ChangeSet ... ran
   successfully`, rất nhiều dòng). Đây là phần lâu nhất (vài phút, CPU lên gần 1 core).
4. `Tomcat started on port 8080` + `Started ServerApplication` → `startupProbe` qua → pod `1/1 Running`.

Pod `fineract-web` lên gần như ngay (nginx), nhưng gọi API qua nó sẽ lỗi 502 cho đến khi pod Fineract Ready.

Trong lúc chờ, xem bảng được tạo dần (`\dt` = liệt kê bảng; đếm số dòng):
```bash
kubectl cnpg psql pg -n databases -- -d fineract_default -tAc "select count(*) from pg_tables where schemaname='public'"
```
Xong, xem số kết nối thật (phải ≤ 20 với role `fineract`, nhờ giới hạn pool ở 14c):
```bash
kubectl -n databases exec pg-1 -c postgres -- psql -tAc \
  "select usename, datname, count(*) from pg_stat_activity where usename is not null group by 1,2 order by 1"
```

**Nếu pod không lên** (`CrashLoopBackOff` hoặc startupProbe fail): `kubectl -n fineract logs deploy/fineract --previous | tail -50`
(log của lần chạy trước khi bị restart). Lỗi hay gặp: `password authentication failed` (Secret `fineract-db` sai), 
`too many connections for role` (pool), `OOMKilled` trong `kubectl describe pod` (thiếu RAM → tăng limit).

**4. Kiểm tra API từ trong cluster** (trước khi mở trình duyệt):
```bash
# health tổng (có hỏi DB): {"status":"UP",...}
kubectl -n fineract exec deploy/fineract-web -- wget -qO- http://fineract:8080/fineract-provider/actuator/health
# qua nginx (đường trình duyệt sẽ đi): cũng phải ra UP
kubectl -n fineract exec deploy/fineract-web -- wget -qO- http://127.0.0.1/fineract-provider/actuator/health
```
Dùng `127.0.0.1`, **không** dùng `localhost`: trong pod `localhost` trỏ tới cả `::1` (IPv6) và `127.0.0.1`, `wget` thử
`::1` trước, mà nginx (`listen 80;`) chỉ nghe IPv4 → `Connection refused`. Probe, Service, port-forward đều đi IPv4 nên
không bị ảnh hưởng.
- `kubectl exec deploy/fineract-web -- <lệnh>`: chạy lệnh trong pod web (image nginx alpine có sẵn `wget`), không cần
  tạo pod tạm.
- `wget -qO-`: tải URL, `-q` im lặng, `-O-` in nội dung ra màn hình.

**5. Mở giao diện:**
```bash
kubectl -n fineract port-forward svc/fineract-web 18080:80
```
Trong IDE forward cổng **18080** (giống 18069 của Odoo), mở `http://localhost:18080`.
- Đăng nhập: **`mifos` / `password`** (user mặc định Liquibase tạo sẵn). Tenant `default` đã được web-app điền sẵn.
- **Đổi mật khẩu ngay**: menu tài khoản (góc phải trên) → *Settings*/*Profile* → *Change Password*. Fineract yêu cầu
  mật khẩu mạnh (chữ hoa, thường, số, ký tự đặc biệt).

Thử API thẳng bằng `curl` trên bastion (port-forward đang chạy ở terminal khác). API dùng **Basic Auth** và header tenant:
```bash
curl -s -u 'mifos:<mật khẩu mới>' -H 'Fineract-Platform-TenantId: default' \
  http://localhost:18080/fineract-provider/api/v1/offices
# [{"id":1,"name":"Head Office",...}]
```
- `-u user:pass`: Basic Auth (trình duyệt cũng làm vậy sau khi login).
- `-H 'Fineract-Platform-TenantId: default'`: báo Fineract dùng tenant nào → database `fineract_default`.

**6. Dùng thử một vòng nghiệp vụ** (đủ để có dữ liệu thật trong DB, ~15 phút):

| Bước | Menu | Ghi chú |
|---|---|---|
| a. Tiền tệ | *Organization* → *Currency Configuration* | Thêm `USD` (hoặc `VND`) nếu danh sách trống; sản phẩm vay cần tiền tệ |
| b. Khách hàng | *Clients* → *Create Client* | Office: *Head Office*, Legal form: *Person*, tên, tick *Active* |
| c. Sản phẩm vay | *Products* → *Loan Products* → *Create* | Tên, short name, tiền tệ ở (a), principal 1000, 12 kỳ, mỗi kỳ 1 tháng, lãi 12 %/năm, *Accounting: None* |
| d. Khoản vay | Mở client (b) → *New Loan* | Chọn sản phẩm (c), *Submit* |
| e. Duyệt, giải ngân | Trong khoản vay: *Approve* → *Disburse* | Trạng thái thành *Active*, có lịch trả nợ 12 kỳ |
| f. Trả nợ | *Make Repayment* | Nhập số tiền kỳ 1, xem *Transactions* |

(Tên menu có thể hơi khác giữa các bản web-app; tìm theo từ khoá.)

**7. Dữ liệu nằm ở đâu** (dữ liệu thật trong Postgres, pod Fineract không giữ gì):
```bash
kubectl cnpg psql pg -n databases -- -d fineract_default -c \
  'select id, display_name, status_enum from m_client'               # khách hàng vừa tạo
kubectl cnpg psql pg -n databases -- -d fineract_default -c \
  'select id, account_no, principal_amount, loan_status_id from m_loan'   # 300 = active
kubectl cnpg psql pg -n databases -- -d fineract_tenants -c \
  'select t.identifier, t.timezone_id, c.schema_server, c.schema_name, length(c.schema_password) as pw_len
     from tenants t join tenant_server_connections c on c.id = t.oltp_id'
# default | Asia/Ho_Chi_Minh | pg-rw.databases.svc.cluster.local | fineract_default | <độ dài>  ← mật khẩu đã mã hoá
```
Bảng `tenants` + `tenant_server_connections` chính là "danh bạ" ở đầu mục 14: tenant `default` trỏ tới database
`fineract_default` trên `pg-rw`. Chỉ in **độ dài** cột mật khẩu (đã mã hoá bằng master password), không in nội dung.

**Nếu web-app không tương thích** (đăng nhập báo lỗi lạ, trang trắng, nhiều request đỏ trong DevTools → tab
*Network*): đổi **chỉ** web-app, API giữ nguyên:
```bash
helm upgrade fineract ./chart -n fineract --reuse-values --set web.image.tag=1.14
```
**Không** hạ Fineract xuống 1.14.0 trên database đã được 1.16.1 tạo bảng: Liquibase không có bước "hạ cấp". Muốn hạ
thì phải gỡ, xoá sạch 2 database (đặt `ensure: absent` rồi `present` lại ở 14b) và cài lại từ đầu.

**Gỡ** (không có PVC nên không còn gì trong namespace; dữ liệu vẫn nằm trong 2 database):
```bash
helm uninstall fineract -n fineract
```

### 14e. Thử HA: Fineract sống sót qua sự cố thế nào

Cùng 3 bài như Odoo (13e) để **so sánh**: app không có volume thì khác gì? Mỗi bài ghi: thời gian gián đoạn, dữ liệu
còn không (client + khoản vay ở 14d), pod có bị restart không.

**0. Chuẩn bị: pod theo dõi** [`fineract/watcher.yaml`](fineract/watcher.yaml) (giống watcher của Odoo, đặt trên master):
```bash
cd ~/devops-tma/task_week2/fineract
kubectl apply -f watcher.yaml
kubectl -n fineract logs -f watcher                 # để chạy ở 1 terminal riêng suốt 14e
```

| Cột | Gọi | Ý nghĩa |
|---|---|---|
| `app` | `/actuator/health/readiness` | Trạng thái chính Fineract (đúng thứ readinessProbe hỏi), **không** hỏi DB |
| `app+db` | `/actuator/health` (tổng) | Thêm kiểm tra `db` (Spring Boot tự chạy 1 query) → `503` khi không nói chuyện được với Postgres |
| `web` | như `app+db` nhưng **qua nginx** của pod web | Đường trình duyệt đi; `502` = nginx sống nhưng không tới được Fineract |

`000` = không ai trả lời (không pod nào Ready sau Service). Dòng bình thường: `app=200 app+db=200 web=200`.

Kiểm tra dữ liệu sau mỗi bài (không cần mật khẩu UI):
```bash
kubectl cnpg psql pg -n databases -- -d fineract_default -tAc \
  "select (select count(*) from m_client) clients, (select count(*) from m_loan) loans, (select count(*) from m_loan_transaction) tx"
# lúc viết: 1|1|3
```

**Bài 1. Xoá pod Fineract**
```bash
kubectl -n fineract delete pod -l app.kubernetes.io/component=api
kubectl -n fineract get pods -o wide -w
kubectl -n fineract logs deploy/fineract | grep -iE 'liquibase|Started ServerApplication'
```
- `-l app.kubernetes.io/component=api`: chọn đúng pod API nhờ label thêm ở 14c (không xoá nhầm pod web).

Mong đợi: watcher `000` (app), `502` (web) cho tới khi pod mới Ready. **Lâu hơn Odoo (34 s)** dù không có volume: JVM +
Spring Boot khởi động chậm, và Liquibase vẫn **kiểm tra** từng changeset (thấy đã chạy hết thì bỏ qua) → khoảng 1-2 phút.
Không volume nên pod mới không phải chờ gắn ổ đĩa.

**Bài 2. Đổi primary Postgres trong lúc Fineract đang chạy**
```bash
kubectl get cluster pg -n databases                  # cột PRIMARY
kubectl get pods -n databases -o wide                # chọn một instance KHÁC primary
kubectl cnpg promote pg pg-1 -n databases            # thay pg-1 bằng instance đã chọn
kubectl -n fineract get pods                         # RESTARTS không tăng
```
Mong đợi: `app=200` **suốt** (readiness không hỏi DB), `app+db` vài lần `503` rồi `200` (pool Hikari vứt kết nối tới
primary cũ, mở kết nối mới tới `pg-rw`), **Fineract không bị restart**. Giống kết quả Odoo bài 2.

**Bài 3. Tắt node đang chạy Fineract**
```bash
kubectl -n fineract get pods -o wide                 # pod api và web đang ở node nào (lúc viết: cả 2 ở rke2-worker-2)
NODE=$(kubectl -n fineract get pod -l app.kubernetes.io/component=api -o jsonpath='{.items[0].spec.nodeName}'); echo $NODE
kubectl get pods -n databases -o wide | grep $NODE   # có instance Postgres (primary?) trên node này không
ID=$(aws ec2 describe-instances --filters "Name=tag:Name,Values=devops-$NODE" "Name=instance-state-name,Values=running" \
  --query "Reservations[0].Instances[0].InstanceId" --output text)
aws ec2 stop-instances --force --instance-ids $ID; date
watch -n 5 'kubectl get nodes; kubectl -n fineract get pods -o wide; kubectl get cluster -n databases'
```
Diễn biến mong đợi: như Odoo, nhưng **không có bước tháo/gắn volume**:

| Khoảng | Chuyện gì xảy ra |
|---|---|
| 0 s | Watcher `000`/`502` (nếu pod web cũng ở node này thì `web=000`) |
| ~40-60 s | Node `NotReady`; pod vẫn ghi `Running` |
| +300 s | Hết `tolerationSeconds` → pod bị đuổi, ReplicaSet tạo pod mới **ngay** trên worker còn lại |
| +1-2 phút | JVM khởi động → `200` |

So với Odoo (7 phút 7 giây): phần chờ 300 s giống nhau, chỉ bớt được thời gian tháo/gắn volume. Kết luận: với 1 pod,
**thời gian chờ phát hiện node chết** mới là phần lớn nhất, không phải volume.
```bash
aws ec2 start-instances --instance-ids $ID
kubectl get cluster pg -n databases                  # về 3/3 (10h nếu kẹt)
```
Pod cũ trên node vừa bật lại: Kubernetes dọn (`Terminating` → biến mất); pod mới vẫn ở node kia (Kubernetes **không**
tự dời pod về chỗ cũ).

**Bài 4. Rút ngắn thời gian chờ** (Fineract không có volume nên đây là lựa chọn ít rủi ro hơn Odoo):
```bash
helm upgrade fineract ./chart -n fineract --set nodeDownTolerationSeconds=30
kubectl -n fineract get pods -w        # RollingUpdate: pod mới Ready rồi pod cũ mới tắt → watcher KHÔNG gián đoạn
```
Đây cũng là dịp thấy **RollingUpdate** (14c) khác `Recreate` của Odoo: upgrade này đổi pod template (tolerations) nhưng
watcher vẫn `200` suốt. Rồi lặp lại bài 3 → gián đoạn còn khoảng **2-3 phút**. Đánh đổi: node chập chờn mạng 30 s cũng
làm pod bị chuyển đi; với Fineract cái giá chỉ là khởi động lại JVM (không đụng dữ liệu).

**Vì sao không chạy 2 pod Fineract để gián đoạn = 0?** Về lưu trữ thì được (không volume). Nhưng mỗi pod Fineract mặc
định vừa phục vụ API **vừa chạy job nền** (đóng sổ cuối ngày COB, tính lãi...: `FINERACT_MODE_BATCH_MANAGER_ENABLED`,
`..._BATCH_WORKER_ENABLED` = true). Hai pod như vậy = job có thể chạy **hai lần**. Cách đúng: tách 1 pod "batch manager"
+ N pod chỉ phục vụ API (đọc/ghi) — kiến trúc của bản production, để sau.

**Dọn**
```bash
kubectl -n fineract delete -f watcher.yaml
```

**Ghi kết quả** (điền khi chạy):

| Bài | Gián đoạn (watcher) | Dữ liệu còn | Fineract restart | So với Odoo |
|---|---|---|---|---|
| 1. Xoá pod | **2 phút 30 giây** `000`/`502` (03:33:10 → 03:35:40) | Có | Pod mới (đúng ý đồ) | 34 s |
| 2. Switchover Postgres | **~2 s**: 1 lần `web=503`, `app` luôn `200` (03:38:54) | Có | **Không** | ~7 s, không restart |
| 3. Tắt node `rke2-worker` (300 s) | **8 phút 31 giây** (04:21:59 → 04:30:30) | Có (1 client, 1 loan, 3 tx) | Pod mới trên worker-2 | 7 phút 7 giây |
| 4a. `helm upgrade` (RollingUpdate) | API: **0**; web: 1 lần `000` (~2 s, 04:38:19) | Có | Pod mới Ready sau 2 phút 21 giây, rồi pod cũ mới tắt | Recreate: có gián đoạn |
| 4b. Tắt node (30 s) | chưa làm | | | chưa làm |

Nhận xét:
- **Bài 1 và 3 lâu hơn Odoo dù không có volume.** Thời gian khởi động JVM (~2 phút 20 giây, CPU kẹt ở limit 1 core:
  `kubectl top pod` thấy 998m) lớn hơn nhiều so với thời gian tháo/gắn volume của Odoo. Bài 3 ≈ 40 s phát hiện node
  `NotReady` + 300 s toleration + ~2.5 phút khởi động. Volume không phải "thủ phạm" chính, **thời gian chờ + thời gian
  khởi động** mới là.
- **Bài 2 nhẹ hơn Odoo**: pool Hikari kiểm tra kết nối trước khi dùng (`connectionTestQuery`), kết nối hỏng bị thay
  ngay; chỉ 1 lần đo bắt được lỗi.
- **Bài 4a**: API không gián đoạn giây nào (pod cũ phục vụ tới khi pod mới Ready). Pod web bị 1 lần `000`: khi pod cũ
  bị tắt, có một khoảnh khắc Service vẫn còn gửi request tới nó (danh sách endpoint cập nhật tới các node chậm hơn
  nginx tắt). Cách chữa thường dùng: `lifecycle.preStop` cho pod `sleep 5` trước khi tắt, để endpoint kịp gỡ.
