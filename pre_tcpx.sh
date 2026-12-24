#!/bin/bash
#  install app here 2025-06-02_02-50-06
#
# Description:
# This script removes any crontab entry tagged with '#install_1112_related_pre_tcpx_sh'

#################
#################
#################
pip install --break-system-packages tiktoken
# ===== temporary workspace =====
OLD_TMPDIR="${TMPDIR:-}"

TMPDIR_NEW=$(mktemp -d "$HOME/.tmp.XXXXXX")
export TMPDIR="$TMPDIR_NEW"

cleanup_tmp() {
	rm -rf "$TMPDIR_NEW"

	if [ -n "$OLD_TMPDIR" ]; then
		export TMPDIR="$OLD_TMPDIR"
	else
		unset TMPDIR
	fi
}

trap cleanup_tmp EXIT

##############################

curl -Lo /tmp/acme_one_time_install_after_rebuild.sh https://raw.githubusercontent.com/HelloWorldWinning/vps/main/acme_one_time_install_after_rebuild.sh
chmod +x /tmp/acme_one_time_install_after_rebuild.sh
nohup bash /tmp/acme_one_time_install_after_rebuild.sh >/var/log/acme_install.log 2>&1 &

# Define the tag to search for
TAG="#install_1112_related_pre_tcpx_sh"

# Backup current crontab
echo "Backing up current crontab to crontab.bak..."
crontab -l >crontab.bak 2>/dev/null
if [ $? -ne 0 ]; then
	echo "No existing crontab found. Exiting."
#   exit 1
fi

# Remove lines containing the specific tag
echo "Removing lines containing the tag: $TAG"
crontab -l | grep -v "$TAG" >crontab.tmp

# Check if any changes were made
if cmp -s crontab.bak crontab.tmp; then
	echo "No lines with the tag '$TAG' were found. No changes made."
	rm crontab.tmp
#   exit 0
fi

# Install the updated crontab
crontab crontab.tmp
if [ $? -eq 0 ]; then
	echo "Crontab updated successfully."
	# Optionally, remove the backup after successful update
	# rm crontab.bak
else
	echo "Failed to update crontab."
	# Restore from backup in case of failure
	crontab crontab.bak
#   exit 1
fi

# Clean up temporary file
rm crontab.tmp

#
#
#
#
#read -t 5 -p "1 vmess80 ,2 vmess80 openai " REPLY || REPLY=1
#
## Handle timeout/empty input to 1, and invalid inputs to 2
#if [[ -z "$REPLY" ]] || [[ "$REPLY" == "1" ]]; then
#    REPLY=1
#else
#    REPLY=2
# # Prompt for IP/Domain input
# read -p "Please openai ss IP or domain to replace OPENAI_IP_DOMAIN: " new_domain
#fi
#
#echo "Selected: $REPLY"

# Define the cron job command

##(crontab -l 2>/dev/null; echo "44 4 * * * systemctl stop nginx && systemctl stop xray && \"/root/.acme.sh\"/acme.sh --cron --home \"/root/.acme.sh\" && systemctl start nginx && systemctl start xray > /dev/null") | crontab -

#(crontab -l 2>/dev/null; echo "44 4 * * * systemctl stop nginx && systemctl stop xray; \"/root/.acme.sh\"/acme.sh --cron --home \"/root/.acme.sh\" > /root/acme-cron.log 2>&1; systemctl start nginx && systemctl start xray") | crontab -
#(crontab -l 2>/dev/null; echo "44 4 * * * systemctl stop nginx ; systemctl stop xray; \"/root/.acme.sh\"/acme.sh --cron --home \"/root/.acme.sh\" > /root/acme-cron.log 2>&1; systemctl start nginx ; systemctl start xray") | crontab -
#(crontab -l 2>/dev/null; echo "44 4 * * * systemctl stop nginx ; systemctl stop xray; \"/root/.acme.sh\"/acme.sh --cron --home \"/root/.acme.sh\" --force  > /root/acme-cron.log 2>&1; systemctl start nginx ; systemctl start xray") | crontab -
(
	crontab -l 2>/dev/null
	echo "44 4 * * * systemctl stop nginx ; sleep 10 ; systemctl stop xray ; sleep 10 ; docker-compose -f /root/xray_docker_d/docker-compose.yml down ; sleep 10 ; "/root/.acme.sh"/acme.sh --cron --home "/root/.acme.sh"  > /root/acme-cron.log 2>&1 ; docker-compose -f /root/xray_docker_d/docker-compose.yml up -d ; systemctl start nginx ; systemctl start xray"
) | crontab -

