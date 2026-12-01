#!/bin/bash
# pet-zzdsa 一键更新：GitHub 最新代码 → Cloudflare Worker(pet-zzdsa) → 线上校验
# 用法：./update.sh
set -euo pipefail
cd "$(dirname "$0")"

echo "== 1/4 拉取 GitHub 最新代码 =="
if [ -z "$(git status --porcelain -- index.html assets 2>/dev/null)" ]; then
  # 工作区干净时以仓库为准；HTTP2 偶发失败自动退回 HTTP1.1 重试一次
  git pull --ff-only origin main \
    || git -c http.version=HTTP/1.1 pull --ff-only origin main \
    || echo "   ! 拉取失败（网络原因），按本地已审内容继续"
else
  echo "   ! 本地有未提交改动（如刚导入的 Muse 新版本），本次按本地内容部署"
fi
COMMIT=$(git log -1 --format='%h %s (%ci)')
echo "   基线提交：$COMMIT"

echo "== 2/4 校验图片引用完整性 =="
python3 - <<'PY'
import re, os, sys
html = open('index.html', encoding='utf-8', errors='replace').read()
html_nc = re.sub(r'<!--[\s\S]*?-->', '', html)          # 注释里的路径不算引用
refs = set()
# 属性引用 + JS 对象里的字符串引用（产品图都存在 img:"assets/..." 这种位置）
for m in re.finditer(r'["\']((?:https://pet\.zzdsa\.com/)?assets/[^"\'\s>]+)["\']', html_nc, re.I):
    u = m.group(1).split('?')[0]
    u = u.replace('https://pet.zzdsa.com/', '')
    refs.add(u)
asset_refs = sorted(refs)
missing = [r for r in asset_refs if not os.path.exists(r)]
print(f"   引用 {len(asset_refs)} 个本地资源，缺失 {len(missing)} 个")
if missing:
    print("   缺失：", ", ".join(missing[:10]))
    print("   ✘ 中止部署：这些资源不在 assets/ 里，直接上线会 404")
    sys.exit(1)
inline = len(re.findall(r'data:image/(png|jpeg|webp);base64,', html))
if inline:
    print(f"   ! 注意：index.html 仍内联了 {inline} 张 base64 图片（会显著变胖，建议改外链）")
PY

echo "== 3/4 同步到 dist、外链化内联图片并部署 =="
mkdir -p dist
cp index.html dist/index.html
rm -rf dist/assets && cp -R assets dist/assets
[ -f robots.txt ] && cp robots.txt dist/robots.txt
[ -f _headers ] && cp _headers dist/_headers
# muse 若又输出「所有图都 base64 内联」的单文件，这里自动拆成独立文件再上线
python3 - <<'PY'
import re, os, hashlib, base64
p = 'dist/index.html'
html = open(p, encoding='utf-8', errors='replace').read()
pat = re.compile(r'data:image/(png|jpeg|jpg|webp);base64,([A-Za-z0-9+/=]+)')
cache, n_keep, n_split = {}, 0, 0
def repl(m):
    global n_keep, n_split
    ext, b64 = m.group(1).replace('jpg', 'jpeg'), m.group(2)
    if len(b64) < 24000:            # 小于 ~18KB 的（图标等）保留内联，省一次请求
        n_keep += 1
        return m.group(0)
    h = hashlib.md5(b64.encode()).hexdigest()[:8]
    if h not in cache:
        name = f'assets/inline-{h}.{ext}'
        os.makedirs('dist/assets', exist_ok=True)
        open(os.path.join('dist', name), 'wb').write(base64.b64decode(b64))
        cache[h] = name
    n_split += 1
    return cache[h]
html2 = pat.sub(repl, html)
if n_split:
    open(p, 'w', encoding='utf-8').write(html2)
    print(f"   内联图片外链化：拆出 {len(cache)} 张、替换 {n_split} 处；保留小图标内联 {n_keep} 处")
    print(f"   首页 {len(html)/1024:.0f}KB -> {len(html2)/1024:.0f}KB")
PY
npx --yes wrangler@latest deploy --config wrangler.toml 2>&1 | grep -E "Uploaded|Deployed|Version|error|ERROR" || true

echo "== 4/4 线上校验 =="
CODE=$(curl -sS -o /tmp/pet_check.html -w "%{http_code}" --max-time 25 https://pet.zzdsa.com/ || echo 000)
SIZE=$(wc -c < /tmp/pet_check.html | tr -d ' ')
echo "   首页 https://pet.zzdsa.com/  ->  $CODE  (${SIZE}B)"
if [ "$CODE" != "200" ]; then echo "   ✘ 上线异常，请回到上一条输出排查"; exit 1; fi
IMG=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 15 https://pet.zzdsa.com/assets/img-01.png || echo 000)
echo "   图片 /assets/img-01.png      ->  $IMG"
echo "   ✔ 更新完成：$COMMIT"
