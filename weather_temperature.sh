#!/bin/bash
# Debian version
# Saves today's and tomorrow's weather to ~/.weather_temperature
# Source: weather.com.cn (101250101 = Changsha)

export LC_ALL=C # process the page as raw bytes (same result in cron and Terminal)

url="https://www.weather.com.cn/weather/101250101.shtml"
out="/root/.weather_temperature"

temp_file=$(mktemp)
trap 'rm -f "$temp_file"' EXIT

fetch() {
	curl "$1" -A "Mozilla/5.0" -fsSL --compressed --connect-timeout 10 --max-time 30 "$url" -o "$temp_file"
}

# IPv6 first, then IPv4. If both fail, keep the old value.
fetch -6 2>/dev/null || fetch -4 || exit 1

# 7-day list -> one line per day (line 1 = today, line 2 = tomorrow)
days=$(sed -n '/<ul class="t clearfix">/,/<\/ul>/p' "$temp_file" |
	tr -d '\r\n' |
	awk '{ gsub(/<li/, "\n<li"); print }' |
	grep 'class="wea"')

# Nothing parsed: keep the old value
[ -z "$days" ] && exit 1

format_day() {
	local line wea tem high low
	line=$(echo "$days" | sed -n "$1p")
	wea=$(echo "$line" | sed -n 's/.*class="wea">\([^<]*\)<.*/\1/p')
	tem=$(echo "$line" | sed -n 's/.*class="tem">//p' | sed 's/<\/p>.*//')
	high=$(echo "$tem" | sed -n 's/.*<span>\([^<]*\)<\/span>.*/\1/p')
	low=$(echo "$tem" | sed -n 's/.*<i>\([^<]*\)<\/i>.*/\1/p')
	high=${high%℃}
	low=${low%℃}

	if [ -n "$high" ]; then
		# "A转B" means A by day, B by night; otherwise the same for both
		echo "${wea%%转*}${high}${wea##*转}${low}"
	else
		# No high: today's entry only has the night forecast
		echo "${wea}${low}"
	fi
}

result="$(format_day 1)_$(format_day 2)"

echo "$result" >"$out"
echo "$result"
