import re
s = open('jinsb.xcodeproj/project.pbxproj', encoding='utf-8').read()
# file references: ID /* name */ = {isa = PBXFileReference; ... path = X; ...}
refs = {}
for m in re.finditer(r'([0-9A-F]{24}) /\* (.+?) \*/ = \{isa = PBXFileReference;(.+?)\};', s, re.S):
    rid, name, body = m.group(1), m.group(2), m.group(3)
    p = re.search(r'path = ("?)([^";]+)\1;', body)
    refs[rid] = (name, p.group(2) if p else '')
print('filerefs', len(refs))
for rid,(n,p) in sorted(refs.items(), key=lambda x: x[1][1]):
    print(rid, p)
