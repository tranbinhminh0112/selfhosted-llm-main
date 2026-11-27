# Tổng quan kiến trúc nền tảng hosting LLM/VLM

Nền tảng nhận request từ ứng dụng, kiểm tra quyền gọi model và giới hạn sử dụng, chạy inference trên GPU, rồi trả kết quả theo chính sách dữ liệu. **Gateway** kiểm soát request và response. **Worker vLLM** chạy model. **Control plane** quyết định model nào được triển khai và GPU nào được cấp hoặc thu hồi. Các module gateway có thể chạy chung tiến trình trong bản đầu. [Kiến trúc hệ thống](01-system-architecture.md)

Chương 02 là danh mục từng component. Chương 01 mô tả cách chúng kết nối. Các chương còn lại đi sâu theo chủ đề xuyên hệ thống. Chẳng hạn, quyền tenant được kiểm tra ở gateway và worker, còn privacy áp dụng cho request, output, cache, log và backup. Đọc overview này trước, rồi mở chương tương ứng với phần đang triển khai. [Danh mục component](02-component-catalog.md)

## Sơ đồ tổng thể

```mermaid
flowchart TB
    Client["Ứng dụng hoặc CLI"] --> Edge["Reverse proxy và giới hạn kết nối"]
    Edge --> Gateway["Gateway: xác thực, policy, DLP, admission"]
    Gateway --> Router["LiteLLM adapter và định tuyến"]
    Router --> Ingress["Worker ingress: kiểm tra quyền dispatch"]
    Ingress --> Engine["vLLM trên GPU"]
    Engine --> Output["Kiểm soát output tại gateway"]
    Output --> Result["Kết quả về client qua reverse proxy"]

    Admin["Quản trị viên"] --> Control["Control API và model catalog"]
    Control --> State["PostgreSQL: cấu hình, ngân sách, usage"]
    Gateway --> State
    Gateway --> Redis["Redis: bộ đếm và slot khi chạy phân tán"]
    Control --> Fleet["Fleet controller và provider adapter"]
    Fleet --> Ingress
    Fleet --> Registry["Registry: worker đã xác minh"]
    Registry --> Router
    Artifacts["Kho model weights, tokenizer và image"] --> Engine
    Gateway -.-> Metrics["Metrics, audit và cảnh báo"]
    Control -.-> Metrics
    Engine -.-> Metrics
    Fleet -.-> Metrics
```

