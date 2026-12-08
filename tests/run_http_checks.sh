#!/usr/bin/env bash
# 端到端 HTTP 自检：对已启动的服务跑正常换帧 + 回读校验 + 坏文件矩阵。
# 用法：
#   先启动服务（docker compose up --build 或 python3 server.py）
#   BASE_URL=http://127.0.0.1:8000 bash tests/run_http_checks.sh
set -u

BASE_URL="${BASE_URL:-http://127.0.0.1:8000}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TMP="$(mktemp -d /tmp/apng-http-check.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
ok()   { echo "  ✅ $*"; PASS=$((PASS+1)); }
bad()  { echo "  ❌ $*"; FAIL=$((FAIL+1)); }

json_get() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(d$2)" "$TMP/$1" 2>/dev/null; }

echo "== 目标服务：$BASE_URL =="

# 1. 健康检查
code=$(curl -sS -o "$TMP/health.json" -w '%{http_code}' "$BASE_URL/healthz")
[ "$code" = "200" ] && ok "healthz 200" || bad "healthz HTTP $code"

# 2. 首页
code=$(curl -sS -o "$TMP/index.html" -w '%{http_code}' "$BASE_URL/")
[ "$code" = "200" ] && grep -q 'APNG 换帧工作台' "$TMP/index.html" \
  && ok "首页 200 且含标题" || bad "首页异常 HTTP $code"
grep -q 'local_frame_depends_prev.apng' "$TMP/index.html" && ok "首页列出样例" || bad "首页缺少样例链接"

# 3. 正常换帧（JSON API，0 基帧 1）
code=$(curl -sS -X POST "$BASE_URL/api/replace" \
  -F "apng=@$ROOT/samples/local_frame_depends_prev.apng" \
  -F "png=@$ROOT/samples/replacement_160x120.png" \
  -F "frame=1" -F "base=zero" \
  -o "$TMP/ok.json" -w '%{http_code}')
[ "$code" = "200" ] && [ "$(json_get ok.json "['ok']")" = "True" ] \
  && ok "API 正常换帧 HTTP 200" || { bad "API 正常换帧失败 HTTP $code"; cat "$TMP/ok.json"; }

JOB=$(json_get ok.json "['job_id']")
BYTES=$(json_get ok.json "['output_bytes']")
DL=$(json_get ok.json "['download_url']")
echo "     job=$JOB output_bytes=$BYTES"

# 4. 下载并回读校验
code=$(curl -sS -o "$TMP/out.apng" -w '%{http_code}' "$BASE_URL$DL")
[ "$code" = "200" ] && ok "下载成片 HTTP 200" || bad "下载失败 HTTP $code"
GOT=$(stat -c %s "$TMP/out.apng" 2>/dev/null || stat -f %z "$TMP/out.apng")
[ "$GOT" = "$BYTES" ] && ok "下载字节数 $GOT == 报告 $BYTES" || bad "字节数不符 got=$GOT want=$BYTES"

if python3 "$ROOT/tests/verify_output.py" \
      --original "$ROOT/samples/local_frame_depends_prev.apng" \
      --replacement "$ROOT/samples/replacement_160x120.png" \
      --output "$TMP/out.apng" --frame 1 --expect-bytes "$BYTES" >"$TMP/verify.log" 2>&1; then
  ok "回读校验通过（像素不变量 + 元数据 + Pillow 交叉核对）"
else
  bad "回读校验失败，见 $TMP/verify.log"; cat "$TMP/verify.log"
fi

# 5. HTML 表单（1 基帧 2 => 索引 1），结果页必须显示字节数
code=$(curl -sS -X POST "$BASE_URL/process" \
  -F "apng=@$ROOT/samples/local_frame_depends_prev.apng" \
  -F "png=@$ROOT/samples/replacement_160x120.png" \
  -F "frame=2" -F "base=one" \
  -o "$TMP/result.html" -w '%{http_code}')
[ "$code" = "200" ] && ok "表单提交 HTTP 200" || bad "表单提交 HTTP $code"
grep -q "<div class=\"b-num\">$BYTES</div>" "$TMP/result.html" \
  && ok "结果页显示成片字节数 $BYTES" || bad "结果页未显示字节数 $BYTES"
grep -q "替换帧：第 1 帧" "$TMP/result.html" && ok "1 基帧号 2 正确映射到索引 1" || bad "帧号基址映射错误"
grep -q "/download/" "$TMP/result.html" && ok "结果页含下载链接" || bad "结果页缺少下载链接"

# 6. 坏文件矩阵：必须 422 且报出文件与字节位置
check_error () {
  local case_name="$1"; shift
  local allow_null="no"
  if [ "${1:-}" = "--allow-null-offset" ]; then allow_null="yes"; shift; fi
  local body="$TMP/err_$case_name.json"
  local code
  code=$(curl -sS -X POST "$BASE_URL/api/replace" "$@" -o "$body" -w '%{http_code}')
  if [ "$code" != "422" ]; then bad "$case_name 期望 422，实际 $code"; return; fi
  python3 - "$body" "$case_name" "$allow_null" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
e = d.get('error') or {}
null_ok = sys.argv[3] == "yes"
offset_ok = isinstance(e.get('offset'), int) or (null_ok and e.get('offset') is None)
ok = (not d.get('ok')) and e.get('file') and offset_ok and e.get('message')
if ok:
    print(f"  ✅ {sys.argv[2]}: {e['code']} 文件={e['file']} 偏移={e['offset']}")
    sys.exit(0)
print(f"  ❌ {sys.argv[2]}: 错误结构缺少 file/offset -> {d}")
sys.exit(1)
EOF
  [ $? -eq 0 ] && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
}

check_error crc       -F "apng=@$ROOT/samples/tail_crc_error.apng" \
                      -F "png=@$ROOT/samples/replacement_160x120.png" -F "frame=1"
check_error trunc     -F "apng=@$ROOT/samples/tail_truncated.apng" \
                      -F "png=@$ROOT/samples/replacement_160x120.png" -F "frame=1"
check_error oob       -F "apng=@$ROOT/samples/frame_out_of_bounds.apng" \
                      -F "png=@$ROOT/samples/replacement_160x120.png" -F "frame=1"
check_error palette   -F "apng=@$ROOT/samples/local_frame_depends_prev.apng" \
                      -F "png=@$ROOT/samples/palette_160x120.png" -F "frame=1"
check_error dim       -F "apng=@$ROOT/samples/local_frame_depends_prev.apng" \
                      -F "png=@$ROOT/samples/replacement_120x80.png" -F "frame=1"
# 帧“号”超出帧数属于表单输入错误，无文件字节偏移，允许 offset=null
check_error frange --allow-null-offset \
                      -F "apng=@$ROOT/samples/local_frame_depends_prev.apng" \
                      -F "png=@$ROOT/samples/replacement_160x120.png" -F "frame=9"

# 7. 样例静态路由
code=$(curl -sS -o /dev/null -w '%{http_code}' "$BASE_URL/samples/tail_crc_error.apng")
[ "$code" = "200" ] && ok "样例文件路由 200" || bad "样例路由 HTTP $code"

# ===========================================================================
# 8. 封面制作：独立封面布局（任选帧）
# ===========================================================================
code=$(curl -sS -X POST "$BASE_URL/api/cover" \
  -F "apng=@$ROOT/samples/cover_independent_cover.apng" \
  -F "frame=1" -F "base=zero" -F "cover_mode=default_image" \
  -o "$TMP/cover.json" -w '%{http_code}')
[ "$code" = "200" ] && [ "$(json_get cover.json "['ok']")" = "True" ] \
  && ok "API 封面制作（独立封面）HTTP 200" \
  || { bad "API 封面制作失败 HTTP $code"; cat "$TMP/cover.json"; }

CJOB=$(json_get cover.json "['job_id']")
CBYTES=$(json_get cover.json "['output_bytes']")
CELAPSED=$(json_get cover.json "['elapsed_ms']")
CDL=$(json_get cover.json "['download_url']")
echo "     job=$CJOB output_bytes=$CBYTES elapsed_ms=$CELAPSED"
[ -n "$CELAPSED" ] && ok "API 返回制作耗时 elapsed_ms=$CELAPSED" || bad "缺少 elapsed_ms"

code=$(curl -sS -o "$TMP/cover.apng" -w '%{http_code}' "$BASE_URL$CDL")
[ "$code" = "200" ] && ok "下载封面成片 HTTP 200" || bad "封面下载失败 HTTP $code"
CGOT=$(stat -c %s "$TMP/cover.apng" 2>/dev/null || stat -f %z "$TMP/cover.apng")
[ "$CGOT" = "$CBYTES" ] && ok "封面下载字节数 $CGOT == 报告 $CBYTES" || bad "封面字节数不符 got=$CGOT want=$CBYTES"

if python3 "$ROOT/tests/verify_cover.py" \
      --source "$ROOT/samples/cover_independent_cover.apng" \
      --output "$TMP/cover.apng" --frame 1 --mode default_image \
      --expect-bytes "$CBYTES" >"$TMP/verify_cover.log" 2>&1; then
  ok "封面回读校验通过（静态默认图 + 动画逐帧 + Pillow 交叉核对）"
else
  bad "封面回读校验失败，见 $TMP/verify_cover.log"; cat "$TMP/verify_cover.log"
fi

# 9. 封面表单（HTML 结果页必须显示字节数与耗时）
code=$(curl -sS -X POST "$BASE_URL/cover/process" \
  -F "apng=@$ROOT/samples/cover_independent_cover.apng" \
  -F "frame=2" -F "base=one" -F "cover_mode=default_image" \
  -o "$TMP/cover_result.html" -w '%{http_code}')
[ "$code" = "200" ] && ok "封面表单提交 HTTP 200" || bad "封面表单 HTTP $code"
grep -q "<div class=\"b-num\">$CBYTES</div>" "$TMP/cover_result.html" \
  && ok "封面结果页显示成片字节数 $CBYTES" || bad "封面结果页未显示字节数"
grep -q "ms</span>" "$TMP/cover_result.html" && ok "封面结果页显示制作耗时" || bad "封面结果页缺少耗时"
grep -q "封面帧：第 1 帧" "$TMP/cover_result.html" && ok "1 基帧号 2 正确映射到封面帧 1" || bad "封面帧号映射错误"
grep -q "/download/" "$TMP/cover_result.html" && ok "封面结果页含下载链接" || bad "封面结果页缺少下载链接"

# 10. 封面入口页与一次性直取接口
code=$(curl -sS -o "$TMP/cover_index.html" -w '%{http_code}' "$BASE_URL/cover")
[ "$code" = "200" ] && grep -q '封面制作' "$TMP/cover_index.html" \
  && ok "封面入口页 200" || bad "封面入口页异常 HTTP $code"
code=$(curl -sS -X POST "$BASE_URL/cover/fetch" \
  -F "apng=@$ROOT/samples/cover_independent_cover.apng" \
  -F "frame=0" -F "cover_mode=default_image" \
  -o "$TMP/cover_direct.apng" -w '%{http_code}')
[ "$code" = "200" ] && ok "封面直取接口 HTTP 200" || bad "封面直取失败 HTTP $code"
curl -sS -X POST "$BASE_URL/cover/fetch" \
  -F "apng=@$ROOT/samples/cover_independent_cover.apng" \
  -F "frame=0" -F "cover_mode=default_image" \
  -o "$TMP/cover_direct2.apng"
cmp -s "$TMP/cover_direct.apng" "$TMP/cover_direct2.apng" \
  && ok "封面直取产物重复请求字节确定一致" || bad "封面直取产物不确定"

# 11. 默认图即首帧布局（仅帧 0 合法）
code=$(curl -sS -X POST "$BASE_URL/api/cover" \
  -F "apng=@$ROOT/samples/cover_default_first_frame.apng" \
  -F "frame=0" -F "cover_mode=first_frame" \
  -o "$TMP/cover_ff.json" -w '%{http_code}')
[ "$code" = "200" ] && ok "默认图即首帧布局 HTTP 200" \
  || { bad "默认图即首帧布局失败 HTTP $code"; cat "$TMP/cover_ff.json"; }
FFJOB=$(json_get cover_ff.json "['job_id']")
FFBYTES=$(json_get cover_ff.json "['output_bytes']")
curl -sS -o "$TMP/cover_ff.apng" "$BASE_URL/download/$FFJOB"
python3 "$ROOT/tests/verify_cover.py" \
  --source "$ROOT/samples/cover_default_first_frame.apng" \
  --output "$TMP/cover_ff.apng" --frame 0 --mode first_frame \
  --expect-bytes "$FFBYTES" >"$TMP/verify_ff.log" 2>&1 \
  && ok "默认图即首帧回读校验通过" || { bad "首帧布局回读失败"; cat "$TMP/verify_ff.log"; }

# 12. 封面坏文件/坏参数矩阵：422 且带文件与字节偏移
check_cover_error () {
  local case_name="$1"; shift
  local allow_null="no"
  if [ "${1:-}" = "--allow-null-offset" ]; then allow_null="yes"; shift; fi
  local body="$TMP/cerr_$case_name.json"
  local code
  code=$(curl -sS -X POST "$BASE_URL/api/cover" "$@" -o "$body" -w '%{http_code}')
  if [ "$code" != "422" ]; then bad "封面-$case_name 期望 422，实际 $code"; return; fi
  python3 - "$body" "$case_name" "$allow_null" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
e = d.get('error') or {}
null_ok = sys.argv[3] == "yes"
offset_ok = isinstance(e.get('offset'), int) or (null_ok and e.get('offset') is None)
ok = (not d.get('ok')) and e.get('file') and offset_ok and e.get('message')
if ok:
    print(f"  ✅ 封面-{sys.argv[2]}: {e['code']} 文件={e['file']} 偏移={e['offset']}")
    sys.exit(0)
print(f"  ❌ 封面-{sys.argv[2]}: 错误结构缺少 file/offset -> {d}")
sys.exit(1)
EOF
  [ $? -eq 0 ] && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
}

check_cover_error seq      -F "apng=@$ROOT/samples/cover_bad_sequence.apng" \
                         -F "frame=0" -F "cover_mode=default_image"
check_cover_error crc      -F "apng=@$ROOT/samples/tail_crc_error.apng" \
                         -F "frame=0" -F "cover_mode=default_image"
check_cover_error trunc    -F "apng=@$ROOT/samples/tail_truncated.apng" \
                         -F "frame=0" -F "cover_mode=default_image"
check_cover_error palette  -F "apng=@$ROOT/samples/palette_160x120.png" \
                         -F "frame=0" -F "cover_mode=default_image"
# 默认图即首帧却选非 0 帧：表单语义错误，无文件字节偏移
check_cover_error mode --allow-null-offset \
                         -F "apng=@$ROOT/samples/cover_default_first_frame.apng" \
                         -F "frame=1" -F "cover_mode=first_frame"
# 帧号越界同样允许 offset=null
check_cover_error frange --allow-null-offset \
                         -F "apng=@$ROOT/samples/cover_independent_cover.apng" \
                         -F "frame=9" -F "cover_mode=default_image"

echo
echo "========================================"
echo "HTTP 自检结果：PASS=$PASS FAIL=$FAIL"
echo "========================================"
[ "$FAIL" -eq 0 ]
