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
