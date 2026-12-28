#!/system/bin/sh
# 只读测量：对真实下载根做「遍历 + 每文件 stat」一趟的墙钟。
# 不写用户数据；中间文件放 /data/local/tmp 并清理。
R=/storage/emulated/0/1/pica/picakeep
LIST=/data/local/tmp/pk_scan_list.bin
SIZES=/data/local/tmp/pk_scan_sizes.txt
MODE=$1

now_ms() {
  date +%s%N | awk '{ printf "%d", $1 / 1000000 }'
}

start=$(now_ms)
find "$R" -type f -print0 > "$LIST"
mid=$(now_ms)
xargs -0 -n 200 stat -c %s < "$LIST" > "$SIZES"
stop=$(now_ms)

files=$(tr -cd '\0' < "$LIST" | wc -c)
bytes=$(awk '{ s += $1 } END { print s + 0 }' "$SIZES")
tm=$(cat /sys/class/thermal/thermal_zone0/temp)

echo "mode=$MODE files=$files bytes=$bytes traverse_ms=$((mid - start)) stat_ms=$((stop - mid)) pass_ms=$((stop - start)) temp_c=$((tm / 1000))"
rm -f "$LIST" "$SIZES"
