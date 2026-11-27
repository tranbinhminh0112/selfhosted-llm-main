# 13 — Failure handling và runbook

## 1. Nguyên tắc phục hồi

Ngăn công việc mới khi correctness/privacy không rõ; giữ nguyên chứng cứ metadata; khôi phục bằng artifact pin; không retry phá policy/budget. Một thao tác “systemctl start trả 0” hoặc “container running” chưa chứng minh engine phục vụ được. Mỗi runbook kết thúc bằng semantic probe và ledger/resource reconciliation.

## 2. Failure matrix

| Failure | Hành vi tức thời | Phục hồi | Rủi ro còn lại |
|---|---|---|---|
| Engine process chết | Readiness false, stop new dispatch | Agent restart có backoff/preflight | In-flight mất, usage có thể uncertain |
| Một TP/EP rank chết | Cả replica unhealthy | Restart nguyên nhóm đã fence | Không live-migrate stream |
| GPU OOM | Quarantine attempt/replica | Recheck envelope, rollback tuning | Không tăng utilization mù |
| GPU ECC/Xid | Stop admission, quarantine host | Replace owned host nếu budget cho | Artifact download/warmup mất thời gian |
| Spot/mất host | Registry expiry hoặc drain notice | Replacement hoặc capacity-unavailable | Không có failover nếu chỉ một replica |
| Mooncake/external KV lỗi | Disable suspect load, recompute nếu supported | Invalidate tier và verify correctness | Có thể giảm capacity, tăng latency |
| DLP lỗi | Fail-closed input/output release | Restore scanner/policy version | Strict stream tăng delay |
| Redis mất | Freeze new distributed admission | Rebuild counters từ durable/worker state | Không refund active attempts theo TTL mù |
| PostgreSQL mất | Stop new reservation/control writes | Restore/failover, reconcile outbox | In-flight đã reserve có bounded continuation |
| Gateway chết | Connection interrupted, worker ticket expiry/abort | Restart gateway, reconcile attempt | Zero-persistence không replay output |
| Controller chết | Existing serving tiếp tục theo lease/policy | New leader fence old operations | Cloud resource tiếp tục tính tiền |
| Provider API timeout | Operation UNKNOWN, budget hold | Discover theo operation identity | Eventual consistency, billing tail |
| Wrong release/weights | Preflight/readiness fail | Known-good release | Không nhận traffic “để thử” |
| Disk full | Stop bootstrap/admission có dependency | Dọn owned artifacts theo retention | Không xóa ledger hoặc active weights |
| Model output garbage | Semantic canary fail, quarantine | Clear suspect cache/rollback | Output đã phát không thu hồi |
| Budget gần hết | Stop new purchase/expensive admission | Drain theo TTL hoặc owner-approved renewal | Delete failure có thể overrun |

## 3. Runbook: engine chết hoặc OOM

1. Xác định replica/release/boot epoch, active attempts và readiness; mark unready trước thao tác.
2. Thu metadata lỗi, GPU/host metrics và effective config digest; không dump prompt/heap.
3. Abort/fence attempts, đánh dấu usage uncertain nếu thiếu terminal evidence.
4. Agent kiểm VRAM đã được thu hồi, mounts/checkpoint/driver và dependencies.
5. Restart có retry budget; nếu lỗi lặp thì rollback known-good profile hoặc quarantine, không loop vô hạn.
6. Synthetic text/image/tool canary và memory sanity pass; mới READY, đối soát slots/ledger.

## 4. Runbook: Spot interruption/mất capacity

Notice hoặc missing heartbeat → DRAINING/UNHEALTHY → router ngừng new work → hoàn tất/abort trong deadline. Controller kiểm pending/recovering resources và persistent requests trước tạo replacement.

Nếu còn budget và privacy placement hợp lệ, tạo operation mới có reservation; nếu không, service status báo unavailable/cold capacity. Không tự bật on-demand ngoài ceiling hoặc chuyển dữ liệu sang region khác. Phiên lab kết thúc phải hạ desired replicas về 0 và xác nhận không có request cloud tự restart.