#cat >>/etc/hosts<<EOF
#$(ip route get 1.2.3.4 | awk '{print $7}')   $('hostname')
#EOF

#(crontab -l 2>/dev/null; echo "44 4 * * * systemctl stop nginx && \"/root/.acme.sh\"/acme.sh --cron --home \"/root/.acme.sh\" && systemctl start nginx > /dev/null") | crontab -

echo 'export COLORTERM=truecolor' >>~/.bashrc
apt update

apt install -y sudo
apt install -y jq
apt-get update

echo "nameserver 8.8.4.4" | tee -a /etc/resolv.conf
echo "nameserver 8.8.8.8" | tee -a /etc/resolv.conf

apt update
apt-get update

apt install -y python3-pynvim
apt install -y vnstat
apt install -y shfmt
apt install -y colordiff
apt install -y fuse3

apt-get install -y silversearcher-ag
apt-get install -y fd-find
apt-get install -y ripgrep
apt-get install -y git-lfs
apt-get install -y dnsutils

ln -s /usr/lib/cargo/bin/fd /usr/local/bin/fd

apt install -y ncdu
apt install -y duf
apt install -y ftp
apt install -y dfc
apt install -y black
apt install -y eza
apt install -y exa

apt-get install -y xsel
apt-get install -y xclip
apt-get install -y git
apt-get install -y poppler-utils
apt-get install -y calcurse
apt-get install -y imagemagick
apt-get install -y apache2-utils

git config http.postBuffer 524288000

apt-get install -y apache2-utils
apt-get install -y lsof
apt-get install -y wget
apt-get install -y curl
apt-get install -y nmap
apt-get install -y neofetch
apt-get install -y btop
apt-get -y install fd-find
apt-get -y install httpie

git config --global core.editor "vim"

#apt install fzf -y

#apt install docker-compose -y
### compose v2 install
# Record the Docker bootstrap and the first six service installers separately.
docker_setup_log=$(mktemp /var/log/pre_tcpx-docker.XXXXXX) || docker_setup_log=/dev/stderr
printf 'Docker setup log: %s\n' "$docker_setup_log"

