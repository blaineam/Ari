import sys, json, os, numpy as np
import mlx.core as mx
from pathlib import Path
from mlx_vlm.utils import load_model
path = Path(os.path.expanduser('~/.cache/qwen4-mlx/model'))
model = load_model(path, lazy=True)
ids = [248045,8678,198,24342,286,4879,369,716,310,1496,13,248046,198,248045,846,198,12675,1017,248046,198,248045,74455,198,248068]
if len(sys.argv)>2: ids = json.load(open(sys.argv[2]))
lm = model.language_model
from mlx_lm.models.cache import make_prompt_cache
cache = lm.make_cache() if hasattr(lm,'make_cache') else None
out=None
for i in range(0,len(ids),512):
    out = lm(mx.array([ids[i:i+512]]), cache=cache); mx.eval(out.logits if hasattr(out,'logits') else out)

logits = out.logits if hasattr(out,'logits') else out
last = logits[0,-1].astype(mx.float32)
mx.eval(last)
a = np.array(last)
top = np.argsort(-a)[:8]
print("top8 ids:", top.tolist(), "values:", [float(a[i]) for i in top])
json.dump(a.tolist(), open(sys.argv[1],'w'))
nxt = int(a.argmax()); gen=[]
for _ in range(40):
    gen.append(nxt)
    o = lm(mx.array([[nxt]]), cache=cache)
    l = (o.logits if hasattr(o,'logits') else o)[0,-1].astype(mx.float32)
    nxt = int(mx.argmax(l).item())
print("generated:", gen)
