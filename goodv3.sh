#!/usr/bin/bash
#!/bin/bash

guarded_reinstall() {
	( # subshell: nothing leaks into your script, and your set -e/-u/pipefail cannot interfere
		set +e +u
		set +o pipefail 2>/dev/null
		if ! : </dev/tty 2>/dev/null; then
			echo "guarded_reinstall: no terminal (/dev/tty) available - refusing to continue." >&2
			exit 1
		fi

		W=66
		RST=$'\033[0m'

		#	BGR=$'\033[1;97;41m'

		BGR=$'\033[1;31m'
		BYL=$'\033[1;30;43m'
		RED=$'\033[1;31m'
		GRN=$'\033[1;32m'
		YLW=$'\033[1;33m'
		CYN=$'\033[1;36m'
		MAG=$'\033[1;35m'
		BLU=$'\033[1;34m'
		DIM=$'\033[2m'
		BLNK=$'\033[5m'

		bar() { printf '%s%*s%s\n' "$1" "$W" "" "$RST"; }
		line() { printf '%s  %-*s%s\n' "$1" $((W - 2)) "$2" "$RST"; }
		ask() { read -rp "${CYN}>> $1${RST}" "$2" </dev/tty; }
		danger() {
			echo
			bar "$BGR"
			line "$BGR$BLNK" "!!!  DANGER:  FULL DISK WIPE + OS REINSTALL  !!!"
			line "$BGR" "$1"
			bar "$BGR"
			echo
		}

		# --- IPv6 / IPv4 helpers ---
		v6_norm() { # any IPv6 notation -> 8 groups, lowercase, no leading zeros
			local a=${1,,} left right miss h i
			local -a l r out res
			[[ $a =~ ^[0-9a-f:]+$ ]] || return 1
			[[ $a == *:::* ]] && return 1
			if [[ $a == *::* ]]; then
				right=${a#*::}
				[[ $right == *::* ]] && return 1
				left=${a%%::*}
				IFS=: read -ra l <<<"$left"
				IFS=: read -ra r <<<"$right"
				miss=$((8 - ${#l[@]} - ${#r[@]}))
				[ "$miss" -ge 1 ] || return 1
				out=("${l[@]}")
				for ((i = 0; i < miss; i++)); do out+=(0); done
				out+=("${r[@]}")
			else
				IFS=: read -ra out <<<"$a"
			fi
			[ ${#out[@]} -eq 8 ] || return 1
			for h in "${out[@]}"; do
				[[ $h =~ ^[0-9a-f]{1,4}$ ]] || return 1
				res+=("$(printf '%x' "$((16#$h))")")
			done
			(
				IFS=:
				echo "${res[*]}"
			)
		}
		norm_ip() { if [[ $1 =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then echo "$1"; else v6_norm "$1"; fi; }

		# --- this server's own addresses: public IP + addresses on the default-route interface
		#     (docker/bridge/NetBird interfaces are skipped on purpose: same on many VPS) ---
		addr_list() {
			local ip4 ip6 fam d a
			ip4=$(curl -fs4 --connect-timeout 3 --max-time 4 https://api.ipify.org 2>/dev/null)
			ip6=$(curl -fs6 --connect-timeout 3 --max-time 4 https://api6.ipify.org 2>/dev/null)
			{
				echo "$ip4"
				echo "$ip6"
				if command -v ip >/dev/null 2>&1; then
					for fam in -4 -6; do
						for d in $(ip $fam route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}' | sort -u); do
							ip -o $fam addr show dev "$d" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1
						done
					done
				else
					hostname -I 2>/dev/null | tr ' ' '\n'
				fi
			} | while read -r a; do [ -n "$a" ] && norm_ip "$a"; done | sort -u
		}
		ip_ok() { # typed text must be a FULL address of this server (any IPv6 notation)
			local t n=$1
			t=${n//[[:space:]]/}
			t=${t//\[/}
			t=${t//\]/}
			t=${t%%/*}
			n=$(norm_ip "$t") || return 1
			grep -qxF -- "$n" <<<"$ADDRS"
		}

		# --- NetBird: this machine's own DNS label (top-level "fqdn" of status --json) ---
		fqdn_from_json() {
			local j
			j=$(cat)
			if command -v jq >/dev/null 2>&1; then
				printf '%s' "$j" | jq -r '.fqdn // empty' 2>/dev/null
			elif command -v python3 >/dev/null 2>&1; then
				printf '%s' "$j" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("fqdn") or "")' 2>/dev/null
			else # no jq/python3: peers are listed first, so this machine'"'"'s fqdn is the LAST one
				printf '%s' "$j" | grep -o '"fqdn":"[^"]*"' | tail -1 | cut -d'"' -f4
			fi
		}
		nb_fqdn() { # prints the label, or fails when NetBird is missing / silent / has no label
			local j f
			command -v netbird >/dev/null 2>&1 || return 1
			j=$(timeout 8 netbird status --json 2>/dev/null) || return 1
			f=$(printf '%s' "$j" | fqdn_from_json)
			f=${f,,}
			f=${f//[[:space:]]/}
			f=${f%.}
			[ -n "$f" ] || return 1
			echo "$f"
		}

		# --- server location: IP geolocation over the internet (informational only, never a check) ---
		json_str() { # $1 = key; JSON on stdin -> top-level string value ("" if missing)
			local j k=$1
			j=$(cat)
			if command -v jq >/dev/null 2>&1; then
				printf '%s' "$j" | jq -r --arg k "$k" '.[$k] // empty | strings' 2>/dev/null
			elif command -v python3 >/dev/null 2>&1; then
				printf '%s' "$j" | python3 -c 'import sys,json; v=json.load(sys.stdin).get(sys.argv[1]); print(v if isinstance(v,str) else "")' "$k" 2>/dev/null
			else
				printf '%s' "$j" | grep -o "\"$k\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"$//'
			fi
		}
		geo_lookup() { # sets GEO_CC / GEO_COUNTRY / GEO_CITY / GEO_SRC; fails if no provider answers
			local u j k country cc city t0=$SECONDS
			GEO_CC=""
			GEO_COUNTRY=""
			GEO_CITY=""
			GEO_SRC=""
			for u in https://ipwho.is/ https://get.geojs.io/v1/ip/geo.json https://ipapi.co/json/ https://ipinfo.io/json; do
				[ $((SECONDS - t0)) -lt 6 ] || break
				j=$(curl -fs --connect-timeout 2 --max-time 3 -A 'Mozilla/5.0 (X11; Linux x86_64)' "$u" 2>/dev/null) || continue
				[ -n "$j" ] || continue
				country=""
				for k in country_name countryName country; do
					country=$(printf '%s' "$j" | json_str "$k")
					[ -n "$country" ] && break
				done
				cc=""
				for k in country_code countryCode; do
					cc=$(printf '%s' "$j" | json_str "$k")
					[ -n "$cc" ] && break
				done
				city=""
				for k in city cityName; do
					city=$(printf '%s' "$j" | json_str "$k")
					[ -n "$city" ] && break
				done
				if [ -z "$cc" ] && [ ${#country} -eq 2 ]; then
					cc=$country
					country=""
				fi # ipinfo style: "country":"JP"
				[ -n "$country$cc" ] || continue
				GEO_CC=${cc^^}
				GEO_COUNTRY=$country
				GEO_CITY=$city
				GEO_SRC=${u#https://}
				GEO_SRC=${GEO_SRC%%/*}
				return 0
			done
			return 1
		}

		# Emoji only when the session looks UTF-8 on a graphical terminal (not the Linux console,
		# not a dumb/VT terminal). Emoji go on their OWN line, never inside the coloured box, so a
		# terminal that draws them double-width or as boxes cannot break the layout.
		# Override: GUARD_EMOJI=1 (force on) / GUARD_EMOJI=0 (force off).
		emoji_ok() {
			case "${GUARD_EMOJI:-auto}" in 1) return 0 ;; 0) return 1 ;; esac
			case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in *[Uu][Tt][Ff]-8* | *[Uu][Tt][Ff]8*) ;; *) return 1 ;; esac
			case "${TERM:-dumb}" in linux | dumb | vt* | ansi | cons*) return 1 ;; esac
			return 0
		}
		flag_emoji() { # 2-letter country code -> flag emoji, written as raw UTF-8 bytes (locale independent)
			local cc=${1^^} i c out=""
			[[ $cc =~ ^[A-Z]{2}$ ]] || return 1
			for ((i = 0; i < 2; i++)); do
				c=$(($(printf '%d' "'${cc:i:1}") - 65 + 166)) # regional indicator = F0 9F 87 (A6 + letter index)
				out+=$(printf "$(printf '\\xf0\\x9f\\x87\\x%02x' "$c")")
			done
			printf '%s' "$out"
		}
		spread() { # "Hong Kong" -> "H O N G   K O N G"  (plain CAPS if too long or not ASCII)
			local s=$1 out="" i ch lim=$2
			case $s in *[!\ -~]*)
				printf '%s' "$s"
				return
				;;
			esac # non-ASCII (e.g. Sao Paulo with accents): leave as is
			s=${s^^}
			for ((i = 0; i < ${#s}; i++)); do
				ch=${s:i:1}
				if [ "$ch" = " " ]; then out+="  "; else out+="$ch "; fi
			done
			out=${out% }
			if [ ${#out} -le "$lim" ]; then printf '%s' "$out"; else printf '%s' "$s"; fi
		}

		# LOCATION: bold white on bright magenta, yellow values
		LBLU=$'\033[1;97;45m'

		LYEL=$'\033[1;97;45m'

		loc_line() { # label in white, value in bright yellow, on a full-width blue bar
			local pad=$((W - 2 - ${#1} - ${#2}))
			[ "$pad" -lt 0 ] && pad=0
			printf '%s  %s%s%s%*s%s\n' "$LBLU" "$1" "$LYEL" "$2" "$pad" "" "$RST"
		}
		show_location() {
			local cname country_txt city_txt
			echo
			if [ -z "$GEO_CC$GEO_COUNTRY" ]; then
				echo "${BGR}  $(printf '\xf0\x9f\x93\x8d')  >>>  WHERE IS THIS SERVER?  <<<  $(flag_emoji "$GEO_CC")  ${RST}"
				echo "${YLW}  Location lookup failed (offline?) - continuing without it.${RST}"
				return
			fi
			cname=${GEO_COUNTRY:-$GEO_CC}
			country_txt=$(spread "$cname" $((W - 19)))
			if [ -n "$GEO_COUNTRY" ] && [ -n "$GEO_CC" ]; then country_txt+="   ($GEO_CC)"; fi
			city_txt=$(spread "${GEO_CITY:-UNKNOWN}" $((W - 12)))
			if emoji_ok; then
				echo "${CYN}  $(printf '\xf0\x9f\x93\x8d')  >>>  WHERE IS THIS SERVER?  <<<  $(flag_emoji "$GEO_CC")${RST}"
			else
				echo "${BGR}  >>>  WHERE IS THIS SERVER?  <<<${RST}"
			fi
			bar "$LBLU"
			loc_line "COUNTRY : " "$country_txt"
			loc_line "CITY    : " "$city_txt"
			bar "$LBLU"
			echo "${DIM}  Approximate (IP geolocation via $GEO_SRC) - for orientation only.${RST}"
		}

		identify() {
			[ -n "${IDENT_DONE:-}" ] && return
			HN=$(hostname | tr 'a-z' 'A-Z')
			NB=$(nb_fqdn) || NB=""
			ADDRS=""
			[ -n "$NB" ] || ADDRS=$(addr_list)
			geo_lookup || true
			IDENT_DONE=1
		}
		fail() {
			echo
			bar "$BGR"
			line "$BGR" "ABORTED - nothing was changed."
			bar "$BGR"
			echo "${YLW}This server is actually:${RST} ${BYL} $HN ${RST}"
			if [ -n "$NB" ]; then
				echo "${YLW}NetBird label:         ${RST} ${BYL} $NB ${RST}"
			else echo "${YLW}IP address(es):        ${RST} ${BYL} $(echo $ADDRS) ${RST}"; fi
			echo "${YLW}If that is not the VPS you meant - good catch.${RST}"
			exit 1
		}

		guard() {
			local A B
			echo "${DIM}Checking this server's identity and location...${RST}"
			identify
			danger "Confirm you are on the RIGHT VPS: 2 steps, both must match"
			show_location
			echo

			echo "${CYN}STEP 1/2${RST}  ${BYL} HOSTNAME ${RST}"
			ask "Type this server's HOSTNAME in CAPITALS: " A
			[ -n "$A" ] && [ "$A" = "$HN" ] || fail
			echo

			if [ -n "$NB" ]; then
				echo "${CYN}STEP 2/2${RST}  ${BLU} NETBIRD DETECTED ${RST}"
				ask "Type this machine's NetBird DNS label :" B
				B=${B,,}
				B=${B//[[:space:]]/}
				B=${B%.}
				[ -n "$B" ] && [ "$B" = "$NB" ] || fail
			else
				echo "${CYN}STEP 2/2${RST}  ${MAG} NO NETBIRD - USING IP ${RST}"
				[ -n "$ADDRS" ] || {
					echo "${RED}Cannot detect any IP on this server - refusing to continue.${RST}"
					exit 1
				}
				ask "Type this server's FULL public IP (IPv4 or IPv6): " B
				ip_ok "$B" || fail
			fi
			echo
			echo "${GRN}Guard passed for $HN - continuing with the reinstall command...${RST}"
		}

		guard
	) || exit 1
}
# Get country code (e.g., HK, TW, JP)
country_code_UPPER=$(echo "$country_code" | tr '[:lower:]' '[:upper:]') # Ensure uppercase

# Convert to flag emoji
# This works by converting each letter to its regional indicator Unicode character
first_char=$(printf "\U$(printf %x $(($(printf "%d" "'${country_code_UPPER:0:1}") + 127397)))")
second_char=$(printf "\U$(printf %x $(($(printf "%d" "'${country_code_UPPER:1:1}") + 127397)))")

# Display the emoji
flag_emoji="${first_char}${second_char}"
#echo "$flag_emoji"

docker_vmess_80_openai_65504() {
	#!/bin/bash
	#read -p "Please enter the IP or domain to replace OPENAI_IP_DOMAIN: " new_domain
	read -p "openai: ss 65504  IP or domain: " new_domain
	bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vmess_D/xray_vmess_80_ws_docker_openai_ss_65504.sh)

	# Define the configuration file path
	CONFIG_PATH="/root/xray_docker_d/config.yml"

	# Check if config file exists at the specified path
	if [ ! -f "$CONFIG_PATH" ]; then
		echo "Error: config.yml not found at $CONFIG_PATH"
		exit 1
	fi

	# Prompt for IP/Domain input

	# Validate input is not empty
	if [ -z "$new_domain" ]; then
		echo "Error: Input cannot be empty"
		exit 1
	fi

	# Create backup of original file
	cp "$CONFIG_PATH" "${CONFIG_PATH}.backup"

	# Replace the text using sed
	# Note: Using different delimiter (|) since the path might contain forward slashes
	sed -i "s|OPENAI_IP_DOMAIN|$new_domain|g" "$CONFIG_PATH"

	# Check if replacement was successful
	if [ $? -eq 0 ]; then
		echo "Successfully replaced OPENAI_IP_DOMAIN with $new_domain"
		echo "A backup of the original file has been created as ${CONFIG_PATH}.backup"
	else
		echo "Error occurred during replacement"
		# Restore from backup
		mv "${CONFIG_PATH}.backup" "$CONFIG_PATH"
		exit 1
	fi

	# Make sure the config file has correct permissions
	chmod 777 "$CONFIG_PATH"

	cd /root/xray_docker_d/
	docker-compose down
	docker-compose pull
	sleep 3
	docker-compose up -d
}

ins_dt() {
	# First, get the content of the script
	curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tmp-move.sh >/tmp/tmp-move.sh

	# Then, create a function in .bashrc with the content
	echo 'dt() {' >/tmp/dt_function
	cat /tmp/tmp-move.sh >>/tmp/dt_function
	echo '}' >>/tmp/dt_function

	# Replace the existing dt function in .bashrc
	sed -i '/dt()/,/}/d' ~/.bashrc
	cat /tmp/dt_function >>~/.bashrc

	# Clean up
	rm /tmp/tmp-move.sh /tmp/dt_function

}

#`echo -e "        \e[1;38;2;252;33;137m$(hostname)\e[0m         \e[38;2;247;47;244m$(pwd)\e[0m            "
#  `  今天运行/总运行 $today_hit / $all_hit
##`echo -e "    \e[1;38;2;252;33;137m$(hostname)\e[0m    "`  今天运行/总运行 $today_hit / $all_hit
#	eval  'rm -fr  ~/.ssh ;mkdir  ~/.ssh ; echo "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQC7lMkBC39ZW0RFnZZQCrfW2g2mGa2a8TvVd9d+UAfC13oybzrQ4oTEGnJbfhUneDHlo2/sPqN+WsI+xV9bKvUqfv8UfzBk12gB8JRH+gEaj98GqMdiF7YsHLOTDSyUZOEF0WdGORjAFPYOylEQWG/4rDJz7HHTNVoFp5qt8l542ldbSRTNWu8XWsSivEDDkYeb0FeAntn/biz3wXQmwz3myKNcEEBy3UfeysMGDvy/1noL9SQIuyB0Biwtuw4AstykUvoH0AP3nlSc4Cey/n3neCl8di+SBjzWUsICPmJkUQY7szzkFYUbChSO3A9lfmHpJsEGzDiLsF3v2Xdi3UfmfB1MumarW5byR18+KGL2QhCESqLffSONuCQ9UjJdVgdhyKfTTYkjIg8gJ9+1zJbJQq0MBQZw3WQCvyeiaxK/lOAL8CgHGuWDMfshwBgAxiU5mnGICdc253Bdr0pYG3R8CYJZvRmdSfygSZXv3EYDXu1Cz3NBDfdeAU2x6SFygE8= " > ~/.ssh/authorized_keys; sed -i "s/PasswordAuthentication yes/PasswordAuthentication no/g"  /etc/ssh/sshd_config;sed -i "s/#Port 22/Port 54322/g"  /etc/ssh/sshd_config ;sed -i "s/Port 22/Port 54322/g"  /etc/ssh/sshd_config ; sed -i "s/PermitRootLogin no/PermitRootLogin yes/g"  /etc/ssh/sshd_config ; systemctl restart sshd' ;

#	echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDdbCXW2H3AwV6g9N1FXJp1/8EfWQbSJUuIbdHPoBgMU" >> ~/.ssh/authorized_keys;

Bold_prefix="\033[1m"

Red_font_prefix="\033[31m"
Font_color_suffix="\033[0m"

ps_filter() {
	read -p "Enter a string to filter: " input_string
	if [ -z "$input_string" ]; then
		ps aux
	else
		ps aux | grep "$input_string"
	fi
}

#       netstat -lpntuae
netstat_filter() {
	read -p "Enter a string to filter: " input_string
	if [ -z "$input_string" ]; then
		netstat -lpntu
	else
		netstat -lpntu | grep "$input_string"
	fi
}

netstat_filter_quick() {
	netstat -lpntu | grep -v "Active" | grep -v "Proto" |
		awk '{
        # Add line type for sorting (1=udp6, 2=udp, 3=tcp6, 4=tcp)
        if ($1=="udp6") type=1;
        else if ($1=="udp") type=2;
        else if ($1=="tcp6") type=3;
        else if ($1=="tcp") type=4;
        # Extract port number after colon
        split($4,port,":");
        # Print with type and port for sorting
        printf "%d %s %s\n", type, port[2], $0;
    }' |
		sort -k1,1n -k2,2n |
		cut -d' ' -f3-
}

# Function to resolve domain to IP address
resolve_domain_to_ip() {
	local domain="$1"
	local ip_address=$(dig +short "$domain")
	if [[ -n "$ip_address" ]]; then
		echo "" >&2
		echo "$ip_address"
	else
		echo "Failed to resolve IP for domain $domain."
		return 1
	fi
}

# Function to get the fraud score
get_fraud_score() {
	local input="$1"
	local curl_output
	local fraud_score
	local ip_address

	if [[ -z "$input" ]]; then
		ip_address=$(curl -s ifconfig.me)
	elif [[ "$input" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
		ip_address="$input"
	else
		ip_address=$(resolve_domain_to_ip "$input")
		if [[ $? -ne 0 ]]; then
			echo "Failed to resolve domain to IP."
			return 1
		fi
	fi

	curl_output=$(curl -s "https://scamalytics.com/ip/${ip_address}")
	fraud_score=$(echo "$curl_output" | perl -nle 'print $& if m{Fraud Score: (\d+)}')

	if [[ -n "$fraud_score" ]]; then
		echo ""
		echo "IP: ${ip_address}"
		echo "${fraud_score}"
		echo ""
	else
		echo "Fraud Score could not be determined."
	fi
}

## Function to resolve domain to IP address using nslookup
#resolve_domain_to_ip() {
#  local domain="$1"
#  local ip_address=$(nslookup "$domain" | awk '/^Address: / { print $2 }')
#  echo " "
#  echo "$ip_address"
#}
#
## Function to get the fraud score
#get_fraud_score() {
#  local input="$1"
#  local curl_output
#  local fraud_score
#  local ip_address
#
#  if [[ "$input" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
#    ip_address="$input"
#  else
#    ip_address=$(resolve_domain_to_ip "$input")
#    if [[ -z "$ip_address" ]]; then
#      echo "Failed to resolve domain to IP."
#      return 1
#    fi
#  fi
#
#  curl_output=$(curl -s "https://scamalytics.com/ip/${ip_address}")
#  fraud_score=$(echo "$curl_output" | perl -nle 'print $& if m{Fraud Score: (\d+)}')
#
#  if [[ -n "$fraud_score" ]]; then
#    echo ""
#    echo "IP: ${ip_address}"
#    echo "${fraud_score}"
#    echo ""
#  else
#    echo ""
#    echo "Fraud Score could not be determined."
#    echo ""
#  fi
#}

## Function to get the fraud score
#get_fraud_score() {
#  local input="$1"
#  local curl_output
#  local fraud_score
#  local ip_address
#
#  if [[ "$input" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
#    ip_address="$input"
#  else
#    ip_address=$(resolve_domain_to_ip "$input")
#    if [[ -z "$ip_address" ]]; then
#      echo "Failed to resolve domain to IP."
#      return 1
#    fi
#  fi
#
#  curl_output=$(curl -s "https://scamalytics.com/ip/${ip_address}")
#  fraud_score=$(echo "$curl_output" | grep -oP 'Fraud Score: \K\d+')
#
#  if [[ -n "$fraud_score" ]]; then
#    echo "IP: ${ip_address}"
#    echo "Fraud Score: ${fraud_score}"
#  else
#    echo "Fraud Score could not be determined."
#  fi
#}

## Function to get the fraud score
#get_fraud_score() {
#  local input="$1"
#  local curl_output
#  local fraud_score
#  local ip_address
#
#  if [[ "$input" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
#    ip_address="$input"
#  else
#    ip_address=$(resolve_domain_to_ip "$input")
#    if [[ -z "$ip_address" ]]; then
#      echo "Failed to resolve domain to IP."
#      return 1
#    fi
#  fi
#
#  curl_output=$(curl -s "https://scamalytics.com/ip/${ip_address}")
#  fraud_score=$(echo "$curl_output" | grep -oP 'Fraud Score: \K\d+')
#
#  if [[ -n "$fraud_score" ]]; then
#    echo "Fraud Score: ${fraud_score}"
#  else
#    echo "Fraud Score could not be determined."
#  fi
#}

# Function to be triggered by the 88th option
option_88_function() {
	echo "Enter IP or Domain (Leave blank for current VPS IP):"
	read user_input

	if [[ -z "$user_input" ]]; then
		# Automatically get the IP address of the current VPS
		user_input=$(curl -s ifconfig.me)
	fi

	get_fraud_score "$user_input"
}

#prefer_ipv4() {
#  # Check for root privileges
#  if [ "$EUID" -ne 0 ]; then
#    echo "Please run as root"
#    return 1
#  fi
#
#  # Add the precedence line to /etc/gai.conf
#  echo "precedence ::ffff:0:0/96  100" >> /etc/gai.conf
#
#  # Restart the networking service
#  systemctl restart networking
#
#  echo "IPv4 is now preferred over IPv6 and networking service is restarted."
#}

prefer_ipv4() {
	# Check for root privileges
	if [ "$EUID" -ne 0 ]; then
		echo "Please run as root"
		return 1
	fi

	# Backup the original gai.conf file
	cp /etc/gai.conf /etc/gai.conf.bak

	# Check if the line already exists to avoid duplicate entries
	if ! grep -q "^precedence ::ffff:0:0/96  100" /etc/gai.conf; then
		# Add the precedence line to /etc/gai.conf
		echo "precedence ::ffff:0:0/96  100" >>/etc/gai.conf
	else
		echo "The precedence line already exists in /etc/gai.conf"
	fi

	# Validate if networking service exists and is active
	if systemctl is-active --quiet networking; then
		# Custom pre-check: Ensure that network interfaces are up
		if ip link show | grep -q "state UP"; then
			# Actual restart of the networking service
			systemctl restart networking
			echo "IPv4 is now preferred over IPv6 and networking service is restarted."
		else
			echo "Network interfaces are not up. Aborting restart to avoid potential loss of connection."
			return 1
		fi
	else
		echo "Networking service is not active. Manually restart to apply changes."
	fi

	# If something goes wrong, instruct the user to restore the backup
	echo "If you encounter issues, restore the original gai.conf using 'cp /etc/gai.conf.bak /etc/gai.conf' and restart networking."
}

#https://bodhilinux.boards.net/thread/450/wireguard-rtnetlink-answers-permission-denied
fix_wg_ipv6_RTNETLINK() {
	cat >>/etc/sysctl.conf <<EOF
net.ipv6.conf.all.disable_ipv6 = 0
net.ipv6.conf.default.disable_ipv6 = 0
net.ipv6.conf.lo.disable_ipv6 = 0
EOF
	sysctl -p

}

##today_all=$(curl -s --max-time 10 "https://hits.seeyoufarm.com/api/count/incr/badge.svg?url=https%3A%2F%2Fraw.githubusercontent.com%2FHelloWorldWinning%2Fvps&count_bg=%2379C83D&title_bg=%23555555&icon=&icon_color=%23E7E7E7&title=hits&edge_flat=false" | tail -3 | head -n 1 | awk '{print $5,$7}')
#today_all=$(curl -s --max-time 10 "https://hitscounter.dev/api/hit?url=https%3A%2F%2Fraw.githubusercontent.com%2FHelloWorldWinning%2Fvps%2Fmain%2Fgoodv3.sh&label=try&icon=alarm&color=%23198754" | tail -3 | head -n 1 | awk '{print $5,$7}')
##echo $today_all
#
#today_hit=$(echo "${today_all}"|cut -d" " -f1)
#all_hit=$(echo "${today_all}"|cut -d" " -f2)

## METHOD 2 - Pattern matching (8ms, but more reliable)
#response=$(curl -s --max-time 10 "https://hitscounter.dev/api/hit?url=https%3A%2F%2Fraw.githubusercontent.com%2FHelloWorldWinning%2Fvps%2Fmain%2Fgoodv3.sh&label=try&icon=alarm&color=%23198754")
#hit_data=$(echo "$response" | grep -o '[0-9]* / [0-9]*' | head -1)
#today_hit=$(echo "$hit_data" | cut -d' ' -f1)
#all_hit=$(echo "$hit_data" | cut -d' ' -f3)
#

net_card=$(ip addr | grep BROADCAST | head -1 | awk '{print $2; exit}' | cut -d ":" -f 1)

wgcf_card=$(ip addr | grep "wgcf:" | awk '{print $2}' | cut -d ":" -f 1)
warp_card=$(ip addr | grep "warp:" | awk '{print $2}' | cut -d ":" -f 1)

if [ "$wgcf_card" == "wgcf" ]; then
	wg_card="wgcf"
elif [ "$warp_card" == "warp" ]; then
	wg_card="warp"
#elif [ -z "$wgcf_card" ] && [ -z "$warp_card" ]; then
else
	wg_card=$net_card
fi

# apt-get install wget --inet4-only
# 26)eval 'apt update;apt install -y wget --inet4-only curl git  vim tree lsof sudo htop rsync screen jq net-tools telnet' ;;

get_az_api='方法1：使用cloudshell by Powershell
多订阅：az ad sp create-for-rbac --role owner --scopes /subscriptions/订阅ID
单订阅：$sub_id=$(az account list --query [].id -o tsv) ; az ad sp create-for-rbac --role owner --scopes /subscriptions/$sub_id

方法2：cloudshell by Bash

sub_id=$(az account list --query [].id -o tsv) && az ad sp create-for-rbac --role contributor --scopes /subscriptions/$sub_id'

#80_VLESS-WSS-Nginx='bash <(curl -sSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/80_VLESS-WSS-Nginx.sh)'

new_nginx_conf='bash <(curl -sSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/new_nginx_conf.sh )'
new_nginx_conf_docker='bash <(curl -sSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/new_nginx_conf_docker.sh )'

tuic='bash <(curl -sSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tuic.sh )'
hy_mine='bash <(curl -sSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/hy_mine.sh )'
probe_x='bash <(curl -sSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/probe_x.sh )'

modify_id_of_v2ray='bash <(curl -sSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/modify_id_of_v2ray.sh)'
install_freenom='bash <(curl -sSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_freenom.sh)'
install_nginx='bash <(curl -sSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_nginx.sh)'

docker_socks5_serjs='docker run -d --name socks5 -p 10869:1080 -e PROXY_USER=10869 -e PROXY_PASSWORD=10869 serjs/go-socks5-proxy'

#aws_arm_dd='bash <(wget --inet4-only --no-check-certificate -qO- 'https://raw.githubusercontent.com/HelloWorldWinning/vps/main/InstallNET_modified_chu.sh') -d 12 -v 64 -p "1" -port "54322" -console ttyS0,115200'
aws_arm_dd='bash <(wget --no-check-certificate -qO- 'https://raw.githubusercontent.com/HelloWorldWinning/vps/main/InstallNET_modified_chu.sh') -d 12 -v 64 -p "weijingweiyi" -port "54322" -console ttyS0,115200'

realm2='wget -N --no-check-certificate https://git.io/realm.sh && chmod +x realm.sh && ./realm.sh'

azure_create='bash <(curl -sSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/azure_create.sh)'

html='bash <(curl -sSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/html.sh)'

ping_local_fast='bash <(curl -sSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ping_local_fast.sh)'

ss_rust2='bash <(curl -fsSL  https://raw.githubusercontent.com/xOS/Shadowsocks-Rust/master/ss-rust.sh)'

pre_InstallNET_modified_chu='bash <(curl -fsSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/pre_InstallNET_modified_chu.sh)'
pre_InstallNET_modified_chu_debian12='bash <(curl -fsSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/pre_InstallNET_modified_chu_debian12.sh )'

dd_debian11='bash <(wget --no-check-certificate -qO- 'https://raw.githubusercontent.com/HelloWorldWinning/vps/main/InstallNET_modified_chu.sh') -d 11 -v 64 -p "1" -port "54322"'

xray_mianliu='bash <(curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_mianliu.sh)'

trojan_go_mianliu='bash <(curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/trojan_go_mianliu.sh)'

tcpx121721='bash <(curl -fsSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tcp131721.sh)'

jobs_spiders='wget --no-check-certificate -O ~/jobs_spiders.sh https://raw.githubusercontent.com/HelloWorldWinning/vps/main/jobs_spiders.sh   && chmod +x ~/jobs_spiders.sh  && ~/jobs_spiders.sh && source ~/.bashrc  '

ping_local='bash <(curl -fsSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ping_local.sh)'

superspeed_uxh='bash <(curl -fsSL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/superspeed_uxh.sh)'

hysteria='bash <(curl -fsSL https://git.io/hysteria.sh)'

delete_user='bash <(curl -sL    https://raw.githubusercontent.com/HelloWorldWinning/vps/main/delete_user.sh)'

rdp='bash <(curl -sL    https://raw.githubusercontent.com/HelloWorldWinning/vps/main/rdp.sh)'

ss_rust='wget -N --no-check-certificate -c -t3 -T60 -O ss-plugins.sh https://git.io/fjlbl && chmod +x ss-plugins.sh && ./ss-plugins.sh'

#Linux_tools='wget --inet4-only -N --no-check-certificate https://raw.githubusercontents.com/Misaka-blog/MisakaLinuxToolbox/master/MisakaToolbox.sh && bash MisakaToolbox.sh'
Linux_tools='wget -N --no-check-certificate https://gitlab.com/misakablog/vps-toolbox/-/raw/main/MisakaToolbox.sh && bash MisakaToolbox.sh'

iptables_rules='bash <(curl -sL   https://raw.githubusercontent.com/HelloWorldWinning/vps/main/iptables.sh)'

disable_all_wg_servers='bash <(curl -sL    https://raw.githubusercontent.com/HelloWorldWinning/vps/main/disable_all_wg_servers.sh)'

latest_arm_kernel='bash <(curl -sL    https://raw.githubusercontent.com/HelloWorldWinning/vps/main/latest_arm_kernel.sh)'

debian_tools='source <(curl -sL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/debian_tools ) '

bashrc='source <(curl -sL   https://raw.githubusercontent.com/HelloWorldWinning/vps/main/bashrc ) '

jupyter_notebook_remote_access='bash <(curl -sL     https://raw.githubusercontent.com/HelloWorldWinning/vps/main/jupyter_notebook_remote_access.sh)'

install_docker_ccaa='bash <(curl -sL     https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_docker_ccaa.sh)'

install_docker='yes|bash <(curl -sL     https://raw.githubusercontent.com/HelloWorldWinning/vps/main/docker.sh)'

ping_ip='bash <(curl -sL    https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ping_ip.sh)'

#isp_checker2='bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/isp_checker)'

isp_checker2='bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/credit.sh)'

#bierendegongju='wget --inet4-only -O jcnfbox.sh https://raw.githubusercontent.com/Netflixxp/jcnf-box/main/jcnfbox.sh && chmod +x jcnfbox.sh && clear && ./jcnfbox.sh'

bierendegongju1='bash <(curl -Ss https://www.idleleo.com/install.sh)'
bierendegongju2='wget -P /root -N --no-check-certificate "https://raw.githubusercontent.com/mack-a/v2ray-agent/master/install.sh" && chmod 700 /root/install.sh && /root/install.sh'

update_Aria2='crontab -l > conf && echo  -e "* */4 * * *   bash /etc/ccaa/upbt.sh >> /tmp/tmp.txt" >> conf && crontab conf && rm -f conf'

Aria2='bash <(curl -Lsk https://raw.githubusercontent.com/helloxz/ccaa/master/ccaa.sh)'

isp_ip='bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/isp_ip.sh) | head -25'

ipv4_v6_forwarding='bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ip_forwarding.sh)'

oc_ipv4_v6_forwarding='bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/oc_ip_forwarding.sh)'

open_ipv6='bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/open_ipv6.sh)'

xui='bash <(curl -Ls https://raw.githubusercontent.com/vaxilu/x-ui/master/install.sh)'

ss_rust='wget -N --no-check-certificate -c -t3 -T60 -O ss-plugins.sh https://git.io/fjlbl && chmod +x ss-plugins.sh && bash ss-plugins.sh'

#nfFree='wget --inet4-only -N https://cdn.jsdelivr.net/gh/fscarmen/warp/menu.sh && bash menu.sh '
#nfFree='wget -N https://raw.githubusercontent.com/fscarmen/warp/main/menu.sh && bash menu.sh'
nfFree='wget -N               https://cdn.jsdelivr.net/gh/fscarmen/warp/menu.sh && bash menu.sh'

#nf_free2='wget --inet4-only -N https://cdn.jsdelivr.net/gh/kkkyg/CFwarp/CFwarp.sh && bash CFwarp.sh'
nf_free2='bash <(curl -Ls https://gitlab.com/rwkgyg/CFwarp/raw/main/CFwarp.sh)'
nf_free3='bash <(curl -fsSL git.io/warp.sh) menu'

#nfFree='bash <(curl -sSL https://raw.githubusercontent.com/fscarmen/tools/main/a.sh)'

#nf='bash <(curl -L -s https://raw.githubusercontent.com/lmc1000/RegionRestrictionCheck/main/check.sh)'
#nf='bash <(curl -L -s check.unlock.media)'
nf='bash <(curl -L -s media.ispvps.com)'

s5='wget --no-check-certificate -O gost.sh https://raw.githubusercontent.com/KANIKIG/Multi-EasyGost/master/gost.sh && chmod +x gost.sh && ~/gost.sh'

# dd_oracle='bash <(wget --inet4-only --no-check-certificate -qO- 'https://moeclub.org/attachment/LinuxShell/InstallNET.sh') -d 11 -v 64 -a -p  1'

dd_oracle='bash <(wget --no-check-certificate -qO- 'https://raw.githubusercontent.com/HelloWorldWinning/vps/main/dd_oracle_arm.sh') -d 11 -v 64 -a -p  1'

# dd_1='wget --inet4-only --no-check-certificate -O AutoReinstall.sh https://git.io/AutoReinstall.sh && bash AutoReinstall.sh'

dd_1='wget --no-check-certificate -O AutoReinstall.sh https://raw.githubusercontent.com/HelloWorldWinning/vps/main/AutoReinstall2.sh && bash AutoReinstall.sh'

dd='wget --no-check-certificate -O AutoReinstall.sh https://raw.githubusercontent.com/HelloWorldWinning/vps/main/AutoReinstall.sh && chmod a+x AutoReinstall.sh && bash AutoReinstall.sh'

# tcpx='wget --inet4-only -N --no-check-certificate "https://github.000060000.xyz/tcpx.sh" && chmod +x tcpx.sh && ./tcpx.sh'

tcpx='bash <(curl -fSsL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tcpx_modified.sh)'

realm='wget -N --no-check-certificate https://git.io/realm.sh && chmod +x realm.sh && ./realm.sh'
xray='bash <(curl -sL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xrayMINE)'
# xray='bash <(curl -sL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_vless.sh)'

#trojan='bash <(curl -sL https://s.hijk.art/trojan-go.sh)'

trojan='bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/trojan-go.sh)'

# speed='curl -Lso- -no-check-certificate https://raw.githubusercontent.com/oooldking/script/master/superbench.sh | bash'

speed='curl -Lso- -no-check-certificate https://raw.githubusercontent.com/HelloWorldWinning/vps/main/speed5.sh | bash'
# speed2='bash <(curl -Lso- https://git.io/Jlkmw)'
speed2='bash <(curl -Lso-  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/speed17.sh) |tee speed2.log'
#speed3='wget --inet4-only -qO- bench.sh | bash |tee speed3.log'
speed3='bash <(curl -Lso-  bench.sh) |tee speed3.log'

# wg='wget --inet4-only --no-check-certificate -O ~/wireguard.sh https://raw.githubusercontent.com/teddysun/across/master/wireguard.sh && chmod 755  ~/wireguard.sh && bash ~/wireguard.sh -r && bash  ~/wireguard.sh  -u && wg-quick down wg0   &&  mv  /etc/wireguard/wg0.conf   /etc/wireguard/wg111.conf   && wget --inet4-only -O  /etc/wireguard/wg0.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg0.conf &&  sed -i 's/eth0/${net_card}/g'  /etc/wireguard/wg0.conf   &&wg-quick up wg0 && wget --inet4-only -O  /etc/wireguard/wg1.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg1.conf && sed -i 's/eth0/${net_card}/g'  /etc/wireguard/wg1.conf && wg-quick up wg1 && systemctl enable wg-quick@wg1.service'
# wg='wget --inet4-only --no-check-certificate -O ~/wireguard.sh https://raw.githubusercontent.com/teddysun/across/master/wireguard.sh && chmod 755  ~/wireguard.sh && bash ~/wireguard.sh -s && bash  ~/wireguard.sh  -u && wg-quick down wg0   &&  mv  /etc/wireguard/wg0.conf   /etc/wireguard/wg111.conf   && wget --inet4-only -O  /etc/wireguard/wg0.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg0.conf &&  sed -i "s/eth0/${net_card}/g"  /etc/wireguard/wg0.conf   &&wg-quick up wg0 && wget --inet4-only -O  /etc/wireguard/wg1.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg1.conf && sed -i "s/eth0/${net_card}/g"  /etc/wireguard/wg1.conf && wg-quick up wg1 && systemctl enable wg-quick@wg1.service;  wget --inet4-only -O  /etc/wireguard/wg2.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg2.conf && sed -i "s/eth0/${net_card}/g"  /etc/wireguard/wg2.conf && wg-quick up wg2 && systemctl enable wg-quick@wg2.service'

wg61='wget --no-check-certificate -O ~/wireguard.sh https://raw.githubusercontent.com/teddysun/across/master/wireguard.sh ; chmod 755  ~/wireguard.sh ; bash ~/wireguard.sh -s ; bash  ~/wireguard.sh  -u ; wg-quick down wg0  ; mv  /etc/wireguard/wg0.conf   /etc/wireguard/wg111_oringal.conf  ; wget -O  /etc/wireguard/wg0.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg0.conf ;  sed -i "s/eth0/${net_card}/g"  /etc/wireguard/wg0.conf   ; wg-quick up wg0 ; systemctl enable wg-quick@wg0.service;wget -O  /etc/wireguard/wg1.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg1.conf ; sed -i "s/eth0/${net_card}/g"  /etc/wireguard/wg1.conf ;  wg-quick up wg1 ; systemctl enable wg-quick@wg1.service;  wget -O  /etc/wireguard/wg2.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg2.conf ; sed -i "s/eth0/${net_card}/g"  /etc/wireguard/wg2.conf ; wg-quick up wg2 ; systemctl enable wg-quick@wg2.service; sysctl -p /etc/sysctl.conf '

#backup wg='apt update -y && apt upgrade -y && apt install iptables wireguard -y ; wget --inet4-only -O  /etc/wireguard/wg0.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg0.conf ;  sed -i "s/eth0/${net_card}/g"  /etc/wireguard/wg0.conf   ; wg-quick up wg0 ; systemctl enable wg-quick@wg0.service;wget --inet4-only -O  /etc/wireguard/wg1.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg1.conf ; sed -i "s/eth0/${net_card}/g"  /etc/wireguard/wg1.conf ;  wg-quick up wg1 ; systemctl enable wg-quick@wg1.service;  wget --inet4-only -O  /etc/wireguard/wg2.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg2.conf ; sed -i "s/eth0/${net_card}/g"  /etc/wireguard/wg2.conf ; wg-quick up wg2 ; systemctl enable wg-quick@wg2.service;sysctl -p /etc/sysctl.conf ;  sysctl -p '

#wg='apt update -y && apt upgrade -y && apt install iptables wireguard -y ; wget --inet4-only -O  /etc/wireguard/wg0.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg0.conf ;  sed -i "s/eth0/${net_card}/g"  /etc/wireguard/wg0.conf   ; wg-quick up wg0 ; systemctl enable wg-quick@wg0.service;wget --inet4-only -O  /etc/wireguard/wg1.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg1.conf ; sed -i "s/eth0/${net_card}/g"  /etc/wireguard/wg1.conf ;  wg-quick up wg1 ; systemctl enable wg-quick@wg1.service;  wget --inet4-only -O  /etc/wireguard/wg2.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg2.conf ; sed -i "s/eth0/${net_card}/g"  /etc/wireguard/wg2.conf ; wg-quick up wg2 ; systemctl enable wg-quick@wg2.service;sysctl -p /etc/sysctl.conf ;  sysctl -p '

#### good wg='apt update -y && apt upgrade -y && apt install iptables wireguard -y ; wget --inet4-only -O  /etc/wireguard/wg0.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg0.conf ;  sed -i "s/eth0/${wg_card}/g"  /etc/wireguard/wg0.conf   ; wg-quick up wg0 ; systemctl enable wg-quick@wg0.service;wget --inet4-only -O  /etc/wireguard/wg1.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg1.conf ; sed -i "s/eth0/${wg_card}/g"  /etc/wireguard/wg1.conf ;  wg-quick up wg1 ; systemctl enable wg-quick@wg1.service;  wget --inet4-only -O  /etc/wireguard/wg2.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg2.conf ; sed -i "s/eth0/${wg_card}/g"  /etc/wireguard/wg2.conf ; wg-quick up wg2 ; systemctl enable wg-quick@wg2.service;sysctl -p /etc/sysctl.conf ;  sysctl -p '
wg='apt update -y ; apt upgrade -y ; apt install iptables wireguard -y ; wget -O  /etc/wireguard/wg0.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg0.conf ;  sed -i "s/eth0/${wg_card}/g"  /etc/wireguard/wg0.conf   ; wg-quick up wg0 ; systemctl enable wg-quick@wg0.service;wget -O  /etc/wireguard/wg1.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg1.conf ; sed -i "s/eth0/${wg_card}/g"  /etc/wireguard/wg1.conf ;  wg-quick up wg1 ; systemctl enable wg-quick@wg1.service;  wget -O  /etc/wireguard/wg2.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg2.conf ; sed -i "s/eth0/${wg_card}/g"  /etc/wireguard/wg2.conf ; wg-quick up wg2 ; systemctl enable wg-quick@wg2.service;sysctl -p /etc/sysctl.conf ;  sysctl -p '

wg_to_wgcf='wget --no-check-certificate -O ~/wireguard.sh https://raw.githubusercontent.com/teddysun/across/master/wireguard.sh && chmod 755  ~/wireguard.sh && bash ~/wireguard.sh -s && wg-quick down wg0   &&  mv  /etc/wireguard/wg0.conf   /etc/wireguard/wg111.conf   && wget -O  /etc/wireguard/wg0.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg0_wgcf.conf && wg-quick up wg0 && wget -O  /etc/wireguard/wg1.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg1_wgcf.conf && wg-quick up wg1 && systemctl enable wg-quick@wg1.service'

wg_after_warp=' wget -O  /etc/wireguard/wg0.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg0_wgcf.conf && wg-quick up wg0  && wget -O  /etc/wireguard/wg1.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg1_wgcf.conf && wg-quick up wg1 && systemctl enable wg-quick@wg1.service  && systemctl enable wg-quick@wg0.service'

wg_for_oracle='wget -O  /etc/wireguard/wg0.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg0_enp0s3.conf && wg-quick up wg0  ; wget -O  /etc/wireguard/wg1.conf  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg1_enp0s3.conf ; wg-quick up wg1; systemctl enable wg-quick@wg1.service  ; systemctl enable wg-quick@wg0.service'

openvpn='bash <(curl -sL https://raw.githubusercontent.com/angristan/openvpn-install/master/openvpn-install.sh )'
openvpn2='wget https://git.io/vpn -O openvpn-install.sh && bash openvpn-install.sh'
v2ray='bash <(curl -s -L https://git.io/v2ray.sh)'

#kcptun='wget --inet4-only --no-check-certificate https://github.com/kuoruan/shell-scripts/raw/master/kcptun/kcptun.sh &&chmod +x ~/kcptun.sh &&bash ~/kcptun.sh'
kcptun='bash <(curl -s -L https://raw.githubusercontent.com/HelloWorldWinning/vps/main/kcptun_modified.sh)'

ss_go='wget -N --no-check-certificate https://raw.githubusercontent.com/ToyoDAdoubiBackup/doubi/master/ss-go.sh && chmod +x ss-go.sh && bash ss-go.sh'
ss_latest='bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ss.sh)'
ssr='wget -N --no-check-certificate https://raw.githubusercontent.com/ToyoDAdoubi/doubi/master/ssr.sh && chmod +x ssr.sh && bash ssr.sh'

##		#6.1) eval $wg ; eval $ipv4_v6_forwarding;crontab -l > conf && echo  -e "50 5 * * *   bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/restart_wg_everyday.sh)  >/root/feedback_restart_wg_everyday.txt" >> conf && crontab conf && rm -f conf; bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/restart_wg_everyday.sh) ;;
##		6) eval $wg61 ; eval $ipv4_v6_forwarding;crontab -l > conf && echo  -e "55 5 * * *   bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/restart_wg_everyday.sh)  >/root/feedback_restart_wg_everyday.txt" >> conf && crontab conf && rm -f conf; bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/restart_wg_everyday.sh) ;;

while true; do
	read -p "$(echo -e "请选择

${Red_font_prefix}222${Font_color_suffix} tcpx
${Red_font_prefix}62${Font_color_suffix} trojan
${Red_font_prefix}63${Font_color_suffix} xray
${Red_font_prefix}64${Font_color_suffix} realm 中转用
${Red_font_prefix}5${Font_color_suffix} network_monitor_openai.sh  
${Red_font_prefix}55${Font_color_suffix} 回程路由测试 https://github.com/vpsxb/testrace
${Red_font_prefix}555${Font_color_suffix}  wget -qO- bench.sh | bash | tee benchspeed.log
${Red_font_prefix}6${Font_color_suffix} apt install wireguard
${Red_font_prefix}6.1${Font_color_suffix} wg teddysun/across/master/wireguard.sh https://github.com/teddysun/across 
${Red_font_prefix}7z${Font_color_suffix} docker: start_up_openvpn-server_z.sh
${Red_font_prefix}7.0${Font_color_suffix} openvpn angristan/openvpn-install/
${Red_font_prefix}7.1${Font_color_suffix} openvpn Nyr / openvpn-install
${Red_font_prefix}50${Font_color_suffix} v2ray
${Red_font_prefix}8.1${Font_color_suffix} modify_id_of_v2ray
${Red_font_prefix}999${Font_color_suffix} kcptun
${Red_font_prefix}10${Font_color_suffix} ss_go
${Red_font_prefix}11o${Font_color_suffix} dd  aws/aws windows   ,甲骨文, 用默(DHCP) , , GCP 子网掩码mask 255.255.255.0
${Red_font_prefix}11${Font_color_suffix} bash <(wget --no-check-certificate -qO- 'https://raw.githubusercontent.com/HelloWorldWinning/vps/main/InstallNET_modified_chu.sh') -d 11 -v 64 -p "1" -port "54322"  --ip-mask     --ip-gate  255.255.255.0    --ip-addr   
${Red_font_prefix}12${Font_color_suffix} dd_1 azure用默认
${Red_font_prefix}13${Font_color_suffix} gost s5 socks5代理用
${Red_font_prefix}13.1${Font_color_suffix}reaml2 转发
${Red_font_prefix}14${Font_color_suffix} netflix available test
${Red_font_prefix}15${Font_color_suffix} nf freedom
${Red_font_prefix}16${Font_color_suffix} ss_rust
${Red_font_prefix}17${Font_color_suffix} speed2   of vps 全网/三网
${Red_font_prefix}18${Font_color_suffix} wg to wgcf 有wgcf 解锁nf 情况用
${Red_font_prefix}19${Font_color_suffix} x ui 面板
${Red_font_prefix}20${Font_color_suffix} open ipv6
${Red_font_prefix}21${Font_color_suffix} 甬哥 netflix free
${Red_font_prefix}221${Font_color_suffix} P3terx  netflix free
${Red_font_prefix}23${Font_color_suffix} 先 warp 再 wg
${Red_font_prefix}24${Font_color_suffix} ipv4 v6转发
${Red_font_prefix}25${Font_color_suffix} xray 换统一的uuid 并且 重启
${Red_font_prefix}26${Font_color_suffix} 安装   wget curl vim tree lsof  sudo htop rsync screen jq net-tools
${Red_font_prefix}27${Font_color_suffix} dd后. /etc/ssh/sshd_config  systemctl restart sshd 新建 ~/.ssh,覆盖安装
${Red_font_prefix}28${Font_color_suffix} wg 甲骨文网卡enp0s3专用
${Red_font_prefix}29${Font_color_suffix} dd甲骨文 debian 11 密码是:1
${Red_font_prefix}30${Font_color_suffix} 秋水逸冰大佬的写的Bench.sh脚本
${Red_font_prefix}31${Font_color_suffix} s.hijk.art的最新ss脚本
${Red_font_prefix}32${Font_color_suffix} ssr 多用户脚本
${Red_font_prefix}33${Font_color_suffix} isp ipdata.co check
${Red_font_prefix}34${Font_color_suffix} 网盘 Aria2秘密安装时候设定。ccaa:进入CCAA操作界面 ；文件管理默认用户名为ccaa，密码为admin，登录后可在后台修改
${Red_font_prefix}35${Font_color_suffix} 自动更新${Red_font_prefix}34${Font_color_suffix}的Aria2，bash /etc/ccaa/upbt.sh >> /tmp/tmp.txt
${Red_font_prefix}36${Font_color_suffix} 甲骨文 ipv4 v6转发 enp0s3网卡
${Red_font_prefix}37${Font_color_suffix} 37.1 37.2 别人的vps 工具包 
${Red_font_prefix}38${Font_color_suffix} https://www.ip2location.com/ check
${Red_font_prefix}39${Font_color_suffix} https://www.boce.com/ping/  | jq 'del(.. | .report_source?)'
${Red_font_prefix}40${Font_color_suffix} sysctl -p /etc/sysctl.conf
${Red_font_prefix}41${Font_color_suffix} install docker
${Red_font_prefix}41.1${Font_color_suffix} install nginx
${Red_font_prefix}41.2${Font_color_suffix} docker MySQL MyNodeQuery
${Red_font_prefix}42${Font_color_suffix} install_docker_ccaa
${Red_font_prefix}43${Font_color_suffix} wget bashrc 。手工输入  source  ~/.bashrc
${Red_font_prefix}44${Font_color_suffix} enable jupyter_notebook_remote_access  jupyter notebook   --port=16666 --ip 0.0.0.0 --no-browser --allow-root
${Red_font_prefix}45${Font_color_suffix} 升级到最新的 armv8 debian系统
${Red_font_prefix}46${Font_color_suffix} systemctl stop wg-quick@${wg_i} systemctl disable wg-quick@${wg_i}   systemctl stop and disable all wg
${Red_font_prefix}47${Font_color_suffix} iptables -P  INPUT/OUTPUT/FORWARD  ACCEPT
${Red_font_prefix}48${Font_color_suffix} Misaka Linux VPS tools
${Red_font_prefix}49${Font_color_suffix} shadowrocket rust + many plugins(kcptun...)
${Red_font_prefix}8${Font_color_suffix} eval "netstat -lpntu"
${Red_font_prefix}tt${Font_color_suffix} "read -p "script to run ": ${x}"
${Red_font_prefix}56${Font_color_suffix} rdp_docker_33399.sh
${Red_font_prefix}rdp${Font_color_suffix} rdp_docker_33399.sh
${Red_font_prefix}33389${Font_color_suffix} install_rdesktop_33389.sh  abc:abc
${Red_font_prefix}566${Font_color_suffix} (amd64)一键安装 远程桌面 echo xfce4-session>/home/<rdp_username>/.xsession ; sudo service xrdp stop /status
${Red_font_prefix}rdpcli${Font_color_suffix} (amd64)一键安装 远程桌面 echo xfce4-session>/home/<rdp_username>/.xsession ; sudo service xrdp stop /status
${Red_font_prefix}57${Font_color_suffix} delete user  'getent passwd | awk -F: '{ print \$1}'|sort'
${Red_font_prefix}58${Font_color_suffix} bash <(curl -fsSL https://git.io/hysteria.sh)
${Red_font_prefix}581${Font_color_suffix} install_hysteria HyNetwork  
${Red_font_prefix}582${Font_color_suffix} install_hysteria mine
${Red_font_prefix}59${Font_color_suffix} superspeed_uxh.sh 
${Red_font_prefix}60${Font_color_suffix} ping_local
${Red_font_prefix}611${Font_color_suffix} 一键工作爬虫搞定 source ~/.bashrc  jobs_spiders  jupyter notebook password
${Red_font_prefix}61${Font_color_suffix} mini_conda.sh
${Red_font_prefix}1111${Font_color_suffix} 一键搞定13 17 21,需要reboot
${Red_font_prefix}1${Font_color_suffix} tcpc 脚本
${Red_font_prefix}mianliu2${Font_color_suffix} trojan_go ws ${Red_font_prefix}免流${Font_color_suffix}
${Red_font_prefix}3${Font_color_suffix} xray ${Red_font_prefix}免流${Font_color_suffix}
${Red_font_prefix}d80${Font_color_suffix} docker xray ${Red_font_prefix}免流${Font_color_suffix}  xray_vmess_80_ws_docker_startup.sh 
${Red_font_prefix}d80ai${Font_color_suffix} docker xray ${Red_font_prefix}免流${Font_color_suffix}  xray_vmess_80_ws_docker_startup.sh 
${Red_font_prefix}65504${Font_color_suffix} docker ss-rust-launch-tcp-only.sh
${Red_font_prefix}444${Font_color_suffix} 可以检查mask ip gate ${Red_font_prefix}DD${Font_color_suffix}
${Red_font_prefix}412${Font_color_suffix} 可以检查mask ip gate ${Red_font_prefix}DD debian12${Font_color_suffix}
${Red_font_prefix}65${Font_color_suffix} ss_rust
${Red_font_prefix}66${Font_color_suffix} parallel ping_local_fast.sh
${Red_font_prefix}67${Font_color_suffix} html
${Red_font_prefix}68${Font_color_suffix} azure relative
${Red_font_prefix}69${Font_color_suffix} aws_arm_dd ${Red_font_prefix}ARM${Font_color_suffix}
${Red_font_prefix}70${Font_color_suffix} docker_socks5_serjs
${Red_font_prefix}71${Font_color_suffix} install_freenom.sh
${Red_font_prefix}rename${Font_color_suffix} rename vps
${Red_font_prefix}7${Font_color_suffix} receive on 9
${Red_font_prefix}9${Font_color_suffix} send on 9
${Red_font_prefix}75${Font_color_suffix} docker azure panel ip:8888  1 19860826
${Red_font_prefix}75.1${Font_color_suffix} echo get az  api 
${Red_font_prefix}76${Font_color_suffix} aws   panel http://ip:8011 admin admin123456
${Red_font_prefix}1777${Font_color_suffix} tuic
${Red_font_prefix}78${Font_color_suffix} new_nginx_conf.sh
${Red_font_prefix}79${Font_color_suffix} docker nginx 
${Red_font_prefix}799${Font_color_suffix} docker nginx  can render index.html
${Red_font_prefix}80${Font_color_suffix} check commands new_nginx_conf.txt.sh
${Red_font_prefix}81${Font_color_suffix} neovim and  to install: :PlugInstall :UpdateRemotePlugins ~/.config/nvim/init.vim
${Red_font_prefix}811${Font_color_suffix} install_neovim_bin.sh (host install)
${Red_font_prefix}81a${Font_color_suffix} add vundle.sh to  ~/.vim/bundle
${Red_font_prefix}82${Font_color_suffix} git clone vps
${Red_font_prefix}83${Font_color_suffix} md file to html
${Red_font_prefix}84${Font_color_suffix} ports  转发
${Red_font_prefix}85${Font_color_suffix} clean_footprint
${Red_font_prefix}86${Font_color_suffix} 融合怪命令
${Red_font_prefix}866${Font_color_suffix} https://github.com/masonr/yet-another-bench-script
${Red_font_prefix}87${Font_color_suffix} prefer_ipv4
${Red_font_prefix}88${Font_color_suffix} get_fraud_score
${Red_font_prefix}89${Font_color_suffix} some notes
${Red_font_prefix}90${Font_color_suffix} ohmyposh ohmyposhold
${Red_font_prefix}91${Font_color_suffix} hysteria2.sh
${Red_font_prefix}cloudreve${Font_color_suffix} install_cloudreve.sh
${Red_font_prefix}93${Font_color_suffix} install_resolvconf.sh
${Red_font_prefix}94${Font_color_suffix} ${Red_font_prefix}freqtrade ${Font_color_suffix} install folder 
${Red_font_prefix}944${Font_color_suffix} docker_path.sh
${Red_font_prefix}95${Font_color_suffix} change Swap
${Red_font_prefix}96${Font_color_suffix} pdf_txt.sh
${Red_font_prefix}97${Font_color_suffix} tika.sh
${Red_font_prefix}981${Font_color_suffix}${Red_font_prefix} 一 docker token page 6868 6969  docker:Token 6868 web 6969 backend deploy_token_service_backend_webpage.sh ${Font_color_suffix}  
${Red_font_prefix}98${Font_color_suffix} ${Red_font_prefix} 二 docker tika ${Font_color_suffix}   : bridge, setup_docker_compose_google_todynalist_pdftotxt.sh
${Red_font_prefix}980${Font_color_suffix} ${Red_font_prefix}三 docker:9977 webpage of tika${Font_color_suffix}    for 9966(9998) deploy-extractor_docker.sh
${Red_font_prefix}988${Font_color_suffix} pdf_to_html_combined_tika.sh
${Red_font_prefix}sncli${Font_color_suffix} sncli install
${Red_font_prefix}lab${Font_color_suffix} ${Red_font_prefix}jupyter_lab lab_install.sh  ${Font_color_suffix}
${Red_font_prefix}100${Font_color_suffix} ${Red_font_prefix}jupyter: jupyter16666.sh${Font_color_suffix}
${Red_font_prefix}1007${Font_color_suffix} ${Red_font_prefix}jupyter notebook7 : notebook7_install.sh  ${Font_color_suffix}
${Red_font_prefix}101${Font_color_suffix} ${Red_font_prefix}docker: startup_port16_py_jupyter.sh   jupyter1666.sh jupyter166.sh  markdown.sh${Font_color_suffix}
${Red_font_prefix}d88${Font_color_suffix}  ${Red_font_prefix} docker: typecho_docker_setup.sh ${Font_color_suffix}  
${Red_font_prefix}1011${Font_color_suffix} ${Red_font_prefix}calibre_linux_setup_ebook_online_reader.sh${Font_color_suffix}
${Red_font_prefix}d189${Font_color_suffix} Docker 189 readwise  setup-readwise_highlights_viewer.sh
${Red_font_prefix}10111${Font_color_suffix} Docker start_book_docker_instance.sh 
${Red_font_prefix}10112${Font_color_suffix} Docker  public_everyone_start_book_docker_instance.sh
${Red_font_prefix}187${Font_color_suffix} docker 187  : calibre_highlights_converter_dockerup.sh
${Red_font_prefix}102${Font_color_suffix} 中文编码问题 txt
${Red_font_prefix}103${Font_color_suffix} bash  <(curl -sLk  yabs.sh  ) -i
${Red_font_prefix}104${Font_color_suffix} TA-Lib install
${Red_font_prefix}105${Font_color_suffix} git new branch.sh 
${Red_font_prefix}7777${Font_color_suffix} ${Red_font_prefix}docker 7777  :upload_folder.py ${Font_color_suffix}
${Red_font_prefix}7788${Font_color_suffix} ${Red_font_prefix}docker 7788 setup_7788_web_download_docker.sh  ${Font_color_suffix}
${Red_font_prefix}107${Font_color_suffix} curl -sL yabs.sh | bash -s -- -i
${Red_font_prefix}108${Font_color_suffix} ddp_master.sh pytorch ddp distribution  computing
${Red_font_prefix}109${Font_color_suffix} ray_install3.sh
${Red_font_prefix}0${Font_color_suffix} ip checker
${Red_font_prefix}2${Font_color_suffix} list docker_path
${Red_font_prefix}666${Font_color_suffix} temporary bash
${Red_font_prefix}a${Font_color_suffix}  177 docker  markdown_render_dockerfile/markdown_render_docker.sh
${Red_font_prefix}ax${Font_color_suffix} markdown.sh 177 render
${Red_font_prefix}b${Font_color_suffix} config_fzf.sh   install fzf
${Red_font_prefix}cccc${Font_color_suffix} tmux_d/tmux_install.sh
${Red_font_prefix}d${Font_color_suffix} share_data_to_accessor.sh /etc/exports /etc/fstab /mnt/vps_
${Red_font_prefix}e${Font_color_suffix} install_ftp_server.sh
${Red_font_prefix}i${Font_color_suffix} do_zip.sh zip to /data 
${Red_font_prefix}g${Font_color_suffix} distri.sh
${Red_font_prefix}h${Font_color_suffix} init_github_project.sh
${Red_font_prefix}run3g${Font_color_suffix} tmpfs_manager_run.sh
${Red_font_prefix}write${Font_color_suffix} install_dc install_affine install_notepad install_notepad_passwd  install_flatnote install_wf install_standard_note  install_standard_note_443
${Red_font_prefix}some${Font_color_suffix}  neo4j   journald_conf_set docu   outline_coll 
${Red_font_prefix}some${Font_color_suffix}  rt|xray_reality_tcp xray_tls_cl  test_reality  xray_xhttp  xray_grpc  xray_reality_xhttp
${Red_font_prefix}some${Font_color_suffix}  up_v6_gcp_gm  up_v6_gcp_gp  up_v6_aws
${Red_font_prefix}q${Font_color_suffix} exit
sed -i 's/eth0/enp0s3/g'  /etc/sysctl.conf 
nohup command > /dev/null 2>&1 &
nc -l 9  | tar xfvz - ;tar cfzv  -   <*/filei_path> | nc -q 1   <IP> 9 
Receiver: nc -l -p 9 > bar.zip
Sender: nc -q 1 data.zhulei.eu.org 9 < bar.zip
ls ~/.codex/




$(
		echo -e "                 \e[1;38;2;252;33;137m$(hostname)\e[0m      $(echo "$flag_emoji")      \e[1;38;2;252;33;137m$(pwd)\e[0m            \e[1;38;2;252;33;137m$(/usr/bin/ls | wc -l)\e[0m                   "
	)          $today_hit $all_hit
  \r\n\n\n              \e[1;38;2;252;33;137m   👉\e[0m 
\n\n
")" choose
	case $choose in
	222) eval $tcpx ;;
	62) eval $trojan ;;
	63) eval $xray ;;
	64) eval $realm ;;
		#	5) eval $speed;;
	555) wget -qO- bench.sh | bash | tee benchspeed.log ;;
	55) bash <(curl -fSsL https://raw.githubusercontent.com/vpsxb/testrace/main/testrace.sh) ;;

	6.1)
		wg-quick down wg0
		wg-quick down wg1
		wg-quick down wg2
		fix_wg_ipv6_RTNETLINK
		eval $wg61
		bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wgiptabels.sh)
		bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ip_forwarding.sh)
		/sbin/sysctl -p
		;;
	d6) bash <(curl -LSs "https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg_d/wireguard_docker_startup_65506.sh") ;;
		########wg)
		########	wg-quick down wg0
		########	wg-quick down wg1
		########	wg-quick down wg2
		########	fix_wg_ipv6_RTNETLINK
		########	eval $wg
		########	bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wgiptabels.sh)
		########	bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ip_forwarding.sh)
		########	/sbin/sysctl -p
		########	;;
	wg)
		bash <(curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg_setup.sh)
		bash <(curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/iptables_55000_rules.sh)
		;;
	wg-fix) curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg_setup.sh | bash -s -- --keep-confs ;;
	wgv6) bash <(curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg_exit_follows_entry.sh) ;;
	6)
		wg-quick down wg0
		wg-quick down wg1
		wg-quick down wg2
		fix_wg_ipv6_RTNETLINK
		eval $wg
		bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wgiptabels.sh)
		bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ip_forwarding.sh)
		/sbin/sysctl -p
		;;

	7z) bash <(curl -Lk https://raw.githubusercontent.com/HelloWorldWinning/vps/main/openvpn-server_z_good_claude_D/start_up_openvpn-server_z.sh) ;;
	7.0) eval $openvpn ;;
	7.1) eval $openvpn2 ;;
	openvpn2) eval $openvpn2 ;;
	50) eval $v2ray ;;
	8.1) eval $modify_id_of_v2ray ;;
	999) eval $kcptun ;;
	99) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/one_file_transfer4.sh) ;;
	10) eval $ss_go ;;
	11o) eval $dd ;;
	11) eval $dd_debian11 ;;
	12) eval $dd_1 ;;
		#	13) eval $s5;;
		#	13) bash  <(curl -4LkSs https://raw.githubusercontent.com/KANIKIG/Multi-EasyGost/master/gost.sh )       ;;
	13) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/gost.sh) ;;

	13.1) eval $realm2 ;;
	14) eval "${nf}" | tee netflix.log ;;
	15) eval $nfFree ;;
		#       	155) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/warp3 ) ;;
	155) wget -N --no-check-certificate -O /etc/wireguard/warp3 https://raw.githubusercontent.com/HelloWorldWinning/vps/main/warp3 && chmod +x /etc/wireguard/warp3 && sudo ln -s /etc/wireguard/warp3 /usr/bin/warp3 ;;
	16) eval $ss_rust ;;
		#        17) eval $speed2;;
	17) bash <(curl -Lso- https://down.wangchao.info/sh/superspeed.sh) ;;
	18) eval $wg_to_wgcf ;;
	19) eval $xui ;;
	20) eval $open_ipv6 ;;
	21) eval $nf_free2 ;;
	221) eval $nf_free3 ;;
	23)
		eval $wg_after_warp
		eval $ipv4_v6_forwarding
		;;
	24) eval $ipv4_v6_forwarding ;;
	25) (
		sed -i 's/\w\{8\}\-\w\{4\}\-\w\{4\}\-\w\{4\}\-\w\{12\}/12345678-1234-1234-1234-123456789012/g' /usr/local/etc/xray/config.json
		echo 14 | eval $xray
	) ;;

	26) eval "$debian_tools" ;;
	27) eval 'rm -fr  ~/.ssh ;mkdir  ~/.ssh ; echo "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQC7lMkBC39ZW0RFnZZQCrfW2g2mGa2a8TvVd9d+UAfC13oybzrQ4oTEGnJbfhUneDHlo2/sPqN+WsI+xV9bKvUqfv8UfzBk12gB8JRH+gEaj98GqMdiF7YsHLOTDSyUZOEF0WdGORjAFPYOylEQWG/4rDJz7HHTNVoFp5qt8l542ldbSRTNWu8XWsSivEDDkYeb0FeAntn/biz3wXQmwz3myKNcEEBy3UfeysMGDvy/1noL9SQIuyB0Biwtuw4AstykUvoH0AP3nlSc4Cey/n3neCl8di+SBjzWUsICPmJkUQY7szzkFYUbChSO3A9lfmHpJsEGzDiLsF3v2Xdi3UfmfB1MumarW5byR18+KGL2QhCESqLffSONuCQ9UjJdVgdhyKfTTYkjIg8gJ9+1zJbJQq0MBQZw3WQCvyeiaxK/lOAL8CgHGuWDMfshwBgAxiU5mnGICdc253Bdr0pYG3R8CYJZvRmdSfygSZXv3EYDXu1Cz3NBDfdeAU2x6SFygE8= " > ~/.ssh/authorized_keys; sed -i "s/PasswordAuthentication yes/PasswordAuthentication no/g"  /etc/ssh/sshd_config;sed -i "s/#Port 22/Port 54322/g"  /etc/ssh/sshd_config ;sed -i "s/Port 22/Port 54322/g"  /etc/ssh/sshd_config ; sed -i "s/PermitRootLogin no/PermitRootLogin yes/g"  /etc/ssh/sshd_config ; systemctl restart sshd' ;;
	28) eval $wg_for_oracle ;;
	29) eval $dd_oracle ;;
	30) eval $speed3 ;;
	31) eval $ss_latest ;;
	32) eval $ssr ;;
	33) eval $isp_ip ;;
	34) eval $Aria2 ;;
	35) eval "$update_Aria2" ;;
	36) eval "$oc_ipv4_v6_forwarding" ;;
	37.1) eval "$bierendegongju1" ;;
	37.2) eval "$bierendegongju2" ;;
	38) eval "$isp_checker2" ;;
	39) eval "$ping_ip" ;;
	40) eval 'sysctl -p /etc/sysctl.conf' ;;
	41) eval $install_docker ;;
	41.1) eval $install_nginx ;;
	41.2) eval "$probe_x" ;;
		#	42)eval $install_docker_ccaa;;
	ccaa) eval $install_docker_ccaa ;;
	43) eval "$bashrc" ;;
	44) eval "$jupyter_notebook_remote_access" ;;
	45) eval "$latest_arm_kernel" ;;
	46) eval "$disable_all_wg_servers" ;;
	47) eval "${iptables_rules}" ;;
	48) eval "$Linux_tools" ;;
	49) eval "$ss_rust" ;;
	7) eval netstat_filter_quick ;;
	77) eval netstat_filter ;;
	5)
		bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/network_monitor_openai.sh)
		;;
	500) eval ps_filter ;;
	r) read -p 'script to run': x && ${x} ;;
	566) eval "$rdp" ;;
	rdpcli) eval "$rdp" ;;
	56)
		bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/rdp_docker_33399.sh)
		;;
	rdp)
		bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/rdp_docker_33399.sh)
		;;
	33389)
		bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_rdesktop_33389.sh)
		;;
	57) eval "$delete_user" ;;
	58)
		eval "$hysteria"
		sed -i 's/8.8.8.8/8.8.4.4/g' /etc/hihy/conf/hihyServer.json
		;;
	581)
		bash <(curl -Ls https://raw.githubusercontent.com/HyNetwork/hysteria/master/install_server.sh)
		;;
	582) eval "$hy_mine" ;;
	59) eval "$superspeed_uxh | tee speeds.log" ;;
	60) eval "$ping_local" ;;
	61) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/mini_conda.sh) ;;
	miniconda) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/mini_conda.sh) ;;
	611) eval "$jobs_spiders" ;;
		#	eval "$jupyter_notebook_remote_access" ;
		#	bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/jupyter26666.sh)  ;;
	1111)
		eval 'rm -fr  ~/.ssh ;mkdir  ~/.ssh ; echo "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQC7lMkBC39ZW0RFnZZQCrfW2g2mGa2a8TvVd9d+UAfC13oybzrQ4oTEGnJbfhUneDHlo2/sPqN+WsI+xV9bKvUqfv8UfzBk12gB8JRH+gEaj98GqMdiF7YsHLOTDSyUZOEF0WdGORjAFPYOylEQWG/4rDJz7HHTNVoFp5qt8l542ldbSRTNWu8XWsSivEDDkYeb0FeAntn/biz3wXQmwz3myKNcEEBy3UfeysMGDvy/1noL9SQIuyB0Biwtuw4AstykUvoH0AP3nlSc4Cey/n3neCl8di+SBjzWUsICPmJkUQY7szzkFYUbChSO3A9lfmHpJsEGzDiLsF3v2Xdi3UfmfB1MumarW5byR18+KGL2QhCESqLffSONuCQ9UjJdVgdhyKfTTYkjIg8gJ9+1zJbJQq0MBQZw3WQCvyeiaxK/lOAL8CgHGuWDMfshwBgAxiU5mnGICdc253Bdr0pYG3R8CYJZvRmdSfygSZXv3EYDXu1Cz3NBDfdeAU2x6SFygE8= " > ~/.ssh/authorized_keys; sed -i "s/PasswordAuthentication yes/PasswordAuthentication no/g"  /etc/ssh/sshd_config;sed -i "s/#Port 22/Port 54322/g"  /etc/ssh/sshd_config ;sed -i "s/Port 22/Port 54322/g"  /etc/ssh/sshd_config ; sed -i "s/PermitRootLogin no/PermitRootLogin yes/g"  /etc/ssh/sshd_config ; systemctl restart sshd'

		echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDdbCXW2H3AwV6g9N1FXJp1/8EfWQbSJUuIbdHPoBgMU" >>~/.ssh/authorized_keys

		read -p 'hostname =>' USER_NAME && hostnamectl set-hostname $USER_NAME
		cat >>/etc/hosts <<EOF