run_docker_setup() (
	local script=$1 tmp rc=0
	shift
	printf '\n[%s] START %s\n' "$(date -Is)" "$script"
	tmp=$(mktemp) || return 1
	trap 'rm -f -- "$tmp"' EXIT
	if ! curl -fsSL --retry 3 --connect-timeout 15 --max-time 120 \
		"https://raw.githubusercontent.com/HelloWorldWinning/vps/main/$script" -o "$tmp" ||
		[[ ! -s $tmp ]]; then
		echo "[FAIL] download $script"
		return 1
	fi
	bash -n "$tmp" || {
		echo "[FAIL] syntax $script"
		return 1
	}
	bash "$tmp" || rc=$?
	printf '[EXIT %s] %s\n' "$rc" "$script"
	if (($#)); then
		local name state
		for name in "$@"; do
			state=$(docker container inspect -f '{{.State.Status}}' "$name") || state=unknown
			printf '[CONTAINER] %s %s\n' "$name" "$state"
			[[ $state == running ]] || rc=1
		done
	fi
	return "$rc"
)

docker_setup_step() {
	if ! run_docker_setup "$@" >>"$docker_setup_log" 2>&1; then
		printf '[WARN] %s failed. See %s\n' "$1" "$docker_setup_log" >&2
	fi
}

docker_setup_step install_docker_compose_v2_claude.sh
#####bash <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_docker_compose_v1_claude.sh )

sleep 4

#bash <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_vmess_80_ws_docker_startup.sh)

apt install -y net-tools
apt install -y unzip
apt install -y mc
apt install -y lynx
apt install -y telnet
apt install -y zip
apt install -y lsof
apt install -y vim
apt install -y httpie
apt install -y netcat-openbsd
apt install -y tree
apt install -y screen
apt install -y htop
apt install -y tmux
apt install -y rsync

timedatectl set-timezone Australia/Perth

#echo '--ipv4' >>~/.curlrc
#echo 'inet4_only = on' >>~/.wgetrc
#alias tls="tmux list-sessions"

ln -s /usr/bin/python3 /usr/local/bin/python

bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ip_forwarding.sh)
###########

mkdir -p /data

#source /root/.bashrc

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

prefer_ipv4

mkdir -p /root/themes/

#wget   --inet4-only  -O  /root/themes/gmay3.omp.json https://raw.githubusercontent.com/HelloWorldWinning/vps/main/gmay3.omp.json

wget -O /root/themes/gmay3.omp.json https://raw.githubusercontent.com/HelloWorldWinning/vps/main/gmay3.omp.json

mkdir -p ~/.vscode-server/data/Machine/
sleep 1
wget -O ~/.vscode-server/data/Machine/settings.json https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vim.d/settings_vscode.json
wget -O ~/.vscode-server/data/Machine/custom.css https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vim.d/custom.css

# ipv4_v6_forwarding='bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ip_forwarding.sh  )'
bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ip_forwarding.sh)
#
#
##### vim
#bash <(curl -4Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vim.d/nvim.sh)

#### bash  <(curl --ipv4 -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/swapDD.sh  )

# Set XDG_CACHE_HOME for the current session
#export XDG_CACHE_HOME="/root/.cache/oh-my-posh"

##echo 'export XDG_CACHE_HOME="/root/.cache/oh-my-posh"' >>  $HOME/.bashrc

export XDG_CACHE_HOME=$HOME/.cache/oh-my-posh
export OMP_CACHE_DIR=$HOME/.oh-my-posh/cache
mkdir -p "$XDG_CACHE_HOME"
mkdir -p "$OMP_CACHE_DIR"

cat <<EOF >>$HOME/.bashrc
export XDG_CACHE_HOME=$HOME/.cache/oh-my-posh
export OMP_CACHE_DIR=$HOME/.oh-my-posh/cache
export UV_CACHE_DIR="$HOME/.cache/uv"
EOF
source $HOME/.bashrc

#echo "XDG_CACHE_HOME has been set to $XDG_CACHE_HOME"

####bash  <(curl --ipv4 -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ohmyposh.sh  )
#
#3bash  <(curl --ipv4 -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ohmyposh_23_7_2.sh  )

###curl -4s https://ohmyposh.dev/install.sh | bash -s
# export env1=value1 && export env2=value2 && bash my.sh

#(export XDG_CACHE_HOME=$HOME/.cache/oh-my-posh && export OMP_CACHE_DIR=$HOME/.oh-my-posh/cache) && (curl -s https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ohmyposh_23_7_2.sh | bash -s)

mkdir -p /root/.config/neofetch

wget -O /root/.config/neofetch/config.conf https://raw.githubusercontent.com/HelloWorldWinning/vps/main/neofetch_config.conf

cat <<"EOF" >>/etc/sysctl.conf
net.core.rmem_max=26214400
net.core.wmem_max=26214400
net.ipv4.tcp_rmem=4096 87380 26214400
net.ipv4.tcp_wmem=4096 65536 26214400
EOF

cat <<"EOF" >>~/.bashrc
alias h='htop'
alias hc='htop --sort-key PERCENT_CPU'
alias hm='htop --sort-key PERCENT_MEM'
alias bt='btop'
EOF

cat <<"EOF" >/etc/resolv.conf
nameserver 8.8.4.4
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF

########### vmess
#bash <(curl -4fSsL  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_mianliu_only_vmess_80_DD.sh )

#  docker version

