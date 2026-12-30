"""Regression eval for textup prompts, through the real app path (`textup run --json`).

Usage: python3 scripts/eval/grade.py scripts/eval/cases.json [REPS]
Cases are [mode, text, expected output language ("en" | "zh")]. Checks are heuristics:
wrong direction, unchanged text, kana / Simplified Chinese, preamble, Markdown decoration.
"""
import json,sys,re,subprocess,concurrent.futures as cf
cases=json.load(open(sys.argv[1])); reps=int(sys.argv[2]) if len(sys.argv)>2 else 2
CJK=re.compile(r'[一-鿿]'); KANA=re.compile(r'[぀-ヿ]')
SIMP=set('这们个说会时为么后发对开过还没样么让给门问间')
PRE=re.compile(r'(translat|^the text|here is|here\'s|^this (text|is)|以下|翻譯如下|譯文|原文|working directory|environment)',re.I)
def check(mode,text,exp,out):
    o=out.strip(); errs=[]
    if not o: return ['empty']
    if o==text.strip() and mode=='translate': errs.append('unchanged')
    if exp=='en' and CJK.search(o): errs.append('has-CJK')
    if exp=='zh':
        if not CJK.search(o): errs.append('no-CJK')
        if KANA.search(o): errs.append('kana')
        if any(c in SIMP for c in o): errs.append('simplified')
    if PRE.search(o) and not PRE.search(text): errs.append('preamble?')
    if o.startswith(('#','**','"','「')) and not text.startswith(('#','**','"','「')): errs.append('decor')
    if '\n\n' in o and '\n' not in text: errs.append('multipara')
    return errs
fails=0; total=0; ms=[]
for r in range(reps):
    for mode,text,exp in cases:
        p=subprocess.run(['textup','run','--json','-m',mode,text],capture_output=True,text=True)
        try: j=json.loads(p.stdout); out=j['text']; ms.append(j['ms'])
        except Exception: out=''; j={}
        e=check(mode,text,exp,out); total+=1
        if e: fails+=1; print(f"FAIL {e} [{mode}] {text[:30]!r} -> {out[:120]!r}")
ms.sort()
print(f"== {total-fails}/{total} pass; p50 {ms[len(ms)//2] if ms else 0}ms p90 {ms[int(len(ms)*.9)] if ms else 0}ms")