## 5. Runbook: scanner hoặc privacy canary lỗi

Scanner lỗi: new input từ chối, output chưa kiểm giữ lại rồi safe terminate; không bypass. Canary thấy content ở sink: stop exporter/sink route, preserve metadata timeline, hạn chế affected path, revoke access nếu có dấu hiệu credential exposure. Điều tra bằng synthetic reproduction. Release lại chỉ sau canary trên mọi sink và crash/error path.

Không bật verbose prompt logging để điều tra một sự cố privacy. Nếu không biết sink/backup nào bị ảnh hưởng, ghi rõ phạm vi chưa xác định và tiếp tục inventory; không tuyên bố đã purge hoàn toàn.

## 6. Runbook: Redis/DB unavailable

Redis mất: admission mới fail-closed. Existing committed reservations có thể hoàn tất trong execution deadline; completion metadata nằm trong bounded RAM nếu DB đang down, không nhận vô hạn công việc mới. Nếu không thể persist settlement, giữ durable reservation chưa settle và dùng worker evidence để reconcile khi DB trở lại.

DB mất: không tạo user/key/budget/launch operation; controller không mua máy mới. Worker chỉ thực hiện ticket đã cấp còn hạn. Sau restore, launcher tắt cho đến khi inventory resource thực tế đã đối chiếu, revocation và reservation không bị rollback thành quyền cũ.

Bất kỳ giới hạn continuation nào phải được thử bằng fault injection; khi không còn chắc ownership/lease thì abort thay vì chạy vô hạn.

## 7. Runbook: provider launch/delete uncertain

Tra operation ID trong journal, inventory theo owned labels và đủ region scope; không tạo lại vì thiếu record response. Resource tìm được phải match account/project, model spec và generation trước attach. Delete timeout giữ state STOPPING/UNKNOWN và tiếp tục accrue conservative cost. Operator escalate theo deadline, không xóa resource chỉ trùng tên.

Daily sweeper tìm owned orphan host/volume/persistent request/snapshot/EIP; action destruct chỉ trong ownership và policy retention. Tài nguyên không rõ owner được báo để review, không tự terminate.

## 8. Runbook: triển khai gateway/model

Gateway: build/pin → import/contract/privacy checks → temp instance cùng limits/state → synthetic canary → chuyển traffic → drain old streams → remove old. Không restart DB đi kèm recreate gateway. Strict output gate và tenant context phải hiện diện ở cả old/new path.

Model: reserve duplicate capacity nếu muốn không downtime → stage artifact → preflight → load/warm/canary → weighted rollout theo allowed pool → monitor → drain old. Với chỉ một nhóm GPU, công bố maintenance và downtime; không gọi đó là zero-downtime.

Rollback model pointer không hoàn tiền cloud đã dùng, không quay lại policy/key đã revoke và không ghi đè DB schema. Rollback target phải có artifact còn tồn tại và hardware compatibility.

## 9. Runbook: backup restore

Tạo recovery environment private, launcher disabled, restore DB/schema/policy, khôi phục secret references bằng quyền riêng. Kiểm tenant ACL/key revocation và ledger invariant; đối chiếu cloud owned resources trước desired-state reconcile. Chạy synthetic requests, finance reconciliation và audit outbox. Ghi measured RTO/RPO; dọn recovery resources sau evidence.

## 10. Cửa sổ vận hành cá nhân

Session start: check quota/capacity/price → set budget/TTL → hub/state ready → worker release/canary → workload. Session end: stop admission → cancel queued/abort long work → settle → desired=0 → stop/terminate + cancel persistent requests → backup metadata → inventory volumes/image costs → report elapsed cost. Automation phải sống ngoài terminal laptop nếu terminal chết không được để GPU chạy vô hạn.

## 11. Status và incident report

Status tách edge up, authentication up, scanner up, model warm/cold/unavailable và capacity blocked. Incident report gồm timeline UTC + timezone hiển thị, affected release/pool, counts, recovery measurement, ledger uncertainty, actual/estimated cost và corrective action. Không cần prompt thật để viết postmortem có giá trị.
