# 06 — Bảo mật prompt, sensitive information và DLP

## 1. Ba mục tiêu khác nhau

| Mục tiêu | Kiểm soát | Điều không được suy diễn |
|---|---|---|
| Không ghi nội dung vào telemetry | Allowlist fields và sink canary | Không có nghĩa model chưa thấy secret |
| Hạn chế dữ liệu đi vào model | Input DLP, local processing, provider policy | Không có nghĩa output chắc chắn sạch |
| Hạn chế dữ liệu trả ra | Output DLP và release gate | Không bảo đảm phát hiện mọi biểu diễn của secret |

Theo policy repo hiện tại, baseline giữ **metrics/metadata only**. Prompt/output đã redact vẫn là content và không được persist vào tracing mặc định. Việc kiểm tra dữ liệu nhạy cảm xử lý cục bộ trong RAM trước khi xuất kết quả; không cần lưu nguyên prompt để làm DLP.

## 2. Phân lớp dữ liệu và policy route

| Class | Ví dụ | Input | Output/placement |
|---|---|---|---|
| PUBLIC | Synthetic demo, dữ liệu công khai | Scan và allow | Shared pool được phê duyệt |
| INTERNAL | Code/tài liệu nội bộ thông thường | Scan, enforce tenant policy | Provider/region allowlist, no content telemetry |
| CONFIDENTIAL | PII, thông tin khách hàng, nội dung kinh doanh riêng | Redact hoặc block theo loại | Strict output, tenant pool nếu policy yêu cầu |
| RESTRICTED | Private key, access token sống, dữ liệu cấm lên host thuê | Block hoặc chỉ route enclave/dedicated đã approve | Không external fallback; unsupported route phải reject |

Class cuối được server quyết định từ tenant floor + detector evidence + route capability. Client có thể yêu cầu strict hơn, không được tự khai PUBLIC để hạ mức. Nếu không xác định được class hoặc scanner coverage, strict policy chọn block; kết quả “unknown” không phải “clean”.

## 3. Phạm vi scan input

Scan tất cả content-bearing fields trong schema đã chuẩn hóa: system/developer/user/assistant history, tool definitions/descriptions, tool-call arguments, tool results, Responses input items, filenames nếu được đưa vào model, OCR text, retrieval snippets và attachment metadata liên quan. Decode JSON escapes/Unicode theo bounded normalization, không mở rộng zip/base64 vô hạn.

Các header và URL có thể chứa secret; chúng không được ghi log. Token Authorization dùng để auth không được chuyển vào prompt. JSON key có thể chứa thông tin nhạy cảm như value; generic metadata map không được bỏ qua.

Không scan bằng cách gọi model bên ngoài chứa nguyên nội dung cần bảo vệ. Optional semantic detector phải chạy ở trust boundary tương ứng và có compute/timeout budget.

## 4. Detector pipeline

1. Schema-aware extraction, language/type identification và bounded canonicalization.
2. Deterministic recognizers: credential formats, private key blocks, connection strings, email/phone/account patterns; checksum/context khi phù hợp.
3. Local entity recognizer, chẳng hạn Presidio với recognizer bổ sung cho tiếng Việt và domain. Không mặc định một NLP model tiếng Anh xử lý tốt CCCD/tên/địa chỉ tiếng Việt.
4. Entropy/context rules cho secrets trong code; high entropy không đủ để block mọi hash hoặc UUID.
5. Optional local classifier cho dữ liệu kinh doanh không có regex; quyết định phải đo false positive/negative và được version hóa.
6. Merge overlapping spans, ưu tiên risk cao; transform hoặc reject; scan lại payload biến đổi.

Detector không phải permission engine. Số thẻ giả trong test có thể được đánh dấu bằng synthetic fixture policy riêng; user không tự gắn “test” để bypass. Không gọi API kiểm tra credential sống trừ quy trình được duyệt riêng vì có thể làm lộ hoặc sử dụng secret.

## 5. Action theo loại

| Loại finding | Mặc định đề xuất | Lý do |
|---|---|---|
| Private key / live-looking auth token | Block, thông báo rotate nếu phù hợp | Không cần đưa credential vào LLM để debug |
| Email/phone/name ở task không cần định danh | Replace bằng placeholder nhất quán trong request | Giảm dữ liệu mà vẫn giữ cấu trúc task |
| Account/payment/identity number | Block hoặc mask theo tenant rule | Thiệt hại nếu false negative cao |
| Password trong connection string | Redact credential, giữ cấu trúc nếu task cho phép | Vẫn hữu ích cho debugging |
| Unknown high-entropy string | Local classifier/rule review, theo class | Tránh phá mã nguồn chứa hash hợp lệ |
| Prompt injection suspect | Restrict tools/route hoặc reject theo risk | Không coi classifier là boundary duy nhất |

Public error chỉ nêu loại policy tổng quát và request ID; không echo matched value hoặc span xung quanh. Security event lưu detector ID/version, action, class, counts và latency; không lưu matched text, unkeyed fingerprint hoặc base64 ảnh.

## 6. Redaction và tokenization

**Irreversible redaction** là baseline: placeholder có kiểu và chỉ nhất quán trong request. **Reversible tokenization** là extension: mapping có độ nhạy như dữ liệu gốc, ở RAM tenant/request-scoped, TTL gắn deadline, không vào Redis/DB/log. Mapping mất thì không de-tokenize; không cố khôi phục từ trace.

Nếu cho khôi phục PII ở output cho đúng principal, cần object authorization, field allowlist, explicit policy và DLP lần cuối với rule cho phép đúng mapping. Không khôi phục private keys/tokens. Không rehydrate vào tool call có tác động bên ngoài nếu tool policy chưa cho phép. Baseline chưa bật reversible mode để giảm rủi ro và state.

