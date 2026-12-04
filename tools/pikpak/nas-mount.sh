#!/bin/sh
# Mount the Huawei home-storage SMB share (aria2's download target).
#
# Credentials: /etc/nas.cred (chmod 600), plain "username=..." / "password=..."
# lines. NOTE: OpenWrt 19.07 has no cifs-utils, so busybox mount hands options
# straight to the kernel, which does NOT understand credentials=FILE -- the
# username/password therefore have to be passed inline (visible in /proc/mounts).
#
# The Huawei AS6020 speaks SMB 2.1 only (3.0 -> ENOENT), so try that first.
#
# 这个 NAS 的 SMB 会话会隔几小时自己死掉，而且死法很恶心：/proc/mounts 里还
# 挂着，路径却已经 404（dentry 没了）。所以这里的关键是：
#   1. 用 umount -l（即使路径已不存在也能摘），并等到 /proc/mounts 真正干净
#   2. 摘干净后 rm -rf + mkdir 重建挂载点，绝不叠加挂载
#   3. 挂完必须写入验证，失败就重来，最多 3 轮
#
# cache=none 很关键：默认的 cache=strict 下，写大文件（GB 级）会触发内核
# lib/iov_iter.c:979 的 WARNING，把整个 cifs 会话打死。实测 cache=none 下
# 写 1.5GB 零告警、34MB/s，会话稳定。
CRED=/etc/nas.cred
SHARE="//192.168.2.108/家庭共享"
MP=/mnt/nas
PROBE="$MP/.k3health"
TAG=nas-mount

log() { logger -t "$TAG" "$*"; }

[ -f "$CRED" ] || { log "missing $CRED"; exit 1; }
. "$CRED"

mkdir -p "$MP" 2>/dev/null

mounted() { grep -q " $MP cifs" /proc/mounts; }

# 会话是否真的可用：写入 + 读回（读缓存靠不住，必须写）
alive() {
	[ -d "$MP" ] || return 1
	echo k3 > "$PROBE" 2>/dev/null || return 1
	[ "$(cat "$PROBE" 2>/dev/null)" = "k3" ] || return 1
	return 0
}

unmount_all() {
	i=0
	while mounted && [ $i -lt 10 ]; do
		i=$((i + 1))
		umount "$MP" 2>/dev/null || umount -f "$MP" 2>/dev/null || umount -l "$MP" 2>/dev/null
		sleep 1
	done
	mounted && return 1
	return 0
}

mount_once() {
	# 干净挂载点：必须是普通空目录，不能叠在残留挂载上
	if [ -d "$MP" ] && ! mounted; then
		rm -rf "$MP" 2>/dev/null
	fi
	mkdir -p "$MP" 2>/dev/null || return 1

	for v in 2.1 3.0 2.0; do
		if mount -t cifs "$SHARE" "$MP" \
			-o "username=$username,password=$password,iocharset=utf8,vers=$v,uid=0,gid=0,file_mode=0666,dir_mode=0777,rsize=65536,wsize=65536,actimeo=1,cache=none"; then
			if alive; then
				log "mounted $SHARE (smb $v)"
				mkdir -p "$MP/下载" 2>/dev/null
				return 0
			fi
			log "mounted with smb $v but unusable, retrying"
			umount -l "$MP" 2>/dev/null
			sleep 1
			mkdir -p "$MP" 2>/dev/null
		fi
	done
	return 1
}

# 会话还活着就直接退出
if mounted && alive; then
	mkdir -p "$MP/下载" 2>/dev/null
	exit 0
fi

if mounted; then
	log "stale cifs session, remounting"
	unmount_all || log "unmount failed, will try to mount anyway"
fi

try=0
while [ $try -lt 3 ]; do
	try=$((try + 1))
	if mount_once; then
		exit 0
	fi
	log "mount attempt $try failed"
	unmount_all
	sleep 2
done

log "mount failed after 3 attempts"
exit 1
