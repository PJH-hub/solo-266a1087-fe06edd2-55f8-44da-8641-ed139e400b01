# 展馆讲解动画 · APNG 换帧 / 封面制作工作台

一个 Flask 网页工具，提供两个入口（同一套严格校验与纯标准库编解码管线）：

1. **换帧工作台**：上传**展馆讲解 APNG** 和一张**同画布大小的 8 位非隔行 RGBA 静态 PNG**，
   按帧号把某一帧的整幅画面换成替换图，下载可播放的新 APNG。
2. **封面制作（本次新增）**：只上传一份 **APNG**，选择原动画中的一帧，
   下载**静态展机与动画展机共用的同一份成片**——只读静态 PNG 的展机解码出
   所选帧合成后的整幅 RGBA；播放 APNG 的展机得到与源片画面、帧序、时长、
   循环次数完全一致的动画。

核心保证（两个入口共同）：

- 输入都**逐 chunk 校验到文件末尾**（长度边界 + 每块 CRC + 全流解压/反滤波/合成），
  全部通过后才生成任务、开放下载；
- 遇到**截断、CRC 错误、帧序错误、帧区域越界**，返回/显示**文件名与字节偏移**；
- 结果页与 API 都给出**成片字节数**；封面结果页与 API 另外给出**制作耗时**。

封面制作的专属保证：

- 源片限 **8 位、非隔行、RGBA（color type 6）**、所有动画帧
  **blend_op=SOURCE、dispose_op=NONE**；
- 静态 PNG 解码成片（忽略 `acTL/fcTL/fdAT`）得到的像素 ==
  所选帧**合成后的整幅 RGBA**（逐字节）；
- 动画播放的**画面、帧序、每帧时长（`delay_num/delay_den`）、
  循环次数（`acTL num_plays`）照旧**；
- 默认图支持两种布局：**独立封面**（默认图与首帧是两份独立图像，任选帧）
  与**默认图即首帧**（标准 APNG 布局，仅能选第 0 帧）；
- 源片已有独立封面、且首个动画帧只覆盖局部时，重编码后该帧矩形之外的
  区域**仍然透明**。

换帧入口的核心保证（保持不变）：

- 新（被替换）帧的成片像素与替换 PNG **逐字节一致**（PNG 无损）；
- 其余各帧**合成后的整幅 RGBA 像素保持原样**；
- **帧数、每帧时长（`delay_num/delay_den`）、循环次数（`acTL num_plays`）照旧**。

## 工作原理

任务约定输入动画的语义为：首帧是铺满画布的默认图，后续帧可局部覆盖，
所有帧 `blend_op=SOURCE`（帧 RGBA 整体覆盖矩形）、`dispose_op=NONE`。
因此第 j 帧显示的整幅画布，就是把各帧矩形依次原样拷贝到画布上的结果。

工具的处理管线（`apng_codec.py`，仅用 Python 标准库）：

1. **严格走查 chunk**：校验 PNG 签名；逐块读取长度/类型/数据/CRC，任何
   越界（截断）或 CRC 不符都抛出带绝对字节偏移的错误；一直走到 `IEND` 之后。
2. **格式门槛**：`IHDR` 必须为 8 位、颜色类型 6（RGBA）、压缩/滤波方法 0、非隔行。
3. **解析 APNG 控制块**：`acTL`（帧数/循环）、每帧 `fcTL`（序号、区域、
   延时、dispose/blend）、`IDAT/fdAT` 图像流；校验序列号连续唯一、
   fcTL 区域不越出画布。
4. **完整解码**：zlib 解压 + 五种 PNG 反滤波（None/Sub/Up/Average/Paeth），
   按 SOURCE/NONE（并兼容 OVER 与其他 dispose）合成出每一帧的全画布 RGBA 状态。
5. **换帧**：把目标帧的合成状态整体替换为替换 PNG 解码出的 RGBA
   （先校验两者画布宽高一致）。
6. **无损重编码**：把全部帧以**全画布 + SOURCE + NONE** 重新编码为 APNG，
   保留原始每帧延时与 `num_plays`，序列号按规范从 0 连续编号。

> 为什么“重编码全部合成帧”而不是只替换某块 chunk？因为目标帧之前的帧不受影响；
> 而目标帧之后的局部帧是叠加在画布上的——若只做 chunk 级手术，换了底图后
> 后续局部帧之外的像素会随之改变，无法满足“其余帧合成整幅 RGBA 保持原样”。
> 先扁平化出每帧合成状态、再逐帧全画布重编码，可以对任意目标帧严格满足两条像素不变量。

