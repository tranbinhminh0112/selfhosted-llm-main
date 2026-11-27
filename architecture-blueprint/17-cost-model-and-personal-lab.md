# 17 — Cost model và cách vận hành project cá nhân

## 1. Chi phí cần tính

Total cost = hub/state runtime + GPU runtime (boot + warmup + useful inference + idle + drain + retry) + storage/artifacts/backups + network + scan/OCR + telemetry + provider overhead/tax. Optional managed identity, DB, load balancer, NAT, endpoint và domain có chi phí riêng.

Token budget của user là phân bổ sử dụng, không phải tổng tiền cloud. Khi không có request mà GPU vẫn chạy, cost vẫn tăng. Khi output bị block hoặc client disconnect, compute đã thực hiện không biến mất.

## 2. Ba chế độ hoạt động

| Mode | Capacity | Mục tiêu | Enforcement |
|---|---|---|---|
| Dev | Fake worker hoặc 1 GPU nhỏ | Phần lớn code/policy/recovery tests | Owner session, min=0, low max work |
| Showcase | 1 nhóm GPU lớn | Chứng minh 200–235B thật | Fixed end time, approved price ceiling và launch count |
| Shared | Warm replicas theo workload | User sử dụng thường xuyên | Warm-floor budget và measured service envelope |

Chọn mode trước khi lập hóa đơn dự toán. Bản showcase không cần giữ online 24/7; evidence công khai có thể lưu lâu dài mà không giữ GPU lâu dài.

## 3. Công thức dự toán

- Group hourly rate = giá cả host/provider offer; chỉ nhân giá/card khi offer thực sự có cùng cách tính.
- Session GPU cost = group rate × total allocated hours, kể cả boot/retry/idle tail.
- Cloud purchase hold = group rate ceiling × session horizon + estimated drain/delete tail + storage/network allowance + uncertainty reserve.
- Request effective cost = allocated infrastructure cost trong cùng window / completed requests, hoặc attribution theo measured work; báo rõ phương pháp.
- Monthly always-on = rate × số giờ tháng; không dùng giá theo phiên rồi nói là phí tháng.

Ví dụ số học minh họa, **không phải báo giá hiện tại**: một nhóm 4 GPU giá tổng $16/h, phiên cấp máy 10h tiêu $160 compute. Nếu 2h dùng cho boot/debug, chỉ còn 8h useful work nhưng tiền vẫn $160. Nếu ba lần boot fail mỗi lần 20 phút, thêm một giờ billable. Model caching/storage có thể giảm download time nhưng giữ storage lâu hơn.

## 4. Budget hierarchy cho personal lab

Platform monthly/session ceiling → pool/model allocation → tenant/team allocation → request reservation. Các chiều này không được cộng thành một con số giả: request allocation có thể chưa dùng trong khi platform đã tốn tiền GPU idle.

Default dev policy: một small replica, không tự fallback sang large; large profile phải manual-enable cho session có expiry. Tăng max replica/model class/provider trust hoặc gia hạn phiên là hành động control-plane có audit/re-auth.

## 5. Session checklist

### Trước khi bật

Xác nhận quota và actual capacity, hardware topology, image/weight availability, scanner/privacy gates, cloud price ceiling, total budget hold, stop deadline và independent TTL mechanism. Chuẩn bị workload và benchmark commands ở giai đoạn triển khai sau, không ngồi sửa gateway căn bản trong lúc node lớn đang bill.

### Trong phiên

Hiển thị estimated accrued + reserved tail + remaining time; ghi phase timing boot/load/warm/useful/idle/drain. Boot failed quá retry budget thì dừng phiên. Khi controller mất heartbeat, independent lifecycle guard xử lý TTL; không dựa vào shell laptop còn sống.

### Kết thúc

Desired=0, disable auto-launch, cancel persistent purchase requests, stop/drain/terminate đúng policy, confirm provider state, inventory volumes/snapshots/EIPs/registry layers, backup metadata, export evidence synthetic. Không xóa DB/weights đang dùng chỉ để đưa monthly estimate về 0.

## 6. Những lựa chọn giảm chi phí mà vẫn giữ giá trị học

- Phần lớn test identity, quota, DLP, controller race bằng fake worker/provider.
- Hub local hoặc theo phiên; giữ workload identity và TLS/tunnel dù hub local.
- Một region/provider trước; multi-region sau khi có residency và cost evidence.
- Metrics/alert là baseline; tracing metadata optional; chưa cần full Langfuse/ClickHouse/MinIO để có request waterfall.
- Artifact lifecycle: giữ active + rollback có kiểm soát, không mọi bản checkpoint.
- Benchmark có kế hoạch và sample size; tránh lặp expensive suite khi thay đổi không ảnh hưởng engine.
- Quyết định Spot theo tổng chi phí mất phiên/reload và availability, không chỉ đơn giá GPU.

## 7. AWS-specific considerations

Repo `p5.48xlarge` tính tiền toàn instance 8 GPU kể cả engine chỉ dùng 4. Có thể chọn family/precision khác sau qualification nhưng không mặc định cùng giá/card hay cùng kernel support. Hub giữ đầy đủ observability cần RAM thực, không chọn micro instance rồi chấp nhận OOM.

EBS vẫn có phí khi EC2 stopped, artifacts/backup vẫn tồn tại, IPv4 và network có thể tính thêm. Giữ thiết kế không NAT khi phù hợp và an toàn; NAT/interface endpoint không phải thành phần miễn phí. GPU quotas có thể chưa được cấp ở account cá nhân; kiểm trước session.

AWS Budgets có độ trễ, không dùng làm công tắc hard real-time. Internal launch/admission fences + TTL stop automation + resource inventory cần cùng hoạt động. Bản thân persistent Spot và controller có thể làm máy quay lại nếu chỉ stop thủ công.

## 8. Non-AWS considerations

GPU price phải đi kèm available host group, host RAM, bandwidth, storage, network/trust và startup overhead. Serverless min=0 không có nghĩa không tính phí boot/idle tail. Credits compute không nhất thiết bao gồm shared model endpoint tokens hoặc storage; đọc điều kiện trước khi dự toán.

Cloud adapter ghi quote timestamp/currency/offer ID và billing semantics; stale/missing price không được chuyển thành 0. Không tự chọn host trust thấp hơn cho dữ liệu confidential để tiết kiệm tiền.

## 9. Cost evidence của portfolio

Mỗi run report elapsed billed window, rate/source/discount, invoice actual hoặc estimated flag, model/hardware, successful work, boot/idle/retry fraction, peak capacity và teardown confirmation. Ghi cost per successful run bên cạnh throughput để thể hiện engineering trade-off. Không công bố account IDs hoặc hóa đơn có thông tin cá nhân.

## 10. Ngưỡng quyết định

Khi chưa có end-to-end small model, không bật auto-purchase large group. Khi startup/failure rate làm số giờ useful thấp, sửa pipeline thay vì tăng budget. Khi shared warm floor vượt khả năng chi trả, giữ chế độ showcase hoặc giới hạn giờ phục vụ. Khi cần HA thật, dự toán duplicate model capacity và state failover trước khi công bố SLO.
