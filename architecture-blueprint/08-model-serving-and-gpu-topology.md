# 08 — Model serving, GPU topology và performance

## 1. Model profile là hợp đồng có kiểm chứng

Một release phải pin weights revision/checksum, tokenizer + chat template, engine/base image digest, patch set, driver/CUDA compatibility, quantization, hardware topology, API capabilities, max input/output/media, measured concurrency và startup/recovery envelope. Profile cũng chứa privacy capabilities: cache isolation, logging behavior, abort support và output format.

Không dùng một profile DeepSeek chỉ đổi tên model thành Qwen. Parser, speculative decoding, attention, KV layout, vision tower, CPU offload và custom patch có tính model/build-specific. Patches phải thành image build artifact được test; startup không mount file bất kỳ không có checksum.

## 2. Các cấp model của project

| Profile logical | Mục tiêu | Cấu hình khởi điểm cần đo |
|---|---|---|
| small-vlm | Phát triển end-to-end | 4–8B, 1 GPU 24GB, context 8K, ít ảnh |
| medium-vlm | Benchmark và so sánh precision | 30–32B quantized trên 48GB; BF16 trên nhóm GPU đủ RAM |
| large-vlm-fp8 | Showcase hosting 200–235B | Qwen3-VL-235B FP8 có recipe TP4 H100 cho ảnh; đo lại profile cụ thể |
| deepseek-existing | Di trú cấu hình repo | Giữ pinned recipe làm tham chiếu, không coi đã đạt mọi gate mới |
| dedicated-tenant | Dữ liệu class cao | Replica/host riêng theo policy; model size không quyết định isolation |

Đây là envelope dự kiến, không phải compatibility matrix đã chạy. Khả năng budget/availability có thể chọn 70–72B làm milestone trước 235B. Một release lớn được demo phải thực sự chạy trên phần cứng tương ứng.

## 3. Bộ nhớ và tính capacity

Weights raw xấp xỉ N parameters × bytes/parameter. Với 235B: BF16 khoảng 470GB decimal, FP8 khoảng 235GB, 4-bit khoảng 117,5GB trước scales/metadata và phần module giữ precision cao hơn. Đây không phải toàn memory footprint.

Tổng VRAM cần có: weights shards + KV cache + activation/workspace + vision encoder + CUDA graphs/compile buffers + communication buffers + fragmentation + safety margin. Phần nhân bản giữa ranks phải cộng đúng; tổng VRAM toàn node không chứng minh từng rank fit. GB decimal và GiB phải ghi rõ.

KV phụ thuộc architecture, KV heads/layers, dtype, context, concurrent sequences và cache sharing. Không dùng công thức transformer chuẩn cho mọi MoE/MLA/hybrid model. Đo runtime KV pool, startup max-concurrency estimate và load ladder; sau đó xác định supported workload envelope.

MoE active parameters giảm compute theo token, không làm toàn weights tự biến mất khỏi GPU. CPU/NVMe offload tiết kiệm VRAM nhưng tăng latency/bandwidth và trust footprint; chỉ bật sau benchmark và failure test.

## 4. Phân biệt các loại parallelism

| Kiểu | Đơn vị scale | Dùng khi | Rủi ro/điều kiện |
|---|---|---|---|
| Tensor parallel (TP) | Shard layer trên nhiều GPU | Một model không fit hoặc cần bandwidth | NCCL/link topology; layer/head divisibility; một rank lỗi ảnh hưởng replica |
| Pipeline parallel (PP) | Nhóm layer theo stage | Model quá lớn cho node hoặc topology phù hợp | Bubble, stage imbalance, failure coordination |
| Expert parallel (EP) | Phân expert của MoE | Engine/model hỗ trợ và workload phù hợp | All-to-all, routing imbalance; cần benchmark |
| Data parallel (DP) | Nhiều replica model đầy đủ | Tăng throughput/availability | Nhân toàn weights/cost; cache từng replica |
| Prefill/decode disaggregation | Pool P/D riêng | Workload đủ lớn và KV transport đã chứng minh | KV transfer, coordinator, network và correctness phức tạp |