### 封面制作的两种默认图布局

APNG 的默认图是第一个 `fcTL` 之外的静态 PNG 图像（`IDAT`），只读静态 PNG 的
展机看到的就是它；动画播放器则按 `acTL/fcTL/fdAT` 播动画。工具支持：

| 布局 | 静态展机看到 | 动画展机看到 | 可选封面帧 |
| --- | --- | --- | --- |
| `default_image`（独立封面，默认/推荐） | 写入独立默认图槽位的所选帧画面 | 源片全部动画帧，画面/帧序/时长/循环不变 | 任意帧 |
| `first_frame`（默认图即首帧） | 首帧整幅画面（标准 APNG 布局） | 同上，首帧与默认图是同一张图 | 仅第 0 帧 |

独立封面布局的成片结构：`IHDR · acTL · IDAT(封面) · fcTL#0 · fdAT#0 ·
fcTL#1 · fdAT#1 · … · IEND`，序列号仍按规范从 0 连续编号。

若源片本身带独立封面、首个动画帧只是局部矩形（如 `cover_independent_cover.apng`
的首帧仅覆盖左上角 48×40），扁平化重编码后该帧合成状态在矩形之外**保持全透明**，
不会被默认图“染色”——默认图与动画帧在容器里本就是两份独立图像。

## 目录结构

```
.
├── server.py                 # Flask 服务：两个入口的页面 / 表单 / JSON API / 下载 / 样例路由
├── apng_codec.py             # 严格校验、解码合成、换帧、封面编码与 CLI
├── requirements.txt          # Flask
├── Dockerfile                # python:3.12-slim + 非 root 用户 + healthcheck
├── docker-compose.yml        # 一键启动（端口 8000，任务目录命名卷）
├── .dockerignore
├── templates/
│   ├── index.html            # 换帧上传页（含错误定位、样例列表、API 示例）
│   ├── cover_index.html      # 封面制作上传页（帧号 + 两种默认图布局）
│   ├── result.html           # 换帧结果页（成片字节数、元数据、逐帧预览、下载）
│   └── cover_result.html     # 封面结果页（字节数、制作耗时、静态封面/动画帧预览）
├── static/style.css
├── samples/                   # 随附样例（见下表）
├── scripts/make_samples.py  # 重新生成全部样例（纯标准库）
└── tests/
    ├── verify_output.py      # 换帧成片回读校验（本工具解码 + Pillow 独立交叉核对）
    ├── verify_cover.py       # 封面成片回读校验（静态读法 + 动画读法 + Pillow 交叉核对）
    └── run_http_checks.sh    # 对运行中的服务跑完整 HTTP 自检（两个入口）
```

## 用 Docker Compose 启动（推荐）

```bash
docker compose up --build
# 浏览器打开 http://localhost:8000
```

- 端口可用 `HOST_PORT` 覆盖，例如 `HOST_PORT=8080 docker compose up --build`；
- 任务成片保存在命名卷 `apng-frame-replace-jobs` 的 `/data/jobs/<job_id>/`，
  容器内服务监听 `0.0.0.0:8000`；
- 镜像内置 `HEALTHCHECK`（访问 `/healthz`）。

## 本地直接运行（不使用 Docker）

```bash
python3 -m pip install -r requirements.txt   # 仅需 Flask
python3 server.py                            # http://localhost:8000
```

可选环境变量：`PORT`（默认 8000）、`JOBS_DIR`（默认 `./jobs`）、
`SAMPLES_DIR`（默认 `./samples`）、`MAX_UPLOAD_MB`（默认 64，两份文件合计）。

## 网页使用

### 换帧工作台（首页 `/`）

1. 打开首页；
2. 选择 APNG 与同画布的替换 PNG；
3. 填写帧号并选择计数方式：
   - **0 基索引（默认）**：`0` = 首帧（默认图），与 APNG 中 fcTL 帧顺序一致；
   - **从 1 开始**：`1` = 首帧；
4. 点击“校验并生成成片”。成功后结果页显示**成片字节数**、帧数/时长/循环、
   替换帧标记与逐帧预览，并提供下载按钮；
5. 校验失败时页面红色面板逐条给出 **文件标签、字节偏移、错误原因与错误码**。

### 封面制作（`/cover`，首页顶部可切换）