#if [ "$REPLY" -eq 1 ]; then
#    # commands for when REPLY equals 1
#    echo "You selected option 1"
#else
#bash <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vmess_D/xray_vmess_80_ws_docker_openai_ss_65504.sh)
## Define the configuration file path
#CONFIG_PATH="/root/xray_docker_d/config.yml"
#
## Check if config file exists at the specified path
#if [ ! -f "$CONFIG_PATH" ]; then
#    echo "Error: config.yml not found at $CONFIG_PATH"
#    exit 1
#fi
#
### Prompt for IP/Domain input
##read -p "Please enter the IP or domain to replace OPENAI_IP_DOMAIN: " new_domain
#
### Validate input is not empty
##if [ -z "$new_domain" ]; then
##    echo "Error: Input cannot be empty"
##    exit 1
##fi
#
## Create backup of original file
#cp "$CONFIG_PATH" "${CONFIG_PATH}.backup"
#
## Replace the text using sed
## Note: Using different delimiter (|) since the path might contain forward slashes
#sed -i "s|OPENAI_IP_DOMAIN|$new_domain|g" "$CONFIG_PATH"
#
## Check if replacement was successful
#if [ $? -eq 0 ]; then
#    echo "Successfully replaced OPENAI_IP_DOMAIN with $new_domain"
#    echo "A backup of the original file has been created as ${CONFIG_PATH}.backup"
#else
#    echo "Error occurred during replacement"
#    # Restore from backup
#    mv "${CONFIG_PATH}.backup" "$CONFIG_PATH"
#  # exit 1
#fi
#
## Make sure the config file has correct permissions
#chmod 644 "$CONFIG_PATH"
#cd /root/xray_docker_d/
#docker-compose down
#sleep 2
#docker-compose up -d
#cd  $HOME
#fi
#

########### vmess end
#bash <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_vmess_80_ws_docker_startup.sh )

# Give the daemon time to start. Keep the remaining installers independent.
{
	echo "[$(date -Is)] Docker checks before the first service"
	command -v docker docker-compose || :
	docker compose version || :
	for ((attempt = 1; attempt <= 15; attempt++)); do
		timeout 5s docker info >/dev/null 2>&1 && break
		sleep 2
	done
	timeout 10s docker version || echo '[WARN] Docker unavailable'
} >>"$docker_setup_log" 2>&1

docker_setup_step ss-rust-launch-tcp-only.sh ss-rust-server-tcp
docker_setup_step openvpn-server_z_good_claude_D/start_up_openvpn-server_z.sh openvpn_tcp
docker_setup_step openvpn-server_z_good_claude_D_udp_82/start_up_openvpn-server_z_udp.sh openvpn_udp
docker_setup_step upload_folder_d/run_docker_compose.sh upload_service_docker_compose_folder-markdown-app-1
docker_setup_step start_jupyter166_1666_instances.sh jupyter166_d-jupyter166-1 jupyter1666_d-jupyter1666-1
docker_setup_step markdown_render_dockerfile/markdown_render_docker.sh markdown_render_docker-markdown-app-1

cat <<"EOF" >>/etc/resolv.conf
nameserver 8.8.4.4
nameserver 1.1.1.1
nameserver 8.8.8.8
nameserver 1.0.0.1
EOF

### compose v2 install
#bash <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_docker_compose_v2_claude.sh )

# Define the unique identifier
#unique_id_bashrc="echo_To_bashrc_txt_unique_id_bashrc"
#
## Check if the unique identifier exists in ~/.bashrc
#if grep -q "$unique_id_bashrc" ~/.bashrc; then
#	echo "Unique identifier found in ~/.bashrc. Ignoring."
#else
#	# If the unique identifier doesn't exist, append the content to ~/.bashrc
#	echo "Unique identifier not found in ~/.bashrc. Adding."
#	echo export setup_time_first=\"$(date)\" >>~/.bashrc
#	echo 'export next_payment_date=""' >>~/.bashrc
#	curl -sSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/echo_To_bashrc.txt >>~/.bashrc
#fi

bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/swapDD.sh)

curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/python_D/cleanpy.sh >/usr/bin/cpy
chmod +x /usr/bin/cpy

bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/disable_ssh_password.sh)

bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vifm_installer.sh)

