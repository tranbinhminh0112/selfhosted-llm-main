# 07 — Security architecture và threat model

## 1. Tài sản và đối thủ

Tài sản: prompt/output/media, credentials, tenant metadata, model artifacts, GPU capacity, cloud budget, policy/release integrity, KV state và audit. Đối thủ gồm caller chưa auth, user hợp lệ cố vượt quyền, payload độc hại, dependency/model artifact bị cài mã, host/provider không nằm trong trust class, operator thao tác sai và controller cũ sau partition.

Mức bảo vệ phải chỉ rõ trust assumption. Encryption không ngăn root host đọc memory; private subnet không thay application authorization; prompt hệ thống không phải kho secret.

## 2. Threat-control matrix

| Threat | Boundary/control | Cách kiểm |
|---|---|---|
| Giả tenant/user header | Server identity context, strip headers, signed worker ticket | Forged header + object access tests |
| API key bị lộ | Key verifier, expiry/revoke, scopes, never log | Revocation across gateways |
| Bypass gateway gọi engine | Private/tunnel network + worker auth | Direct worker probe bị deny |
| Chèn instruction để đọc dữ liệu khác | Không cấp dữ liệu/quyền vượt scope; tool sandbox/ACL | Cross-tenant RAG/tool tests nếu bật |
| SSRF qua image URL | Fetcher allowlist, DNS/IP/redirect checks, egress policy | Metadata IP, IPv6, DNS rebinding, redirects |
| Prompt/secret lọt vào log | Producer allowlist + collector + sink canary | Text/media/tool/output/error canary |
| Supply-chain model/image | Immutable digest, checksums, provenance, dependency review | Tampered artifact blocks boot |
| DoS bằng context/ảnh/regex | Bounded CPU/RAM/bytes/tokens, queue, regex timeout | Decompression bomb và long-input test |
| Chiếm GPU/budget | Distributed limits + purchase fence + TTL | Concurrency/race/unknown launch tests |
| Cloud credential trên worker bị lấy | Worker role tối thiểu, controller-only create rights | IAM capability negative tests |
| Poisoning/cross-tenant cache | Salt server-side, pool separation, content cache off | Warm-cache isolation tests |
| Admin session compromise | MFA, re-auth, private access, least privilege, audit | Role escalation/CSRF tests |
| Debug/admin vLLM endpoint public | Prod dev mode off, route allowlist, worker auth | Enumerate/reset/debug endpoints inaccessible |

## 3. Network và transport

Public surface chỉ có inference TLS và login endpoint nếu cần. Control UI/API, DB, Redis, exporters, worker administration và LiteLLM management ở private management network/tunnel. Scrape metrics bằng workload identity/ACL, không public metrics chứa tên tenant.

AWS: security group giới hạn từ đúng gateway path; SSM là tùy chọn quản trị. Non-AWS: authenticated TLS tunnel/mTLS hoặc private networking provider; dùng public worker endpoint phải có TLS và workload authentication. Không gửi prompt qua HTTP cleartext trên Internet. NCCL/EFA/Ray ports chỉ trong replica network, không public.

Egress worker chỉ tới artifact store, secret bootstrap cần thiết và telemetry metadata sink đã approve; tách media fetcher. Runtime inference không tự gọi URL do prompt hoặc model sinh. Supply-chain downloads ở build/provision stage có allowlist, checksum và proxy khi phù hợp.

## 4. Workload và host hardening

Pin base image/engine/driver compatibility. Model mount read-only; không arbitrary user code/remote model repo. `trust_remote_code` mặc định off; khi bắt buộc, review pinned commit và ghi exception vào release. Không download script từ main rồi execute trong startup.

Container non-root khi hỗ trợ; drop capabilities, chỉ giữ IPC_LOCK hoặc IPC/shared-memory settings thật sự cần cho engine. GPU container không được gắn Docker socket/host credentials. Host IPC hoặc GPU driver làm boundary yếu hơn sandbox CPU: ghi rõ trong risk register.

Production không bật `VLLM_SERVER_DEV_MODE` chỉ để có reset/debug API. Tác vụ cache reset nằm ở authenticated control path với audit. Coredump, verbose request logs và crash uploads phải tắt/kiểm định. Patch phải build thành immutable image, không copy một Python file không version lên host rồi coi là release.

## 5. Secrets và service identities

Controller dùng provider role/key có quyền tạo/xóa đúng owned resources và budget scope. Worker chỉ pull đúng artifacts, heartbeat về controller và nhận traffic gateway; không quyền liệt kê prompt/job tenant. Scanner không provider credentials. Gateway không cloud launch role. Secret rotation có expiry, audit, deployment overlap và rollback.

Root/master key dùng bootstrap/admin emergency, không làm SDK key của user hay metrics token. Tách credential scrape metrics khỏi inference/admin. Backup secrets được mã hóa và quản lý độc lập với DB backup; không commit `.env`, cert private key hoặc account-specific identifiers trong blueprint.

## 6. Prompt injection và tools

Input DLP phát hiện sensitive information; injection detector phát hiện một số instruction nguy hiểm. Hai việc khác nhau. Không để text trong prompt quyết định identity, tool permissions, routing, file access hoặc budget.

Baseline model chỉ sinh tool-call proposal, không trực tiếp execute. Nếu thêm tool execution: sandbox riêng, allowlist capabilities, tenant-scoped credentials, không mạng nội bộ tùy ý, giới hạn runtime/output và human confirmation cho hành động theo policy. Tool result là untrusted input phải scan trước vòng inference tiếp theo. Tool call JSON hợp lệ không có nghĩa hành động được phép.

RAG extension phải authorization trước retrieval, namespace/index theo tenant và ACL tại document level. Không retrieve mọi thứ rồi trông chờ LLM/DLP quyết định ai được đọc. System prompts không chứa access token, DB password hoặc private business secrets cần giấu khỏi caller.

## 7. Denial-of-wallet và cloud boundary

Request không được trực tiếp chọn instance type hoặc tạo worker. Entitlement map model → approved capacity profiles. Một lần scale cần cost reservation, max group count, TTL và provider idempotency. Request flood từ một user chỉ được dùng allocation đã cấp; không làm controller mua máy không giới hạn.

Cloud permissions không có atomic account-wide hard spend cap. App admission fence, launch fence, stop schedule độc lập và reconciliation cùng giảm rủi ro; provider invoice delay vẫn tồn tại. Budget change tăng chi tiêu phải có actor, reason và effective ceiling.

## 8. Incident response và access review

Có emergency switches theo key/tenant/model/pool/provider, ưu tiên deny new work và drain. Quarantine host bị nghi, chuyển service status; không fallback dữ liệu nhạy cảm sang host trust yếu hơn. Audit mọi policy bypass/secret access/drain/delete nhưng không ghi payload.

Định kỳ kiểm tra orphan keys, quyền admin, provider grants, unused volumes, public ports, export credentials và release exceptions. Kết quả review là metadata và action list có owner. Review định kỳ không thay runtime enforcement.

## 9. Rủi ro còn lại

PII detection có false negative; shared accelerator có isolation giới hạn; zeroization vật lý GPU/RAM không thể hứa chỉ bằng Python cleanup; host/provider có quyền đặc biệt; streamed data không retract; third-party control API và billing có delay. Tenant có yêu cầu vượt mức này cần dedicated/attested infrastructure đã được xác minh hoặc route phải bị từ chối.
