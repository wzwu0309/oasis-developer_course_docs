#!/usr/bin/env bash
set -euo pipefail

# ================= 1. 配置区域 =================
BASE_URL="https://developer.gp.qq.com/video/api"
COURSE_TYPE=1                                  # 1 = 工坊教学
PAGE_SIZE=12                                   # 每页拉取章节数

SAVE_DIR="./Oasis_Course_Docs"                 # 文档保存根目录
STATE_FILE="./sync_state.tsv"                  # 本地同步状态记录文件

AUTO_EXTRACT=true                              # true: 下载后自动解压到同名文件夹
OVERWRITE_EXTRACT=true                         # true: 清空旧解压目录再重新解压；false: 增量覆盖
DELETE_ZIP_AFTER_EXTRACT=true                  # true: 解压后自动删除原始 .zip 压缩包
STRIP_WRAPPER_DIR=true                         # true: 自动剥离压缩包自带的同名顶层嵌套目录
# ===============================================

mkdir -p "$SAVE_DIR"
touch "$STATE_FILE"

now_ts() {
    python3 -c "import time; print(int(time.time() * 1000))"
}

# 使用 Python 内置 zipfile 解压：兼容 UTF-8 / GBK 编码 + 可选剥离同名顶层目录
extract_zip_py() {
    local zip_path="$1"
    local target_dir="$2"
    local overwrite="$3"
    local strip_wrapper="$4"

    python3 -c '
import sys, os, zipfile, shutil, tempfile

zip_path = sys.argv[1]
target_dir = sys.argv[2]
overwrite_flag = sys.argv[3] == "true"
strip_flag = sys.argv[4] == "true"

if overwrite_flag and os.path.exists(target_dir):
    shutil.rmtree(target_dir)

os.makedirs(target_dir, exist_ok=True)
abs_target = os.path.abspath(target_dir)

with zipfile.ZipFile(zip_path, "r") as zf:
    for info in zf.infolist():
        name = info.filename
        if not (info.flag_bits & 0x800):
            try:
                name = name.encode("cp437").decode("gbk")
            except Exception:
                pass

        base = os.path.basename(name)
        if "__MACOSX" in name or base.startswith("._") or base == ".DS_Store":
            continue

        dest = os.path.abspath(os.path.join(target_dir, name))
        if not dest.startswith(abs_target + os.sep) and dest != abs_target:
            continue

        if info.is_dir():
            os.makedirs(dest, exist_ok=True)
        else:
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            with zf.open(info) as src, open(dest, "wb") as dst:
                shutil.copyfileobj(src, dst)

# 检测并剥离自带的同名顶层包裹目录
if strip_flag:
    def normalize_name(s: str) -> str:
        return "".join(s.split()).replace("：", ":").lower()

    entries = [
        e for e in os.listdir(target_dir)
        if e not in (".DS_Store", "__MACOSX") and not e.startswith("._")
    ]

    if len(entries) == 1:
        only_item = os.path.join(target_dir, entries[0])
        outer_name = os.path.basename(abs_target)
        if os.path.isdir(only_item) and normalize_name(entries[0]) == normalize_name(outer_name):
            tmp_dir = tempfile.mkdtemp(dir=os.path.dirname(abs_target))
            try:
                for child in os.listdir(only_item):
                    shutil.move(os.path.join(only_item, child), os.path.join(tmp_dir, child))
                os.rmdir(only_item)
                for child in os.listdir(tmp_dir):
                    shutil.move(os.path.join(tmp_dir, child), os.path.join(target_dir, child))
            finally:
                if os.path.exists(tmp_dir):
                    shutil.rmtree(tmp_dir)
' "$zip_path" "$target_dir" "$overwrite" "$strip_wrapper"
}

echo "1. 正在拉取全部课程章节列表 (GetChapterList)..."

CHAPTERS=()
PAGE=0
CHAPTER_TOTAL=0

