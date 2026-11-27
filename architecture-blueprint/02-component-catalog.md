# 02 — Catalog component và trách nhiệm

Các component dưới đây là logical boundaries. Baseline có thể gộp 02–07 thành một gateway application với LiteLLM adapter nội bộ. Không cần một network hop cho mỗi hàng. Một component phải có đúng owner cho từng quyết định; nhiều lớp có thể kiểm tra lại nhưng không được tự reserve tiền hai lần.

## 01. Edge / reverse proxy

- **Mục đích:** TLS, chuẩn hóa headers, connection/byte limits, bảo vệ trước khi parse payload lớn.
- **Input/output:** HTTP không tin cậy → request với request ID do server sinh. Giới hạn method/path/content type; admin endpoints không public.
- **State:** TLS material, bounded connection counters; không có user prompt store.
- **Security:** strip identity, cache-salt, tracing-baggage và redaction-bypass headers từ client. Không access log query string/body; disable request body spool ra disk trong privacy mode.
- **Lỗi:** upstream timeout trả code trung tính; không dump HTML traceback. Readiness của edge không thay readiness model.
- **Evidence:** payload quá lớn bị chặn; header spoof bị loại; canary không xuất hiện trong access/error/temp files.

## 02. Identity và credential verifier

- **Mục đích:** xác định user/service account và tenant, không suy ra từ body.
- **Interface:** OIDC cho UI; opaque API key cho SDK; context đã xác thực chuyển xuống policy.
- **State:** salted/HMAC verifier của key, key ID, scope, expiry, revoked status; issuer/JWKS trust config.
- **Lỗi:** chưa xác thực 401; principal hợp lệ thiếu quyền 403; DB/cache không xác minh được thì không dispatch mới.
- **Evidence:** revoke propagation có bound; key user A không gọi tài nguyên tenant B.

## 03. Policy / entitlement engine

- **Mục đích:** quyết định ai được dùng model nào, dữ liệu nào, provider/region nào và output mode nào.
- **Interface:** trusted context + catalog revision → signed/immutable decision gắn policy version và reason code.
- **State:** policy bundle versioned; deny overrides; không lưu matched sensitive text.
- **Lỗi:** conflict chọn restrictive result; thiếu rule hoặc policy expired thì deny cho request mới.
- **Evidence:** mọi route/fallback được kiểm tra cùng rule; user không tự chọn chế độ privacy yếu hơn mức tenant yêu cầu.

## 04. Input DLP và media processor

- **Mục đích:** phân loại secret/PII trước khi prompt tới engine hoặc provider.
- **Interface:** text/tool/schema/media → nội dung allowed đã biến đổi hoặc decision block. Không gọi dịch vụ bên ngoài để scan mặc định.
- **State:** detector versions, threshold theo class; tokenization mapping tạm trong RAM nếu được bật.
- **Lỗi:** unsupported language/media, OCR lỗi, scan timeout tạo kết quả riêng, không được đánh dấu “clean”. Strict route từ chối.
- **Evidence:** corpus synthetic tiếng Việt/Anh, Unicode, secret trong code/tool args, ảnh/QR và malformed media.

## 05. Admission / distributed limits

- **Mục đích:** cấp quyền dùng tài nguyên trước inference: rate, token, concurrency, queue slot, cost reservation.
- **Interface:** normalized request cost estimate + policy → admission lease hoặc rejection reason.
- **State:** Redis atomic counters; PostgreSQL budget reservations; request state machine và reconciliation metadata.
- **Lỗi:** fail-closed admission mới khi state không xác định; trả reservation nếu thất bại trước dispatch; uncertain execution không refund mù.
- **Evidence:** 100 request đồng thời qua nhiều gateway không vượt scope budget/slot theo invariant đã định nghĩa.

## 06. Queue và scheduler

- **Mục đích:** fair queuing giữa tenant, bảo vệ model khỏi overload, quản lý deadline/cold start.
- **Interface:** admission ticket + sanitized payload handle → dispatch tới một replica hợp lệ.
- **State:** interactive queue payload ở RAM có TTL; Redis chỉ giữ metadata/order. Batch persistence opt-in qua object store.
- **Lỗi:** gateway crash làm mất interactive job trả thất bại, không replay vô hạn; expired job không giữ GPU slot.
- **Evidence:** tenant gửi prompt dài không làm starvation toàn bộ; queue có giới hạn bytes lẫn số lượng và độ tuổi.

## 07. LiteLLM adapter / router

- **Mục đích:** chuyển protocol, chọn deployment trong eligible set, chuẩn hóa usage và lỗi.
- **Interface:** admission-approved request → OpenAI-compatible engine API; Anthropic/Responses chỉ bật khi profile có contract tests.
- **State:** deployment view, cooldown/circuit breaker, shared Redis cần thiết cho nhiều instance.
- **Security:** management API private; không cho caller pass upstream URL/key; callbacks không nhận quyền export content.
- **Lỗi:** retry trước bytes đầu theo quota retry; sau khi đã phát output thì báo interrupted. Không tự nâng model, region hoặc external fallback.
- **Evidence:** protocol matrix, reasoning/tool arguments, errors sanitization, cancellation propagation. Không mặc định cho rằng hook nào cũng chạy trên mọi endpoint.

## 08. Output policy gate

