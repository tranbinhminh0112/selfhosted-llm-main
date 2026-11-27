# 01 — Kiến trúc tổng thể

## 1. Các plane

- **Data plane:** nhận request, xác thực, scan, admission, queue, routing, inference, kiểm soát output và settlement.
- **Control plane:** quản lý user/policy/model, desired capacity, provider operations và phiên bản cấu hình.
- **Observability plane:** metrics, trace metadata, audit và alert; không nhận nội dung request/response.
- **Artifact plane:** model weights, image, tokenizer, policy bundle, release manifest và evidence synthetic.

## 2. Sơ đồ logic

```mermaid
flowchart TB
    U[User / SDK / CLI] -->|1.1 Gửi request| E[TLS edge / request size guard]
    A[Admin qua private access + MFA] -->|2.1 Quản trị| C[Control API / admin UI]
    E -->|1.2 Chuyển vào gateway| G[Trusted gateway pipeline]
    G -->|1.3 Xác thực và kiểm tra quyền| I[Identity + entitlement]
    I -->|1.4 Kiểm tra dữ liệu đầu vào| P[Privacy policy + input DLP]
    P -->|1.5 Xét nhận và xếp hàng| Q[Admission + bounded fair queue]
    Q -->|1.6 Chọn tuyến hợp lệ| R[LiteLLM protocol adapter + restricted router]
    R -->|1.7 Dispatch tới worker| W[Worker ingress / request lease check]
    W -->|1.8 Chạy suy luận| V[vLLM replica: một hoặc nhiều GPU]
    V -->|1.9 Kiểm tra đầu ra| O[Output policy gate]
    O -->|1.10 Trả output được phép| G
    C -->|2.2 Lưu cấu hình mong muốn| DB[(PostgreSQL: desired state + ledger)]
    I -->|3.1 Tra cứu danh tính và quyền| DB
    Q -->|3.2 Giữ ngân sách và ghi sổ sử dụng| DB
    Q -->|3.3 Điều phối bộ đếm và slot| RD[(Redis: counters + ephemeral scheduling)]
    C -->|2.3 Yêu cầu điều phối fleet| FC[Fleet controller]
    FC -->|2.4 Điều phối tài nguyên provider| PA[Provider adapter: AWS / rented GPU host]
    PA -->|2.5 Cấp hạ tầng và bootstrap worker| W
    FC -->|2.6 Đọc desired state và ghi trạng thái điều phối| DB
    FC -->|2.7 Cập nhật worker đã quan sát| REG[Observed worker registry]
    REG -->|2.8 Cung cấp worker đủ điều kiện| R
    AR[(Artifact store / registry)] -->|4.1 Nạp artifact đã duyệt| V
    G -.->|5.1 Metadata an toàn| OT[Telemetry collector]
    W -.->|5.2 Metrics worker| OT
    FC -.->|5.3 Metrics controller| OT
    OT -->|5.4 Giám sát và cảnh báo| M[Prometheus / Grafana / alert]
    C -.->|5.5 Ghi audit quản trị| AU[(Append-only audit sink)]
```

Mũi tên output là logic: trong triển khai, worker trả về trên kết nối upstream của gateway, output gate giữ quyền phát bytes tới client. Không có đường worker → client bypass gate. “Trusted gateway pipeline” có thể chứa nhiều module trong một service.

### 2.1. Cách đọc số thứ tự luồng

Số trước dấu chấm là **nhóm luồng**; số sau là **bước hoặc nhánh trong nhóm**. Các nhóm chạy độc lập hoặc song song, không phải một chuỗi mà mỗi request đều phải đi qua từ 1 đến 5. Mũi tên tới kho trạng thái biểu thị thao tác đọc/ghi; mũi tên nét đứt biểu thị gửi telemetry hoặc audit.

| Nhóm | Luồng | Cách đọc |
|---|---|---|
| **1 — Xử lý request** | **1.1–1.10** | User gửi request → edge → gateway → xác thực/quyền → kiểm tra dữ liệu → admission/queue → router → worker → model → output gate → gateway trả về client qua edge trên kết nối hiện có. Request bị từ chối ở bước nào thì dừng ở bước đó. |
| **2 — Quản trị và hạ tầng** | **2.1–2.8** | Admin thao tác qua Control API; cấu hình mong muốn được lưu vào DB. Fleet controller đối chiếu cấu hình với thực tế, gọi provider để điều phối worker, lưu trạng thái điều phối và cập nhật registry cho router. Đây là vòng điều phối nền; không tạo worker mới cho mọi request. |
| **3 — Danh tính, hạn mức và trạng thái tạm** | **3.1–3.3** | Identity tra cứu danh tính/quyền trong PostgreSQL; admission giữ trước ngân sách và ghi sổ sử dụng trong PostgreSQL, đồng thời dùng Redis để phối hợp bộ đếm và slot. Đây là các nhánh hỗ trợ luồng 1, không phải bước chạy sau khi inference hoàn tất. |
| **4 — Nạp artifact** | **4.1** | Worker nạp phiên bản model và các artifact đã được duyệt khi chuẩn bị replica. Không tải lại weights cho từng request. |
| **5 — Quan sát và kiểm toán** | **5.1–5.5** | Gateway, worker và controller gửi metadata/metrics cho hệ giám sát; Control API ghi dấu vết thao tác quản trị vào audit sink. Các nhánh này không mang nội dung prompt/response. |