Đường liền thể hiện các luồng request, trạng thái hoặc điều phối. Đường nét đứt chỉ mang metrics và metadata được phép. Control API và các endpoint vận hành dùng đường truy cập riêng. Response của worker quay lại trên kết nối upstream của gateway, đi qua kiểm soát output rồi mới tới client. [Ranh giới tin cậy](01-system-architecture.md#3-ranh-giới-tin-cậy) · [Bảo mật](07-security-and-threat-model.md)

## Component nào làm gì

| Component | Trách nhiệm | Chi tiết |
|---|---|---|
| Reverse proxy | Kết thúc TLS, giới hạn kết nối và kích thước request, chỉ mở các route được phép. | [03](03-request-lifecycle-and-api.md) · [07](07-security-and-threat-model.md) |
| Identity | Xác thực API key hoặc phiên đăng nhập, xác định principal, tenant và project từ dữ liệu server. | [04](04-identity-tenancy-and-access.md) |
| Policy và entitlement | Quyết định principal có thể gọi model nào, với lớp dữ liệu, provider và chế độ output nào. | [04](04-identity-tenancy-and-access.md) · [06](06-prompt-privacy-and-dlp.md) |
| Input DLP và xử lý media | Kiểm tra dữ liệu nhạy cảm, áp dụng block hoặc redact theo policy và kiểm tra ảnh nếu profile hỗ trợ. | [06](06-prompt-privacy-and-dlp.md) |
| Admission và quota | Giới hạn request, token, concurrency và queue. Giữ ngân sách sử dụng trước dispatch khi bật ledger. | [05](05-limits-quotas-and-accounting.md) |
| Queue và scheduler | Chờ trong giới hạn thời gian và bộ nhớ, rồi dispatch khi có worker phù hợp. | [03](03-request-lifecycle-and-api.md) · [05](05-limits-quotas-and-accounting.md) |
| LiteLLM adapter và router | Chuyển đổi giao thức và định tuyến tới deployment được phép. | [02](02-component-catalog.md) · [03](03-request-lifecycle-and-api.md) |
| Output gate | Áp dụng policy trước khi phát text, reasoning, tool arguments hoặc output có cấu trúc. | [03](03-request-lifecycle-and-api.md) · [06](06-prompt-privacy-and-dlp.md) |
| Model catalog và release registry | Ánh xạ alias sang release, lưu model/tokenizer/image digest, giới hạn đã đo và release dùng để rollback. | [08](08-model-serving-and-gpu-topology.md) · [18](18-control-plane-contracts.md) |
| Worker ingress và lifecycle agent | Xác thực luồng từ gateway, kiểm tra quyền dispatch, báo readiness và xử lý drain, abort, restart. | [09](09-autoscaling-and-worker-lifecycle.md) · [18](18-control-plane-contracts.md) |
| vLLM và GPU replica | Nạp model, batch request và sinh kết quả. Một replica dùng một hoặc nhiều GPU theo profile. | [08](08-model-serving-and-gpu-topology.md) |
| Fleet controller và provider adapter | Đối chiếu tài nguyên mong muốn với trạng thái thực tế, quản lý cấp máy, thu hồi và giới hạn chi phí. | [09](09-autoscaling-and-worker-lifecycle.md) · [11](11-deployment-and-provider-adapters.md) |
| Control API và giao diện quản trị | Quản lý key, policy, release, ngân sách và số replica mong muốn bằng quyền quản trị có audit. | [04](04-identity-tenancy-and-access.md) · [18](18-control-plane-contracts.md) |
| Lưu trữ, artifact và observability | PostgreSQL giữ trạng thái bền vững và ledger. Redis giữ trạng thái điều phối tạm thời. Object storage và registry lưu artifact và backup theo quyền riêng. Prometheus, Grafana và audit cung cấp số liệu vận hành. | [10](10-data-and-state-management.md) · [12](12-observability-and-slos.md) |

## Hành trình của một request

1. **Nhận và xác thực.** Client gọi một model alias. Reverse proxy áp giới hạn kết nối và body. Gateway xác thực key, xác định tenant và kiểm quyền gọi alias.
2. **Kiểm tra nội dung và cấp quyền chạy.** Gateway chuẩn hóa payload, áp dụng các phép biến đổi đã cấu hình, kiểm tra policy/DLP và tính giới hạn token trên payload đã duyệt. Khi ledger được bật, admission giữ ngân sách trước khi scheduler dispatch.
3. **Chạy inference.** LiteLLM gửi request tới worker đã xác thực, đúng model release và đang sẵn sàng. Worker ingress kiểm quyền dispatch trước khi chuyển việc cho vLLM.
4. **Trả output và ghi usage.** Output quay về gateway. Chế độ strict giữ toàn bộ output trong RAM để kiểm tra trước khi phát. Chế độ inspected streaming chỉ áp dụng cho lớp dữ liệu được phép, với giới hạn bảo vệ được công bố. Gateway ghi usage và kết quả phân phối bằng metadata.
5. **Xử lý mất kết nối.** Gateway yêu cầu abort và giữ trạng thái attempt cho đến khi biết worker đã dừng, hoàn tất hoặc cần đối soát. Client có thể mất kết nối khi GPU vẫn đang chạy. [Request lifecycle](03-request-lifecycle-and-api.md) · [Quota và accounting](05-limits-quotas-and-accounting.md)

## Vòng đời của một GPU worker

Người vận hành chọn model release, cấu hình GPU, ngân sách và hạn phiên. Provider cấp máy, worker tải artifact đã ghim phiên bản, kiểm tra phần cứng và chạy thử request synthetic. Sau khi vào trạng thái **ready**, worker mới được nhận traffic. Khi drain, worker ngừng nhận request mới dù tiến trình vLLM vẫn còn sống. Khi hết phiên, cơ chế dừng độc lập thu hồi Pod và người vận hành đối chiếu trạng thái cùng storage còn tính phí. [Vòng đời worker](09-autoscaling-and-worker-lifecycle.md) · [Runbook](13-reliability-and-runbooks.md)

**Quota request** kiểm soát lượng inference mà user được dùng. **Ngân sách cloud** bao gồm thời gian cấp máy, tải model, warmup, idle, các lần chạy lại và storage. Một phiên vẫn phát sinh tiền GPU khi worker đang chờ request. [Chi phí lab](17-cost-model-and-personal-lab.md)

## Phạm vi đề xuất cho phiên 30B rồi 120B

| Bước | Thành phần chạy | Kết quả cần thấy |
|---|---|---|
| Dev local | Gateway, cấu hình model alias, worker giả lập và metrics cơ bản | Dựng lại được từ checkout sạch. Gọi API bằng key đúng, key sai và mô phỏng stream bị ngắt. Xác nhận gateway là đường gọi duy nhất và mỗi request đã dispatch chỉ có một attempt tự động. |
| Phiên 30–35B | Một người dùng, dữ liệu synthetic, LiteLLM local và một Runpod Pod | Chạy API thật, kiểm thử streaming, hủy request, readiness, log và phục hồi lỗi. Cơ chế dừng độc lập thu hồi Pod trong cửa sổ thuê 5 giờ. |
| Phiên 120–122B | Cùng gateway và API, với profile worker và GPU phù hợp cho model lớn | Chạy lại cùng bộ test. Đo cold start, VRAM, thời gian đến token đầu, tốc độ sinh token, context, concurrency và chi phí. |

`/v1/chat/completions` là API đầu tiên được đề xuất. Nếu cần xử lý ảnh hoặc dùng Codex, thêm kiểm thử ảnh hoặc `/v1/responses` từ phiên 30B. Phiên đầu dùng cấu hình worker riêng cho từng model, tắt retry/fallback tự động và giữ đường kết nối tới worker trong mạng riêng hoặc tunnel đã xác thực. Chuyển model bằng alias sau canary. Với một worker mỗi phiên, rollback có thể cần cấp GPU và tải lại model 30B. [API contract](03-request-lifecycle-and-api.md) · [Triển khai](11-deployment-and-provider-adapters.md) · [Nghiệm thu](14-validation-and-acceptance.md)

Phiên này là một bước triển khai lab. Các mốc tiếp theo bổ sung nhiều tenant, quota phân tán, DLP đầy đủ, điều phối GPU tự động và HA theo nhu cầu. Showcase 200–235B nhiều GPU là mục tiêu mở rộng trong roadmap. [Phạm vi và tier](00-requirements-and-use-cases.md) · [Roadmap](15-roadmap-and-repo-migration.md)

## Đọc tiếp theo công việc

| Công việc | Chương nên mở |
|---|---|
| Hiểu phạm vi, các luồng và trách nhiệm | [00 Yêu cầu](00-requirements-and-use-cases.md) · [01 Kiến trúc](01-system-architecture.md) · [02 Component](02-component-catalog.md) |
| Viết gateway, quyền truy cập và policy | [03 API](03-request-lifecycle-and-api.md) · [04 Identity](04-identity-tenancy-and-access.md) · [05 Quota](05-limits-quotas-and-accounting.md) · [06 DLP](06-prompt-privacy-and-dlp.md) · [07 Bảo mật](07-security-and-threat-model.md) |
| Triển khai worker, GPU và hạ tầng | [08 Model serving](08-model-serving-and-gpu-topology.md) · [09 Vòng đời worker](09-autoscaling-and-worker-lifecycle.md) · [10 Lưu trữ](10-data-and-state-management.md) · [11 Deployment](11-deployment-and-provider-adapters.md) · [18 Hợp đồng control plane](18-control-plane-contracts.md) |
| Vận hành, nghiệm thu và theo dõi chi phí | [12 Observability](12-observability-and-slos.md) · [13 Runbook](13-reliability-and-runbooks.md) · [14 Validation](14-validation-and-acceptance.md) · [17 Chi phí](17-cost-model-and-personal-lab.md) |
| Chốt thứ tự triển khai và quyết định còn mở | [15 Roadmap](15-roadmap-and-repo-migration.md) · [16 Quyết định kiến trúc](16-architecture-decisions.md) · [19 Nguồn và câu hỏi mở](19-sources-and-open-decisions.md) |