$(ip route get 1.2.3.4 | awk '{print $7}')   $('hostname')
EOF
		#yes | bash  <(curl --ipv4 -Ls  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/pre_tcpx.sh )
		#bash  <(curl --ipv4 -Ls  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tcpx.sh_v100.0.1.26_modified.sh )
		tmux new-session -d -s pre_ins ' yes | bash  <(curl  -Ls  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tcpx.sh_v100.0.1.26_modified_111.sh ) '
		;;
	1112)
		yes | bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/pre_tcpx.sh)
		;;
	1) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tcpx.sh_v100.0.1.26_modified.sh) ;;
	1.1)

		eval 'rm -fr  ~/.ssh ;mkdir  ~/.ssh ; echo "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQC7lMkBC39ZW0RFnZZQCrfW2g2mGa2a8TvVd9d+UAfC13oybzrQ4oTEGnJbfhUneDHlo2/sPqN+WsI+xV9bKvUqfv8UfzBk12gB8JRH+gEaj98GqMdiF7YsHLOTDSyUZOEF0WdGORjAFPYOylEQWG/4rDJz7HHTNVoFp5qt8l542ldbSRTNWu8XWsSivEDDkYeb0FeAntn/biz3wXQmwz3myKNcEEBy3UfeysMGDvy/1noL9SQIuyB0Biwtuw4AstykUvoH0AP3nlSc4Cey/n3neCl8di+SBjzWUsICPmJkUQY7szzkFYUbChSO3A9lfmHpJsEGzDiLsF3v2Xdi3UfmfB1MumarW5byR18+KGL2QhCESqLffSONuCQ9UjJdVgdhyKfTTYkjIg8gJ9+1zJbJQq0MBQZw3WQCvyeiaxK/lOAL8CgHGuWDMfshwBgAxiU5mnGICdc253Bdr0pYG3R8CYJZvRmdSfygSZXv3EYDXu1Cz3NBDfdeAU2x6SFygE8= " > ~/.ssh/authorized_keys; sed -i "s/PasswordAuthentication yes/PasswordAuthentication no/g"  /etc/ssh/sshd_config;sed -i "s/#Port 22/Port 54322/g"  /etc/ssh/sshd_config ;sed -i "s/Port 22/Port 54322/g"  /etc/ssh/sshd_config ; sed -i "s/PermitRootLogin no/PermitRootLogin yes/g"  /etc/ssh/sshd_config ; systemctl restart sshd'

		echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDdbCXW2H3AwV6g9N1FXJp1/8EfWQbSJUuIbdHPoBgMU" >>~/.ssh/authorized_keys
		bash <(curl -Ls "https://github.com/ylx2016/Linux-NetSpeed/raw/master/tcpx.sh")

		;;

	mianliu2) eval "$trojan_go_mianliu" ;;
	3) eval "$xray_mianliu" ;;
	d80) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_vmess_80_ws_docker_startup.sh) ;;
	xray80) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_vmess_80_ws_docker_startup.sh) ;;

	d80ai) docker_vmess_80_openai_65504 ;;

	d81) bash <(curl -Lk https://raw.githubusercontent.com/HelloWorldWinning/vps/main/openvpn-server_z_good_claude_D/start_up_openvpn-server_z.sh) ;;
	d82) bash <(curl -Lk https://raw.githubusercontent.com/HelloWorldWinning/vps/main/openvpn-server_z_good_claude_D_udp_82/start_up_openvpn-server_z_udp.sh) ;;
	openvpn) bash <(curl -Lk https://raw.githubusercontent.com/HelloWorldWinning/vps/main/openvpn-server_z_good_claude_D_udp_82/start_up_openvpn-server_z_udp.sh) ;;
	openvpn82) bash <(curl -Lk https://raw.githubusercontent.com/HelloWorldWinning/vps/main/openvpn-server_z_good_claude_D_udp_82/start_up_openvpn-server_z_udp.sh) ;;
	openvpn81) bash <(curl -Lk https://raw.githubusercontent.com/HelloWorldWinning/vps/main/openvpn-server_z_good_claude_D/start_up_openvpn-server_z.sh) ;;

	65504) bash <(curl -Lk 'https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ss-rust-launch-tcp-only.sh') ;;
	411) eval "$pre_InstallNET_modified_chu" ;;
	444) eval "$pre_InstallNET_modified_chu_debian12" ;;
	4)
		bash <(curl -Lk 'https://raw.githubusercontent.com/HelloWorldWinning/vps/main/CHU_reinstall_debian_current.sh')
		;;
	dd13)
		bash <(curl -Lk 'https://raw.githubusercontent.com/HelloWorldWinning/vps/main/CHU_reinstall_debian_current13.sh')
		;;
	ddupdate)
		guarded_reinstall
		curl -fLO https://raw.githubusercontent.com/bin456789/reinstall/main/reinstall.sh && bash reinstall.sh debian 13 --username "root" --password "password" --ssh-port 54322 && echo "rebooting in 4s, Ctrl-C to cancel" && sleep 4 && reboot
		;;

	ddupdate_now_now)
		curl -fLO https://raw.githubusercontent.com/bin456789/reinstall/main/reinstall.sh && bash reinstall.sh debian 13 --username "root" --password "password" --ssh-port 54322 && echo "rebooting in 4s, Ctrl-C to cancel" && sleep 4 && reboot
		;;
	4441) bash <(wget --no-check-certificate -qO- 'https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_debian_current_netboot.sh') ;;
	65) eval "$ss_rust2" ;;
		#     66)eval "$ping_local_fast" ;;
		#        66) bash  <(curl --ipv4 -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ping_ask.sh ) ;;
	66) bash <(curl -Ls http://jingyi.today:9090/ping_ask.sh) ;;

	67) eval "$html" ;;
	68)
		read -p "$(echo -e "