rm /root/crontab.bak
rm /root/pre_tcpx.sh

############  wg
#
#net_card=$(ip addr | grep BROADCAST | head -1 | awk '{print $2; exit}' | cut -d ":" -f 1)
#
#wgcf_card=$(ip addr | grep "wgcf:" | awk '{print $2}' | cut -d ":" -f 1)
#warp_card=$(ip addr | grep "warp:" | awk '{print $2}' | cut -d ":" -f 1)
#
#if [ "$wgcf_card" == "wgcf" ]; then
#	wg_card="wgcf"
#elif [ "$warp_card" == "warp" ]; then
#	wg_card="warp"
##elif [ -z "$wgcf_card" ] && [ -z "$warp_card" ]; then
#else
#	wg_card=$net_card
#fi
#
# fix_wg_ipv6_RTNETLINK() {
#	cat >>/etc/sysctl.conf <<EOF
#net.ipv6.conf.all.disable_ipv6 = 0
#net.ipv6.conf.default.disable_ipv6 = 0
#net.ipv6.conf.lo.disable_ipv6 = 0
#EOF
#	sysctl -p
#}
#sleep 5
#
#wg-quick down wg0
#wg-quick down wg1
#wg-quick down wg2
#fix_wg_ipv6_RTNETLINK
#
#apt upgrade -y
#apt update -y
#apt install iptables -y
#apt install wireguard -y
#wget -O /etc/wireguard/wg0.conf https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg0.conf
#sed -i "s/eth0/${wg_card}/g" /etc/wireguard/wg0.conf
#systemctl enable wg-quick@wg0.service
#systemctl restart wg-quick@wg0.service
#
#wget -O /etc/wireguard/wg1.conf https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg1.conf
#sed -i "s/eth0/${wg_card}/g" /etc/wireguard/wg1.conf
#systemctl enable wg-quick@wg1.service
#systemctl restart wg-quick@wg1.service
#
#wget -O /etc/wireguard/wg2.conf https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg2.conf
#sed -i "s/eth0/${wg_card}/g" /etc/wireguard/wg2.conf
#systemctl enable wg-quick@wg2.service
#systemctl restart wg-quick@wg2.service
#
#/usr/bin/wg-quick up wg0
#/usr/bin/wg-quick up wg1
#/usr/bin/wg-quick up wg2
#
##  bash  <(curl -Ls  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wgiptabels.sh )
#sleep 6
#bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wgiptabels.sh)
#bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/iptables_55000_rules.sh)
#bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ip_forwarding.sh)
#
##bash  <(curl -4LSs  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/udp_redirect54000_54999.sh )
##/sbin/sysctl -p
##sysctl -p /etc/sysctl.conf
#
############wg  end

###########  wg
sleep 5
apt-get update -y && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
bash <(curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg_setup.sh)
bash <(curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/iptables_55000_rules.sh)
###########wg  end

#apt install -y zoxide
bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/fzf_d/config_fzf.sh)

# startup_port16_py_jupyter.sh
bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/16_d/startup_port16_py_jupyter.sh)

#bash <(curl -fSsL4  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install-helix.sh   )
bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_rust.sh)

bash <(curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/setup_highlight_converter__D_fastapi_docker2/calibre_highlights_converter_dockerup.sh)

##########
##########
##########
##########
##########
# First, get the content of the script
#curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tmp-move.sh >/tmp/tmp-move.sh
#
## Then, create a function in .bashrc with the content
#echo 'dt() {' >/tmp/dt_function
#cat /tmp/tmp-move.sh >>/tmp/dt_function
#echo '}' >>/tmp/dt_function
#
## Replace the existing dt function in .bashrc
#sed -i '/dt()/,/}/d' ~/.bashrc
#cat /tmp/dt_function >>~/.bashrc
#
## Clean up
#rm /tmp/tmp-move.sh /tmp/dt_function
##########
##########
##########
##########
##########
# install app here 2025-06-02_02-50-06

dpkg --configure -a

wget https://dystroy.org/dysk/download/x86_64-linux/dysk -O dysk && chmod +x dysk && mv dysk /usr/local/bin/

