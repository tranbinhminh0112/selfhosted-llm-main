#!/usr/bin/env bash
# ab-measure.sh -- the same numbers as the FP8 baseline (2026-09-11 04:03 UTC), on the box,
# against raw vLLM :8001. Synthetic prompts only. Prints one block you can paste into README.
#   ab-measure.sh [label]
set -u
L=${1:-$(systemctl is-active vllm-glm-nvfp4.service >/dev/null 2>&1 && echo nvfp4 || echo fp8)}
U=http://127.0.0.1:8001; M=glm-5-3-flash
J=$(journalctl -u vllm-glm-nvfp4.service -u vllm-glm.service --no-pager -b -o cat --since "-30min")
echo "=== $L  $(date -u +%FT%TZ) ==="
echo "backend : $(grep -oE "Using '[A-Za-z_0-9]+' (NvFp4|Fp8) MoE backend|Using [A-Za-z ]+ Unquantized MoE backend" <<<"$J" | sort -u | tr '\n' ';')"
echo "KV      : $(grep -oE 'GPU KV cache size: [0-9,]+ tokens, Maximum concurrency for [0-9,]+ tokens per request: [0-9.]+x' <<<"$J" | tail -1)"
echo "weights : $(grep -oE 'Loading weights took [0-9.]+ seconds' <<<"$J" | tail -1)"
echo "init    : $(grep -oE 'init engine \(profile, create kv cache, warmup model\) took [0-9.]+ s' <<<"$J" | tail -1)"
echo "errors  : $(grep -cE 'ERROR|Traceback' <<<"$J") lines (last 30 min, both units)"
short() { # 3 short completions: wall time
  for i in 1 2 3; do
    s=$(date +%s.%N)
    curl -s -m 60 $U/v1/chat/completions -H 'content-type: application/json' -d "{\"model\":\"$M\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with the single word: pong $i\"}],\"max_tokens\":16,\"temperature\":0,\"chat_template_kwargs\":{\"enable_thinking\":false}}" >/dev/null
    printf 'short   : %.2f s\n' "$(echo "$(date +%s.%N) - $s" | bc)"
  done
}
decode() { # 2x 400-token greedy decode: tok/s from usage
  for i in 1 2; do
    s=$(date +%s.%N)
    r=$(curl -s -m 180 $U/v1/completions -H 'content-type: application/json' -d "{\"model\":\"$M\",\"prompt\":\"Write a long, detailed essay about the history of the number zero, run $i.\",\"max_tokens\":400,\"temperature\":0,\"ignore_eos\":true}")
    e=$(echo "$(date +%s.%N) - $s" | bc)
    n=$(python3 -c "import sys,json;print(json.load(sys.stdin)['usage']['completion_tokens'])" <<<"$r" 2>/dev/null || echo 0)
    printf 'decode  : %s tok in %.2f s = %.1f tok/s\n' "$n" "$e" "$(echo "$n / $e" | bc -l)"
  done
}
short; decode
m=$(curl -s -m 5 $U/metrics)
acc=$(grep -E '^vllm:spec_decode_num_accepted_tokens_total' <<<"$m" | awk '{s+=$NF} END{print s+0}')
dr=$(grep -E '^vllm:spec_decode_num_drafts_total' <<<"$m" | awk '{s+=$NF} END{print s+0}')
[ "$dr" != 0 ] && printf 'MTP     : %.2f accepted tokens / draft (%s drafts)\n' "$(echo "$acc / $dr" | bc -l)" "$dr" || echo "MTP     : no draft metrics"
echo "greedy  : $(curl -s -m 60 $U/v1/completions -H 'content-type: application/json' -d "{\"model\":\"$M\",\"prompt\":\"def fibonacci(n):\",\"max_tokens\":48,\"temperature\":0}" | python3 -c "import sys,json;print(repr(json.load(sys.stdin)['choices'][0]['text'][:160]))" 2>/dev/null)"
