# 04 — User, tenant, quyền truy cập và cách ly

## 1. Mô hình identity

Tenant là ranh giới tổ chức/dữ liệu. Tenant có teams, projects, users, service accounts và policy. Baseline có một tenant cá nhân nhưng ít nhất hai test principals và hai synthetic tenants để chứng minh isolation trước khi mở nhiều user.

Một user có thể thuộc nhiều tenant; mỗi credential/session có active tenant được server xác nhận từ membership. Không suy ra active tenant từ email domain hoặc body user field. Service account phải có owner, expiry/review date và phạm vi project/model cụ thể.

## 2. Credential lifecycle

| Loại | Thiết kế | Quy tắc |
|---|---|---|
| UI session | OIDC, short-lived session, protected cookie | MFA cho admin, CSRF defense, logout/revoke |
| API key | Opaque random secret, public key ID + verifier | Chỉ hiển thị secret một lần; không log Authorization |
| Workload identity | Short-lived signed token hoặc mTLS identity | audience, scope, tenant/request binding và expiry |
| Provider key | Secret manager | Chỉ controller/provider adapter được đọc |
| Break-glass | Credential riêng, hạn dùng ngắn | Reason + alert + audit; không tắt content privacy ngầm |

Lưu verifier một chiều phù hợp với high-entropy token; secret HMAC pepper trong secret manager, không cùng DB backup. Verify constant-time; rotate có overlap hữu hạn; revoked key bị từ chối theo propagation bound được đo. Key không có tên chứa email hoặc secret; metadata alias có giới hạn ký tự và độ dài để tránh log injection.

Revocation check trước dispatch; request đang chạy bị kiểm soát bởi abort mechanism và deadline. Mục tiêu propagation ban đầu ≤60s, không hứa thu hồi bytes đã phát. Khóa platform khẩn cấp phải ngăn admission và capacity purchase ngay ở trusted boundary còn hoạt động.

## 3. RBAC

| Vai trò | Quyền chính | Giới hạn |
|---|---|---|
| Platform owner | Provider/budget ceiling, platform policy, releases | Thao tác có audit và re-auth cho thay đổi rủi ro |
| Platform operator | Observe, drain, rollback release đã approve | Không mặc định đọc prompt hay tạo provider credential |
| Security operator | Detector/policy review, incident metadata | Không tự tăng cloud budget |
| Tenant admin | Membership, project keys, quota trong allocation | Không vượt tenant ceiling, không đổi provider allowlist nền |
| Team/project manager | Phân bổ quota con, đọc usage trong scope | Không xem team khác |
| User | Gọi model được cấp, xem usage của mình | Không model management, không worker endpoints |
| Service account | Gọi API trong scope cố định | Không interactive admin |
| Auditor | Đọc audit đã lọc | Không ghi policy hoặc đọc request content |

Tính năng enterprise của một sản phẩm như SSO/RBAC không được giả định có trong bản OSS. Baseline có thể dùng OIDC provider độc lập + policy application; kiểm tra license/feature khi chọn version. Không đưa master key của LiteLLM cho test user.

## 4. Authorization theo object

Mọi query cho API key, usage, job, file, batch result, model alias và policy đều cần tenant scope. Object ID đoán khó không thay authorization. API list, count, search và export phải dùng cùng rule với API get.

Tenant context được xác minh ở ingress và ràng buộc trong admission ticket. Worker không chấp nhận client header tự khai tenant. Admin acting-on-behalf có actor và subject tách biệt, lý do và thời hạn; không tạo request giả danh không có audit.

## 5. Entitlement model

Một grant gồm model alias/revision range, API capabilities, allowed region/provider, privacy class tối đa, pool isolation, max context/output/media, token/concurrency/rate allocation và effective dates. Policy hiệu lực là giao của platform → tenant → team/project → credential; deny và mức restrictive ưu tiên.

Ví dụ tenant được 32K context nhưng model chỉ có validated 16K thì limit cuối là 16K. Key hết budget không được gọi alias rẻ khác ngoài entitlement. Fallback sang model nhỏ phải được user chọn hoặc policy công bố và có response metadata.

## 6. Các mức cách ly

| Mức | Cách triển khai | Dùng cho |
|---|---|---|
| T1 — shared trusted pool | Chung engine, server-derived cache namespace, strict gateway | Lab/dữ liệu synthetic, users cùng trust domain |
| T2 — tenant pool | Replica hoặc process riêng theo tenant/security domain | Team có dữ liệu private, cần tách KV và scheduling |
| T3 — dedicated host | Host/GPU/volume/network/credential riêng | Yêu cầu isolation cao hoặc ràng buộc provider |

Process riêng trên cùng GPU không tương đương host riêng. MIG/process memory partition không tự giải quyết mọi side channel hoặc quyền root host. Khả năng tenant pool của mỗi model/provider phải được kiểm chứng.

## 7. Cache và noisy neighbor

Cache key/namespace được server tạo từ tenant security domain + model/tokenizer revision + policy transform revision. Client cache salt bị loại. Nếu engine version có cache-salt phù hợp thì kiểm chứng đường API/adapter thực sự truyền salt; nếu không, disable shared prefix cache hoặc tách pool. Không mặc định rằng tắt prefix cache xóa mọi dữ liệu GPU.

Response/semantic cache mặc định tắt. Khi bật cần namespace, TTL, invalidation, policy và output recheck; không chia sẻ response dựa trên prompt giống nhau giữa tenant. Encoder/media caches, LoRA adapters và external KV cũng phải nằm trong cùng trust policy.

Fair queue hạn chế tenant chiếm hết GPU bằng nhiều prompt rất dài. Pool cho batch có thể tách interactive. Không để concurrency trên một alias bỏ qua concurrency của cùng backend qua alias khác.

## 8. Quản trị và kiểm chứng

Onboarding tạo tenant allocation trước, rồi user/key. Offboarding revoke keys/sessions, cancel queued jobs, kiểm soát in-flight, dọn batch objects theo retention và giữ audit tối thiểu. Không “xóa user” rồi mất ownership của resource cloud còn đang chạy.

Acceptance: forged tenant headers, user ID body override, IDOR job/file, cross-tenant cache timing boundary, key revoke trên nhiều gateway, stale membership cache và race giảm quota khi đang có request. Mọi test dùng dữ liệu synthetic; kết quả được lưu không kèm secret thật.