#plain=off
#oldtext=darkred
#newtext=white
#diffstuff=cyan
#cvsstuff=magenta

cat >/etc/colordiffrc <<'EOF'
newtext=white
banner=no
EOF

apt install fuse -y
apt install fuse -y

bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vpn-tools.sh)

bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/nginx-fileserver-setup_7799.sh)

bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/1777_d/startup_port1777_md.sh)

bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/file_recv_ap2/startup_port7778_file_save.sh)

bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/dust_gdu_install.sh)

apt update
apt full-upgrade -y
apt install -y linux-image-amd64 linux-headers-amd64

#
apt install systemd-timesyncd -y
systemctl enable systemd-timesyncd
systemctl start systemd-timesyncd
timedatectl set-ntp true
#

bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/chrony.sh)

#bash <(curl -fSsL4  https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_netbird_docker.sh )
bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/netbird_cli.sh)

bash <(curl -fSsL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/wg_newer.sh)

bash <(curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vim.d/nvim_dc.sh)
######## for nvim start

pip install pynvim
pip install jedi

pip3 install pynvim
pip3 install jedi

npm i -g typescript-language-server typescript
######## for nvim  end

apt install -y bsdmainutils
apt install -y bc

curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/_f_cached_setup.sh | bash
bash <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/setup_Minimalist_Web_Notepad.sh)
bash <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/setup_Minimalist_Web_Notepad_passwd.sh)

apt update && apt install cargo ripgrep pandoc -y
cargo install ripgrep_all

#bash <(curl -4Ls https://raw.githubusercontent.com/HelloWorldWinning/vps/main/vim.d/nvim.sh)
# rt 443 安装
####printf "\n\n\n0\n" | bash <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/xray_reality_maneger.sh)

