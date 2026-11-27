# 00 — Yêu cầu, phạm vi và use case

## 1. Mục tiêu sản phẩm

Xây một dịch vụ inference LLM/VLM tự vận hành, có thể giải thích và chứng minh được từ lúc user được cấp quyền đến khi GPU bị thu hồi. Người dùng gồm chủ project, user thử nghiệm, team có quota riêng và service account. Mục tiêu ban đầu là portfolio và lab cá nhân; production là cấu hình mở rộng có gate, không phải trạng thái mặc nhiên.

Đơn vị phục vụ là model deployment đã được phê duyệt. Không cho user tùy ý cung cấp model path, container image hoặc địa chỉ upstream.

## 2. Các cấp triển khai

| Cấp | Quy mô | Hành vi cam kết | Giới hạn được công bố |
|---|---|---|---|
| L0 — local simulation | Không GPU hoặc worker giả lập | Kiểm tra user, policy, accounting và reconcile | Không có bằng chứng performance model |
| L1 — personal lab | 1 hub, 1 worker, model nhỏ | End-to-end, scale-to-zero, tự phục hồi có giới hạn | Không HA; mọi dữ liệu dùng cho demo là synthetic |
| L2 — large-model showcase | 1 node nhiều GPU, 200–235B theo profile | Model loading, TP/EP phù hợp, benchmark và fault recovery | Theo phiên có TTL, không nhận SLA luôn online |
| L3 — shared service | Nhiều user, ít nhất 2 replica khi cần availability | Tenant isolation, distributed limits, audit, alert, backup | Capacity và cost đã được owner phê duyệt |
| L4 — HA/regulated design | Dự phòng gateway/state/capacity, pool riêng khi cần | Có RTO/RPO đã diễn tập và residency được chứng minh | Cần review chuyên biệt; không tự nhận chứng chỉ tuân thủ |

Một L1 hoàn chỉnh có thể chứa đầy đủ luồng policy và failure handling của L3, nhưng không có cùng mức availability. Tài liệu và UI phải phân biệt rõ hai điều này.

## 3. Yêu cầu chức năng

| ID | Yêu cầu | Tiêu chí tối thiểu |
|---|---|---|
| F01 | Text chat và VLM ảnh | Kiểm tra semantic nội dung ảnh, không chỉ HTTP 200 |
| F02 | Streaming và non-streaming | SSE đúng protocol, cancellation đi tới engine |
| F03 | User/team/project/service account | Request luôn có tenant và principal đáng tin cậy |
| F04 | API keys và đăng nhập admin | Key có scope, expiry, revoke; admin có MFA |
| F05 | Model catalog và entitlement | User chỉ thấy và gọi alias được cấp |
| F06 | RPM/TPM/concurrency/context/image limits | Áp dụng toàn cục qua nhiều gateway |
| F07 | Ngân sách token và cloud | Reservation, settlement, cloud purchase fence |
| F08 | DLP input/output | Policy theo class dữ liệu, detector có version |
| F09 | Privacy telemetry | Không lưu content, kể cả exception và callback |
| F10 | Autoscaling theo model | Scale replica nguyên nhóm GPU, có cold-start handling |
| F11 | Recovery và draining | Readiness khác liveness; state machine rõ |
| F12 | Usage/cost attribution | Phân biệt giá nội bộ với hóa đơn cloud thực tế |
| F13 | Release/rollback | Pin artifact, canary, checkpoint semantic tests |
| F14 | Batch/job dài | Chỉ bật với storage và retention được opt-in |
| F15 | External fallback | Deny mặc định, opt-in theo tenant và dữ liệu |

## 4. Yêu cầu phi chức năng

