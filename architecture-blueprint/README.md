# Kiến trúc nền tảng hosting LLM/VLM lớn

**Trạng thái:** đề xuất kiến trúc, chưa triển khai. **Ngày:** 12/11/2026.

Thư mục này là bản thiết kế độc lập để phát triển tiếp repo hiện tại. Chỉ chứa tài liệu Markdown và sơ đồ Mermaid; không chứa code, manifest triển khai hoặc thay đổi cấu hình đang chạy.

Mục tiêu là một nền tảng cá nhân có thể phát triển bằng model nhỏ, kiểm chứng bằng model 200–235B trên nhiều GPU, rồi mở rộng sang nhiều user/team với chính sách dữ liệu và chi phí rõ ràng. Không khẳng định bao phủ mọi engine, model, loại dữ liệu hoặc yêu cầu tuân thủ có thể tồn tại. Mỗi khả năng chỉ được công nhận sau acceptance test của profile tương ứng.

## Quyết định cốt lõi

1. Giữ nền tảng vLLM + LiteLLM + reverse proxy + metrics, kế thừa những phần hữu ích của repo.
2. Tách data plane phục vụ request khỏi control plane quản lý user, policy, model và GPU.
3. Provider adapter cho AWS và máy GPU thuê khác; logic quota, privacy và model lifecycle không phụ thuộc EC2.
4. Một model replica có thể chiếm cả nhóm GPU. Scale replica khác với thay tensor parallel của một replica.
5. Nội dung prompt, ảnh, output và tool arguments không được lưu trong telemetry mặc định, kể cả khi đã redact.
6. Phân biệt DLP trước inference, kiểm soát output, và loại bỏ nội dung khỏi log. Ba việc này không thay thế nhau.
7. Quota request và ngân sách cloud là hai sổ khác nhau. Chặn token không tự chặn tiền GPU đang idle.
8. Bản lab được scale về 0, chấp nhận cold start và downtime. Bản HA cần tài nguyên dư, không có HA miễn phí.
9. Không tự chuyển sang API bên ngoài hoặc region khác khi chưa có quyền từ policy của tenant.
10. Áp dụng theo từng giai đoạn; các khối trong sơ đồ là ranh giới trách nhiệm, không phải yêu cầu xây hàng chục microservice ngay.

## Cách đọc

Bắt đầu với [Tổng quan kiến trúc nền tảng hosting LLM/VLM](OVERVIEW.md) để xem một request và một GPU worker đi qua các component như thế nào, rồi mở chương phù hợp với phần đang triển khai.

| Tài liệu | Nội dung |
|---|---|
| [00 — Yêu cầu và use case](00-requirements-and-use-cases.md) | Phạm vi, cấp triển khai, ma trận tình huống |
| [01 — Tổng thể](01-system-architecture.md) | Sơ đồ, trust boundary, các plane và luồng dữ liệu |
| [02 — Từng component](02-component-catalog.md) | Trách nhiệm, interface, trạng thái, lỗi và tiêu chí kiểm chứng |
| [03 — Request và API](03-request-lifecycle-and-api.md) | Text, multimodal, streaming, retry, cancellation, batch |
| [04 — User và tenant](04-identity-tenancy-and-access.md) | Đăng nhập, API key, RBAC, tenant isolation |
| [05 — Limit, queue và accounting](05-limits-quotas-and-accounting.md) | Admission, fairness, token reservation, settlement |
| [06 — Privacy và DLP](06-prompt-privacy-and-dlp.md) | Sensitive information, redact, ảnh, output gate, logging |
| [07 — Bảo mật](07-security-and-threat-model.md) | Threat model, network, secrets, supply chain, injection |
| [08 — Model và GPU](08-model-serving-and-gpu-topology.md) | 4B đến 235B, TP/PP/DP/EP, cache, quantization |
| [09 — Autoscaling](09-autoscaling-and-worker-lifecycle.md) | State machine, demand, scale-to-zero, budget, Spot |
| [10 — Data và state](10-data-and-state-management.md) | PostgreSQL, Redis, object storage, retention, backup |
| [11 — Triển khai](11-deployment-and-provider-adapters.md) | Lab, AWS, Runpod, HA, networking và artifact |
| [12 — Quan sát](12-observability-and-slos.md) | Metrics, tracing, alert, SLO và attribution |
| [13 — Sự cố](13-reliability-and-runbooks.md) | Failure matrix và quy trình phục hồi |
| [14 — Kiểm chứng](14-validation-and-acceptance.md) | Test security, privacy, scale, benchmark, release gates |
| [15 — Lộ trình](15-roadmap-and-repo-migration.md) | Kế thừa repo, các milestone, thứ tự thực hiện |
| [16 — ADR](16-architecture-decisions.md) | Quyết định kiến trúc và trade-off |
| [17 — Chi phí](17-cost-model-and-personal-lab.md) | Công thức, quota cloud, timebox và chiến lược cá nhân |
| [18 — Hợp đồng dữ liệu](18-control-plane-contracts.md) | Entity, event, version, quyền sở hữu và idempotency |
| [19 — Nguồn và câu hỏi mở](19-sources-and-open-decisions.md) | Tài liệu primary, giới hạn và quyết định cần đo |

Đọc nhanh: 01 → 02 → 06 → 09 → 15. Đọc để triển khai: 00 → 03/04/05/18 → 07/08/10/11 → 12/13/14.

## Bản đầu tiên nên chạy những gì?

Một hub theo phiên, một PostgreSQL, một Redis riêng cho platform, một worker GPU, một model nhỏ, một API text/image, một policy engine/DLP cục bộ và Prometheus/Grafana. Identity, admission, DLP và routing có thể là module trong cùng tiến trình gateway có kiểm soát, miễn không có đường bypass. Các hook LiteLLM chỉ là một cơ chế tích hợp và phải được kiểm chứng thứ tự chạy.

Trì hoãn Kubernetes, multi-node, external KV offload, LoRA của user, RAG và external fallback cho đến khi có nhu cầu và test gate riêng. Model lớn thay profile và nhóm GPU; không mang nguyên flags hoặc patches của DeepSeek sang Qwen.

## Chứng cứ hoàn thành

Một release được xem là có thể demo khi dựng lại được từ môi trường sạch, có kiểm chứng cách ly user, có quota toàn cục, có DLP và privacy canary, có tự dừng tài nguyên, có benchmark tái hiện được và có thử phục hồi sự cố. Chạy được một câu chat không đủ để đánh dấu nền tảng hoàn chỉnh.

Mọi con số timeout, quota, SLO và retention trong tài liệu là **giá trị thiết kế ban đầu**, cần hiệu chỉnh bằng measurement; mọi giá cloud là biến đầu vào, không phải cam kết giá hiện tại.
