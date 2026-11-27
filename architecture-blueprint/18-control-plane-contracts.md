# 18 — Entity, event và service contracts

Các bảng dưới đây là logical data contracts để lập schema/API sau này, không phải DDL, JSON schema hoặc code triển khai. Mọi write có schema version và server-generated timestamp. ID opaque không mang email, prompt hoặc secret. Tenant ownership luôn được server xác minh.

## 1. Entity catalog

| Entity | Fields quan trọng | Invariant |
|---|---|---|
| Tenant | ID, status, parent policy, allocations, residency, retention | Không hạ platform floor |
| Principal | ID, kind, identity issuer/subject, status | Không dùng display name làm identity |
| Membership | tenant/principal/role/project, effective dates | Scoped role, revoke có version |
| Credential | key ID, verifier, owner, scopes, expiry, revocation epoch | Không lưu raw API key |
| PolicyBundle | ID/version/digest, owner, effective time, rules, approval | Immutable version; deny-safe khi unsupported |
| DetectorBundle | detector/model versions, languages, coverage, thresholds, validation report | Unknown coverage không thành clean |
| ModelRelease | alias target, weights/tokenizer/image digests, patches, capabilities, validated envelope | Alias pointer đổi có version; artifact immutable |
| HardwareProfile | GPU topology/count/VRAM, CPU/RAM/disk, provider constraints | Tổng VRAM không thay per-rank validation |
| ModelPool | release, privacy domain, region/provider allowlist, min/max, budget, service tier | One policy-compatible eligible set |
| Replica | ID, pool, desired generation, observed boot epoch/state, host resource, heartbeat | READY phải match desired release và lease |
| ProviderOperation | ID, action, resource refs, spec digest, fencing epoch, status, idempotency | UNKNOWN không bị blind retry create |
| Budget | scope, currency/unit, period, allocation, used, reserved, uncertain, revision | Fixed precision; effective limits theo hierarchy |
| Reservation | request/attempt hoặc operation ID, bound, state, lease/deadline, pricing revision | Commit trước dispatch/purchase |
| RequestRecord | IDs, trusted scopes, release/policy, timing/status, estimates/usage | Chỉ metadata, không body/raw errors |
| Attempt | parent request, dispatch ID, replica/epoch, execution/delivery states, usage evidence | Nhiều attempt có cost riêng |
| UsageEvent | unique ID, attempt, token/work usage, quality of estimate, pricing version | Idempotent settlement |
| Job | tenant/project, object refs, state, deadline, retention | Opt-in persistence và object authorization |
| AuditEvent | actor/subject/action/target/version/reason/outcome | Metadata allowlist; không payload diff nhạy cảm |

## 2. Trusted request context

Các trường: request ID, attempt ID, principal/credential ID, tenant/project, entitlement revision, model release, privacy class, allowed pools/providers/regions, output delivery mode, token/media bounds, deadline, reservation ID và trace ID. Field provider URL/key không do client cung cấp.

Context không được chứa raw prompt để tiện debug. Payload handle là reference tới bounded content buffer trong process/trust zone; không ghi vào public API. Nếu chuyển giữa service phải là protected transport, scoped handle và không có quyền đọc chéo tenant. Headers nội bộ bị strip ở ingress và ký/ràng buộc bằng workload identity khi vượt process boundary.

## 3. Admission ticket và dispatch lease

Ticket bind request/attempt, tenant privacy domain, authorized model/pool, limits, policy digest, reservation ID, gateway workload identity, issued/expiry và fencing epoch. Worker xác minh audience/resource identity, replay state và deadline trước nhận. Không cho một ticket model nhỏ gọi model lớn hoặc chạy sau khi budget session hết hạn.

Không đưa full policy document hay secrets vào ticket. Clock skew được bound; expiration quá lệch phải fail và alert, không disable expiry. Ticket signature key rotation có overlap ngắn. Nếu ticket bị replay mà engine vẫn chạy attempt cũ, worker trả existing status thay chạy thêm.

## 4. Worker registration/heartbeat

Register: provider resource proof, ownership, pool/release digests, hardware facts, boot epoch, protected endpoint, capabilities và preflight outcome. Heartbeat: monotonic sequence, state, readiness/drain reason, active attempt count, metrics freshness, lease expiry, config digest và error class enum.

