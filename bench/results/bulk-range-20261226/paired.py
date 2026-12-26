import argparse, os, time, json, tempfile, subprocess, pathlib, tomllib, random, re, statistics
parser=argparse.ArgumentParser()
parser.add_argument('--base',required=True,type=pathlib.Path)
parser.add_argument('--candidate',required=True,type=pathlib.Path)
parser.add_argument('--out',required=True,type=pathlib.Path)
parser.add_argument('--cpus',default='2-6')
args=parser.parse_args()
if args.out.exists(): parser.error('output exists')
bins={'base':args.base,'repo':args.candidate}
suite=tomllib.loads((args.candidate/'bench/zbmk/suite.toml').read_text())
cases=suite['benchmarks']+[{'name':'sm-repeat','args':['sm-repeat','t=1000'],'runtimes':['bench'],'ops_per_run':500000}]
rows=[]
rng=random.Random(20261226)
for b in cases:
    name=b['name']; binary=b['runtimes'][0]
    for ri in range(3):
        variants=['base','repo'];rng.shuffle(variants)
        for variant in variants:
            cmd=['timeout','--kill-after=2','45','taskset','-c',args.cpus,str(bins[variant]/'zig-out/bin'/binary),*(['variant'] if binary=='bench' else []),*b['args']]
            with tempfile.TemporaryFile() as f:
                start=time.perf_counter_ns(); proc=subprocess.Popen(cmd,stdout=f,stderr=f)
                _,status,ru=os.wait4(proc.pid,0); elapsed=time.perf_counter_ns()-start
                rc=os.waitstatus_to_exitcode(status);proc.returncode=rc;f.seek(0);out=f.read().decode(errors='replace')
            row=dict(case=name,round=ri,variant=variant,wall_ns=elapsed,rss_kib=ru.ru_maxrss,rc=rc,out=out)
            if rc==0:
                if binary=='bench':
                    m=re.search(r'(?m)^(\S+)\s+((?:\d+\s+){19}\d+)\s*$',out)
                    if m:
                        x=list(map(int,m[2].split())); row.update(ns_op=x[1]/x[0],allocs_op=x[2]/x[0],bytes_op=x[3]/x[0],internal_rss_kib=x[8],check=x[7])
                elif binary=='bench-rt':
                    m=re.search(r'(?m)^(\S+_rt_\S+)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)$',out)
                    if m: row.update(ns_op=float(m[2]),allocs_op=float(m[3]),bytes_op=float(m[4]))
                else:
                    m=re.search(r'(?m)^(\S+)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s*$',out)
                    if m: row.update(bytes_op=float(m[2]),ns_op=float(m[3]))
            rows.append(row);args.out.write_text(json.dumps(rows,indent=2))
    d={}
    for field in ('wall_ns','rss_kib','ns_op','bytes_op'):
        ratio=[]
        for r in range(3):
            pair={q['variant']:q for q in rows if q['case']==name and q['round']==r}
            if len(pair)==2 and all(v['rc']==0 and field in v for v in pair.values()) and pair['base'][field]!=0:
                ratio.append(pair['repo'][field]/pair['base'][field])
        if ratio:d[field]=round(statistics.median(ratio),4)
    print(name, d, 'RCs', [r['rc'] for r in rows if r['case']==name], flush=True)