- Security: authorization ở mọi object; worker chỉ nhận request đã được gateway tin cậy; management API không nằm trên public inference route.
- Privacy: zero content persistence mặc định; giữ metadata tối thiểu; memory/cache cũng được coi là dữ liệu nhạy cảm.
- Reliability: không giả định retry sau khi đã stream là an toàn; kiểm soát duplicate compute và uncertain settlement.
- Scalability: demand đo bằng công việc đang chờ và khả năng phục vụ, không chỉ GPU utilization.
- Portability: provider adapter có contract và capability discovery; không hứa mọi provider có cùng tính năng.
- Cost: compute idle, boot, retry, scan ảnh và storage đều nằm trong ngân sách.
- Maintainability: một source of truth cho config; docs/box/repo drift được phát hiện.
- Auditability: mọi đổi quyền, policy, model, replica và budget có actor, version, reason và timestamp; không kèm prompt.

## 5. Ma trận tình huống bắt buộc

| Tình huống | Quyết định thiết kế | Tài liệu chính |
|---|---|---|
| Nhiều user gọi cùng model | Fair scheduling, distributed admission, shared hoặc dedicated pool theo trust | 04, 05, 08 |
| User gọi model đắt chưa được cấp | Từ chối trước upload lớn, không tự downgrade/upgrade | 03, 04 |
| User đưa API key trong code | Detector theo loại secret; block/redact theo policy | 06, 07 |
| Ảnh có PII hoặc QR chứa secret | Decode/OCR riêng, quality gate, strict route từ chối nếu coverage không đủ | 06 |
| Tool argument có secret | Scan cả input và output tool arguments; không execute tool tại inference tier | 03, 06 |
| Output nhạy cảm bị chia qua SSE chunks | Strict mode giữ toàn output; streaming hạn chế chỉ là mức bảo vệ thấp hơn | 06 |
| Scanner hỏng | Request mới fail-closed; output chưa được kiểm tra không phát ra | 06, 13 |
| Model alias đổi sang backend ngoài | Authorization/residency mới, không fallback ngầm | 04, 07 |
| Hết GPU hoặc cold start lâu | Bounded queue, deadline, 202 cho job opt-in hoặc 503/429 phù hợp | 03, 09 |
| Budget hết giữa nhiều request đồng thời | Reservation durable trước dispatch, không chỉ cộng tiền sau response | 05 |
| Spot notice, engine OOM, GPU chết | DRAINING/UNHEALTHY, abort/reconcile, recreate replica nếu còn budget | 09, 13 |
| Redis hoặc DB mất | Từ chối admission mới; xử lý request đã reserve theo failure policy | 05, 10 |
| Tenant cố xem job/log của người khác | Server-side tenant scope và object-level authorization | 04, 10 |
| Provider API timeout sau launch | Reconcile theo operation ID, không launch lại mù | 09, 18 |
| Reboot xóa NVMe | Restore pin đúng checkpoint, xác minh rồi mới readiness | 08, 11 |
| Quota cloud thiếu dù còn tiền | Báo capacity/quota blocked; không loop mua tài nguyên | 09, 17 |
| Muốn training/fine-tune | Pipeline riêng, không dùng inference pool; nằm ngoài baseline | 08, 16 |

## 6. Những gì không được hứa

Không bảo đảm phát hiện 100% PII, chống toàn bộ prompt injection, không thể thu hồi bytes đã stream, không có transaction chung xuyên cloud provider và DB, không checkpoint được mọi decode đang chạy. Model nhỏ không chứng minh hiệu năng model lớn. Encryption at rest không làm GPU operator hoặc root host mất khả năng truy cập dữ liệu đang xử lý.

## 7. Thước đo thành công

Mỗi milestone có báo cáo acceptance và evidence; chỉ dùng dữ liệu synthetic cho public showcase. Tiêu chí tuyệt đối trong test boundary: không cross-tenant object access, không request bị dispatch khi thiếu reservation, không nhận raw content trong sink được kiểm tra, không một controller cũ được mua thêm capacity sau khi mất lease. Chất lượng detector và latency được báo bằng số đo cùng tập dữ liệu, không bằng tính từ “an toàn” hoặc “nhanh”.
