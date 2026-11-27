# 16 — Architecture Decision Records

Mọi ADR dưới đây ở trạng thái **PROPOSED**. Chấp thuận blueprint không tự đồng nghĩa đã triển khai hoặc chạy acceptance. Mỗi ADR có điều kiện xem xét lại để tránh giữ lựa chọn chỉ vì repo đã làm như vậy.

## ADR-01 — Giữ vLLM và LiteLLM, tách policy/admission ownership

**Bối cảnh:** repo đã có engine/proxy integration và nhiều incident fixes. **Quyết định:** giữ engine/protocol layer, đặt trusted pipeline trước routing; profile-specific hooks có test. **Trade-off:** có thể cần custom admission/control modules, thêm integration work. **Xem lại khi:** engine khác cho profile có ưu thế đo được hoặc adapter semantics không đáp ứng privacy.

## ADR-02 — Logical modules trước microservices

**Quyết định:** hub baseline gộp identity/policy/DLP orchestration/admission/router trong một deployment, DB/Redis tách process. **Lý do:** ít chi phí và ít network failure modes. **Trade-off:** blast radius hub lớn; cần process/module resource bounds. **Xem lại khi:** scanner workload, independent scaling hoặc security separation đòi hỏi tách service.

## ADR-03 — Provider-independent lifecycle, AWS adapter giữ riêng

**Quyết định:** model/tenant/privacy/budget semantics không phụ thuộc EC2; adapter cung cấp capabilities thực. **Trade-off:** không portable hoàn toàn mọi feature, cần qualification từng provider. **Xem lại khi:** project chỉ phục vụ một môi trường nhưng vẫn không đưa cloud resource IDs vào user API.

## ADR-04 — PostgreSQL durable ledger, Redis coordination

**Quyết định:** money reservation/settlement ở DB, distributed rate/slots ở Redis với saga/reconciliation. **Lý do:** soft router counters không đủ cho hard financial allocation. **Trade-off:** consistency work và DB write latency. **Xem lại khi:** requirement chỉ soft quota hoặc cần hệ ledger chuyên dụng đã chứng minh.

## ADR-05 — No durable content mặc định

**Quyết định:** zero-persistence interactive payload; telemetry metadata only, kể cả content đã redact. **Trade-off:** khó debug/replay/stream resume, synchronous work mất khi gateway chết. **Xem lại khi:** batch/debug opt-in có retention, consent và authorization riêng; không đổi global default ngầm.

## ADR-06 — Strict DLP cần buffering hoặc reject streaming

**Quyết định:** output full scan trước release cho class strict; inspected stream là mode yếu hơn được document. **Lý do:** finite overlap không bảo đảm mọi PII/pattern. **Trade-off:** first-content latency và RAM, output cap bắt buộc. **Xem lại khi:** detector contract có guarantee hẹp đủ cho use case, vẫn không blanket zero-leakage claim.

## ADR-07 — Shared cache chỉ trong trust domain đã kiểm định

**Quyết định:** server-derived salt/namespace, dedicated pool hoặc shared cache off khi không chứng minh được. **Trade-off:** giảm cache hit và tăng compute. **Xem lại khi:** pinned engine có isolation mechanism đã contract-test trên mọi API path; physical remanence vẫn là rủi ro khác.

## ADR-08 — Scale replica nguyên nhóm GPU

**Quyết định:** TP/EP group là một đơn vị deployment/failure; scale-out thêm replica đầy đủ. **Trade-off:** bước tăng cost lớn, cold start dài. **Xem lại khi:** disaggregated/elastic engine được chứng minh; không áp dụng chỉ vì scheduler có GPU autoscaler.

## ADR-09 — Một node nhiều GPU trước multi-node

**Quyết định:** L2 ưu tiên single-node 4–8 GPU; multi-node là extension. **Trade-off:** lựa chọn capacity ít hơn và không nghiên cứu distributed cluster ngay. **Lý do:** đủ showcase multi-GPU inference với ít network/operations complexity. **Xem lại khi:** model không fit, topology/cost hoặc mục tiêu nghề nghiệp cần multi-node.

## ADR-10 — Baseline không bật external KV offload

**Quyết định:** model nhỏ/medium dùng native KV; Mooncake chỉ profile qualified. **Lý do:** repo đã gặp crash/corruption và connector assumptions khác model. **Trade-off:** ít cache capacity, có thể cần queue/limit thấp hơn. **Xem lại khi:** đo được lợi ích và pass correctness/isolation/failure-recompute gates.

## ADR-11 — No silent external fallback

**Quyết định:** fallback chỉ trong eligible model/provider/region set và explicit tenant consent. **Trade-off:** outage có thể trả 503 thay vì câu trả lời từ provider khác. **Lý do:** privacy, cost, capability và quality phải được giữ. **Xem lại khi:** admin thay policy có version và user-visible behavior.

## ADR-12 — Cost-aware scale-to-zero cho lab

**Quyết định:** lab min=0, max=1 replica group, session TTL và independent cleanup. **Trade-off:** cold start/downtime; không SLA 24/7. **Xem lại khi:** nhu cầu shared warm service đủ để trả warm-floor cost.

## ADR-13 — Strict auth/financial/privacy paths fail-closed

**Quyết định:** không admission mới khi không xác minh được identity/policy/reservation hoặc scanner bắt buộc. **Trade-off:** dependency outage giảm availability. **Existing requests:** chỉ tiếp tục trong committed lease/deadline nếu output còn kiểm được. **Xem lại khi:** có offline signed entitlements/escrow budget được thiết kế và test riêng, không local counter fallback tùy tiện.

## ADR-14 — Kubernetes và streaming queue không là điều kiện đầu tiên

**Quyết định:** systemd/container supervision phù hợp provider; queue metadata dùng Redis và payload RAM; chưa cần Kafka/Ray cluster. **Trade-off:** khó scale/operator ecosystem hơn ở L3 lớn. **Xem lại khi:** number of pools/nodes, batch throughput hoặc recovery requirements thực sự vượt baseline.

## ADR-15 — Model inference không có quyền execute tools

**Quyết định:** inference trả proposal, tool runner nếu có nằm ngoài engine với policy riêng. **Trade-off:** thêm integration và approval nếu cần. **Lý do:** prompt injection không được biến thành quyền host/network/cloud. **Xem lại khi:** dedicated sandbox/tool platform được qualified, không cho trực tiếp shell vào GPU worker.

## ADR-16 — Không hứa exactly-once compute hoặc hard invoice cap

**Quyết định:** idempotent ledger, provider operation journal và conservative UNKNOWN handling; mô tả external uncertainty. **Trade-off:** đôi khi giữ tiền/capacity reservation lâu hơn hoặc cần operator. **Lý do:** không có transaction phân tán chung với cloud create/delete/inference; hóa đơn có delay. **Xem lại khi:** provider đưa semantics mạnh hơn và đã được kiểm chứng cho action cụ thể.