while true; do
    TS=$(now_ts)
    CHAPTER_API="${BASE_URL}/GetChapterList?ts=${TS}&page=${PAGE}&count=${PAGE_SIZE}&course_type=${COURSE_TYPE}&is_filter=1"

    RESP=$(curl -sS "$CHAPTER_API" \
        -H "User-Agent: Mozilla/5.0" \
        -H "Referer: https://developer.gp.qq.com/video/")

    PARSED=$(python3 -c '
import sys, json

res = json.loads(sys.stdin.read())
if res.get("code") != 0:
    sys.stderr.write(f"API 返回错误: {res}\n")
    sys.exit(1)

data = res.get("data") or {}
total = data.get("chapter_total", 0)
chapters = data.get("chapter_list") or []

print(f"TOTAL:{total}")
for ch in chapters:
    cid = ch.get("id")
    cname = " ".join(str(ch.get("name", "")).split()).replace("： ", "：")
    if cid is not None and cname:
        print(f"ITEM:{cid}\t{cname}")
' <<< "$RESP")

    PAGE_COUNT=0
    while IFS= read -r line; do
        if [[ "$line" == TOTAL:* ]]; then
            CHAPTER_TOTAL="${line#TOTAL:}"
        elif [[ "$line" == ITEM:* ]]; then
            CHAPTERS+=("${line#ITEM:}")
            PAGE_COUNT=$((PAGE_COUNT + 1))
        fi
    done <<< "$PARSED"

    if [[ "$PAGE_COUNT" -eq 0 ]] || [[ "${#CHAPTERS[@]}" -ge "$CHAPTER_TOTAL" && "$CHAPTER_TOTAL" -gt 0 ]]; then
        break
    fi
    PAGE=$((PAGE + 1))
done

TOTAL_CHAPTERS=${#CHAPTERS[@]}
if [[ "$TOTAL_CHAPTERS" -eq 0 ]]; then
    echo "[!] 未获取到任何章节，请检查网络或接口状态。"
    exit 1
fi

echo "共获取到 ${TOTAL_CHAPTERS}/${CHAPTER_TOTAL} 个课程章节。"
echo "2. 正在遍历各章节获取小节附件 (GetVideoList)..."

TASKS=()

for ch_entry in "${CHAPTERS[@]}"; do
    CHAPTER_ID="${ch_entry%%$'\t'*}"
    CHAPTER_NAME="${ch_entry#*$'\t'}"
    SAFE_CHAPTER=$(echo "$CHAPTER_NAME" | tr '/:*?"<>|' '_')

    TS=$(now_ts)
    VIDEO_API="${BASE_URL}/GetVideoList?ts=${TS}&chapter_id=${CHAPTER_ID}&course_type=${COURSE_TYPE}"

    V_RESP=$(curl -sS "$VIDEO_API" \
        -H "User-Agent: Mozilla/5.0" \
        -H "Referer: https://developer.gp.qq.com/video/")

    VIDEO_ITEMS=$(python3 -c '
import sys, json, urllib.parse, os

res = json.loads(sys.stdin.read())
if res.get("code") != 0:
    sys.exit(0)

video_list = (res.get("data") or {}).get("video_list") or []
for vid in video_list:
    if vid.get("is_hide"):
        continue
    att_raw = vid.get("attachment")
    if not att_raw:
        continue

    att_obj = None
    if isinstance(att_raw, str):
        try:
            att_obj = json.loads(att_raw)
        except Exception:
            if att_raw.strip().startswith("http"):
                att_obj = {"url": att_raw.strip()}
    elif isinstance(att_raw, dict):
        att_obj = att_raw

    if not att_obj:
        continue

    url = str(att_obj.get("url", "")).strip()
    if not url.startswith("http"):
        continue

    fname = str(att_obj.get("filename", "")).strip()
    if not fname:
        path = urllib.parse.urlparse(url).path
        fname = urllib.parse.unquote(os.path.basename(path))

    print(f"{fname}\t{url}")
' <<< "$V_RESP")

    while IFS= read -r v_line; do
        [[ -z "$v_line" ]] && continue
        TASKS+=("${SAFE_CHAPTER}"$'\t'"${v_line}")
    done <<< "$VIDEO_ITEMS"
done

TOTAL_TASKS=${#TASKS[@]}
echo "共解析到 ${TOTAL_TASKS} 个课程文档压缩包，开始增量同步..."
echo "------------------------------------------------------------"

DOWNLOADED=0
SKIPPED=0

for i in "${!TASKS[@]}"; do
    IDX=$((i + 1))
    ITEM="${TASKS[$i]}"

    CHAPTER_DIR_NAME="${ITEM%%$'\t'*}"
    REST="${ITEM#*$'\t'}"
    RAW_FILENAME="${REST%%$'\t'*}"
    URL="${REST#*$'\t'}"

    SAFE_FILENAME=$(echo "$RAW_FILENAME" | tr '/:*?"<>|' '_')
    FOLDER_NAME="${SAFE_FILENAME%.zip}"

    TARGET_CHAPTER_DIR="${SAVE_DIR}/${CHAPTER_DIR_NAME}"
    mkdir -p "$TARGET_CHAPTER_DIR"

    LOCAL_ZIP="${TARGET_CHAPTER_DIR}/${SAFE_FILENAME}"
    EXTRACT_DIR="${TARGET_CHAPTER_DIR}/${FOLDER_NAME}"

    # 1. 发送 HEAD 请求检查云端 ETag 和 Content-Length
    HEADERS=$(curl -sIL "$URL" || true)
    ETAG=$(echo "$HEADERS" | grep -i '^etag:' | tail -n 1 | awk '{print $2}' | tr -d '"\r\n')
    SIZE=$(echo "$HEADERS" | grep -i '^content-length:' | tail -n 1 | awk '{print $2}' | tr -d '\r\n')
    FINGERPRINT="${ETAG}_${SIZE}"

    OLD_FINGERPRINT=$(awk -F'\t' -v u="$URL" '$1 == u {print $2}' "$STATE_FILE" | tail -n 1)

    # 2. 判断本地是否已有有效内容（zip 包还在，或者已解压出非空目录）
    HAS_LOCAL_CONTENT=false
    if [[ -f "$LOCAL_ZIP" ]] || [[ -d "$EXTRACT_DIR" && -n "$(ls -A "$EXTRACT_DIR" 2>/dev/null)" ]]; then
        HAS_LOCAL_CONTENT=true
    fi

    # 3. 指纹未变化且本地内容完整，则直接跳过
    if [[ "$HAS_LOCAL_CONTENT" == true && "$OLD_FINGERPRINT" == "$FINGERPRINT" && -n "$FINGERPRINT" && "$FINGERPRINT" != "_" ]]; then
        if [[ "$AUTO_EXTRACT" == true ]] && { [[ ! -d "$EXTRACT_DIR" ]] || [[ -z "$(ls -A "$EXTRACT_DIR" 2>/dev/null)" ]]; }; then
            echo "[$IDX/$TOTAL_TASKS] 补全解压: ${CHAPTER_DIR_NAME} / ${SAFE_FILENAME}"
            if extract_zip_py "$LOCAL_ZIP" "$EXTRACT_DIR" "$OVERWRITE_EXTRACT" "$STRIP_WRAPPER_DIR"; then
                echo "    └── 已解压至: ${EXTRACT_DIR}"
                [[ "$DELETE_ZIP_AFTER_EXTRACT" == true ]] && rm -f "$LOCAL_ZIP"
            else
                echo "    [!] 解压失败: ${SAFE_FILENAME}"
            fi
        fi
        SKIPPED=$((SKIPPED + 1))
        continue
    fi

    # 4. 下载新增或更新的文件
    echo "[$IDX/$TOTAL_TASKS] 正在下载/更新: ${CHAPTER_DIR_NAME} / ${SAFE_FILENAME}"
    if curl -fSL --retry 3 "$URL" -o "$LOCAL_ZIP"; then
        if [[ "$AUTO_EXTRACT" == true ]]; then
            if extract_zip_py "$LOCAL_ZIP" "$EXTRACT_DIR" "$OVERWRITE_EXTRACT" "$STRIP_WRAPPER_DIR"; then
                echo "    └── 已解压至: ${EXTRACT_DIR}"
                [[ "$DELETE_ZIP_AFTER_EXTRACT" == true ]] && rm -f "$LOCAL_ZIP"
            else
                echo "    [!] 解压失败: ${SAFE_FILENAME}"
            fi
        fi

        grep -vF "$URL" "$STATE_FILE" > "${STATE_FILE}.tmp" || true
        printf "%s\t%s\n" "$URL" "$FINGERPRINT" >> "${STATE_FILE}.tmp"
        mv "${STATE_FILE}.tmp" "$STATE_FILE"

        DOWNLOADED=$((DOWNLOADED + 1))
    else
        echo "[!] 下载失败: ${SAFE_FILENAME}"
    fi
done

echo "------------------------------------------------------------"
echo "同步完成！新增/更新: ${DOWNLOADED} 个，未变动跳过: ${SKIPPED} 个。"
