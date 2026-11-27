# 05 — Limits, quota, queue và accounting

## 1. Hai hệ ngân sách độc lập

**Request allocation:** giới hạn user/team dùng bao nhiêu token, request, GPU slot hoặc giá nội bộ. **Infrastructure budget:** giới hạn tiền thật cho GPU, boot, idle, storage, network, scanner và dự phòng. LiteLLM spend không thể thay provider billing; hai số được reconcile nhưng không ép chúng phải bằng nhau theo từng request.

## 2. Các chiều limit

| Limit | Enforcement | Ghi chú |
|---|---|---|
| Connection/bytes/IP | Edge, trước auth/parse | Chống upload/slow client DoS; không dùng IP làm identity |
| Scan work | Tenant + global scanner pool | Bytes, pixels, OCR pages, timeout |
| RPM | Redis atomic counters/token bucket | Kiểm ở user/key/team/tenant/global theo policy |
| TPM | Ước lượng input + reserved output | Đếm theo time window; reservation/refund có semantics riêng |
| Active/queued requests | Distributed lease + scheduler | Slot queue khác slot GPU đang chạy |
| Context/output | Tokenizer/template revision | Giới hạn input cộng output, kể cả reasoning tokens |
| Media | Số ảnh, pixels, frames, decode bytes | Không chỉ số file hoặc kích thước base64 |
| Fair work allocation | Weighted queue, token/work estimator | Token cùng số lượng không đồng nghĩa cùng GPU cost |
| User/team daily budget | Durable reservation ledger | Không chỉ check balance rồi update sau |
| Cloud hourly/session/monthly budget | Controller purchase fence | Gồm pending, warming, draining và uncertain resources |

## 3. Một owner cho enforcement

Admission module là owner của quyết định. LiteLLM có thể là implementation cho các limit đã được kiểm định; platform không trừ lại cùng budget trong hai ledger. Nếu built-in limiter có soft/eventually-consistent semantics, công bố điều đó hoặc dùng admission coordinator cho requirement cứng.

Redis được dùng chung giữa gateway replicas, nhưng tách namespace và ideally instance khỏi observability Redis. Không fallback sang counter cục bộ khi Redis hỏng cho tenant có hard allocation. DB mới là nguồn durable cho tiền/reservation; Redis tăng tốc counter, không tự quyết rằng budget đã được refund.

## 4. Admission transaction

1. Auth/entitlement và scanner work limit trước nội dung lớn.
2. Sau transform, estimate tokens theo tokenizer và media rules; áp dụng output max/deadline.
3. Atomic acquire rate/concurrency/queue lease; lease có owner + fencing epoch.
4. Trong DB transaction, lock/conditional update budget scopes theo thứ tự cố định; tạo reservation tối đa và audit outbox.
5. Chỉ dispatch sau khi reservation commit. DB failure → compensate Redis lease; sweeper giải phóng orphan lease theo chứng cứ.
6. Dispatch attempt có operation ID; worker nhận ticket một lần theo contract, kiểm deadline và epoch.

Không có transaction chung DB + Redis + worker. Dùng saga có compensation và reconciliation. Safety ưu tiên “reserve thừa tạm thời” hơn “chạy mà chưa reserve”. Không giữ DB transaction suốt thời gian inference.

## 5. Reservation và settlement

Reservation token/cost sử dụng input estimate + max generated tokens được phép, trong đó có reasoning nếu model tính vào output. Giá nội bộ có revision; thiếu giá của model là lỗi cấu hình, không mặc định cost=0.

Mỗi reservation có RESERVED → RUNNING → SETTLED hoặc RELEASED; trạng thái UNCERTAIN giữ tài nguyên tài chính khi không biết compute đã chạy. Mỗi attempt có ledger events với unique constraint để không settle/refund hai lần. Dùng fixed decimal hoặc đơn vị integer, không dùng float tiền.

| Kết quả | Slots | Token/cost accounting |
|---|---|---|
| Reject trước dispatch | Release ngay theo transaction | Refund execution reservation; scan cost nếu có vẫn ghi riêng |
| Worker xác nhận chưa chạy | Release | Refund phần execution chưa dùng |
| Thành công | Release sau worker terminal | Actual usage, trả phần reserve dư |
| Client disconnect/output DLP block | Abort/complete rồi release | Ghi compute đã thực hiện; delivery status tách riêng |
| Engine chết, usage không đủ | Quarantine attempt, reconcile | Giữ conservative reservation; gắn estimated/uncertain |
| Duplicate attempt được phép | Mỗi attempt giữ slot riêng | Provider cost của cả hai vẫn có; không che retry waste |

Reservation hết TTL không tự được refund nếu attempt đã DISPATCHED mà chưa có terminal proof. Worker epoch cũ có thể còn chạy; sweeper phải query/abort/fence hoặc đợi bounded execution deadline. Durable hold không được “hết hạn rồi mất” giống cache.

Nếu actual tokens vượt reserve do bug/template mismatch, ghi overrun, dừng admission tiếp của affected scope theo rule và alert. Không sửa ledger để trông như không vượt. Request total deadline là bound tài nguyên, không chỉ HTTP timeout.

## 6. Fair queue

Phân queue theo model/privacy pool và class interactive/batch. Weighted fair hoặc deficit round-robin theo tenant; trong tenant có per-user cap. Work estimate dùng input length, output cap, media tokens và benchmark profile; engine vẫn giữ continuous batching.

Queue có bound đồng thời theo số request, bytes RAM và oldest age. Queue lease không giữ GPU execution slot trước khi sắp dispatch. Admission không đợi cả cold start dài dưới dạng socket vô hạn. User chọn async opt-in hoặc nhận retryable response.

Chống starvation bằng aging có cap, dành một phần capacity cho short interactive work khi đã benchmark. Không chia một prompt giữa hai engine để “fair hơn”. Prompt rất dài có queue class hoặc cap riêng, tránh preemption thrashing làm mọi user chậm.

## 7. Cloud spend ledger

Cloud budget gồm accrued estimate + reserved future spend + uncertainty margin + storage/network allowance. Cộng cả running, pending, warming, draining và launch-unknown. Giá thiếu/stale → không mua capacity mới; resource đang chạy dùng conservative ceiling đã phê duyệt và TTL.

Một launch reservation bao phủ thời gian boot, phiên chạy tối đa và thời gian drain/delete. Trước gia hạn TTL hoặc tăng max replicas phải có reservation mới. Budget cạn → không nhận thêm job đắt, không mua thêm GPU; controller drain/terminate theo session policy và ghi chi phí tail có thể vượt dự kiến.

Budget không phải cam kết tuyệt đối hóa đơn provider: giá biến động, metering delay, requests đang chạy và delete API failure vẫn có thể tạo overrun. Có hard admission fence nội bộ, resource TTL ngoài process, cảnh báo và reconciliation hóa đơn định kỳ. Giới hạn cloud thật không được suy ra từ alert budget trễ.

## 8. Thay đổi quota và phản hồi user

Giảm quota không hủy bừa các request đã reserve; block admission mới, trừ khi owner dùng emergency kill. Tăng quota con không vượt allocation cha. Hiển thị remaining/used/reserved/uncertain riêng; Retry-After chỉ mô tả thời gian có cơ sở. Tenant dashboard xem số của mình; platform dashboard xem phần hạ tầng theo RBAC.

Giá trị demo ban đầu: tối đa 1 GPU replica cho lab, mỗi user 1 active request, queue 2 request/user, output 2K, context 8K. Đây là policy để test, không phải capacity claim của model 235B. Profile lớn phải đo envelope trước khi tăng.
