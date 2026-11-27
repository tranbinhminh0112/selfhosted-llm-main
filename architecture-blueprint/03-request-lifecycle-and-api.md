# 03 — Request lifecycle và API contract

## 1. Hợp đồng public

| Nhóm | Contract dự kiến | Điều kiện bật |
|---|---|---|
| Text/image chat | Chat Completions-compatible, streaming/non-streaming | Baseline đã kiểm định |
| Responses / Messages | Adapter tương thích subset được công bố | Contract tests cho đúng engine + gateway version |
| Model list | Alias và capability đã lọc entitlement | Không lộ private IP, disk path, deployment ID nội bộ |
| Usage | Metadata theo user/team có quyền | Chỉ ledger đã settled và trạng thái uncertain rõ ràng |
| Jobs/batch | Submit, status, cancel, fetch result | Tenant opt-in persistence và retention |
| Admin | User/key/policy/model/fleet/budget | Private management route và RBAC |

Không hứa toàn bộ OpenAI/Anthropic API. Các tính năng như previous response state, background execution, audio/video, hosted tools và file upload phải được capability-gate riêng. Request chứa trường chưa hỗ trợ bị từ chối rõ ràng, không drop âm thầm. Chính sách compatibility rewrite phải có audit metadata và test.

## 2. Luồng synchronous

```mermaid
sequenceDiagram
    participant U as User
    participant G as Gateway
    participant P as Policy/DLP
    participant L as Admission/Ledger
    participant S as Scheduler/Router
    participant W as Worker
    U->>G: TLS request + key
    G->>G: Bounds + authenticate + resolve tenant
    G->>P: Entitlement, input class, local scan
    P-->>G: Allowed transformed request + policy version
    G->>L: Atomic limits + durable cost reservation
    L-->>G: Admission ticket + lease + deadline
    G->>S: Queue metadata + payload handle in RAM
    S->>W: Eligible deployment + dispatch identity
    W-->>G: Generated output / usage
    G->>P: Output inspection before release
    P-->>G: Allow / redact / block
    G-->>U: Checked response or safe error
    G->>L: Idempotent settle + release slots
```

Trước scan đầy đủ vẫn có connection, byte, CPU và scan-concurrency limit để user không DoS scanner. Auth sớm từ headers; chỉ đọc body đến bound cần thiết. Media scan có work-unit budget riêng; không reserve GPU execution khi còn chờ OCR lâu.

## 3. Request state machine

RECEIVED → AUTHENTICATED → POLICY_APPROVED → RESERVED → QUEUED → DISPATCHED → GENERATING → OUTPUT_CHECKED → COMPLETED.

Các nhánh terminal: REJECTED, EXPIRED_BEFORE_DISPATCH, CANCELLED_CONFIRMED, BLOCKED_OUTPUT, FAILED_CONFIRMED và EXECUTION_UNCERTAIN. Lease/resource release không được phụ thuộc duy nhất vào HTTP connection còn mở. Một request có thể completed upstream nhưng không deliver được cho client; ledger ghi cả execution và delivery status.

- Được retry tự động ở bước chưa dispatch, hoặc khi worker xác nhận chưa bắt đầu và chưa phát byte nào, trong giới hạn retry budget.
- Sau DISPATCHED mà không biết trạng thái, ưu tiên query/abort attempt trước; nếu retry thì ghi attempt mới và chịu khả năng duplicate compute.
- Sau khi phát một byte output, không tự chạy lại toàn request rồi nối vào stream cũ.
- Hoàn thành lease không đồng nghĩa model process đã dừng. Resource slot chỉ được tái sử dụng theo worker confirmation/epoch fencing.

## 4. Streaming

SSE giữ event ordering, event ID/finish semantics theo protocol. Gateway heartbeat không chứa model output và chỉ dùng khi client/protocol cho phép. Kết nối upstream có timeout connect ngắn hơn tổng deadline; output gate có bound RAM và wall-clock riêng.

Hai delivery mode:

