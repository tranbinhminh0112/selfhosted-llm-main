# 12 — Observability, SLO và cost visibility

## 1. Nguyên tắc

Thu đủ dữ liệu để biết ai dùng bao nhiêu và hệ thống lỗi ở đâu, nhưng không ghi user đã hỏi gì hoặc model trả gì. Metrics và metadata được tạo bằng schema allowlist ngay từ producer. Trace ID là opaque reference, không encode tenant email/prompt. Không gắn request ID/user ID vào Prometheus labels.

## 2. Metrics theo component

| Nhóm | Metrics chính | Dùng để quyết định |
|---|---|---|
| Edge | Connection count, byte rejection, TLS/error codes | Abuse và request size |
| Identity/policy | Auth failures, deny reasons, policy/cache freshness | Attack, entitlement drift |
| DLP | Scan latency, timeout, findings count theo loại tổng quát, action | Coverage/performance và fail-closed health |
| Admission | Accepted/rejected, reserved/used/uncertain, lease conflicts | Quota correctness và budget pressure |
| Queue | Count/bytes/oldest age, workload estimate, wait time | Fairness, scale trigger |
| Router | Eligible replicas, circuit state, retry attempts | Backend availability |
| Engine | Running/waiting sequences, TTFT, TPOT, prefill/decode, KV pressure, preemptions | Capacity và tuning |
| GPU | Utilization, memory, thermal/power, ECC/Xid khi exporter hỗ trợ | Hardware health và topology issues |
| Host | RAM, swap, root/NVMe free, network, process restarts | Bootstrap/offload/buffering health |
| Controller | Last successful tick, unknown ops, desired/ready/draining, boot duration | Reconcile health và stuck resources |
| Cost | Accrued/reserved cloud estimate, actual invoice, idle/boot/retry cost | Denial-of-wallet và efficiency |
| Backup | Last successful backup/restore drill, replication lag | RPO/RTO risk |

Metric names là logical contract, không giả định tên upstream giữ nguyên qua mọi vLLM release. Collector/adapter map versioned; missing series là lỗi quan sát, không chuyển thành số 0 yên lặng.

## 3. Dashboards

1. **User:** model access, usage đã settled/reserved, quota remaining, job status; không xem tenant khác.
2. **Platform:** request funnel từ edge → DLP → admission → queue → engine → delivery; tách policy reject khỏi infra fail.
3. **Model performance:** workload buckets, TTFT/TPOT, batch/concurrency, KV/cache hit, warm vs cold.
4. **Fleet:** desired/observed, state machine, boot/recovery, provider error/quota/capacity, stale registry.
5. **Privacy/security:** detector health, policy versions, aggregate block, canary, privileged actions; không sample text.
6. **Finance:** cloud invoice estimate vs request allocation, idle/boot/retry cost và cost per successful completed request.

Tenant-scoped request-level metadata nằm trong authorized DB/UI, không làm Prometheus cardinality tăng theo mọi API key. Grafana org/folder permission phải được kiểm định nếu cho tenant truy cập; baseline cho user xem usage API riêng, Grafana chỉ operator.

## 4. Tracing metadata

Spans: auth → policy → scan → reserve → queue → dispatch → prefill/decode → output scan → settle. Fields cho phép: opaque IDs, model release, policy/detector versions, status/reason enum, timing, token counts, byte/pixel counts, pool/provider region khi operator được phép.

Tắt HTTP payload capture, exception locals, SDK request dump, SQL parameter dump, baggage tùy ý. Không ghi DLP span text, tokenized prompt, URL query hoặc tool arguments. Trace exporter không được có fallback đẩy dữ liệu sang SaaS chưa approve.

## 5. SLI và SLO đề xuất

Các số dưới đây là mục tiêu để đo, chưa phải cam kết của repo hoặc model. Capacity envelope xác định theo model/privacy mode; strict-buffered không dùng cùng first-byte target với inspected streaming.

| SLI | L1/L2 lab | L3 shared candidate target |
|---|---|---|
| Availability trong cửa sổ bật đã công bố | Báo số đo, không SLA 24/7 | 99,5% cho eligible requests, cần HA resources |
| Interactive queue wait | Bounded deadline; reject rõ khi cold | p95 ≤2s trong measured envelope |
| Warm text TTFT | Report theo workload | Target theo model và prompt-length bucket |
| Strict response first content | Báo completion + DLP time | Không gọi full buffering là low-latency streaming |
| Engine recovery | Profile-specific measured | RTO từ failure drill, không suy từ RestartSec |
| Control/state RPO | Độ dài phiên hoặc backup interval công bố | Candidate ≤15 phút nếu WAL/backup hỗ trợ |
| Control/state RTO | Manual restore drill | Candidate ≤60 phút sau khi chứng minh |
| Key revoke propagation | Đo, candidate ≤60s | Có alert nếu vượt bound |
| Privacy canary | Không content trong sink được kiểm | Release gate; no tolerance cho canary leakage |

Eligible request loại các 401/403/413 và explicit policy rejects đúng; vẫn báo riêng rejection rate. Không loại 429 do thiếu capacity hoặc 503 vì scale-to-zero khỏi availability rồi tuyên bố uptime cao. Planned-off trong lab được công bố trước, không sửa denominator sau outage.

## 6. Alerting

| Alert | Trigger thiết kế | Action owner |
|---|---|---|
| Privacy canary leak | Bất kỳ token synthetic trong sink cấm | Security/owner disable sink/route |
| No eligible replicas | Có demand, zero ready quá threshold | Operator check model/bootstrap/capacity |
| Oldest queue/deadline breach | Vượt workload target | Controller/owner capacity hoặc admission |
| DLP unavailable | Scan failures vượt bound | Fail-closed và operator investigate |
| Budget nearing ceiling | Accrued + reserved vượt ngưỡng | Owner không gia hạn/scale, drain theo plan |
| Unknown provider op | Quá reconciliation deadline | Owner inspect owned resources |
| Controller stale | Last successful tick quá nhiều interval | Disable launch, investigate leader |
| ECC/Xid/OOM storm | Lỗi lặp theo profile | Quarantine replica; rollback/reduce envelope |
| Root disk/DB storage | Vượt watermarks | Retention/cleanup; không xóa ledger tùy ý |
| Backup/reconciliation stale | Missed schedule | Operator restore risk và finance reconciliation |

Alert route phải nằm ngoài failure domain hub khi cần biết hub chết. Không tự gửi prompt hoặc raw exception vào email/chat alert. Alert grouping theo incident, maintenance window có expiry và reason; không im lặng vô hạn.

## 7. Accounting visibility

Phân biệt bốn số: provider invoice, estimated infrastructure accrual, user internal allocation và optional billable price. Prefix-cache hit không tự đồng nghĩa engine usage có cached_tokens chính xác. Dashboard báo missing/estimated usage; không mặc định zero. Pricing revision và measurement window gắn với mỗi cost report.

Kiểm tra scrape thật cho controller, GPU exporter, host exporter và authenticated gateway metrics. File `.prom` không được coi đã scrape nếu chưa có textfile collector. Static target và dynamic target trùng phải được dọn để tránh đếm đôi.
