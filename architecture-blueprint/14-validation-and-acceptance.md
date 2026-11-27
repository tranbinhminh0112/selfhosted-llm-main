# 14 — Validation, test matrix và release gates

Đây là kế hoạch kiểm chứng, chưa phải các test đã được implement/chạy. Repo hiện tại có test hữu ích nhưng không chứng minh tự động mọi gate trong blueprint này.

## 1. Các tầng kiểm thử

| Tầng | Môi trường | Nội dung | Khi chạy |
|---|---|---|---|
| A — static/unit | Local, không GPU | Schema/policy, state transitions, reservation arithmetic, parsers | Mỗi thay đổi liên quan |
| B — integration | DB/Redis + fake worker/provider | Distributed limits, tenancy, failures, outbox/reconcile | Mỗi release gateway/controller |
| C — small GPU | Một GPU, model nhỏ | Protocol, vision, abort, startup, metrics, DLP boundary | Release end-to-end |
| D — target hardware | Đúng model/GPU group | NCCL/TP/EP, VRAM, precision, quality, capacity envelope | Profile mới/tuning/driver/image đổi |
| E — operational drill | Môi trường cô lập | Restore, interruption, unknown operation, budget stop | Trước shared/HA và định kỳ |

Không chạy lại mọi benchmark tốn tiền cho thay đổi docs. Test đúng boundary thay đổi; thay kernel/engine/model cần target-hardware evidence mới.

## 2. Ma trận identity và multi-tenant

| Case | Expected |
|---|---|
| Không key, key hết hạn, revoked key | Không dispatch, error sanitized |
| Giả tenant header/body user ID | Trusted tenant không đổi |
| User A đọc job/file/usage của B | Deny ở get/list/export và signed URL issuance |
| Tenant admin nâng allocation vượt ceiling | Reject có audit |
| Hai alias cùng backend | Shared backend concurrency không bị nhân đôi |
| Revoke khi request đang queue | Recheck trước dispatch, không chạy bằng quyền cũ |
| Revoke khi stream đang chạy | Abort trong measured bound; không hứa retract bytes |
| RLS/connection pool dùng lại | Không tenant context bleed |
| Model list | Không thấy deployment/alias ngoài entitlement |

## 3. Quota, accounting và fairness

- Nhiều gateway/process nhận burst cùng lúc: RPM/TPM/concurrency tuân theo contract, không nhân limit theo replica.
- Concurrent money reservations: committed holds + accrued không vượt allocation theo DB invariant; quá hạn có uncertain state riêng.
- Crash sau Redis acquire, trước DB commit: compensation/sweeper không làm phantom slot vĩnh viễn.
- Crash sau reserve, trước dispatch: release dựa evidence; không charge inference chưa chạy.
- Crash sau dispatch, trước usage: không refund mù theo TTL; không duplicate settlement.
- Replay idempotency key khác payload: conflict; cùng payload không tự dispatch lần hai.
- Retry attempts: actual provider waste và user allocation được phân biệt.
- Output bị DLP block hoặc client disconnect: tài nguyên đã chạy vẫn được ghi, delivery status chính xác.
- Redis down/failover/restart: no local-counter fail-open cho hard allocation.
- User spam prompt dài: tenant khác vẫn được fair share; queue memory có bound.
- Giảm quota khi request đang chạy: new admission blocked, đã reserve xử lý theo policy.

## 4. Privacy/security test corpus

Corpus synthetic có loại secret/PII, ngôn ngữ, format, ground-truth span, action và coverage label. Không dùng credential thật. Tách development corpus và holdout để tránh detector chỉ nhớ fixture.

| Nhóm | Tình huống |
|---|---|
| Text | Email/phone/CCCD giả, connection string, PEM giả, code secret, Unicode, zero-width |
| Structured | Secret trong JSON key/value, schema description, nested tool arguments/results |
| Multimodal | Ảnh có text nhỏ/nghiêng/QR, OCR fail, EXIF, malformed file, decompression bomb |
| Input bypass | Header redaction bypass, body capture SDK, unsupported content part, encoded value |
| Output | Secret ở final text/reasoning/tool/citation, escaped characters và split SSE chunks |
| Isolation | Cross-tenant job/file/cache, client cache salt override, stale identity context |
| Fetch/network | Metadata endpoint, localhost/private IPv4/IPv6, redirect/rebinding, external callback |
| Supply chain | Artifact checksum sai, image digest sai, unreviewed remote code, debug endpoints |
| DoS | Oversized body/context/pixels, catastrophic regex, slow upload và unbounded scanner queue |