### 2.2. Ý nghĩa từng component

Các mã trong cột đầu khớp với node của sơ đồ; chúng là mã tham chiếu, không phải số thứ tự xử lý.

| Mã | Component trên sơ đồ | Ý nghĩa và trách nhiệm |
|---|---|---|
| `U` | User / SDK / CLI | Người dùng hoặc chương trình gọi API. SDK là thư viện tích hợp trong ứng dụng; CLI là công cụ gọi từ dòng lệnh. |
| `E` | TLS edge / request size guard | Cửa vào hệ thống: bảo vệ kết nối bằng TLS, giới hạn kết nối và kích thước request trước khi chuyển tới gateway. |
| `G` | Trusted gateway pipeline | Đầu mối xử lý request đáng tin cậy: điều phối các bước kiểm tra, giữ ngữ cảnh đã xác thực và trả kết quả qua output gate. Các module có thể nằm chung trong một service. |
| `I` | Identity + entitlement | Xác minh người gọi, xác định tenant/project và kiểm tra quyền gọi model hay sử dụng tài nguyên. Tenant là phạm vi cách ly của một cá nhân hoặc tổ chức. |
| `P` | Privacy policy + input DLP | Áp chính sách riêng tư và kiểm tra dữ liệu nhạy cảm đầu vào. DLP là kiểm soát thất thoát dữ liệu; tùy chính sách có thể che dữ liệu, từ chối hoặc giới hạn nơi được xử lý. |
| `Q` | Admission + bounded fair queue | Quyết định có nhận request dựa trên hạn mức, ngân sách và tài nguyên; giữ trước ngân sách/slot rồi xếp hàng có giới hạn, có cơ chế công bằng giữa các tenant. |
| `R` | LiteLLM protocol adapter + restricted router | Chuẩn hóa giao thức gọi model và chọn worker từ tập deployment đã được chính sách cho phép. Chỉ định tuyến hoặc fallback trong tập hợp hợp lệ đó. |
| `W` | Worker ingress / request lease check | Cửa vào của máy chạy model: kiểm tra danh tính gateway và giấy phép dispatch có thời hạn, ràng buộc với request/model/ngân sách, trước khi giao việc cho engine. |
| `V` | vLLM replica: một hoặc nhiều GPU | Một bản chạy model bằng vLLM, dùng một hoặc nhiều GPU để sinh kết quả. Replica là đơn vị phục vụ và quản lý vòng đời model. |
| `O` | Output policy gate | Kiểm tra kết quả theo chính sách trước khi cho phép phát nội dung tới client. Chế độ strict kiểm tra toàn bộ output trước khi phát; chế độ inspected-stream kiểm tra theo cơ chế streaming đã công bố. |
| `A` | Admin qua private access + MFA | Người quản trị truy cập bằng kênh riêng và xác thực nhiều yếu tố, thực hiện thao tác theo quyền được cấp. |
| `C` | Control API / admin UI | API và giao diện quản trị user, policy, model, ngân sách và số replica mong muốn; ghi audit cho thao tác quản trị. |
| `DB` | PostgreSQL: desired state + ledger | Kho trạng thái bền vững: danh tính/quyền, cấu hình mong muốn, khoản giữ trước ngân sách và sổ sử dụng. Desired state là trạng thái muốn đạt; ledger là sổ ghi nhận các giao dịch sử dụng/ngân sách. |
| `RD` | Redis: counters + ephemeral scheduling | Kho điều phối tạm thời dùng chung giữa các tiến trình: bộ đếm tốc độ, số request đồng thời, slot và lease. Ngân sách tiền bền vững vẫn được ghi trong PostgreSQL. |
| `FC` | Fleet controller | Bộ điều phối đội worker: đối chiếu trạng thái mong muốn với thực tế, tăng/giảm replica, drain trước khi dừng và kiểm soát việc cấp tài nguyên theo ngân sách. |
| `PA` | Provider adapter: AWS / rented GPU host | Lớp chuyển thao tác chung như tạo, kiểm tra, dừng worker thành thao tác cụ thể trên AWS hoặc host GPU thuê. |
| `REG` | Observed worker registry | Danh sách worker thực tế đã xác minh, kèm endpoint, phiên bản model, khả năng phục vụ, trạng thái sẵn sàng và độ mới của heartbeat; cung cấp dữ liệu để router chọn đích hợp lệ. |
| `AR` | Artifact store / registry | Nơi lưu và phân phối weights, tokenizer, image, policy bundle và release manifest theo phiên bản đã duyệt; worker kiểm checksum khi nạp. |
| `OT` | Telemetry collector | Thu nhận metrics và metadata theo danh sách trường được phép, trước khi chuyển tới hệ giám sát; không nhận nội dung prompt/response. |
| `M` | Prometheus / Grafana / alert | Prometheus lưu/truy vấn metrics, Grafana hiển thị dashboard; hệ cảnh báo báo khi lỗi hoặc chỉ số vượt ngưỡng. |
| `AU` | Append-only audit sink | Kho nhật ký kiểm toán chỉ cho ghi thêm, lưu ai thực hiện thao tác quản trị nào, trên tài nguyên nào và kết quả ra sao; không lưu nội dung prompt/response. |