1   azure_create
others for input location
\r\n
")" choose
		case $choose in
		1) eval "$azure_create" ;;

		*) read -p "user input = ": others ;;
		esac
		;;

	69) eval "$aws_arm_dd" ;;
	70) eval "$docker_socks5_serjs" ;;
	71) eval "$install_freenom" ;;
	rename)
		read -p 'user name =>': USER_NAME && hostnamectl set-hostname $USER_NAME
		cat >>/etc/hosts <<EOF
$(ip route get 1.2.3.4 | awk '{print $7}')   $('hostname')
EOF
		;;

	8) echo -e "${Red_font_prefix}${Bold_prefix}Listening${Font_color_suffix}. Waiting for incoming data..." && nc -l 9 -q 1 | tar xfvz - ;;
		#		74)read -p 'ip or domain =>': IPIP && tar cfzv  - *  | nc -q 1 ${IPIP} 9 ;;
	9) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/sendfiles.sh) ;;
	75) docker run -itd --name az --restart always -p 8888:8888 dqjdda/azure-manager && docker exec -it az flask admin 1 19860826 ;;
	75.1)
		echo '
方法1：使用cloudshell by Powershell
多订阅：az ad sp create-for-rbac --role owner --scopes /subscriptions/订阅ID
单订阅：$sub_id=$(az account list --query [].id -o tsv) ; az ad sp create-for-rbac --role owner --scopes /subscriptions/$sub_id

