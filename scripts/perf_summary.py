"""Parse the six /usr/bin/time -l runs in each benchmark pass."""
from pathlib import Path
from statistics import median
import csv
import sys
import re
with open(sys.argv[1], 'w', newline='') as out:
    writer=csv.writer(out)
    writer.writerow(['version','case','phase','pass','count_or_bytes','ms','gap_ms','user_s','sys_s','peak_RSS_MiB','input_blocks','output_blocks'])
    for filename in sys.argv[2:]:
        log=Path(filename)
        groups={}
        for part in re.split(r'(?m)(?=^(?:UI )?(?:small|large|dev) )',log.read_text())[1:]:
            lines=part.splitlines()
            row=lines[0].split()
            phase='ui' if row[0]=='UI' else 'scan'
            if phase=='ui': row.pop(0)
            def val(key):
                return int(next(line for line in lines if key in line).split()[0])
            times=lines[1].split()
            values=[int(row[1]),float(row[2])*1000, float(row[4])*1000 if phase=='ui' else 0,float(times[2]),float(times[4]),val('maximum resident')/2**20,val('block input'),val('block output')]
            group=groups.setdefault((row[0],phase),[])
            group.append(values)
            writer.writerow([log.stem,row[0],phase,len(group)]+values)
        for case,group in groups.items():
            assert len(group)==3
            print(log.stem,case,[round(median(s),2) for s in zip(*group)])
