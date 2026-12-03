#!/bin/sh
# Mount the Huawei home-storage SMB share (aria2's download target).
#
# Credentials: /etc/nas.cred (chmod 600), plain "username=..." / "password=..."
# lines. NOTE: OpenWrt 19.07 has no cifs-utils, so busybox mount hands options
# straight to the kernel, which does NOT understand credentials=FILE -- the
# username/password therefore have to be passed inline (visible in /proc/mounts).
#
# The Huawei AS6020 speaks SMB 2.1 only (3.0 -> ENOENT), so try that first.
CRED=/etc/nas.cred
SHARE="//192.168.2.108/家庭共享"
MP=/mnt/nas

[ -f "$CRED" ] || { logger -t nas-mount "missing $CRED"; exit 1; }
. "$CRED"

mkdir -p "$MP" 2>/dev/null

# A cifs session can die while the mount entry stays behind (stat -> ENOENT),
# so health-check with a real stat instead of trusting /proc/mounts.
if grep -q " $MP cifs" /proc/mounts; then
	# 写入探针：读缓存会被页缓存骗过，只有真正写下去才知道会话是否还活着
	if echo k3 > "$MP/.k3health" 2>/dev/null; then
		mkdir -p "$MP/下载"
		exit 0
	fi
	logger -t nas-mount "stale cifs session, remounting"
	umount -l "$MP" 2>/dev/null
	sleep 1
	# 会话死透时挂载点目录可能连 dentry 一起消失，必须先重建再挂
	mkdir -p "$MP" 2>/dev/null
fi

for v in 2.1 3.0 2.0; do
	if mount -t cifs "$SHARE" "$MP" \
		-o "username=$username,password=$password,iocharset=utf8,vers=$v,uid=0,gid=0,file_mode=0666,dir_mode=0777,rsize=65536,wsize=65536,actimeo=1"; then
		logger -t nas-mount "mounted $SHARE (smb $v)"
		mkdir -p "$MP/下载"
		exit 0
	fi
done

logger -t nas-mount "mount failed"
exit 1