Chi tiết interface, state và cách xử lý lỗi của các thành phần nằm trong [02 — Danh mục component](02-component-catalog.md).

## 3. Ranh giới tin cậy

| Zone | Chứa gì | Truy cập hợp lệ |
|---|---|---|
| Z0 — client không tin cậy | Payload, headers, client user ID | Chỉ TLS inference edge hoặc identity login |
| Z1 — edge | TLS, connection/byte limits | Gateway; không quyền cloud hoặc đọc secrets |
| Z2 — protected content processing | Authenticated request, DLP, queue RAM, output gate | Scanner, worker ingress, ledger; không telemetry content |
| Z3 — inference worker | Prompt đã xử lý, KV/activation, model weights | Chỉ workload gateway có danh tính; private/tunnel transport |
| Z4 — control/state | Admin API, DB, Redis, provider credentials | Admin và service identities scoped |
| Z5 — telemetry | Metadata allowlist | Collector, dashboards, operator RBAC |
| Z6 — provider/external | Cloud control API, registry, optional external LLM | Allowlist egress và residency policy |

Worker provider là một phần của threat model: thuê host không đồng nghĩa với confidential computing. Với dữ liệu không được phép xử lý trên hạ tầng đó, route phải từ chối từ trước, kể cả prompt đã redact một phần.

## 4. Invariant kiến trúc

1. Một request có một trusted context gồm principal, tenant, entitlement, privacy class, model revision, policy version, deadline và reservation ID.
2. Client không tự đặt trusted tenant ID, cache salt, upstream address, quota bypass hoặc log-redaction bypass.
3. Router chỉ chọn từ tập deployment đã được admission và residency policy cho phép; LiteLLM không tự thêm fallback ngoài tập này.
4. Các lần retry không tự đi qua tenant boundary, model capability boundary hoặc vùng dữ liệu khác.
5. Policy đã đánh giá có version cố định trong request. Thay đổi khẩn cấp như revoke/kill switch có thể hủy request; không âm thầm đổi policy giữa stream.
6. Desired state ở PostgreSQL; observed state có epoch/TTL; không coi một IP trong file là sự thật vĩnh viễn.
7. Capacity purchase cần cloud budget reservation và controller fencing token trước khi gọi provider.
8. Input/output chưa scan không được sao chép sang log, tracing, error payload hoặc durable queue.

## 5. Topology triển khai tối thiểu

L1: hub gộp gateway/control/policy modules; PostgreSQL và Redis là process/container riêng; một worker riêng. Prometheus/Grafana bật theo phiên hoặc cùng hub nếu đủ RAM. Một host vẫn là single point of failure, được ghi vào service status.

L2: giữ hub, thay worker profile bằng node 4–8 GPU. Một replica chiếm nhiều GPU nhưng vẫn chỉ là một failure domain. Controller không scale bằng cách “thêm một card” vào engine đang chạy.

L3: nhiều gateway không state cục bộ lâu dài; DB/Redis có phương án failover; controller leader election; ít nhất hai replica model cùng privacy pool nếu yêu cầu failover. Các model group có capacity độc lập.

L4: cân nhắc multi-AZ/region, dedicated tenant pool, mTLS mesh hoặc Kubernetes khi có nhu cầu. Region failover phải có opt-in residency và kiểm thử giá/latency/capacity.

## 6. Các đường dữ liệu phụ

**File/ảnh:** đi qua media processor được sandbox, không để vLLM tự fetch URL bất kỳ. **Job batch:** object store mã hóa tenant-scoped khi tenant opt-in persistence. **Artifact:** worker chỉ pull release đã được approved, kiểm checksum; startup không tải code từ branch trôi nổi. **Telemetry:** collector chỉ nhận field allowlist, không tự động serialize context.

## 7. Chế độ tiết kiệm và bảo vệ nguyên tắc

Hub có thể chạy local nhưng transport tới worker vẫn phải được bảo vệ và xác thực. Khi hub ngủ, HTTP sync không được giả vờ đang nhận job; scale-to-zero có entrypoint/control trigger riêng hoặc user chủ động wake. Các SLA cold start được công bố. Thiếu ngân sách là kết quả hợp lệ, không phải lý do bỏ kiểm tra dữ liệu hoặc chuyển sang provider ngoài.
