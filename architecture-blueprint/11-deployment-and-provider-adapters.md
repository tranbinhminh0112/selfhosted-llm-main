# 11 — Deployment topology và provider adapters

## 1. Chọn topology theo mục tiêu

| Profile | Hub/state | Worker | Mục tiêu |
|---|---|---|---|
| local-sim | Local containers/processes | Fake worker, synthetic delay/error | Phát triển không tiền GPU |
| personal-session | Local hoặc CPU VM theo phiên | Một GPU host thuê, model nhỏ | End-to-end, private transport, self-stop |
| large-session | Giữ hub đã kiểm chứng | Một host 4–8 GPU theo model profile | Showcase lớn, fixed budget/TTL |
| shared-single-region | Gateway replicas, durable DB, Redis coordination | Nhiều replica theo model/pool | Multi-user và service tier rõ |
| ha | State failover + control fencing + external alert | Dự phòng theo failure domains | RTO/RPO đã diễn tập |

Single host container orchestration + systemd phù hợp baseline. Kubernetes là một implementation tương lai khi cần scheduling nhiều node, isolation/network policies hoặc rollout lớn; nó không tự tạo model-aware autoscaling hay quota tiền đúng.

## 2. Contract của provider adapter

| Operation | Input | Output/semantics |
|---|---|---|
| DiscoverCapabilities | Account/project/region scope | GPU topology, quotas, persistence, networks, interruption semantics |
| ListOffers | Approved hardware profile + location | Price/timestamp, capacity evidence, constraints; không promise còn máy |
| CreateReplicaHost | Immutable spec + operation ID + budget authorization | Provider resource ID hoặc UNKNOWN; idempotent khi hỗ trợ |
| InspectOwnedResources | Ownership tags/IDs + pagination | Actual states có freshness; không chỉ inventory region cấu hình |
| Bootstrap/Attach | Host ID + approved release + short-lived enrollment | Worker identity, boot epoch, outcome |
| Drain/Abort | Replica ID + generation + deadline | Ack và remaining attempts; không pretend migration |
| Stop/Start/Terminate | Owned resource ID + state preconditions | Transition ID + eventual confirmation |
| ReconcileUsage | Time window + resource IDs | Metering facts, estimated/actual flags |
| RetirePersistence | Explicit owned volume/request IDs | Outcome, retention policy, audit |

Adapter không nhận prompt. Provider capabilities khác nhau phải được phơi bày: không có private network, không reserve được nhóm GPU, không có interruption notice, hoặc không hỗ trợ idempotency native thì cần compensating workflow và giới hạn tính năng. Không giả lập thành công.

## 3. AWS implementation dự kiến

- EC2 launch templates/IaC cho worker; model registry tham chiếu template revision rõ.
- IAM instance roles ngắn hạn; worker pull artifacts và publish state trong scope, controller có launch/control đúng owned tags.
- SSM cho quản trị tùy chọn; dữ liệu inference đi qua protected gateway/private network, không cần cấp shell cho user.
- S3 cho release artifacts/backups và batch opt-in; ECR image digest; encryption/retention riêng.
- Một region và ưu tiên cùng AZ cho lab. S3 gateway endpoint khi phù hợp; không thêm NAT gateway/interface endpoints hàng loạt mà chưa tính phí.
- Public-subnet egress như repo có thể dùng với ingress SG chặt; public IP không phải authentication và có phí.
- Persistent Spot phải gắn session ownership và cancel semantics; multi-region capacity hunt chỉ bật khi policy/residency/budget đã cho phép.
- Quota GPU và capacity preflight trước phiên lớn; driver/AMI revision được pin cho release, không tự lấy latest AMI mỗi lần mà không qualification.

## 4. Rented GPU host implementation dự kiến

Runpod/Vast hoặc provider tương tự cung cấp một host có nhóm GPU phù hợp. Template/container tạo worker agent + protected engine ingress; hub có thể local. Provider key ở adapter trên hub, worker nhận enrollment credential một lần/short-lived.

Phải xác minh: đủ GPU cùng host, GPU memory, PCIe/NVLink topology, host RAM/disk, image compatibility, exposed port authentication, persistent volume behavior, download bandwidth và deletion billing. Giá mỗi GPU không bảo đảm offer nhiều GPU đúng spec.

Trường hợp platform chỉ hỗ trợ container entrypoint: supervisor phù hợp container thay systemd; contract liveness/readiness/drain/abort/metrics giữ nguyên. Không mount systemd unit của DLAMI vào môi trường không có systemd rồi mong nó chạy.

## 5. Serverless implementation tùy chọn

Modal/serverless adapter quản lý function/container replica, autoscale settings và maximum concurrency trong limit đã approve. Không để platform autoscale tự mua capacity vượt authorization của platform controller. Chọn một owner cho scaling: platform giữ max/lease, provider thực hiện trong bound; tránh hai feedback loops cùng đuổi queue.

Cold start, container idle tail và image/model load vẫn có compute cost. Worker state/abort/metrics semantics khác host thuê; contract test riêng. Framework học được serving/policy nhưng quyền host/network recovery ít hơn; chọn mode dựa mục tiêu showcase.

## 6. Artifact/release workflow

Source review → dependency/model license review → build immutable image → SBOM/provenance → unit/contract/privacy tests → hardware preflight → canary synthetic → approved model release → rollout có rollback pointer.

Release manifest chứa mọi digest, detector/policy compatibility và migration version. Rollback engine không rollback ledger tiền hoặc key revocation. Gateway schema expand/contract cho blue-green; DB dependency không bị recreate cùng gateway. Quá trình tạo temp gateway phải giữ cùng auth/privacy/quota boundary.

Mount thư mục config versioned/read-only hoặc image artifact rõ ràng; không sửa file bind mount bằng atomic rename rồi tin container đã reload. Runtime báo effective config digest; drift check so desired digest với observed digest.

## 7. Secrets và enrollment

Provider tạo host với enrollment token chỉ dùng cho worker attach, có TTL và resource binding. Controller cấp worker identity sau khi xác minh owned resource + boot epoch + release. Token cũ không enroll host khác. Bootstrap log không chứa provider key/enrollment secret; rotate hoặc revoke sau thành công.

SSM/IAM Roles Anywhere của công ty hiện tại không được tái dùng cho account cá nhân. Tất cả account IDs, cert trust, bucket names, subnets và principal permissions được parameter hóa thành environment của owner mới; migration plan chỉ mô tả, chưa đổi repo.

## 8. HA và failure domains

HA gateway cần entrypoint/load balancer tương ứng; hai container cùng host không chịu được host death. DB backups không thay DB failover; Redis replicas không tự cung cấp hard money consistency. Hai model replica cùng một host cũng có chung failure domain. Khả năng chống mất AZ cần placement và network/storage đủ independent, kèm chi phí đo được.

Strict output gate nằm trên mọi data path kể cả failover; standby cũng được scan/log-canary. Không health route nào bypass auth để thực hiện inference thực. Emergency operator access dùng identity riêng có audit.

## 9. Definition of reproducible deployment

Một môi trường sạch với account/provider được approve có thể tạo hub/state, enroll worker, tải đúng artifacts, chạy synthetic request, thực thi quota/DLP, scrape metrics, drain và dọn owned resources. Không cần file chỉ có trên laptop hoặc `/tmp` ở máy cũ. Quy trình có stop/resume và rollback, không cần live prompt để debug.
