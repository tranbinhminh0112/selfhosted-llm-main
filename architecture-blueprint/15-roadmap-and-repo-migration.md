# 15 — Lộ trình và di trú từ repo hiện tại

## 1. Chiến lược

Giữ framework và kinh nghiệm inference, thay các giả định hard-coded bằng contract có test. Không viết lại mọi thứ hoặc dựng HA trước khi baseline có thể tái triển khai. Mỗi milestone phải chạy độc lập với chi phí và giới hạn được công bố.

## 2. Map repo hiện tại sang kiến trúc đích

| Hiện tại | Giữ/kế thừa | Cải tiến cần thiết |
|---|---|---|
| `ops/box/docker-compose.yml` | Container gateway/state/metrics | Pin versions, package đủ assets, profile bật/tắt observability, không biến toàn stack thành bắt buộc |
| `ops/box/nginx.conf` | Header hygiene, streaming proxy | TLS/access modes, trusted headers, bounded payload/no spool, public vs management routes |
| `ops/box/litellm/litellm-config.yaml` | Protocols, pricing, callbacks | Không dùng blocked static route làm model template source; catalog riêng, strict schema và route allowlist |
| `ops/box/litellm/cap_images.py` | Kinh nghiệm conversation image accumulation | Trim thành opt-in policy; không mặc định mất ảnh cũ không user biết |
| `clamp_reasoning_effort.py`, `strip_server_tools.py` | Compatibility fixes | Profile/endpoint-scoped transformations; test không đổi semantics ngầm |
| `worker_unavailable.py` | Public error sanitization | Internal errors cũng allowlist; message dựa state thực, không hứa thời gian/charge sai |
| `ops/fleet/worker/profiles/` | Hardware/model profiles | Immutable model manifest, measured envelope, capability/privacy metadata |
| `vllm-worker@.service` | Foreground supervision, dependencies | Agent lease/readiness, dev mode off, immutable patches, model-specific preflight |
| `bootstrap.sh`, `restore-engine.sh`, `provision-worker.sh` | NVMe/reboot recovery | Một lifecycle contract, provider capability adapters, checksum-bound marker |
| `nginx-worker.conf`, `spot-watcher.sh` | Drain notice, protected listener | Readiness explicitly fail khi drain, authenticated control, no public bypass |
| `spot-hunter/hunter.py` | Reconcile pure logic/tests, ownership awareness | Demand scaling, existing deployment update, eligible-set cooldown, fencing, budget ledger và UNKNOWN ops |
| `ops/fleet/watchdog/` | Expected maintenance/time windows | Phối hợp controller, external alert và session TTL; tránh hai launcher độc lập |
| `ops/fleet/terraform/`, `ops/iam/` | AWS infra/least privilege/tests | Personal account config, pinned release, provider-independent intent; quota/cost preflight |
| `ops/box/prometheus.yml`, Grafana | Metrics nền | Thêm hunter/GPU/host scrape, alerts, tenant cardinality/ACL, đủ provisioning files |
| `OBSERVABILITY-POLICY.md` | Metrics-only principle | Mở rộng tới DLP/errors/temp/cache và kiểm mọi API path |
| `FINDINGS.md` | Incidents và measurement history | Chuyển thành ADR/release evidence; không coi mọi historical state là current |

## 3. Milestone M0 — chốt scope và contract

Không GPU cần thiết. Chốt tier L1/L2, API đầu tiên, class dữ liệu, strict vs inspected output, lab budget và provider đầu tiên. Tạo inventory model/hardware/license/feature compatibility. Quyết định identity implementation và hard-budget owner. Deliverable: approved design decisions và test plan, chưa mở user thật.

Exit: mọi open decision ảnh hưởng privacy/purchase có owner và default deny; không còn “tự fallback” chưa có policy.

## 4. Milestone M1 — reproducible baseline

Một hub + một worker nhỏ; artifact pin, clean deployment, model catalog, health/readiness/metrics, drift detection và session TTL. Chạy small model để chứng minh text/ảnh/stream/error/cancel. Bỏ phụ thuộc vào file chỉ nằm trên live box.

Exit: một môi trường sạch dựng và dọn được; không resource orphan; warm/cold timing và startup cost đo được. Chưa claim multi-tenant production.

## 5. Milestone M2 — multi-user và quota

Tenant/user/service account/key lifecycle, entitlement, project allocation, Redis coordination, durable budget reservations, fair queue và usage UI. Tối thiểu hai synthetic tenants, nhiều gateway processes để lộ lỗi distributed.

Exit: isolation, IDOR/revoke, concurrency/race/settlement tests pass; user không bypass qua alias/backend/worker. DB/Redis loss có behavior đã thử.

## 6. Milestone M3 — privacy và security gate

Text/tool DLP, no-content telemetry end-to-end, output gate, scanner failure policy, media coverage controls, secrets/workload identity và network allowlist. Ảnh confidential chưa có qualification thì reject; synthetic public ảnh vẫn demo được.

Exit: corpus holdout metrics, canary ở mọi sink, strict streaming semantics, SSRF/debug endpoint/isolation tests. Chỉ sau exit mới mời user nhập dữ liệu trong class được hỗ trợ.

## 7. Milestone M4 — autoscale và cost control

Provider adapter đầu tiên, model-group demand metrics, purchase reservation/fencing, pending/unknown reconciliation, drain/scale-to-zero, Spot workflow và independent TTL cleanup. Các thuật toán test bằng fake provider trước khi launch thật.

Exit: controller crash không blind-create, budget/price missing không purchase, unknown deletes được reconcile, no new traffic vào drain, session end không tự resurrect GPU.

## 8. Milestone M5 — large-model showcase

Chuẩn bị từ small/medium profiles, rồi chạy đúng 200–235B profile trên nhóm GPU thuê có deadline. Kiểm topology, artifact, memory/precision, APIs, DLP boundary, mixed workload benchmark và controlled engine failure. Tối ưu một biến mỗi lần.

Exit: release evidence + benchmark + measured recovery + cost report + video synthetic. Kết thúc phiên có owned-resource inventory và cloud bill reconciliation. Không cần giữ GPU online 24/7 để gọi milestone hoàn thành.

## 9. Milestone M6 — shared service / HA tùy nhu cầu

Redundant gateway/state, standby model capacity nếu SLO yêu cầu, backup/PITR, external alert, key management, access review và restore drills. Multi-node/EP/P-D/RAG/batch/LoRA có extension gates riêng.

Exit: SLO/RTO/RPO đo được trong failure domains được claim; monthly cost fit allocation. Nếu budget không đủ thì giữ L2, không giảm security để có nhãn HA.

## 10. Thứ tự ưu tiên lỗi hiện có

P0 thiết kế trước user thật: gateway bypass, content leakage/error serialization, trusted identity, worker auth, request/cloud budget ownership. P1 vận hành: drain/readiness mismatch, cooldown dựa tổng worker, thiếu update existing deployment, config/artifact drift, boot/tarball qualification. P2 tối ưu: advanced KV offload, cross-region capacity ranking, speculative tuning và dashboard extras.

## 11. Chính sách thay đổi scope

Tính năng mới cần xác định owner, privacy class, API contract, state/retention, failure behavior, budget và acceptance. Nếu không trả lời được một mục thì ở trạng thái experimental, không vào default route. Roadmap không biến thành checklist phải triển khai mọi extension trước khi có bản lab hữu ích.
