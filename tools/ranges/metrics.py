import numpy as np,re,subprocess as sp, csv
from pathlib import Path
from scipy import ndimage as nd
def grid(p):
    h=np.fromfile(p,'<f4')
    return h.reshape(round(h.size**.5),-1)
def examine(path,pr):
    mode=path.parent.name
    key=path.name.split('.')[0]
    txt=path.parent.joinpath(key+'.log').read_text()
    def val(p):return float(re.search(p+'([0-9.]+)',txt)[1].rstrip('.'))
    h=grid(path); b=grid(Path('base')/path.name)
    def lift(p):return grid(p.with_suffix('.lift')).sum(dtype=float)
    u=lift(path)/lift(Path('base')/path.name)
    top=h.max()
    mask=h>0
    a,both=mask.sum(),mask&(b>0)
    r=nd.maximum_filter(h,63)-nd.minimum_filter(h.clip(min=0),63)
    hi=h>=top*.80
    slopes=np.degrees(np.arctan(np.hypot(*np.gradient(h,16))))
    w1=b.max(axis=0).clip(min=0);w2=h.max(axis=0).clip(min=0)
    return dict(site=key,kind=re.search(r'^island: (\w+)',txt,re.M)[1],mode=mode,area=a*.000256,high=top,mean=h[mask].mean(),upper=100*hi.sum()/a,topSlope=np.median(slopes[hi]),relief=np.median(r[mask]),mass=h[mask].sum()*.000000256,live=val('livable '),landings=val('sheltered landings '),crest=val('fall at a crest '),steep=val('over 60° '),low=val('land under 50 m '),density=val('streams draining over 0.12 km² '),basin=val('largest basin at the sea '),coast=val('shore rising 30 m in 50 m '),above=val('height above the nearest stream '),lift_ratio=u,sky=np.abs(w1-w2)[(w1>0)|(w2>0)].mean(),change100=100*(np.abs(h-b)[both]>100).mean(),**dict(zip(('peaks','drop','second','saddle','x1','z1','x2','z2','xp','zp'),map(float,pr))))
if __name__=='__main__':
    paths=sorted(p for p in Path('.').glob('*/*.png.f32') if p.with_suffix('').exists() and p.parent.name not in ('rerun','control2'))
    pr=sp.check_output(['./promin',*map(str,paths)],text=True).splitlines()
    rows=[examine(p,r.split()[1:]) for p,r in zip(paths,pr)]
    with open('data.csv','w') as f:
        w=csv.DictWriter(f,fieldnames=rows[0].keys());w.writeheader()
        for row in rows:w.writerow({k:round(float(v),7) if type(v)!=str else v for k,v in row.items()})
    keys='high area upper topSlope relief live landings steep crest low peaks drop sky change100'.split()
    for kind in ('ridge','inlets','cone'):
        print(kind,' '.join(keys))
        for m in ['base','blocks','heads','both','pulse','surge','graded','shoulders']:
            q=[r for r in rows if r['mode']==m and r['kind']==kind]
            if q:print(m,len(q),*(round(float(np.median([r[k] for r in q])),2) for k in keys))