1. 打开“封面制作”页；
2. 选择一份 APNG（要求 8 位非隔行 RGBA、所有帧 SOURCE/NONE）；
3. 填写封面帧号与计数方式；
4. 选择默认图布局：
   - **独立封面（默认）**：默认图与首帧分离，任何帧都可以当封面；
   - **默认图即首帧**：标准 APNG 布局，帧号必须是 0；
5. 点击“校验并制作两用成片”。结果页显示**成片字节数**、**制作耗时（毫秒）**、
   静态封面预览与动画各帧回读预览；校验失败同样给出字节偏移且不产生下载任务。

### HTTP API

```bash
# 换帧：成功
curl -sS -X POST http://localhost:8000/api/replace \
  -F "apng=@samples/local_frame_depends_prev.apng" \
  -F "png=@samples/replacement_160x120.png" \
  -F "frame=1" -F "base=zero"
# => {"ok": true, "job_id": "...", "output_bytes": 3974,
#     "frame_count": 3, "num_plays": 0, "replaced_index": 1,
#     "delays": [...], "download_url": "/download/<job_id>", ...}

curl -OJ http://localhost:8000/download/<job_id>

# 一次性直取成片二进制（成功即 APNG 文件流，失败仍为 422 JSON）
curl -sS -X POST http://localhost:8000/replace \
  -F "apng=@samples/local_frame_depends_prev.apng" \
  -F "png=@samples/replacement_160x120.png" \
  -F "frame=1" -F "base=zero" -o /tmp/direct.apng

# 封面制作：独立封面布局（cover_mode=default_image，可任选帧）
curl -sS -X POST http://localhost:8000/api/cover \
  -F "apng=@samples/cover_independent_cover.apng" \
  -F "frame=1" -F "base=zero" -F "cover_mode=default_image"
# => {"ok": true, "job_id": "...", "output_bytes": 1496,
#     "elapsed_ms": 530.5, "cover_index": 1, "cover_mode": "default_image",
#     "frame_count": 2, "num_plays": 2, "delays": [...], ...}

# 封面制作：默认图即首帧（frame 必须为 0）
curl -sS -X POST http://localhost:8000/api/cover \
  -F "apng=@samples/cover_default_first_frame.apng" \
  -F "frame=0" -F "cover_mode=first_frame"

# 封面一次性直取
curl -sS -X POST http://localhost:8000/cover/fetch \
  -F "apng=@samples/cover_independent_cover.apng" \
  -F "frame=1" -o /tmp/cover.apng

# 失败（HTTP 422，各 API 均返回同样的错误结构）
# {"ok": false, "error": {"code": "bad_sequence",
#   "file": "APNG 动画文件「cover_bad_sequence.apng」", "offset": 1106,
#   "message": "fdAT 序列号应为 1，实际 2；APNG 序列号不连续（帧序错误）..."}}
```

表单路由：换帧 `POST /process`、封面 `POST /cover/process`，字段同 API，
返回 HTML 结果页或错误页（422）。
其他路由：`GET /healthz`、`POST /replace`、`POST /cover/fetch`（直接返回 APNG）、
`GET /api/jobs/<job_id>/meta`、`GET /samples/<name>`。

### 命令行

```bash
python3 apng_codec.py inspect samples/cover_independent_cover.apng

python3 apng_codec.py replace \
  --apng samples/local_frame_depends_prev.apng \
  --png  samples/replacement_160x120.png \
  --frame 1 --base zero \
  --out /tmp/out.apng --report /tmp/report.json

python3 apng_codec.py cover \
  --apng samples/cover_independent_cover.apng \
  --frame 1 --base zero --mode default_image \
  --out /tmp/cover.apng --report /tmp/cover_report.json
# 坏文件时退出码 1，stderr 输出 [文件名] 字节偏移 N：原因
```

## 随附样例

