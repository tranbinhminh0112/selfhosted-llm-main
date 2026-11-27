import json, time, urllib.request, sys, random
U="http://127.0.0.1:8001"
def call(prompt, max_tokens=1):
    body=json.dumps({"model":"glm-5-3-flash","prompt":prompt,"max_tokens":max_tokens,"temperature":0}).encode()
    t=time.time(); r=urllib.request.urlopen(urllib.request.Request(U+"/v1/completions",body,{"content-type":"application/json"}),timeout=600).read(); e=time.time()-t
    u=json.loads(r)["usage"]; return u["prompt_tokens"], e
words="alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega".split()
random.seed(int(sys.argv[1]) if len(sys.argv)>1 else 1)
for target in (8000, 32000, 131000):
    p=" ".join(random.choice(words) for _ in range(int(target*1.15)))  # unique per seed: no prefix-cache hit
    n,e=call(p)
    print(f"prefill : {n:>7} prompt tok in {e:6.2f} s = {n/e:8.0f} tok/s (TTFT, max_tokens=1)")
# cached re-run of the last prompt: prefix-cache path
n,e=call(p); print(f"cached  : {n:>7} prompt tok in {e:6.2f} s (same prompt again, prefix cache)")
