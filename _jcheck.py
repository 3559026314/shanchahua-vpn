import re, os, json
p = 'jinsb.xcodeproj/project.pbxproj'
s = open(p, encoding='utf-8', errors='replace').read()
# 找出所有 PBXFileReference 里 path = 的文件
refs = re.findall(r'path = ("?[^";]+"?);', s)
missing = []
for r in refs:
    r = r.strip('"')
    if r.endswith(('.m','.mm','.h','.c','.swift','.plist','.json','.s','.storyboard','.xcassets','.png','.x')):
        if not os.path.exists(os.path.join('jinsb', r)) and not os.path.exists(r):
            missing.append(r)
print('missing refs:', missing[:40], len(missing))
print('bundle ids:', sorted(set(re.findall(r'PRODUCT_BUNDLE_IDENTIFIER = ([^;]+);', s))))
print('entitlements refs:', re.findall(r'CODE_SIGN_ENTITLEMENTS = ([^;]+);', s))
print('arch:', sorted(set(re.findall(r'ARCHS = ([^;]+);', s)))[:5])
print('deployment:', sorted(set(re.findall(r'IPHONEOS_DEPLOYMENT_TARGET = ([^;]+);', s)))[:5])
print('frameworks:', sorted(set(re.findall(r'(\w+\.framework)', s)))[:20])
print('libs:', sorted(set(re.findall(r'(lib\w+\.(?:tbd|dylib|a))', s)))[:20])