curl -sL https://github.com/gokcehan/lf/releases/latest/download/lf-linux-amd64.tar.gz | tar xz
mv lf /usr/local/bin/
mkdir -p ~/.config/lf
cat >~/.config/lf/lfrc <<'EOF'
map <enter> open
cmd open $nvim "$f"
EOF
apt install ranger -y
bash <(curl -s https://raw.githubusercontent.com/kamiyaa/joshuto/master/utils/install.sh)

# 1. Download to /usr/local/bin (in $PATH by default on Debian)
wget -O /usr/local/bin/tagcat https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tagcat
chmod +x /usr/local/bin/tagcat

wget -O /usr/local/bin/tokencount https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tokencount
chmod +x /usr/local/bin/tokencount
###apt install  -y openssh-server
#########DEBIAN_FRONTEND=noninteractive yes| apt install -y openssh-server
DEBIAN_FRONTEND=noninteractive apt-get -y -q install openssh-server

dpkg --configure -a

#!/usr/bin/env bash
#set -Eeuo pipefail
install_openssh_server_forcefully() {
	local apt_timeout="${1:-180s}" # hard limit for apt-get install
	local dpkg_timeout="${2:-90s}" # hard limit for dpkg --configure -a
	local kill_after="${3:-5s}"    # after TERM, wait this long, then KILL

	if [ "$(id -u)" -eq 0 ]; then
		SUDO=()
	else
		SUDO=(sudo)
	fi

	hard_kill_apt_dpkg() {
		echo "[WARN] Force killing apt/dpkg/debconf processes..." >&2

		"${SUDO[@]}" bash -c '
      set +e

      pkill -TERM -x apt-get 2>/dev/null
      pkill -TERM -x apt 2>/dev/null
      pkill -TERM -x dpkg 2>/dev/null
      pkill -TERM -x dpkg-preconfigure 2>/dev/null
      pkill -TERM -x debconf 2>/dev/null
      pkill -TERM -f "whiptail|dialog|needrestart|ucf" 2>/dev/null

      sleep 2

      pkill -KILL -x apt-get 2>/dev/null
      pkill -KILL -x apt 2>/dev/null
      pkill -KILL -x dpkg 2>/dev/null
      pkill -KILL -x dpkg-preconfigure 2>/dev/null
      pkill -KILL -x debconf 2>/dev/null
      pkill -KILL -f "whiptail|dialog|needrestart|ucf" 2>/dev/null
    '
	}

	cleanup_apt_dpkg_locks() {
		echo "[WARN] Cleaning apt/dpkg lock files after forced kill..." >&2

		"${SUDO[@]}" bash -c '
      set +e

      rm -f /var/lib/dpkg/lock-frontend
      rm -f /var/lib/dpkg/lock
      rm -f /var/cache/apt/archives/lock
      rm -f /var/lib/apt/lists/lock
    '
	}

	run_with_hard_timeout() {
		local label="$1"
		local limit="$2"
		local kill_after_local="$3"
		shift 3

		echo "[INFO] Running: ${label}"
		echo "[INFO] Hard timeout: ${limit}, kill-after: ${kill_after_local}"

		local rc=0
		"${SUDO[@]}" env \
			DEBIAN_FRONTEND=noninteractive \
			DEBIAN_PRIORITY=critical \
			NEEDRESTART_MODE=a \
			UCF_FORCE_CONFFOLD=1 \
			APT_LISTCHANGES_FRONTEND=none \
			timeout --signal=TERM --kill-after="${kill_after_local}" "${limit}" "$@" || rc=$?

		if [ "$rc" -eq 0 ]; then
			echo "[INFO] Success: ${label}"
			return 0
		fi

		if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
			echo "[ERROR] Timeout/killed: ${label}, rc=${rc}" >&2
			hard_kill_apt_dpkg
			cleanup_apt_dpkg_locks
			return 124
		fi

		echo "[ERROR] Failed: ${label}, rc=${rc}" >&2
		return "$rc"
	}

	local final_rc=0
	local rc=0

	echo "[INFO] Installing openssh-server with hard anti-stuck protection..."

	run_with_hard_timeout \
		"apt-get install openssh-server" \
		"${apt_timeout}" \
		"${kill_after}" \
		apt-get \
		-y \
		-q \
		-o Dpkg::Use-Pty=0 \
		-o DPkg::Lock::Timeout=5 \
		-o Dpkg::Options::=--force-confdef \
		-o Dpkg::Options::=--force-confold \
		install openssh-server

	rc=$?
	if [ "$rc" -ne 0 ]; then
		final_rc="$rc"
		echo "[WARN] apt-get install did not complete cleanly; continuing to protected dpkg recovery..." >&2
	fi

	run_with_hard_timeout \
		"dpkg --configure -a" \
		"${dpkg_timeout}" \
		"${kill_after}" \
		dpkg \
		--force-confdef \
		--force-confold \
		--configure -a

	rc=$?
	if [ "$rc" -ne 0 ]; then
		final_rc="$rc"
		echo "[ERROR] dpkg recovery did not complete cleanly." >&2
		hard_kill_apt_dpkg
		cleanup_apt_dpkg_locks
	fi

	if [ "$final_rc" -eq 0 ]; then
		echo "[INFO] openssh-server install/configure completed without hanging."
	else
		echo "[ERROR] openssh-server install/configure failed or was force-killed, rc=${final_rc}" >&2
	fi

	return "$final_rc"
}

# Usage:
#   install_openssh_server_forcefully <apt_timeout> <dpkg_timeout> <kill_after>

#curl -4Lo /tmp/acme_one_time_install_after_rebuild.sh https://raw.githubusercontent.com/HelloWorldWinning/vps/main/acme_one_time_install_after_rebuild.sh
#chmod +x /tmp/acme_one_time_install_after_rebuild.sh
#nohup bash /tmp/acme_one_time_install_after_rebuild.sh >/var/log/acme_install.log 2>&1 &

bash <(curl -Lk https://raw.githubusercontent.com/HelloWorldWinning/vps/main/7788_web_new/setup_7788_web_download_docker.sh)

apt install -y socat
#install_openssh_server_forcefully 180s 90s 5s
install_openssh_server_forcefully 180s 90s 5s || echo "[WARN] openssh-server step failed, continuing" >&2

bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_acme-renew-all.sh)
##bash <(curl -4LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_acme.sh)
#curl -Lo /tmp/install_acme.sh https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_acme.sh
#chmod +x /tmp/install_acme.sh
#bash -x /tmp/install_acme.sh

bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_filebrowser.sh)
bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/netbird-hosts_install.sh)

