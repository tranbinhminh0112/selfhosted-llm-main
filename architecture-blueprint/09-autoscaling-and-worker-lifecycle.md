# 09 — Autoscaling, fleet controller và worker lifecycle

## 1. Đơn vị autoscaling

Scale theo **model release + privacy pool + region + hardware profile**. Một replica TP4 là một nhóm 4 GPU được cấp và kiểm tra cùng nhau; desired replicas từ 1 lên 2 cần thêm cả nhóm. Thay TP4 thành TP8 là rollout profile mới, không thêm rank vào engine đang phục vụ.

Tách hai quyết định: scheduler có thể nhận request nào trong capacity hiện có; fleet controller được phép mua thêm capacity nào trong budget. Số request tăng không tự cấp quyền chi tiền.

## 2. Worker/replica state machine

```mermaid
stateDiagram-v2
    [*] --> PLANNED
    PLANNED --> BUDGET_RESERVED
    BUDGET_RESERVED --> PROVISIONING
    PROVISIONING --> BOOTSTRAPPING
    BOOTSTRAPPING --> LOADING
    LOADING --> WARMING
    WARMING --> READY
    READY --> DRAINING
    READY --> UNHEALTHY
    DRAINING --> STOPPING
    UNHEALTHY --> RECOVERING
    RECOVERING --> WARMING
    RECOVERING --> STOPPING
    STOPPING --> STOPPED
    STOPPING --> TERMINATED
    STOPPED --> PROVISIONING
    STOPPED --> TERMINATED
    PROVISIONING --> FAILED
    BOOTSTRAPPING --> FAILED
    LOADING --> FAILED
    WARMING --> FAILED
    FAILED --> STOPPING
    TERMINATED --> [*]
```

Có trạng thái operation UNKNOWN riêng khi provider API timeout; không đánh dấu FAILED rồi tạo máy mới ngay. DRAINING có reason (scale-down, deploy, spot, maintenance, budget), deadline và active count. Ready chỉ được publish khi tất cả ranks khỏe, semantic canary pass, policy/engine release đúng và worker lease còn hiệu lực.

## 3. Probes và registry

- **Liveness:** agent/process còn hoạt động; không drain state.
- **Engine health:** engine có phản hồi không; chưa đủ chứng minh nhận traffic mới.
- **Readiness:** trả false khi loading, draining, quarantined, stale lease hoặc không đủ capacity envelope.
- **Semantic canary:** định kỳ prompt synthetic ngắn kiểm text/ảnh/JSON cần thiết; tách readiness thường xuyên để không tăng GPU cost quá mức.
- **Metrics:** vẫn scrape khi draining/unhealthy để chẩn đoán.

Registry record có replica ID, boot epoch, model release, privacy pool, endpoint, readiness, draining, capacity, last heartbeat và resource ownership. Snapshot hết TTL không cấp quyền route mới. Trạng thái draining là authoritative; router cooldown không được tự unblock worker đang drain.

## 4. Reconcile loop

1. Lấy leader lease/fencing epoch; validate policy và price freshness.
2. Đọc desired capacity, owned operations và inventory theo provider scope.
3. Kiểm request/worker liveness, observed state và cloud resources chưa đăng ký.
4. Tính eligible serving set theo đúng model/pool/region, không đếm stopped/failed worker vào khả năng failover.
5. Reconcile registry/router bằng upsert versioned: add/update/block/delete. Config drift của deployment đã tồn tại cũng được cập nhật.
6. Tính demand/capacity deficit, gồm cả warming capacity và pending operations để tránh double-buy.
7. Nếu cần scale-out, reserve cloud budget, persist operation rồi gọi provider với idempotency key/fencing controls.
8. Scale-in qua drain; delete xác nhận; settle cloud spend và dọn artifacts theo policy.
9. Ghi tick timestamp/result metadata. Tick lỗi không xóa deployment vì inventory thiếu.

Không được có hai controller độc lập cùng launch cùng pool. Leader lease DB/coordination có fencing epoch được kiểm ở launch boundary. Chỉ leader-election thông thường không ngăn một process cũ gọi cloud API: adapter phải từ chối epoch cũ, credential/operation ownership được giới hạn và create operation được durable deduplicate.

## 5. Tín hiệu scale-out

