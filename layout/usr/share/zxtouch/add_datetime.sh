#!/var/jb/bin/sh
DIRECTORY=/var/mobile/Library/ZXTouch/coreutils/ScriptRuntime
DATE=/var/jb/usr/bin/date
if [ ! -x "$DATE" ]; then DATE=/usr/bin/date; fi
if [ ! -x "$DATE" ]; then DATE=/bin/date; fi
log_line() {
    today=$($DATE '+%Y-%m-%d')
    printf '%s: %s\n' "$($DATE '+%m-%d-%Y %T')" "$1" >> "$DIRECTORY/output-$today.log"
    now=$($DATE '+%s')
    if [ "$now" -ge "${last_cleanup:-0}" ]; then
        last_cleanup=$((now + 3600))
        cutoff=$((now - 172800))
        legacy="$DIRECTORY/output"
        if [ -f "$legacy" ] && [ "$(stat -f '%m' "$legacy")" -lt "$cutoff" ]; then
            rm -f "$legacy"
        fi
        for file in "$DIRECTORY"/output-????-??-??.log; do
            [ -f "$file" ] || continue
            day=${file##*/output-}
            day=${day%.log}
            end=$($DATE -j -f '%Y-%m-%d %H:%M:%S' "$day 00:00:00" '+%s' 2>/dev/null) || continue
            end=$($DATE -r "$end" -v+1d '+%s')
            if [ "$end" -le "$cutoff" ]; then rm -f "$file"; fi
        done
    fi
}
log_line "Start running script. Script path: $1"
while IFS= read -r line; do
    log_line "$line"
done
