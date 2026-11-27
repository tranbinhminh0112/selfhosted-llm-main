# 10 — Data, state, retention và backup

## 1. Ownership và source of truth

| State | Store | Owner | Durable? |
|---|---|---|---|
| Tenant/user/membership/key metadata | PostgreSQL | Identity/control API | Có |
| Policy/model/release/desired pool | PostgreSQL + immutable artifact | Control plane | Có |
| Budget/reservation/usage/cost ledger | PostgreSQL | Admission/accounting/controller | Có |
| Rate counters, live slot indexes | Redis riêng | Admission | Ephemeral; rebuild/reconcile |
| Leader/worker lease | DB hoặc coordinator với fencing | Controller | Có epoch và audit |
| Worker observed status | Registry + DB latest view | Worker/controller | TTL, không dùng như desired state |
| Interactive prompt/output/mapping | RAM content boundary | Gateway/scanner/engine | Không persist mặc định |
| Batch input/output | Object store tenant-scoped | Job service | Opt-in, encrypted, TTL |
| Weights/tokenizer/images | Object store + registry | Release pipeline | Có, content không chứa user prompt |
| Audit/security events | Outbox → protected sink | Control/security | Có, metadata only |
| Metrics/traces | Metrics/trace storage | Observability | Có retention và field allowlist |

## 2. PostgreSQL

Schema tách identity, catalog, runtime metadata và ledger để quyền DB không mặc nhiên toàn quyền. Row-level security có thể là lớp phòng vệ thêm, application authorization vẫn bắt buộc. Mỗi connection mang trusted tenant context nếu dùng RLS; connection pooling phải reset context để tránh tenant bleed.

Ledger là append-oriented với unique event IDs và immutable charge/reservation history; sửa sai bằng adjustment event có actor/reason. Monetary balance trong transaction có isolation/locking được kiểm dưới race; advisory/local process lock không đủ cho nhiều gateways.

Outbox trong cùng transaction với thay đổi quan trọng đảm bảo audit/event không bị mất vì message publish hỏng. Consumer idempotent; không cần Kafka ở baseline. Outbox không chứa prompt hay matched secret.

Migration có version, backup trước bước destructive và expand/contract tương thích khi blue-green gateway. Không có hai phiên bản gateway ghi cùng DB với schema không tương thích. DB đã đầy hoặc read-only khiến admission mới fail-closed.

## 3. Redis

Chỉ cho internal workload, TLS/auth/ACL theo topology; không public port. Namespaces chứa platform/environment/tenant/model/limit scope. Không dùng chung volatile memory pool với cache observability có thể evict slot counters.

Chọn eviction policy bảo vệ coordination keys và memory bound đã đo. Redis lost/restart → freeze admission mới, reconcile active reservations và worker in-flight trước khi mở lại; không reset tất cả user counters rồi coi ngày mới. Daily money budget không phụ thuộc Redis persistence.

Redis HA là lựa chọn L3; failover vẫn có consistency limits. Những yêu cầu hard financial allocation được fenced tại DB, không đặt toàn bộ vào Redis replica async.

## 4. Object store và filesystem

Artifacts phân theo release digest; worker pull read-only, verify checksum và manifest trước ready. Batch objects dùng tenant/project/job prefix, object-level authorization, encryption và retention; prefix không thay access control. Signed URL có TTL ngắn, scope một object/method, không log URL và không chia tenant.

Download-complete marker phải bind vào model revision/manifest checksum, không chỉ kiểm config.json/index file tồn tại. Stage vào thư mục mới, verify toàn shard cần thiết rồi atomic promote. Thay release không tái sử dụng checkpoint marker cũ. Disk reservation tránh ghi weights vào root khi NVMe chưa mount.

Runtime temp là tmpfs hoặc filesystem được mã hóa/giới hạn theo mode. Không spool request body/output buffer ra host disk vì thiếu RAM. Model artifacts và batch data không chung ACL/write role.

## 5. Retention mặc định đề xuất

| Dữ liệu | Lab default | Shared default | Ghi chú |
|---|---|---|---|
| Raw prompt/output interactive | 0 durable | 0 durable | RAM đến terminal và bounded cleanup |
| DLP matched value | 0 durable | 0 durable | Counts/type/version chỉ là metadata |
| Reversible map | Tắt | Request RAM-only nếu opt-in | Không include trong backup |
| Batch payload/results | Tắt; khi bật ≤24h | Policy cụ thể, default ≤24h | Yêu cầu user chấp nhận persistence |
| Request usage metadata | 30 ngày | 90 ngày | Tổng hợp dài hơn không còn nhận dạng nếu có thể |
| Trace metadata | 7 ngày | 14 ngày | Không content, sampling có chủ đích |
| Metrics | 14–30 ngày | 30–90 ngày | Cardinality cap |
| Audit/security metadata | 90 ngày | 180 ngày theo nhu cầu | Access restricted, retention quyết định riêng |
| Provider resource operations | Đủ cho đối soát hóa đơn | Theo billing period + audit needs | Không xóa trước khi orphan reconciliation |
| Artifact releases | 2–3 known-good + active | Policy versioning | Không giữ mọi checkpoint/image vô hạn |

Đây là lựa chọn kỹ thuật ban đầu, không là quy định pháp lý. Deletion cần purge object versions/replicas/backup theo chính sách; UI không được nói “đã xóa toàn bộ ngay” nếu backup expiry còn tồn tại.

## 6. Backup và restore

Lab: backup DB encrypted trước mỗi phiên/release và sau thay đổi metadata quan trọng; RPO có thể bằng độ dài phiên. Shared: WAL/PITR hoặc managed DB theo target RPO; encryption key tách khỏi backup. Redis counters không thay backup durable ledger.

Backup package chứa DB/schema version, release pointers, policy revisions, encrypted secrets reference và provider inventory metadata. Không include runtime prompt buffers. Restore vào môi trường private mới, disable launcher, reconcile existing cloud resources trước mở traffic; tránh restore desired count rồi mua trùng fleet đang tồn tại.

Restore drill phải kiểm key revocation, tenant ACL, balances/reservations, current release và job ownership. Không chỉ pg_restore thành công. Backup corruption hoặc mất key phải xuất hiện trong risk register và alert.

## 7. Data residency và export

Policy pin primary processing region/provider, storage/backup region và telemetry destination. Metadata có thể vẫn là dữ liệu cá nhân; cross-region export cần quyền riêng. External LLM/scanner/APM mặc định không nhận content. Encryption keys/backup region cũng phải nằm trong residency map.

## 8. Cache lifecycle và remanence

KV/encoder cache có thể mang thông tin prompt dù không lưu text. Eviction, stop/reset và TTL làm giảm reuse nhưng không chứng minh physical zeroization. Class cao yêu cầu dedicated pool/host và provider assurance phù hợp. Không chụp VRAM/heap vào debug artifact; incident cần sử dụng synthetic reproduction.
