import pathlib,sys
root=pathlib.Path(sys.argv[1])
for name,n in [('small',10000),('large',100000),('dev',20000)]:
    for i in range(n):
        d=root/name
        if name=='dev': d=d/['node_modules','.git','target','DerivedData'][i%4]/str(i//20)/'src'
        if i==0 or name=='dev': d.mkdir(parents=True,exist_ok=True)
        p=d/f'file{i}.txt'
        if not p.exists(): p.write_bytes(b'abc')