Redaction có thể làm sai code/JSON/ý nghĩa. Sau transform phải validate schema, giữ mapping vị trí tối thiểu trong RAM và kiểm tra token count lại. Nếu task yêu cầu nguyên văn dữ liệu cấm thì trả policy rejection, không trả lời như đã hiểu đầy đủ.

## 7. Ảnh, PDF, video và audio

Media processor chạy sandbox, không mạng tùy ý, có giới hạn decode bytes/pixels/pages/CPU/memory. Loại bỏ EXIF không cần thiết. OCR và QR/barcode extraction chạy cục bộ nếu được hỗ trợ. Scan text thu được rồi rasterize các vùng cần che **trên ảnh thực sự gửi tới model**; không gửi bản pixel gốc song song.

OCR có thể bỏ sót chữ nhỏ, nghiêng, viết tay, nhiều ngôn ngữ và thông tin phi văn bản như khuôn mặt. Che vùng OCR không tương đương bảo vệ mọi PII ảnh. Strict CONFIDENTIAL/RESTRICTED không nhận ảnh/PDF/video/audio nếu detector coverage và sanitization chưa được kiểm chứng; PUBLIC synthetic ảnh vẫn dùng để test VLM.

PDF cần sandbox extract/raster theo trang; không thực thi JavaScript/embedded attachment. Video có thêm frame sampling và temporal content; sampling không bảo đảm scan mọi frame, nên không dùng nó để tuyên bố full coverage. Audio cần ASR được approve trước scan. Baseline text + ảnh synthetic; các modality khác có gate riêng.

## 8. Output inspection và streaming

Output scan bao gồm final text, reasoning part nếu engine phát, tool/function arguments, structured JSON keys/values, citations và server-generated links. Engine/provider error text cũng là output chưa tin cậy.

**Strict mode:** giữ toàn candidate response trong RAM, kiểm tra đủ rồi mới deliver. Quá size/time bound thì abort và trả safe error; không fallback sang streaming chưa scan. Tool arguments phải parse/validate đầy đủ trước release. Không persist buffer ra disk khi RAM thiếu.

**Inspected streaming:** dùng incremental normalizer/detector, buffer chưa release, overlap phù hợp với pattern hữu hạn và giữ toàn structured field khi cần. Token có thể bị split ở UTF-8, JSON escapes hoặc SSE frames. Pattern/PII có chiều dài không giới hạn không thể được bảo đảm bằng một cửa sổ overlap hữu hạn. Vì vậy route strict data không dùng mode này như một cam kết zero leakage.

Nếu phát hiện sau khi một phần stream đã phát, chặn phần tiếp theo và phát terminal event an toàn. Phần đã gửi không thu hồi được; ghi metadata incident, không ghi lại đoạn bị lộ. Client disconnect/abort còn có thể để engine tính tiếp nếu abort chưa xác nhận.

## 9. Privacy trên toàn đường log

| Sink | Kiểm soát bắt buộc |
|---|---|
| Edge/access/error logs | Không body/query string/auth; header allowlist |
| Gateway/LiteLLM callbacks | Content capture tắt; redaction-bypass headers bị strip; deny outbound callback không approve |
| Scanner debug/error | Không matched value, không context slice, không image dump |
| vLLM stdout | Request logging tắt; engine errors được test vì có thể chứa input |
| OTEL/APM/Sentry tương đương | Tắt HTTP body/header capture, exception locals, baggage tùy ý |
| Spend/audit DB | Schema allowlist; không raw metadata.error_information |
| Queue/object store | Interactive RAM-only; batch opt-in có retention/encryption |
| Core dump/swap/temp | Core dump tắt cho content processes; kiểm soát swap, tmpfs và spool |
| KV/encoder/cache | Data-bearing state, tenant boundary và TTL/eviction; không debug dump |

Defense in depth: content không được đưa vào event object từ đầu; collector thêm drop rules; sink canary xác nhận. Không dựa duy nhất vào regex “rửa sạch” log đã chứa toàn prompt.

## 10. Retention, incident và deletion

Default retention content = 0 durable; request RAM tồn tại đến terminal + bounded cleanup. Batch opt-in có TTL tối đa đề xuất 24h, kết quả hết TTL không tải lại được. Metadata retention theo tài liệu 10; security retention không phải cớ giữ nguyên prompt.

Nếu cần debug content trong tương lai, phải là chế độ opt-in riêng có consent, scope, expiry, encryption và quyền đọc; không nằm trong baseline. Không tự bật content capture khi xảy ra sự cố.

Incident suspected leakage: disable affected sink/route, revoke credential liên quan nếu có bằng chứng, giữ metadata và policy version, chạy canary synthetic, xác định blast radius rồi phục hồi. Không tái hiện bằng việc gửi secret thật qua đường bị nghi.

## 11. Đo chất lượng và gate

Corpora synthetic có tiếng Việt/Anh, code, JSON, OCR, tool calls, Unicode/zero-width, encoded secrets và stream fragments. Báo precision/recall theo loại dữ liệu/ngôn ngữ, latency p95/p99, false block rate và coverage gaps. “Không thấy token trong log” chỉ có nghĩa trong sink và khoảng thời gian đã kiểm, không chứng minh mọi host backup sạch.

Không có detector nào bảo đảm 100% dữ liệu nhạy cảm. Đối với loại dữ liệu chưa được phép rời máy user, lựa chọn đúng là chặn route, không hạ threshold rồi quảng cáo prompt đã được bảo vệ hoàn toàn.