- **Mục đích:** thực thi policy trên text, tool arguments, citations và các output part trước client.
- **Interface:** upstream stream hoặc response → checked output hoặc safe block response.
- **State:** buffer RAM giới hạn, scanner state, terminal status. Không lưu reasoning thô.
- **Lỗi:** scanner chết/timeout thì ngừng phát thêm; strict mode chưa phát nội dung nào. Stream đã gửi không thể thu hồi.
- **Evidence:** secret chia qua nhiều chunk, escape JSON, Unicode, tool-call fragments, size/time overflow.

## 09. Model catalog / release registry

- **Mục đích:** một nguồn sự thật cho model alias, profile, weights/tokenizer/image digest và benchmark envelope.
- **Interface:** release approved → immutable deployment spec; gateway nhận capability và tokenizer reference.
- **State:** revisions, approvals, rollout, rollback target; alias pointer có version.
- **Lỗi:** image/weights mismatch ngăn readiness. Model retired bị chặn admission mới.
- **Evidence:** cùng release dựng được từ host sạch; profile có capacity envelope và compatibility report.

## 10. Worker ingress / lifecycle agent

- **Mục đích:** kiểm tra gateway identity và dispatch lease, drain, heartbeats, abort requests và giám sát engine.
- **Interface:** protected inference, liveness, readiness, metrics và private control RPC.
- **State:** active request IDs, boot epoch, release digest, drain deadline; không giữ provider account key trên worker.
- **Lỗi:** mất điều phối: không nhận request mới sau lease expiry; request hiện có hoàn tất hoặc abort theo deadline. Agent restart phải reconcile engine đang tồn tại trước khi nhận lại.
- **Evidence:** direct unauthenticated request bị chặn; drain làm readiness fail nhưng liveness/metrics vẫn đúng.

## 11. Inference engine và GPU replica

- **Mục đích:** load weights, batching, prefill/decode, tensor/expert parallel phù hợp.
- **Interface:** API nội bộ đã giới hạn, abort capability nếu engine hỗ trợ; metrics không có prompt.
- **State:** weights, tokenizer, KV/encoder cache, compile cache, in-flight sequence; các cache có dữ liệu phải tách theo privacy domain.
- **Lỗi:** một rank chết làm replica unhealthy; restart nguyên nhóm nếu không chứng minh được recovery riêng rank. Không dùng /health thay semantic canary.
- **Evidence:** text/image/tools, OOM envelope, long context, cache correctness và multi-GPU topology.

## 12. Fleet controller và provider adapters

- **Mục đích:** reconcile desired/observed capacity theo demand và budget, quản lý create/drain/delete.
- **Interface:** model capacity intent → provider operation có ID; inventory → observed state có freshness.
- **State:** leader lease/fencing epoch, operation journal, cloud cost reservations, owned resource tags.
- **Lỗi:** cloud API uncertain thì discover trước retry; không thấy resource trong inventory hẹp không đồng nghĩa resource đã mất.
- **Evidence:** controller crash giữa launch và persist không mua thêm máy; stop/terminate không đụng tài nguyên ngoài ownership.

## 13. Control API / admin UI

- **Mục đích:** user/team/key/model/policy/budget management và service status.
- **Interface:** MFA/RBAC protected API, change preview, revision conflict handling, audit event.
- **State:** chỉ persisted qua DB; không có backdoor sửa trực tiếp request tenant.
- **Lỗi:** DB unavailable thì read-only nếu snapshot hợp lệ; thao tác mua capacity hoặc tăng quyền không hoạt động offline.
- **Evidence:** tenant admin không thành platform admin; đổi privacy policy có approval/reason theo vai trò.

## 14. State, artifact và telemetry services

| Component | Vai trò | Điều không được làm |
|---|---|---|
| PostgreSQL | User metadata, desired state, reservations, ledger, audit outbox | Lưu prompt vào JSON metadata không được kiểm soát |
| Redis riêng cho platform | Rate/concurrency coordination, scheduling metadata, leases | Là nguồn duy nhất của ngân sách tiền; trộn với Redis Langfuse |
| Object store / registry | Model artifacts, optional encrypted batch data, backups, evidence | Public bucket hoặc dùng signed URL như authorization tenant |
| Secret manager | Provider credentials, signing keys, DB credentials | Truyền provider credentials vào model context hoặc user container |
| Prometheus/DCGM/host exporter | Latency, queue, GPU, host, controller, budgets | Gắn email, API key, prompt, request ID vào label cardinality cao |
| Trace collector | Metadata waterfall được allowlist | Auto-capture bodies, raw exceptions, SDK payloads |
| Alert manager / external check | Thông báo và kiểm tra khi cả hub chết | Chỉ alert qua chính service đang hỏng |
| Backup/reconciliation job | Restore drill, ledger repair, orphan resource inventory | Tự xóa tài nguyên không chứng minh được ownership |

## 15. Ownership baseline

Chủ project giữ platform-admin và cloud budget owner; test users chỉ tenant-user. Service account gateway không có quyền tạo máy; controller không cần đọc prompt; scanner không có key cloud; worker không có quyền quản lý user; telemetry operator không đọc content. Một cá nhân có thể kiêm nhiều vai trò nhưng credential và service permissions vẫn tách biệt để kiểm thử được blast radius.