| 文件 | 说明 | 预期 |
| --- | --- | --- |
| `samples/local_frame_depends_prev.apng` | 160×120，3 帧；首帧铺满展厅（拱门+山景画），帧 1 是 46×42 局部“错画”补丁（红色抽象），帧 2 是 40×34 讲解卡；均 SOURCE/NONE；延时 1.00s/0.80s/1.20s，`num_plays=0` 无限循环 | 换帧校验通过；建议替换 **帧 1（0 基）**，即“画错的第 2 帧” |
| `samples/replacement_160x120.png` | 同画布 160×120 的正确整幅画面（月夜湖畔），8 位非隔行 RGBA | 与主样例配套 |
| `samples/cover_default_first_frame.apng` | **封面样例布局一**：与主样例同构（默认图即首帧，首帧铺满、后两帧局部覆盖），3 帧、`num_plays=0` | 封面入口选帧 0 + `first_frame`；选非 0 帧配该布局报 `cover_mode_conflict` |
| `samples/cover_independent_cover.apng` | **封面样例布局二**：独立封面（灯箱欢迎画面）+ 2 个动画帧；首帧仅左上角 48×40 局部、矩形外全透明，延时 0.90s/1.10s，`num_plays=2` | 封面入口任选帧 + `default_image`；静态解码得到独立封面 |
| `samples/cover_bad_sequence.apng` | 在布局二样例上把第一个 fdAT 序列号 1 改成 2（CRC 已重算） | 报 `bad_sequence`，fdAT 偏移 **1106** |
| `samples/tail_crc_error.apng` | 主样例尾部 IEND 的 CRC 末字节被翻转 | 报 `crc_error`，偏移 = IEND 块起始（当前文件为 **1924**） |
| `samples/tail_truncated.apng` | 主样例尾部截去 18 字节 | 报 `truncated`，定位到最后一个 fdAT 块（当前偏移 **1691**，EOF=1918） |
| `samples/frame_out_of_bounds.apng` | 64×48 画布，第 2 帧 fcTL 区域 60×60@(0,0) 越出下边界 | 报 `frame_out_of_bounds`，fcTL 偏移 **189** |
| `samples/replacement_120x80.png` | 120×80 替换图 | 报 `dimension_mismatch` |
| `samples/palette_160x120.png` | 8 位索引色（color type 3）PNG | 报 `unsupported_format`（要求 RGBA） |

> 字节偏移会随样例重新生成而变化；以实际报错信息中的数字为准。
> 重新生成样例：`python3 scripts/make_samples.py`（纯标准库）。

## 错误码与定位

| code | 含义 | offset 位置 |
| --- | --- | --- |
| `bad_signature` | PNG 签名错误 | 0 |
| `truncated` | chunk 头/数据/CRC 越界、缺 IEND、图像流截断 | 问题 chunk 起始偏移（消息内含 EOF 与应结束位置） |
| `crc_error` | chunk CRC 不符（数据或 CRC 损坏） | 问题 chunk 起始偏移（消息内含 CRC 字段偏移与双 CRC 值） |
| `bad_sequence` | fcTL/fdAT 序列号重复或不连续（帧序错误） | 问题 fcTL/fdAT chunk 起始偏移 |
| `frame_out_of_bounds` | fcTL 区域宽高/坐标越出画布或宽高为 0 | fcTL chunk 起始偏移 |
| `unsupported_format` | 非 8 位 / 非 RGBA / 隔行 / 压缩或滤波方法非 0 | IHDR chunk 起始偏移（8） |
| `unsupported_blend` / `unsupported_dispose` | 封面入口遇到非 SOURCE 混合或非 NONE 处置 | 问题帧 fcTL 起始偏移 |
| `dimension_mismatch` | 替换图与 APNG 画布不同 | 替换图 IHDR 偏移（8） |
| `cover_mode_conflict` | `first_frame` 布局却选择了非 0 帧（无文件字节位置，`offset=null`） | — |
| `frame_number_out_of_range` | 表单帧号超出帧数（无文件字节位置，`offset=null`） | — |
| `bad_frame_number` / `missing_*` / `bad_cover_mode` | 表单输入缺失或非法 | — |

## 自检与验证

```bash
# 1) 换帧成片像素不变量（可选安装 Pillow 做独立解码交叉核对）
python3 tests/verify_output.py \
  --original samples/local_frame_depends_prev.apng \
  --replacement samples/replacement_160x120.png \
  --output /tmp/out.apng --frame 1 --expect-bytes 3974

# 2) 封面成片：静态读法（默认图）+ 动画读法（逐帧合成）双路回读
python3 tests/verify_cover.py \
  --source samples/cover_independent_cover.apng \
  --output /tmp/cover.apng --frame 1 --mode default_image

# 3) 起服务后跑完整 HTTP 自检（两个入口 + 下载回读 + 坏文件矩阵）
python3 server.py &            # 或 docker compose up --build
BASE_URL=http://127.0.0.1:8000 bash tests/run_http_checks.sh
```

本仓库在交付前已实际执行的验证（Python 3.11 + Flask 3.1.3，
Pillow 13.0 作为独立解码器；Docker 守护进程在构建沙箱中不可用，
故 Compose 栈未在该沙箱内实际 `up`，应用以同一入口 `python server.py` 实测）：