Baseline L2 dùng một node nhiều GPU. L3 tăng DP replica nguyên nhóm. PP/multi-node/P-D là extension có decision gate riêng, không bắt buộc để showcase hoàn chỉnh.

## 5. GPU group và scheduling

Replica spec nêu GPU count/type/memory, cùng host hay nhiều host, NVLink/NVSwitch/EFA/IB yêu cầu, host RAM/NVMe và network bandwidth. Provider offer phải match toàn spec; không chỉ match tổng GB VRAM.

Worker preflight xác minh số card, GPU UUID/topology, driver/runtime, peer access/NCCL smoke nếu cần, disk mount/free space, artifacts, config parser và patch import. NCCL test chạy trong môi trường production-like không mở network ports public. Profile chưa pass không được nhận traffic thật.

Model swap không hot-load vào cùng GPU đang đầy. Drain old replica, stage new artifact trên host khác hoặc chấp nhận downtime trên một host. Zero-downtime upgrade model cần duplicate capacity; controller reserve chi phí phần overlap.

## 6. Batching và memory guard

Gateway admission kiểm aggregate workload; vLLM vẫn thực hiện continuous batching. Không coi max_num_seqs là concurrency guarantee ở mọi context. Long prompt, speculative decoding và multimodal profiling có thể làm workspace tăng mạnh.

Đo max batched tokens, max sequences, graph mode và GPU utilization target theo profile. OOM → đánh dấu unhealthy và giảm approved envelope bằng release/policy change có version; không loop restart mãi với cùng config. Không tự đổi quantization hoặc context của request để cứu OOM.

Test ladder đề xuất: short text → mixed text/image → context tăng dần → concurrency tăng dần → soak với cancellation và mixed lengths. Ghi số request failed/preempted, queue time, actual output và tokenization revision.

## 7. Cache tiers

| Cache | Baseline | Điều kiện mở rộng |
|---|---|---|
| Engine prefix KV | Cho phép trong cùng trust domain khi cache salt thực sự hoạt động | Test API pass-through, revision namespace và timing isolation |
| Encoder/media preprocessing | Tenant-scoped hoặc dedicated pool | Không dùng global hash media trần làm cross-tenant cache |
| External KV RAM như Mooncake | Tắt trên profile mới | Chứng minh correctness multi-group, lease, failure-recompute, isolation |
| NVMe KV tier | Tắt | Encryption, lifecycle, startup hygiene, benchmark read vs recompute |
| Response/semantic cache | Tắt | Tenant authorization, redaction version, invalidation, deletion |
| Compile cache | Artifact/runtime cache không chứa prompt theo build được test | Namespace engine/GPU/model revision; không chia file ghi đồng thời không an toàn |

KV bị nghi sai phải invalidate/recompute, không fallback sang bảng block stale. Bất kỳ caching/offload nào làm tăng dữ liệu phải bảo vệ, không chỉ là tuning performance.

## 8. Tối ưu và chất lượng

Một lần thay một biến: precision, KV dtype, speculative config, batched tokens hoặc cache tier. So sánh cùng dataset, temperature, input/output lengths, images, concurrency và warm/cold state. Quantization cần quality regression riêng; tốc độ tăng không đủ nếu output bị sai.

Speculative decoding phải được model/build hỗ trợ; không áp DSpark/MTP của model này cho model khác. Đo acceptance, throughput và chất lượng với sampling thực tế. Tool/JSON validity và image understanding là quality gates bổ sung.

## 9. Training, LoRA và RAG

Baseline là inference, không training/fine-tuning. User-uploaded LoRA là artifact chưa tin cậy; nếu bật cần registry/validation/quota/isolation và cache namespace. Không chạy fine-tuning trên cùng pool live vì sẽ phá memory/capacity/SLO. RAG là service riêng có document ACL và privacy pipeline, không gắn vector DB vào inference chỉ để có thêm component.

## 10. Acceptance cho một profile

Release chỉ approved sau: reproducible boot, model/tokenizer/digest đúng, text+image semantic tests, contract API, logging/privacy canary, topology checks, load envelope, cancellation behavior, OOM recovery, cache correctness nếu bật và cost report. Profile có flags “experimental” không được tự vào tenant confidential pool.