#rm -r /root/.rustup/toolchains/stable-x86_64-unknown-linux-gnu/share/doc/rust/html
#source "$HOME/.cargo/env" && rustup update
#source "$HOME/.cargo/env" && rustup toolchain install stable
#source "$HOME/.cargo/env" && rustup component add rust-analyzer
#  dns_test_claude.sh
bash <(curl -Lk 'https://raw.githubusercontent.com/HelloWorldWinning/vps/main/dns_test_claude.sh')

pip install --break-system-packages tiktoken

########## small CLI tools (each one independent; a failure never stops the script)
########## small CLI tools (each one independent; a failure never stops the script)
set +e # safety net in case anything above re-enabled errexit
B=https://raw.githubusercontent.com/HelloWorldWinning/vps/main

install_bin() { # $1 = repo file, $2 = destination path
	if curl -fsSL "$B/$1" -o "$2" && chmod 0755 "$2"; then
		echo "[OK]   $2"
	else
		echo "[FAIL] $2 (from $1)" >&2
	fi
}

install_bin compress_xz /usr/local/bin/cx
install_bin k_color.py /usr/local/bin/k
ln -sf /usr/local/bin/k /usr/local/bin/i
ln -sf /usr/local/bin/k /usr/local/bin/ii
install_bin kk /usr/local/bin/kk
install_bin kl /usr/local/bin/kl
ln -sf /usr/local/bin/kl /usr/local/bin/kn
install_bin tt /usr/local/bin/tt
install_bin o_debian /usr/local/bin/o
install_bin pushing_files.sh /usr/local/bin/oo

echo "---- verify ----"
ls -l /usr/local/bin/{cx,k,i,ii,kk,kl,kn,tt,o,oo}

#bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_zram.sh)

curl -Ls https://raw.githubusercontent.com/HelloWorldWinning/raw_note/main/install_manger.sh | bash -s -- --install

rm -f /root/crontab.bak /root/pre_tcpx.sh
echo "---- configure zram ----"

curl -fLSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_zram.sh \
	-o /tmp/install_zram.sh || exit 1

#setsid -w bash /tmp/install_zram.sh </dev/null || exit 1
ZRAM_NO_MENU=1 setsid -w bash /tmp/install_zram.sh </dev/null || exit 1

echo "---- zram configuration finished ----"

(export XDG_CACHE_HOME=$HOME/.cache/oh-my-posh && export OMP_CACHE_DIR=$HOME/.oh-my-posh/cache) && (curl -s https://raw.githubusercontent.com/HelloWorldWinning/vps/main/ohmyposh.sh | bash -s)

bash <(curl -sL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/tmux_d/tmux_install.sh)

marker="echo_To_bashrc_txt_unique_id"

if grep -qF "$marker" ~/.bashrc; then
	echo "Marker found in ~/.bashrc. Ignoring."
else
	echo "Marker not found in ~/.bashrc. Adding."
	tmp=$(mktemp)
	if curl -fsSL https://raw.githubusercontent.com/HelloWorldWinning/vps/main/echo_To_bashrc.txt -o "$tmp"; then
		{
			echo "export setup_time_first=\"$(date)\""
			echo 'export next_payment_date=""'
			cat "$tmp"
		} >>~/.bashrc
	else
		echo "[FAIL] could not download echo_To_bashrc.txt" >&2
	fi
	rm -f "$tmp"
fi

{
	echo "[$(date -Is)] Containers before reboot"
	docker ps -a --format '{{.Names}} {{.Status}}' || echo '[WARN] docker ps failed'
} >>"$docker_setup_log" 2>&1

##################################################
# Future extensions — execute sequentially
##################################################

docker_setup_step pre_tcpx_sub1.sh
docker_setup_step pre_tcpx_sub2.sh
docker_setup_step pre_tcpx_sub3.sh

##################################################

reboot