方法2：cloudshell by Bash

sub_id=$(az account list --query [].id -o tsv) && az ad sp create-for-rbac --role contributor --scopes /subscriptions/$sub_id

账号：defaultuser
密码：Thisis.yourpassword1
https://github.com/elunez/azure-manager
https://zhile.one/archives/1404.html

'
		;;

	76)
		wget -O AWS-Panel-linux-amd64.zip https://github.com/Yuzuki616/AWS-Panel/releases/download/v0.3.6/AWS-Panel-linux-amd64.zip
		unzip AWS-Panel-linux-amd64.zip
		chmod 777 AWS-Panel-linux-amd64
		nohup ./AWS-Panel-linux-amd64 >/dev/null 2>&1 &
		;;
	1777) eval "${tuic}" ;;
	78) eval "${new_nginx_conf}" ;;
	79) eval "${new_nginx_conf_docker}" ;;
	799) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/new_nginx_conf_docker_html.sh) ;;
	80) curl https://raw.githubusercontent.com/HelloWorldWinning/vps/main/new_nginx_conf.txt.sh ;;
	81) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vim.d/nvim_dc.sh) ;;
	nvim_dc) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vim.d/nvim_dc.sh) ;;
	811) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vim.d/install_neovim_bin.sh) ;;
	nvim_cli) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vim.d/install_neovim_bin.sh) ;;
	81a) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vim.d/bundle.sh) ;;
	82) git clone https://github.com/HelloWorldWinning/vps.git ;;
	83) curl https://raw.githubusercontent.com/HelloWorldWinning/vps/main/md2html.py.sh | bash ;;
	84) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ports_transfer.sh) ;;
	85) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/clean_footprint.sh) ;;
	86) curl -L https://gitlab.com/spiritysdx/za/-/raw/main/ecs.sh -o ecs.sh && chmod +x ecs.sh && bash ecs.sh | tee testvps.log ;;
	866) bash <(curl -fSsL yabs.sh) -i ;;

	87) prefer_ipv4 ;;
	88) option_88_function ;;
	89) curl https://raw.githubusercontent.com/HelloWorldWinning/vps/main/some_notes.sh ;;
	90) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ohmyposh_23_7_2.sh) ;;
	ohmyposhold) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ohmyposh_23_7_2.sh) ;;
	900) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ohmyposh.sh) ;;
	ohmyposh) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ohmyposh.sh) ;;
	91) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/hysteria2.sh) ;;
	cloudreve) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_cloudreve.sh) ;;
	93) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_resolvconf.sh) ;;
	ft) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ft.sh) ;;
	2) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/docker_path_quick.sh) ;;
	22) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/docker_path.sh) ;;
	d2) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/overlay-storage-inspector.sh) ;;
	0)
		bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/sys_info.sh)
		bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ip_check3.sh)
		;;

	95) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/swap.sh) ;;
	swap) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/swap.sh) ;;
	96) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/pdf_txt.sh) ;;
	97) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tika.sh) ;;
	988) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/pdf_to_html_combined_tika.sh) ;;
	981) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/deploy_token_service_backend_webpage.sh) ;;
	98) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/setup_docker_compose_google_todynalist_pdftotxt.sh) ;;
	980) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/url_to_text_docker_d/deploy-extractor_docker.sh) ;;
	sncli) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/sncli.sh) ;;
	100) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/jupyter16666.sh) ;;
	lab) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/lab_install.sh) ;;
	1007) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/notebook7_install.sh) ;;
	1011) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/calibre_linux_setup_ebook_online_reader.sh) ;;
	10111) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/calibre_linux_setup_ebook_online_reader__docker_d2/start_book_docker_instance.sh) ;;
	d189)
		bash <(curl -Lk 'https://raw.githubusercontent.com/HelloWorldWinning/vps/main/book1321_readwise_highlight_D3/setup-readwise_highlights_viewer.sh')
		;;
	10112) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/calibre_linux_setup_ebook_online_reader__docker_d2/public_everyone_start_book_docker_instance.sh) ;;
	d88) yes | bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/typecho_docker_setup.sh) ;;
		#	10122) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/setup_highlight_converter.sh )  ;;
		#	10122) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/setup_highlight_converter__D_docker/run_docker.sh )  ;;
	187) bash <(curl -sSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/setup_highlight_converter__D_fastapi_docker2/calibre_highlights_converter_dockerup.sh) ;;
		#	       	bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/setup_highlight_converter_d/run_highlight_service_docker.sh )  ;;
	docker_install) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_docker_compose_v2_claude.sh) ;;
	101)
		#bash  <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/jupyter1666.sh )
		#bash  <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/jupyter166.sh )
		bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/start_jupyter166_1666_instances.sh)
		bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/markdown_render_dockerfile/markdown_render_docker.sh)
		bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/16_d/startup_port16_py_jupyter.sh)
		echo "======================================="
		echo "sleep 3 seconds..."
		sleep 3
		#netstat -tulnp |grep 166
		netstat -tulnp | grep -E '166|177|16'

		#netstat -tulnp |grep 166 | wc -l
		;;

	d16) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/16_d/startup_port16_py_jupyter.sh) ;;
	102) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/cn_coding.sh) ;;
	103) bash <(curl -sLk yabs.sh) -i ;;
	104) yes | bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ta-lib.sh) ;;
	105) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/branch.sh) ;;
	1066) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/upload_folder.sh) ;;
	7777) bash <(curl -Lsk https://raw.githubusercontent.com/HelloWorldWinning/vps/main/upload_folder_d/run_docker_compose.sh) ;;
	7788) bash <(curl -Lk https://raw.githubusercontent.com/HelloWorldWinning/vps/main/7788_web_new/setup_7788_web_download_docker.sh) ;;
	107) curl -sL yabs.sh | bash -s -- -i ;;

	108) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ddp_master.sh) ;;
	109) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ray_install3.sh) ;;
	ax) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/markdown.sh) ;;
	a) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/markdown_render_dockerfile/markdown_render_docker.sh) ;;

	b) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/fzf_d/config_fzf.sh) ;;
	tmux) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tmux_d/tmux_install.sh) ;;
	cccc) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tmux_d/tmux_install.sh) ;;
	d) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/share_data_to_accessor.sh) ;;
	e) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_ftp_server.sh) ;;
	i) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/do_zip.sh) ;;
	g) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/distri.sh) ;;
	h) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/init_github_project.sh) ;;
	d3010) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/start_docker_affine.sh) ;;
	666) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/temp_bash_d/2024-03-20_14-32-34.sh) ;;
	d443) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/outline_d/outline_setup_openai.sh) ;;
	outline_install) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/outline_d/outline_setup_openai.sh) ;;
	outline) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/outline_d/outline_setup_openai.sh) ;;
	outline_tik) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/outline_authentik_setup.sh) ;;
	udp54000) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/udp_redirect54000_54999.sh) ;;
	udp_re) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/custom_udp_redirect.sh) ;;
	run3g) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tmpfs_manager_run.sh) ;;
	backup) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/add_rsyncbackup_user.sh) ;;
		#	dd) yes |docker system prune -a -f --volumes  ;;
	dd) docker system prune -a -f --volumes ;;
	d2) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/overlay-storage-inspector.sh) ;;
	dt) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tmp-move.sh) ;;
	ghost) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ghost-startup_docker.sh) ;;
	jelly) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/start_jellyfin.sh) ;;
	libre) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/start_libretv.sh) ;;
	gcp0) bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/get_gcp_login_email2.sh) ;;
	gcp) curl -s "http://metadata.google.internal/computeMetadata/v1/instance/attributes/ssh-keys" -H "Metadata-Flavor: Google" | grep -oP '"userName":"\K[^"]+' | head -n 1 ;;
	dttt) ins_dt ;;
	hy2_old) bash <(curl -sSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/hy2.sh) ;;
	hy2) bash <(curl -sSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/hy2_manager.sh) ;;
	tv) bash <(curl -sSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tv.sh) ;;
	bbrv3) bash <(curl -sSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_bbrv3.sh) ;;
	vpn_tools) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vpn-tools.sh) ;;
	chrony) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/chrony.sh) ;;
	d7799) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/nginx-fileserver-setup_7799.sh) ;;
	webtop) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_webtop.sh) ;;
	wg_newer) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg_newer.sh) ;;
	nb_docker) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_netbird_docker.sh) ;;
	nb_cli) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/netbird_cli.sh) ;;
	netbird_cli) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/netbird_cli.sh) ;;
	nb) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/netbird_cli.sh) ;;
	nnn) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/netbird_manager_gm.sh) ;;
	nn) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/netbird-viewing_more.sh) ;;
	n) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/command_netbird-viewing_more.sh) ;;
	d1777) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/1777_d/startup_port1777_md.sh) ;;
	savefile) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/file_recv_ap2/startup_port7778_file_save.sh) ;;
	d7778) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/file_recv_ap2/startup_port7778_file_save.sh) ;;
	gdu) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/dust_gdu_install.sh) ;;
	p) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/pushing_files.sh) ;;
	netbird_de) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/deregister_netbird.sh) ;;
	nb_de) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/deregister_netbird.sh) ;;
	re_info) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/redirect_info.sh) ;;
	run_inodes) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/run-mount-inode-manager.sh) ;;
	restic) bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/restic_setup_d/restic_setup.sh) ;;
	f_cache) curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/_f_cached_setup.sh | bash ;;
	install_dc) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_docker_compose_v2_claude.sh) ;;
	install_affine) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/affine_d/affine_setup.sh) ;;
	notepad) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/setup_Minimalist_Web_Notepad.sh) ;;
	3090) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/setup_Minimalist_Web_Notepad.sh) ;;
	notepad_pw) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/setup_Minimalist_Web_Notepad_passwd.sh) ;;
	3099) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/setup_Minimalist_Web_Notepad_passwd.sh) ;;
	install_flatnote) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/setup_flatnotes.sh) ;;
	install_wf) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/writefreely_setup.sh) ;;
	install_standard_note) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/4433_domain.sh) ;;
	4433) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/4433_domain.sh) ;;
	install_standard_note_443) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/443_trusted_domain_use.sh) ;;
	neo4j) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/Neo4j_setup.sh) ;;
	journald_conf_set) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/journald_conf_set.sh) ;;
	ipv6_one) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ipv6_one.sh) ;;
	ipv6_many) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ipv6_many.sh) ;;
	docu) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/docusaurus_manager.sh) ;;
	outline_coll) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/outline_collections_list.sh) ;;
	outline_list) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/outline_collections_list.sh) ;;
	xray_reality_tcp) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_reality_maneger.sh) ;;
	rt) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_reality_maneger.sh) ;;
	xray_tls_gp) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_tls_maneger_gp.sh) ;;
	xray_tls_cl) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_tls_maneger_cl.sh) ;;
	vision) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_tls_maneger_cl.sh) ;;
	xray_reality_xhttp) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_xhttp_reality_maneger.sh) ;;
	xray_grpc) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_grpc_maneger_docker.sh) ;;
	xray_xhttp) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_xhttp3_maneger_docker_xhttp.sh) ;;
	docmost) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/docmost_setup.sh) ;;
	test_reality) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/test_reality.sh) ;;
	up_v6_gcp_gm) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tools/up_v6_gcp_gm.sh) ;;
	up_v6_gcp_gp) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tools/up_v6_gcp_gp.sh) ;;
	up_v6_aws) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/up_v6_aws.sh) ;;
	copier) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/copier.sh) ;;
	t) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tokentool) ;;
		#mm) bash <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/markmap.sh) ;;
		#mm) python <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/markmap.py) ;;
	mm) curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/markmap.py -o /usr/local/bin/mm && chmod +x /usr/local/bin/mm && echo "✅ Done! 'mm' command installed successfully." || echo "❌ Installation failed." ;;
	mmc) curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/mmc -o /usr/local/bin/mmc && chmod +x /usr/local/bin/mmc && echo "✅ Done! 'mmc' command installed successfully." || echo "❌ Installation failed." ;;
	rmm) curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/markmap_html_to_outline.py -o /usr/local/bin/rmm && chmod +x /usr/local/bin/rmm && echo "✅ Done! 'rmm' cormmand installed successfully." || echo "❌ Installation failed." ;;
		#wos) bash <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wos_bib) ;;
		#tag) bash <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tagcat) ;;
	webdav) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/WebDAV.sh) ;;
	nextcloud_aio) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/Nextcloud_AIO_manager.sh) ;;
	nextcloud_doc) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/Nextcloud_Onlyoffice_publicip_domain.sh) ;;
	nextcloud) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/Nextcloud_publicip_domain.sh) ;;

	acme_install) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_acme-renew-all.sh) ;;
		#acme_install) bash <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_acme.sh) ;;
		#install_acme) bash <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_acme.sh) ;;
	acme) bash /usr/local/bin/acme-manager ;;
	ssl) bash /usr/local/bin/acme-manager ;;

		########acme) acme-manager ;;
		########ssl) acme-manager ;;
		#nq) bash <(curl -sL https://run.NodeQuality.com) ;;

	nq) bash <(curl -sL https://run.NodeQuality.com) 2>&1 | tee /root/nodequality_$(date +%Y%m%d_%H%M%S).log ;;

	wos_bib) curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wos_bib -o /usr/local/bin/wos_bib && chmod +x /usr/local/bin/wos_bib ;;
	sco_bib) curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wos_bib_py -o /usr/local/bin/sco_bib && chmod +x /usr/local/bin/sco_bib ;;
	tt) curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tt -o /usr/local/bin/tt && chmod +x /usr/local/bin/tt && echo "tt tokencount installed" ;;
	oo) curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/pushing_files.sh -o /usr/local/bin/oo && chmod +x /usr/local/bin/oo && echo "oo success installed" ;;
	pl) curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/extract_project_digest.py -o /usr/local/bin/pl && chmod +x /usr/local/bin/pl && echo "pl success installed" ;;
	pp) curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/pp -o /usr/local/bin/pp && chmod +x /usr/local/bin/pp && echo "pp success installed" ;;

	refine) curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/refine_bib_by_filter.py -o /usr/local/bin/refine && chmod +x /usr/local/bin/refine ;;

	get_tc) curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wos_bib_py -o /usr/local/bin/get_tc && chmod +x /usr/local/bin/get_tc ;;
	me) curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/mermaid.py -o /usr/local/bin/me && chmod +x /usr/local/bin/me && echo "mermaid me installed" ;;

	cx) curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/compress_xz -o /usr/local/bin/cx && chmod +x /usr/local/bin/cx && echo "cx installed" ;;
	tagcat) curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tagcat -o /usr/local/bin/tagcat && chmod +x /usr/local/bin/tagcat && echo "tagcat installed" ;;

	anytls) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/anytls.sh) ;;
	naive_dc) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/naive_maneger.sh) ;;
	8543) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/naive_maneger.sh) ;;
	naive_cli) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/naive_systemctl_maneger.sh) ;;
	8443_cli) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/naive_systemctl_maneger.sh) ;;
	8443) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/naive_8443_docker.sh) ;;
	naive) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/naive_8443_docker.sh) ;;
	singbox) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/singbox_manager.sh) ;;
	qb) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/qBittorrent_File_Browser_install.sh) ;;
	16080) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/qBittorrent_File_Browser_install.sh) ;;
	ccaa2) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ccaa2.sh) ;;
	file) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_filebrowser.sh) ;;
	nb_dns) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/netbird-hosts_install.sh) ;;
	dns) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/dns_test_claude.sh) ;;
	dns2) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/dns_test_openai.sh) ;;
	strip_test) python <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/strip_test.py) ;;
	smb) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/smb_install_manager_debugged.sh) ;;
	km) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install-km.sh) ;;
	ds) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install-ds.sh) ;;
		#kk) sudo curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/kk.py -o /usr/local/bin/kk && sudo chmod 0755 /usr/local/bin/kk && chmod +x /usr/local/bin/kk && sudo ln -sf /usr/local/bin/kk /usr/local/bin/kkk ;;
		#kk) sudo curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/kk_color.py -o /usr/local/bin/kk && sudo chmod 0755 /usr/local/bin/kk && sudo ln -sf /usr/local/bin/kk /usr/local/bin/kkk ;;
	#ii) sudo curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/i_color.py -o /usr/local/bin/i && sudo chmod 0755 /usr/local/bin/i && sudo ln -sf /usr/local/bin/i /usr/local/bin/ii ;;
	k) sudo curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/k_color.py -o /usr/local/bin/k &&
		sudo chmod 0755 /usr/local/bin/k &&
		sudo ln -sf /usr/local/bin/k /usr/local/bin/i && echo "k installed successfully" ;;

		#	00)eval "exit";;
	q) eval "exit" ;;
	dd_step1) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/step1-rescue-reimage_new.sh) ;;
	dd_step2) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/step2-normal-finalize_new.sh) ;;
	wg_re) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/prepare-wireguard-vps.sh) ;;

	899) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/setup_install_899.sh) ;;

	o) sudo curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/o_debian -o /usr/local/bin/o && sudo chmod 755 /usr/local/bin/o ;;
		#kl) sudo curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/kl -o /usr/local/bin/kl && sudo chmod 0755 /usr/local/bin/kl && sudo ln -sf /usr/local/bin/kl /usr/local/bin/kn ;;
	kk) curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/kk -o /usr/local/bin/kk && chmod 0755 /usr/local/bin/kk && ln -sf /usr/local/bin/kk /usr/local/bin/kn && echo "kk installed success" ;;

	wt0) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/jupyter-wt0-firewall.sh) ;;
	zram) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_zram.sh) ;;
	#g_s) bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/gemini_switcher.sh) ;;
	ge) curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/gemini_switcher.sh -o /usr/local/bin/ge && chmod +x /usr/local/bin/ge && echo "ge success" ;;
	raw_install) curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/raw_note/main/install_manger.sh | bash -s -- --install ;;
	raw) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/raw_note/main/install_manger.sh) ;;
	xrayd) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_docker_multi.sh) ;;
	xraydrandom) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_docker_multi_4_good.sh) ;;
	gh) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/github_projects_manger.sh) ;;
	#v46) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/v4_v6_temporary_switcher.sh) ;;
	v46)
		URL="https://raw.githubusercontent.com/HelloWorldWinning/vps/main/v4_v6_temporary_switcher.sh"
		TMP=$(mktemp) &&
			(curl -4 -fsSL "$URL" -o "$TMP" || curl -6 -fsSL "$URL" -o "$TMP") &&
			bash "$TMP"
		rm -f "$TMP"
		;;
	ip) bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/save_ip_quality_report.sh) ;;
	outline_fix) curl -fsSL https://raw.githubusercontent.com/USERNAME/REPO/BRANCH/fix_ownership.sh | bash -s -- --apply ;;

	*) echo "wrong input" ;;
	esac
	read -p 'time to go': seconds
	[[ -z "${seconds}" ]] && seconds=0
	#sleep ${seconds}

done
exit
