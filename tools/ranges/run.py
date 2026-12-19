from pathlib import Path
import subprocess as sp,sys,concurrent.futures as cf,os
def run(row):
    mode,seed,idx=row
    path=Path(mode)/f'{seed}-{idx}.png'
    if Path(str(path)+'.f32').exists() and path.exists():return
    path.parent.mkdir(exist_ok=True)
    with path.with_suffix('.log').open('w') as f:
        binary='./control' if mode=='base' else './trial'
        sp.run([binary,'--seed='+str(seed),'--island='+str(idx),'--map='+str(path)],env={**os.environ,'RANGES':mode},stdout=f,check=True)
    print(mode,seed,idx,flush=True)
if __name__=='__main__':
    sites=[l.split()[1:3] for l in Path('sites').read_text().splitlines() if l.split()[3] in ('ridge','inlets','cone')]
    sites.sort(key=lambda p:(int(p[1])>0,p[0]!='7',int(p[0])))
    if os.getenv('SITES'): sites=[s.split('-') for s in os.environ['SITES'].split()]
    with cf.ThreadPoolExecutor(max_workers=int(os.getenv('JOBS',4))) as pool:
        list(pool.map(run,[(m,s,i) for s,i in sites for m in sys.argv[1:] if m in ('heads','base','graded') or (s,i) not in {('7','0'),('6','4'),('7','3'),('8','2')}]))