| Tín hiệu | Dùng như thế nào |
|---|---|
| Oldest queue age và deadline | Chính để phát hiện capacity không đáp ứng |
| Queued estimated work | Prefill/output/media work theo benchmark profile |
| Active requests và throughput | Còn slot thực tế hay đã saturation |
| KV pressure/preemptions/OOM | Có thể cần giảm admission hoặc profile mới, không chỉ thêm traffic |
| TTFT/TPOT p95 | Phân biệt prefill queue và decode slowness |
| Boot/warmup p95 | Dự đoán khi nào capacity mới hữu ích |
| GPU utilization | Tín hiệu bổ sung, không là trigger duy nhất |

Ước lượng đơn giản: desired replicas = ceiling(forecast work per second / measured sustainable work per replica / target utilization), rồi áp min/max/pool allocation và budget. Công thức cần đo/hiệu chỉnh với mixed VLM workload; không lấy tokens/s duy nhất cho mọi input.

Scale-out khi deficit tồn tại qua cửa sổ hysteresis và thêm replica kịp phục vụ demand. Nếu startup 10 phút mà request deadline 30 giây, launching không cứu request đó; trả cold-capacity response hoặc dùng warm floor có budget.

## 6. Scale-down và scale-to-zero

Giữ min replicas theo service tier và privacy pool. Candidate scale-down phải ít tải đủ lâu, không pending deploy/recovery, không active job cần protection và còn serving floor. Mark DRAINING → registry/router ngừng new work → chờ terminal/abort deadline → stop/terminate → xác nhận provider state.

Min=0 chỉ khi entrypoint/control wake vẫn hoạt động hoặc user chủ động wake. Không giữ prompt confidential trong Redis trong lúc đợi model boot. Interactive bounded RAM queue có thể timeout; batch opt-in có thể chờ durable. Cache cold start và tải weights được tính vào cost.

Scale-in không coi replica không có request hiện tại là vô dụng nếu còn queued work hoặc model đang prefill/stream output gate. Cancellation đã gửi nhưng chưa ack vẫn là active capacity.

## 7. Spot interruption và capacity shortage

Notice → worker DRAINING ngay → heartbeat registry → ngừng admission vào replica → hoàn tất ngắn/abort dài theo deadline. Notice chỉ best effort; thiết kế vẫn chịu được mất máy không báo. Không hứa migrate KV/in-flight stream.

Replacement trong cùng policy pool nếu còn budget; không automatically on-demand nếu vượt approved ceiling. No capacity → backoff có jitter, thử offer tiếp theo đã allowlist, không spam placement APIs. Quota error được phân loại, dừng retry nhanh và báo operator.

Persistent Spot request có thể tự khởi động lại resource. Session kết thúc phải disable desired capacity/launcher và cancel request theo provider semantics, không chỉ stop instance. Tài nguyên stopped còn volume có thể vẫn tốn tiền.

## 8. Failure containment

Boot failure budget theo release và provider: ví dụ tối đa 2 lần fresh launch trong một giờ/pool trước circuit open. Instance có boot timeout giữ evidence metadata và chuyển failure state, không restart vô hạn đốt tiền. UNKNOWN launch giữ cost hold; sweeper tìm theo operation tags rồi attach hoặc terminate có ownership proof.

Engine restart nội bộ và controller replacement phải phối hợp: có RECOVERING window; controller không mua máy mới ngay khi health mất vài giây trong lúc systemd load lại weights. Ngược lại grace vô hạn làm mất availability; timeout dựa startup/recovery measurements.

## 9. Giá trị khởi đầu để thử

| Setting | Lab | Shared service |
|---|---|---|
| Min/max replica | 0/1 | Theo measured demand và budget; HA floor riêng |
| Control tick | 15–30s metadata, cloud poll rate-limited | Điều chỉnh API quota/scale latency |
| Heartbeat TTL | Khoảng 30s, cần test partition | Theo network và availability target |
| Scale-in idle window | 5–10 phút hoặc stop theo phiên | Hysteresis theo cost/cold start |
| Boot timeout | Profile p95 + margin | Không hard-code 30 phút cho mọi model |
| Session TTL | Bắt buộc với GPU đắt | Có renewal reservation nếu cần luôn online |

Đây là starting points; instance cold boot vài phút phải được phản ánh trong trải nghiệm client và capacity forecast.