Controller từ chối endpoint tùy ý ngoài owned network/approved enrollment, duplicate epoch hoặc release mismatch. Heartbeat cũ đến trễ không ghi đè generation mới. Agent không được tự tăng desired replicas hay budget.

## 5. Router deployment view

View keyed theo pool + replica ID + boot epoch, có endpoint identity, model release, capacity envelope, state/freshness và policy compatibility. Upsert toàn desired shape/version, không chỉ add nếu ID chưa có. Delete cần confirmed gone/retired ownership, không suy từ một lần inventory rỗng.

Circuit breaker là observed health hint, không thay authorization/readiness. Cooldown/fallback count dùng eligible healthy replicas trong cùng group và privacy policy. Router không un-drain vì engine health 200. Static config template không đồng thời là một route có IP live cũ.

## 6. Event envelope

Fields chung: event ID, schema version, entity ID, entity version, tenant scope nếu có, actor/service, timestamp UTC, correlation ID, causation ID, reason enum và safe payload fields. At-least-once delivery; consumer deduplicate và reject stale versions. Event order tổng thể không được giả định; per-entity version để reconcile.

| Event | Producer | Consumer | Nội dung cho phép |
|---|---|---|---|
| CredentialRevoked | Identity/control | Gateway/worker abort coordinator | Key ID/epoch/effective time |
| PolicyPublished | Control | Policy/gateway/controller | Digest/version, affected scopes |
| RequestReserved | Admission | Scheduler/accounting | Reservation IDs và resource bounds |
| AttemptDispatched/Terminal | Scheduler/worker | Ledger/reconciler | Attempt/replica/epoch, state, usage |
| DLPDecision | Scanner/gateway | Security metadata sink | Class/action/types/count/version, không spans |
| CapacityRequested | Controller | Provider adapter | Model/hardware/TTL/budget hold |
| ProviderOperationObserved | Adapter | Controller/finance | Resource states, unknown/confirmed |
| ReplicaReady/Draining/Failed | Worker/controller | Router/scheduler/alerts | State/version/readiness/reason |
| UsageSettled/Adjusted | Accounting | Usage UI/finance | Amounts/units/status, không content |
| SessionExpired | Lifecycle guard | Controller/adapter | Scope/deadline, desired=0 intent |

## 7. Ordering, deduplication và uncertainty

DB mutation + outbox cùng transaction. Consumer publish failure không làm rollback inference đã chạy; ledger xử lý idempotent khi event tới lại. Một event terminal đến trước event dispatched do network vẫn phải reconcile với attempt journal, không bỏ qua rồi refund.

Provider API không nằm trong DB transaction. Native idempotency token ưu tiên; khi không có, persist operation trước call, mark UNKNOWN nếu không rõ, discover theo ownership/operation labels, không tự create lần hai để “chắc”. Không bảo đảm exactly-once cloud compute; journal và budget hold làm duplicate risk nhìn thấy và có bound.

Worker terminal usage là evidence, không client-provided bill. Worker bị compromise hoặc thiếu token count cần quality flag và reconciliation; không tin header user gửi usage=0. Deadline hết không chứng minh resource đã ngừng chạy.

## 8. Concurrency control

Control writes dùng optimistic version/precondition để hai admin không overwrite policy. Budget reservation dùng DB isolation/conditional updates và unique operation keys. Leader lease có fencing, launch broker kiểm epoch và holds tại action boundary. Cloud request đang trên đường có thể hoàn thành sau lease expiry; operation đã authorize vẫn phải được inventory/charged, không biến mất vì đổi leader.

Không giữ lock lâu xuyên model load hoặc provider API. Long operation được journal bằng steps/state và retry policy; mọi bước destructive có ownership proof.

## 9. Failure semantics của control APIs

Read status trả data freshness và source. Mutation trả operation ID khi asynchronous, không “success” trước cloud transition được xác nhận. Retry cùng idempotency key không tạo operation mới. 409 cho stale revision/conflicting key; 403 cho ngoài scope; 503 cho state dependency không đáp ứng. Public control errors không chứa provider credential/raw HTTP payload.

## 10. Audit minimum

Ghi actor, acting subject, action, affected resource IDs, before/after version/digest, bounded safe summary, reason, approval/waiver reference và outcome. Không ghi toàn policy diff nếu diff chứa recognizer denylist có secret hoặc template chứa confidential text. Audit storage quyền append/retention riêng; platform owner kiêm operator ở lab vẫn phải đi qua cùng action path để demo được.