1. **strict-buffered:** thu toàn bộ candidate response, kiểm tra và validate cấu trúc trước khi phát. Route có thể từ chối streaming với reason code, hoặc trả buffered SSE sau scan nếu API đã công bố. Không giả vờ có TTFT streaming tức thì.
2. **inspected-stream:** detector hỗ trợ incremental, giữ overlap/structured field buffers, scan trước phát. Đây là mức bảo vệ best-effort cho loại dữ liệu đã cho phép; không bảo đảm bằng full-response scan.

Tool calls phải buffer toàn arguments JSON trước khi cho downstream thực thi. Strict mode cũng giữ toàn reasoning/output parts trong boundary; raw reasoning không được đi tới user hoặc telemetry chỉ vì nó không phải final answer.

Chỉ nhận HTTP status cho phép trước headers được commit. Khi lỗi xảy ra sau đó, kết thúc bằng terminal event đã document và đóng kết nối; không thể đổi HTTP 200 đã gửi thành 503. Client phải phân biệt complete và interrupted.

## 5. Cancellation và disconnect

Client disconnect, job cancel, revoke khẩn cấp hoặc deadline → gửi abort theo request/attempt ID → chờ worker ack → ghi usage cuối → release GPU slot. Nếu engine không hỗ trợ abort đáng tin cậy, đánh dấu slot đang giữ đến khi sequence kết thúc hoặc replica bị reset; profile đó có khả năng cancellation hạn chế.

Client disconnect không được làm xuất hóa đơn user hai lần hoặc refund toàn bộ compute đã thực hiện. Policy charge được công bố: quota đo tài nguyên thực dùng; invoice thương mại nếu có là module riêng, chưa thuộc baseline.

## 6. Idempotency và retry

Idempotency key scoped theo tenant + principal + API action, có TTL, không dùng làm access token. Lưu keyed HMAC của canonical request với server secret để phát hiện key trùng payload khác; không lưu hash prompt trần có thể dò từ điển. HMAC cũng là dữ liệu hạn chế, không ghi vào metrics.

Trong chế độ zero-persistence, hệ thống có thể trả status của attempt cũ nhưng không phát lại nội dung response đã mất. Không quảng cáo exactly-once inference hoặc stream resume nếu không có durable result store và engine semantics tương ứng.

## 7. Multimodal, tool và dữ liệu dài

- Giới hạn bytes encoded/decoded, pixels, frames, số ảnh, CPU time và tổng token sau template; min output headroom phải còn.
- Media fetcher kiểm DNS/IP trước và sau redirect, chặn private/link-local/metadata endpoints, giới hạn redirects; preferred upload inline hoặc object được ownership kiểm chứng.
- Ảnh hết scan coverage thì strict route reject; gửi pixel gốc cùng OCR đã redact không được coi là sanitization.
- Tool definitions, description, arguments, result, system/developer text đều là input cần scan. Schema code không tự được miễn DLP.
- Baseline không tự cắt ảnh cũ hoặc truncate context. Client opt-in trim policy mới được phép; response metadata cho biết đã biến đổi, không chứa vị trí nhạy cảm chi tiết.
- Lấy tokenizer, chat template và media token estimator từ model revision; final check authoritative tại worker. Sai estimate → safe rejection và reconcile reservation, không gửi chuỗi traceback.

## 8. Error taxonomy

| Mã public | Nghĩa | Retry |
|---|---|---|
| 400/422 | Schema/capability/unsupported parameter | Sửa request |
| 401/403 | Credential/entitlement/ownership | Không tự đổi key hoặc tenant |
| 413 | Body/media/pixel bound | Giảm payload |
| 422 + policy_violation | Input/output bị chặn trước response commit | Sửa nội dung theo thông báo trung tính |
| 429 | Rate/concurrency/tenant allocation/queue full | Retry-After có bound |
| 503 | No healthy capacity, cold start vượt deadline, dependency unavailable | Retry-After nếu biết; không đoán “15 phút” cố định |
| 504 | Deadline exhausted | Không retry mù nếu execution uncertain |
| 202 | Job đã nhận durable | Chỉ batch/async opt-in, có job ID |

Public error chỉ có stable reason, request ID và remediation an toàn. Không có matched secret, upstream raw error, private topology hay engine stack. Full internal error cũng phải serialize bằng allowlist; không “giấu khỏi user nhưng vẫn lưu nguyên lỗi”.
