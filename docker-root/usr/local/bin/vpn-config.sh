#!/bin/bash
_VPN_TYPE="$(cat /etc/vpn-type)"
echo "_VPN_TYPE=$_VPN_TYPE"
echo 'SANGFOR_ROOT=/usr/share/sangfor'
echo 'export VPN_ROOT VPN_RESOURCES VPN_BIN VPN_CONF VPN_TUN FORCE_OPEN_PORTS VPN_UI VPN_PROGS'
case "$_VPN_TYPE" in
	"EC_GUI" | "EC_CLI" )
		echo '
		VPN_ROOT=$SANGFOR_ROOT/EasyConnect
		VPN_RESOURCES=$VPN_ROOT/resources
		VPN_BIN=$VPN_RESOURCES/bin
		VPN_CONF=$VPN_RESOURCES/conf
		VPN_TUN=tun0
		VPN_PROCS="CSClient svpnservice ECAgent"
		FORCE_OPEN_PORTS=54530
		vpn_daemon() {
			rm -f "$VPN_CONF/ECDomainFile"

			# 在 EasyConnect 前端启动过程中，会出现 cms client connect failed 的报错，此时应该启动 sslservice.sh。但这个脚本启动得太早也会没有作用。
			# (来自 https://blog.51cto.com/13226459/2476193 的线索，感谢文章作者)
			# 进一步研究发现此时应启动 svpnservice 和 CSClient 两个程序
			{
				fake-hwaddr-run $VPN_BIN/ECAgent
				kill $!
			} > >(
					grep "\\[Register\\]cms client connect failed|ECDomainFile domain socket connect failed" -Em 1 --line-buffered
					killall -9 svpnservice CSClient
					# 在某些性能不佳的设备上（尤其是如果使用了 qemu-user 来模拟运行其他架构的 EasyConnect），CSClient 和 svpnservice 启动较慢，
					# 此时有可能 CSClient 启动完成前 ECAgent 就会等待超时、登录失败，因此启动 CSClient 前先将 ECAgent 休眠（发送 STOP 信号），
					# CSClient 启动完成（以 fifo 文件 ECDomainFile 存在为标志）后再解除 ECAgent 休眠（发送 CONT 信号）
					killall -STOP ECAgent
					fake-hwaddr-run "$VPN_BIN/svpnservice" -h "$VPN_SOURCES" &
					fake-hwaddr-run "$VPN_BIN/CSClient" &
					wait
					until [ -e "$VPN_CONF/ECDomainFile" ]; do
						sleep 0.1
					done
					killall -CONT ECAgent
					exec cat >/dev/null
				) &
		}'
		if [ "EC_GUI" = "$_VPN_TYPE" ] ; then
			echo '
			VPN_UI=$VPN_ROOT/EasyConnect
			vpn_ui() {
				LD_LIBRARY_PATH="$VPN_ROOT:${LD_LIBRARY_PATH}" "$VPN_UI" --enable-transparent-visuals --disable-gpu
			}'
		else
			echo '
			VPN_UI=$VPN_BIN/easyconn
			vpn_ui() {
				"$VPN_UI" login -t autologin
				pidof -x svpnservice > /dev/null || bash -c "exec easyconn login $CLI_OPTS"
				# # 重启一下 tinyproxy
				# service tinyproxy restart
				while pidof -x svpnservice > /dev/null ; do
				       sleep 1
				done
				echo svpn stop!
			}'
		fi
		;;
	ATRUST )
		echo '
		VPN_ROOT=$SANGFOR_ROOT/aTrust
		VPN_RESOURCES=$VPN_ROOT/resources
		VPN_BIN=$VPN_RESOURCES/bin
		VPN_CONF=$VPN_RESOURCES/conf
		VPN_UI=$VPN_ROOT/aTrustTray
		VPN_TUN=utun7
		FORCE_OPEN_PORTS=54631
		VPN_PROCS=aTrustAgent
		vpn_daemon() {
			# aTrust 用 getlogin_r 或者 loginctl 来获取用于运行 54531 http 服务的非 root 用户：
			# - 先尝试 getlogin_r，若获取到 root 则失败，服务无法启动（这是 podman 上无法启动服务的原因）；
			# - 若获取不到则，使用 loginctl 等工具（已经过 hook，可以提供普通用户供 aTrust 使用，此为原本 docker 上的行为）。
			# 此处使用 LD_PRELOAD 来让 getlogin_r 直接返回该普通用户，从而使 podman 也能够正常启动服务。
			FAKE_LOGIN=sangfor LD_PRELOAD=/usr/local/lib/fake-getlogin.so LD_LIBRARY_PATH="$VPN_ROOT:$VPN_BIN:${LD_LIBRARY_PATH}" \
				fake-hwaddr-run $VPN_BIN/aTrustAgent --plugin plugin-daemon --plugin-cmd \| >/dev/null &
		}
		vpn_ui() {
			$VPN_UI --no-sandbox
		}'
		;;
	ETRUST )
		echo '
		VPN_ROOT=/usr/local/etrust
		VPN_BIN=$VPN_ROOT/bin
		VPN_UI=$VPN_ROOT/ui/etrust-ui
		VPN_TUN=etrust0
		FORCE_OPEN_PORTS=
		VPN_PROCS="etrust-serverd etrust-ui etrust-csproxyd etrust-cmdclient etrust-dnsproxy"
		vpn_daemon() {
			# eTrust(csproxyd) 以相对路径 ./lib/ 加载 ScS 插件，必须在安装目录 /usr/local/etrust 下启动，
			# 否则 opendir ./lib/ 失败(loadScsPlugins error)，数据面起不来。
			cd "$VPN_ROOT" || return 1
			# 启动核心守护进程 etrust-serverd（其后台会按需拉起 etrust-csproxyd / etrust-dnsproxy / strongSwan）。
			./etrust-serverd >/dev/null 2>&1 &
			# 网络守护：eTrust 登录后会下发 OUTPUT 拦截链 ETRUST_ACCESSRESTRICT(末尾默认 DROP，仅放行内网网段)
			# 并改写 /etc/resolv.conf。在容器里这会把 danted/tinyproxy/VNC 的正常出网全部掐断(表现为“网络断了”)。
			# 此处持续清除该拦截链，保证容器自身网络(及代理/VNC)不被 eTrust 的安全策略打断。单实例，避免重连时堆积。
			if [ ! -e /tmp/etrust_netguard.pid ] || ! kill -0 "$(cat /tmp/etrust_netguard.pid 2>/dev/null)" 2>/dev/null; then
				(
					while true; do
						iptables -D OUTPUT -j ETRUST_ACCESSRESTRICT 2>/dev/null
						iptables -F ETRUST_ACCESSRESTRICT 2>/dev/null
						sleep 2
					done
				) &
				echo $! > /tmp/etrust_netguard.pid
			fi
		}
		vpn_ui() {
			cd "$VPN_ROOT" || return 1
			"$VPN_UI"
		}'
		;;
	* )
		echo "ERROR: Unknown _VPN_TYPE: $_VPN_TYPE" >&2
		;;
esac
