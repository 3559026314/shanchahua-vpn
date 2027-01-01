import json
d = json.load(open('jinsb/default_source.json', encoding='utf-8'))
for p in d['packages']:
    if p.get('id') == 'com.heitaoA.pubg' or p.get('app'):
        print({k: (v[:200] if isinstance(v,str) and k!='iconData' else ('<%d b64>' % len(v) if k=='iconData' else v)) for k,v in p.items()})
print('total packages', len(d['packages']))