- `tests/run_http_checks.sh` 全绿（**39 项**）：健康检查、首页/封面页、
  换帧 API/表单/下载与 `verify_output.py` 像素断言、封面 API/表单/直取/下载、
  `verify_cover.py` 静态+动画+Pillow 三路核对、两种默认图布局、
  坏文件矩阵（CRC/截断/帧序/越界/索引色/尺寸/帧号/布局冲突）全部 422 且带文件与偏移；
- 封面回读：独立封面布局成片静态解码（默认图 IDAT）== 所选帧合成整幅 RGBA；
  动画各帧全画布 RGBA 与源片逐字节相同；帧数、延时 `90/100、110/100`、
  `num_plays=2` 保留；默认图即首帧布局静态画面 == 动画首帧；
- 局部透明：独立封面源片首帧仅 48×40@(8,8)，重编码后矩形之外 0 个非透明像素；
- Pillow 交叉核对：静态读取（不 seek）得到默认图；独立封面文件中 Pillow 把默认图
  计为额外第 0 帧，其后动画帧与本工具合成状态逐像素一致；
- 坏文件实测报错偏移：帧序（fdAT @1106）、CRC（IEND @1924 / 独立封面样例 IEND @1540）、
  截断（fdAT @1691 / 独立封面样例 @1353）、帧越界（fcTL @189）、
  索引色 PNG（IHDR @8）、坏签名（@0）、OVER 混合（fcTL @53，`unsupported_blend`）、
  BACKGROUND/PREVIOUS 处置（@53，`unsupported_dispose`）；
- 封面结果页与 API 均含成片字节数与制作耗时（`elapsed_ms`，实测约 0.5 s 量级）；
  样例重复生成 MD5 确定性一致；`docker compose config`（含 `HOST_PORT` 覆盖）校验通过。

## 已实现 / 已验证 / 未完成

**已实现**

- 两个网页入口（首页顶部可互相切换）：换帧工作台 + 封面制作（帧号、计数基址、
  两种默认图布局、错误定位、结果页字节数/耗时与逐帧预览、下载）；
- 纯标准库 APNG/PNG 严格校验到末尾（截断/CRC/帧序/越界/格式，均带文件与字节偏移），
  解析同时支持“默认图即首帧”与“独立默认图（独立封面）”两种容器布局；
- 自实现 PNG 反滤波与 APNG 合成（主路径 SOURCE/NONE 精确覆盖，换帧入口兼容 OVER/dispose）；
- 封面制作：SOURCE/NONE 门槛校验 + 全帧无损扁平化重编码 + 独立默认图编码，
  静态解码等于所选帧、动画画面/帧序/时长/循环保留；
- 换帧 + 全帧无损重编码，帧数/时长/循环保留，目标帧等于替换图、其余帧合成像素不变；
- JSON API、CLI（`inspect`/`replace`/`cover`）、Dockerfile、docker-compose.yml、健康检查；
- 两种默认图布局的局部帧样例（含独立封面 + 局部透明首帧）、帧序损坏样例，
  以及原有换帧样例与可重复生成脚本；
- 可重复的回读校验脚本（静态 + 动画双路）与 HTTP 自检脚本。

**已验证**（见上节与 `tests/`）

- 两个入口的正常 HTTP 全流程、下载、页面字节数/耗时、两种帧号基址；
- 封面成片用本工具与 Pillow 双解码器、静态与动画两种读法回读，像素不变量全部成立；
- 全部要求的损坏类别（截断/CRC/帧序）与附加非法输入均返回带文件名和字节位置的错误，
  且不产生下载任务。

**未完成 / 环境限制**

- 交付沙箱内没有 Docker 守护进程/CLI，未能在沙箱内实际执行
  `docker compose up --build`；Compose/Dockerfile 按标准 python:3.12-slim
  编写，应用代码仅依赖 Flask 与标准库，已用等价的本机 Python + Flask 运行实测
  （`docker compose config` 校验通过）。在具备 Docker 的环境执行
  `docker compose up --build` 即可复现全部 HTTP 自检。
- 未做身份认证/多用户配额与任务定期清理（任务文件按 job_id 存于卷中，
  仅持有 32 位 hex job_id 者可下载）；如部署到公网需自行加网关/鉴权与清理策略。
- 封面入口按需求只接受 SOURCE/NONE 源片；OVER 混合或 BACKGROUND/PREVIOUS 处置的
  素材会被明确拒绝并定位到对应 fcTL（换帧工作台仍保留对这些历史素材的兼容解码）。