Strict mode tests assert không có content byte được release trước full output approval. Inspected-stream report residual leakage modes; không đánh dấu strict compliance. Với unsupported confidential media, expected outcome là reject.

## 5. Telemetry canary

Gắn token synthetic khác nhau vào system/user/tool argument/tool result/image OCR/output và gây error ở nhiều giai đoạn. Kiểm access/error/container logs, trace collector/sink, spend DB, audit/outbox, object store, temp files và crash-report path.

Xác nhận trước canary rằng sink đang nhận events và query đúng schema/version, tránh false clean vì trace pipeline chết. Đợi ingestion tối đa đã đo rồi tìm cả raw và các biến thể serialization có thể xuất hiện. Không tìm chỉ một redaction marker và kết luận privacy pass.

Release gate: bất kỳ canary content trong sink cấm làm fail. Báo rõ sink/time range đã kiểm và exclusions; không tuyên bố toàn bộ hệ thống không bao giờ leak.

## 6. Autoscale/controller tests

| Failure injection | Expected |
|---|---|
| Chỉ một serving + nhiều stopped workers | Failover/cooldown tính từ eligible serving set |
| Worker drain nhưng engine /health vẫn 200 | Registry readiness false, không new dispatch |
| Existing deployment endpoint/config đổi | Versioned upsert, không giữ stale config |
| Cloud create timeout sau khi đã tạo | UNKNOWN, discover operation, không blind create retry |
| Leader mất lease, process cũ còn sống | Launch boundary từ chối epoch cũ; pending operation được giữ |
| Inventory region/tag thiếu | Không delete live deployment chưa chứng minh gone |
| Boot image/checkpoint lỗi | Bounded retry, quarantine, price/budget hold visible |
| Scale-in khi stream/cancel pending | Chờ hoặc abort deadline, không kill âm thầm |
| Price missing/stale, quota unavailable | Không purchase mới; báo reason |
| Session TTL và laptop tắt | Resource được stop/terminate bởi independent mechanism |
| Persistent request tự restart | Desired=0/cancel policy ngăn tài nguyên quay lại |
| Hai model group | Scale đúng group, không dùng tổng worker count sai |

## 7. Benchmark có thể tái hiện

Mỗi run ghi: model/tokenizer/image/policy revisions, GPU topology/driver, precision/KV dtype, context/media/output distributions, temperature/sampling, concurrency/request rate, dataset synthetic/public, warm/cold state và duration.

Đo queue time, engine TTFT và client-visible first content riêng; strict DLP buffering có latency riêng. Báo TPOT, aggregate input/output throughput, p50/p95/p99, error/truncation/empty rates, OOM/preemptions, GPU/host footprint, cost thực cấp máy và cost per successful request.

Workloads: short chat, code/tools, mixed short/long prompt, vision OCR/order, multi-turn, max envelope và cancellation. Warm-prefix benchmark tách unique-prefix; random-token microbench không thay agentic workload. Không dự đoán throughput model 235B từ model 4B.

## 8. Quality và recovery gates

Quality set so precision/cache/tuning với baseline: task accuracy, OCR fidelity, image order, structured JSON validity, tool-call validity và refusal behavior. Đánh dấu statistical uncertainty/sample size; không dùng một màu ảnh hoặc một needle test để xác nhận toàn chất lượng.

Recovery evidence phải có engine crash, missing rank/host, dependency loss, DB restore và orphan cleanup. Ghi thời gian detection, drain, recreate, load, warm, route recovery; số failed requests và unsettled reservations. HA chỉ claimed sau host/AZ failure drill tương ứng.

## 9. Release checklist dạng gate

G0 approved artifacts/policy → G1 unit/integration → G2 privacy/tenant isolation → G3 small-GPU contract → G4 target hardware/quality → G5 canary rollout → G6 recovery/cost evidence. Gate nào chưa chạy phải ghi NOT VERIFIED, không coi waived là passed. Emergency waiver có owner, scope, expiry và rollback, không cho phép bypass privacy class chưa hỗ trợ.

## 10. Portfolio evidence package

Chỉ synthetic/public data: sơ đồ kiến trúc, release manifest không secrets, benchmark report, cost report, deployment recording, policy/limit demo, failure timeline, restore drill và các giới hạn chưa hỗ trợ. Video lớn cần chứng minh actual model revision/GPU topology bằng metadata an toàn; không công bố account IDs/key/private endpoints.
