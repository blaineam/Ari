import sys,importlib.util,types,os,json
from tokenizers import AddedToken
d=os.path.expanduser('~/.cache/qwen4-mlx/model')
pkg=types.ModuleType('q4'); pkg.__path__=[d]; sys.modules['q4']=pkg
for n in ['encoding_qwen4','tokenization_qwen4']:
    s=importlib.util.spec_from_file_location('q4.'+n,f'{d}/{n}.py'); m=importlib.util.module_from_spec(s); sys.modules['q4.'+n]=m; s.loader.exec_module(m)
tc=json.load(open(d+'/tokenizer_config.json'))
Tok=sys.modules['q4.tokenization_qwen4'].Qwen4Tokenizer
t=Tok(d+'/tiktoken.model',added_tokens_decoder={int(k):AddedToken(v['content'],special=v.get('special',True)) for k,v in tc['added_tokens_decoder'].items()})
out={}
tests=[[{"role":"user","content":"Hi there"}],[{"role":"system","content":"Be brief."},{"role":"user","content":"Hi"},{"role":"assistant","content":"Hello!"},{"role":"user","content":"Bye"}]]
out['chat']=[{'rendered':t.apply_chat_template(m,tokenize=False),'ids':t.apply_chat_template(m,tokenize=True)} for m in tests]
out['enc']=[{'text':s,'ids':t.encode(s,allow_special_tokens=False)} for s in ["Hello, world! 12345 héllo\n\nok","  leading spaces and 日本語 text 🚀","don't I'll We've"]]
print(json.dumps(out,ensure_ascii=False,indent=1))

import random
random.seed(7)
words="the quick brown fox jumps over lazy dog while seven bright planets orbit a distant star and engineers debug careful systems at midnight".split()
para=" ".join(random.choice(words) for _ in range(2600))
msgs=[{"role":"user","content":"Summarize the following text in one sentence.\n\n"+para}]
ids=t.apply_chat_template(msgs,tokenize=True)
json.dump(ids,open(os.path.dirname(os.path.abspath(__file__))+'/long_ids.json','w'))
print("long ids",len(ids))
