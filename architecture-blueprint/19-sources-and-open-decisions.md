# 19 — Nguồn tham khảo, assumptions và câu hỏi mở

**Ngày đối chiếu tài liệu:** 12/11/2026. Blueprint là đề xuất kỹ thuật dựa trên repo và tài liệu primary; không phải khẳng định các sản phẩm tự cung cấp toàn bộ yêu cầu. Phải pin version khi triển khai và kiểm tra tính năng/license tại version đó.

## 1. Nguồn primary

| Nguồn | Dùng để kiểm chứng | Giới hạn áp dụng |
|---|---|---|
| [vLLM — Parallelism and Scaling](https://docs.vllm.ai/en/latest/serving/parallelism_scaling/) | Phân biệt multi-GPU/multi-node và parallel deployment | Không thay topology/capacity benchmark của profile |
| [vLLM — Prefix Caching design](https://docs.vllm.ai/en/latest/design/prefix_caching/) | Prefix reuse và cache_salt theo request | Phải kiểm đường pass-through qua gateway; không giải quyết mọi cache/physical remanence |
| [vLLM — Qwen3-VL recipe](https://docs.vllm.ai/projects/recipes/en/latest/Qwen/Qwen3-VL.html) | Có cấu hình Qwen3-VL-235B FP8 TP4 cho ảnh và TP8/BF16 | Không áp recipe sang DeepSeek hoặc toàn modality/context tùy ý |
| [Qwen3-VL-235B FP8 model card](https://huggingface.co/Qwen/Qwen3-VL-235B-A22B-Instruct-FP8) | Checkpoint cụ thể cho showcase VLM lớn | Pin commit, kiểm license/capability/quality khi chọn |
| [LiteLLM — Shared state across proxy workers](https://docs.litellm.ai/docs/router/learn/shared_state) | Redis routing state và soft router RPM/TPM, khác key/team limiter | Không suy built-in soft routing counter là hard financial reservation |
| [Presidio — tài liệu hiện tại](https://presidio.dataprivacystack.org/) | Analyzer/anonymizer, recognizers, language/image processing extension | Cần corpus tiếng Việt/domain; không hứa phát hiện mọi sensitive information |
| [OWASP — Prompt Injection](https://genai.owasp.org/llmrisk/llm01-prompt-injection/) | Direct/indirect/multimodal injection và giảm quyền downstream | System prompt/DLP không phải authorization boundary |
| [AWS — EC2 instance quotas](https://docs.aws.amazon.com/ec2/latest/instancetypes/ec2-instance-quotas.html) | On-Demand/Spot quota theo family/region | Account cụ thể và actual capacity cần kiểm riêng |
| [AWS — Budgets](https://docs.aws.amazon.com/cost-management/latest/userguide/budgets-managing-costs.html) | Budget tracking/action và độ trễ cập nhật | Không là hard real-time invoice cap |
| [AWS — EBS pricing](https://aws.amazon.com/ebs/pricing/) | Storage/provisioned resources có phí riêng | Dự toán theo region/usage, không chỉ GPU |
| [Runpod — Pods billing](https://docs.runpod.io/pods/pricing) | Compute/storage semantics, persistent disks | Stop không tự xóa mọi chi phí; kiểm offer trước launch |
| [Runpod — Serverless billing](https://docs.runpod.io/serverless/pricing) | Flex/active và thời gian worker được tính phí | Scale-to-zero không xóa cold-start/storage cost |
| [Modal — Scaling](https://modal.com/docs/guide/scale) | Min/max containers, idle scale-down, scale-to-zero | Phải chọn owner scaling để không có hai controller xung đột |
| [Modal — Pricing](https://modal.com/pricing) | GPU/CPU/RAM và điều kiện compute vs shared endpoint | Không coi credit compute là free mọi dịch vụ |

Các công thức, retention, SLO, component decomposition và default policy trong blueprint là **quyết định đề xuất**, không được gán thành tính năng hoặc bảo đảm của nguồn trên. Không quote raw prompt hoặc tài liệu doanh nghiệp vào nguồn public.

## 2. Bằng chứng từ repo hiện tại

- `OBSERVABILITY-POLICY.md`: metrics-only, redaction bypass headers, kiểm nội dung ở sink.
- `FINDINGS.md`: startup/recovery timing, những lỗi thật của engine/cache/tokenizer, drift repo-live.
- `ops/fleet/worker/profiles/hopper-deepseek-v41-tp8.env`: model/image pin và tested flags, preflight còn model-specific.
- `ops/fleet/spot-hunter/hunter.py`: reconcile, model registration, ownership, budget rank và các gap cần nâng cấp.
- `ops/fleet/worker/nginx-worker.conf`: drain path khác health; blueprint tách readiness để tránh controller hiểu sai.
- `ops/box/docker-compose.yml`, `ops/box/prometheus.yml`: hub services/mounts/scrapes cần packaging và operational checks.
- `ops/fleet/terraform/`, `ops/iam/`, `access/`: AWS/private access foundation có thể kế thừa, account-specific inputs phải thay.

Những file trên là context thiết kế, không là instruction để chạy cloud mutation. Thư mục blueprint không sửa hoặc deploy chúng.

## 3. Open decisions cần chốt trước implementation milestone tương ứng

| ID | Quyết định | Default an toàn/tiết kiệm | Gate phải chốt |
|---|---|---|---|
| O01 | Provider đầu tiên | Một rented GPU host hoặc AWS một region | M0/M1, trước chi tiền |
| O02 | Ngân sách tháng/phiên | Không auto-purchase large profile | M0/M4 |
| O03 | Model nhỏ/large checkpoint | Small VLM trước, large FP8 candidate | M1/M5 |
| O04 | Dữ liệu demo hay private thật | Synthetic/public | M0, trước mời user |
| O05 | Identity provider/RBAC implementation | OIDC-compatible + app authorization, không dựa paid feature chưa xác nhận | M2 |
| O06 | Hard limit semantics và ledger owner | Durable reservation + Redis coordination | M2 |
| O07 | Streaming strict policy | Strict-buffered cho confidential; inspected stream chỉ allowed class | M3 |
| O08 | DLP recognizers tiếng Việt/code | Local recognizers có holdout corpus | M3 |
| O09 | Image confidential | Deny đến khi coverage/sanitization qualified | M3 |
| O10 | Cache isolation | Server namespace + test; nếu chưa được thì disable sharing/dedicated | M3/M5 |
| O11 | Shared vs dedicated tenant pool | Shared synthetic lab; private theo policy | Trước class cao |
| O12 | Batch/RAG/tool runner | Tắt baseline, extension riêng | Trước bật feature |
| O13 | SLO/RTO/RPO | Lab theo phiên, không HA claim | M6 |
| O14 | External fallback/residency | Deny mặc định | Trước bật provider ngoài |
| O15 | Kubernetes/multi-node/EP/P-D | Chỉ single-node multi-GPU ban đầu | Sau M5 khi có nhu cầu |
| O16 | Telemetry/logging tools | Metadata-only, Prometheus/Grafana baseline | M1/M3 |
| O17 | Final licensed feature map | OSS/managed capabilities được kiểm version/license | M0, trước chọn sản phẩm |
| O18 | Sensitive debug content opt-in | Không có trong baseline | Security decision riêng |

## 4. Risk register

| Risk | Mitigation | Bằng chứng cần có |
|---|---|---|
| Detector bỏ sót/false block | Class gate, local corpus, restrictive unknown handling | Precision/recall theo loại/ngôn ngữ |
| Stream leak trước phát hiện | Strict buffering cho class yêu cầu | Chunk-boundary + structured output tests |
| Shared GPU/cache isolation yếu | Trust pools, namespace, dedicated placement | Cache/API/security tests và documented residuals |
| Host/provider privileged access | Provider trust policy, dedicated/attested nếu cần | Placement review; không marketing confidentiality quá mức |
| Cloud unknown ops/billing delay | Holds, journal, TTL, independent cleanup | Crash/reconcile/invoice drill |
| Autoscale quá chậm model lớn | Warm floor có budget hoặc async/cold status | Boot p95 và queue SLI |
| Model/compiler/driver drift | Immutable release và hardware qualification | Clean boot và regression report |
| Repo-live config drift | Effective digests và versioned deployment | Drift canary, no manual file-only fix |
| Tài khoản cá nhân thiếu quota | Preflight trước session | Approved quotas và available offer |
| Kiến trúc quá lớn để hoàn thành | Modules trước microservices, milestone gates | L1 end-to-end chạy trước extensions |

## 5. Những giới hạn cần nói rõ trong README sản phẩm sau này

Privacy mode và supported data classes; content persistence/retention; provider/region trust; cold-start và planned-off windows; model/API compatibility subset; chất lượng DLP/vision đo được; cancellation/retry semantics; price attribution so với invoice; verified SLO tier; các extension chưa được implement.

Blueprint được xem là đủ để bắt đầu implementation sau khi các quyết định M0 được chốt. Nó chưa là bằng chứng rằng nền tảng đã hoạt động, đã đạt privacy/security guarantees, hoặc đã được triển khai cho user thật.
