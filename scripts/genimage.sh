#!/bin/bash

set -e

ROOTFS_PATH=$(find ${PWD} -maxdepth 1 -mindepth 1 -type d -name '.debos-*' -printf '%T@ %p\n' | sort -nr | head -n 1 | awk '{ print $2 }')/root
ROOTFS_SIZE=$(du -sm $ROOTFS_PATH | awk '{ print $1 }')

ZIP_NAME=${1}
VG_NAME=${2} && [ "${VG_NAME}" == "False" ] && VG_NAME="droidian"
EXTRA_ARTIFACTS=${3}
ROOTFS_LV_LIST=($4)

WORK_DIR=${ZIP_NAME}.work
IMG_SIZE=$(( ${ROOTFS_SIZE} + 250 + 128 + 150 )) # FIXME 250MB + 128MB + 150MB contingency
IMG_MOUNTPOINT=".image"

clean() {
	rm -rf ${WORK_DIR}
}
trap clean EXIT

# Crate temporary directory
mkdir ${ZIP_NAME}.work

# create target base image
echo "Creating empty image"
dd if=/dev/zero of=${WORK_DIR}/userdata.raw bs=1M count=${IMG_SIZE}

# Loop mount
echo "Mounting image"
DEVICE=$(losetup -f)

losetup ${DEVICE} ${WORK_DIR}/userdata.raw

# Create LVM physical volume
echo "Creating PV"
pvcreate ${DEVICE}

# Create LVM volume group
echo "Creating VG"
vgcreate "${VG_NAME}" "${DEVICE}"

# Create LVs, currently
# 1) droidian-persistent (128M)
# 2) droidian-reserved (32M)
# 3) droidian-rootfs (rest)
echo "Creating LVs"
lvcreate --zero n -L 128M -n droidian-persistent "${VG_NAME}"
lvcreate --zero n -L 32M -n droidian-reserved "${VG_NAME}"
lvcreate --zero n -l 100%FREE -n droidian-rootfs "${VG_NAME}"

vgchange -ay "${VG_NAME}"
vgscan --mknodes -v

sleep 5

# Try to determine the real device. vgscan --mknodes would have
# created the links as expected, but our /dev won't actually have
# the device mapper devices since they appeared after the container
# start.
# A workaround for that (see moby#27886) is to bind mount the host's /dev,
# but since we start systemd as well this might/will create issues with
# the host system.
# We workaround that by bind-mounting /dev to /host-dev, so that the host's
# /dev is still available, but we need to determine the correct path
# by ourselves
ROOTFS_VOLUME=$(realpath /dev/mapper/${VG_NAME}-droidian--rootfs)
ROOTFS_VOLUME=${ROOTFS_VOLUME/\/dev/\/host-dev}

# Create rootfs filesystem
echo "Creating rootfs filesystem"
mkfs.ext4 -O ^metadata_csum -O ^64bit -O ^orphan_file ${ROOTFS_VOLUME}

# mount the image
echo "Mounting root image"
mkdir -p $IMG_MOUNTPOINT
mount ${ROOTFS_VOLUME} ${IMG_MOUNTPOINT}

# copy rootfs content
echo "Syncing rootfs content"
rsync --archive -H -A -X ${ROOTFS_PATH}/* ${IMG_MOUNTPOINT}
rsync --archive -H -A -X ${ROOTFS_PATH}/.[^.]* ${IMG_MOUNTPOINT}
sync

# Create stamp file
mkdir -p ${IMG_MOUNTPOINT}/var/lib/halium
touch ${IMG_MOUNTPOINT}/var/lib/halium/requires-lvm-resize

# create artifact rootfs files tar.gz
if [ "${EXTRA_ARTIFACTS}" == "True" ]; then
    echo "Creating artifact rootfs files tar.gz"
    tar zcf  "out/${ZIP_NAME%.zip}_ROOTFS.tar.gz" -C ${IMG_MOUNTPOINT} .
fi

# umount the image
echo "umount root image"
umount ${IMG_MOUNTPOINT}

# create artifact rootfs lv raw image
if [ "${EXTRA_ARTIFACTS}" == "True" ]; then
    echo "Creating artifact rootfs lv raw image"
    dd if="${ROOTFS_VOLUME}" of="${WORK_DIR}/${ZIP_NAME%.zip}_LV-rootfs.raw" bs=4M
    echo "Compressing raw image artifact into a tar.gz"
    tar zcf "out/${ZIP_NAME%.zip}_LV-rootfs.raw.tar.gz" -C "${WORK_DIR}" "${ZIP_NAME%.zip}_LV-rootfs.raw"
    echo "Cleaning uncompressed image"
    rm "${WORK_DIR}/${ZIP_NAME%.zip}_LV-rootfs.raw"
fi

# clean up
vgchange -an "${VG_NAME}"

losetup -d ${DEVICE}

img2simg ${WORK_DIR}/userdata.raw ${WORK_DIR}/userdata.img
rm -f ${WORK_DIR}/userdata.raw

# Prepare target zipfile
echo "Preparing zipfile"
cp -R android-image-flashing-template/template ${WORK_DIR}/target
mv ${WORK_DIR}/userdata.img ${WORK_DIR}/target/data/userdata.img

# Copy kernel and stuff
bootimage=$(find ${ROOTFS_PATH}/boot -iname boot.img* -type f | head -n 1)
recovery=$(find ${ROOTFS_PATH}/boot -iname recovery.img* -type f | head -n 1)
dtbo=$(find ${ROOTFS_PATH}/boot -iname dtbo.img* -type f | head -n 1)
vbmeta=$(find ${ROOTFS_PATH}/boot -iname vbmeta.img* -type f | head -n 1)
vendorboot=$(find ${ROOTFS_PATH}/boot -iname vendor_boot.img* -type f | head -n 1)

[ -e "${bootimage}" ] && cp "${bootimage}" ${WORK_DIR}/target/data/boot.img
[ -e "${recovery}" ] && cp "${recovery}" ${WORK_DIR}/target/data/recovery.img
[ -e "${dtbo}" ] && cp "${dtbo}" ${WORK_DIR}/target/data/dtbo.img
[ -e "${vbmeta}" ] && cp "${vbmeta}" ${WORK_DIR}/target/data/vbmeta.img
[ -e "${vendorboot}" ] && cp "${vendorboot}" ${WORK_DIR}/target/data/vendor_boot.img

if [ -e "${bootimage}" ]; then
	kernel_version=$(basename ${bootimage})
	kernel_version=${kernel_version/boot.img-//}

	cat \
		${ROOTFS_PATH}/usr/lib/flash-bootimage/flash-bootimage.conf \
		${ROOTFS_PATH}/usr/lib/flash-bootimage/${kernel_version}.conf \
		> ${WORK_DIR}/target/data/device-configuration.conf
else
	touch ${WORK_DIR}/target/data/device-configuration.conf
fi

# Create boot images related artifacts
# First get the kernel image version using strings
if [ -e "${bootimage}" ] && [ "${EXTRA_ARTIFACTS}" == "True" ]; then
    MKBOOT_IN_PATH="${ROOTFS_PATH}/boot"
    MKBOOT_IN_FILE="$(basename ${bootimage})"
    echo "Executing berb-mkbootimg-mgr to get the kernel version using strings"
    strings_kernel_ver="$(\
        berb-mkbootimg-mgr \
        --device-target=vayu \
        --action=strings-kernel-ver \
        --bootimg-get-from=dir \
        --bootimg-get-from-dir-path=${MKBOOT_IN_PATH} \
        --bootimg-get-from-dir-file=${MKBOOT_IN_FILE} \
        --ramdisk-get-from=image \
        --kernel-get-from=image \
        --batch \
        | tail -n 1 )"
    echo "VAR strings_kernel_ver = ${strings_kernel_ver}"
fi

# Create multiple (or single) boot imgs for boot LVs list
# Function for multi scenario
generate_multi_lv_artifacts() {
    # Skip if not enabled
    [ "${ROOTFS_LV_LIST[0]}" == "False" ] && return 0
    echo "Generating boot image artifacts for multiple rootfs LVs"
    for lv_name in ${ROOTFS_LV_LIST[@]}; do
        berb-mkbootimg-mgr \
        --device-target=vayu \
        --action=bootimg-repack \
        --cmdline-input-type=image \
        --os-patchlvl-input-type=image \
        --git-repo-mode=url \
        --bootimg-get-from=dir \
        --bootimg-get-from-dir-path=${MKBOOT_IN_PATH} \
        --bootimg-get-from-dir-file=${MKBOOT_IN_FILE} \
        --bootimg-out-path=/buildd/sources/out \
        --bootimg-out-file=default-ext  \
        --ramdisk-get-from=image \
        --kernel-get-from=image \
        --action-sub=cmdline-rootfs-lv-edit \
        --rootfs-lv=${lv_name} \
        --batch
    done
        #--action-sub=ramdisk-get-skel \
        #--bootimg-build-release=testing
}
# Finally creeate the boot image artifact/s
if [ -e "${bootimage}" ] && [ "${EXTRA_ARTIFACTS}" == "True" ] && [ "${#ROOTFS_LV_LIST[@]}" -gt "0" ]; then
    generate_multi_lv_artifacts
elif [ -e "${bootimage}" ] && [ "${EXTRA_ARTIFACTS}" == "True" ]; then
    echo "Creating artifact single boot-lv out/boot-${strings_kernel_ver}.img"
    cp "${bootimage}" "out/boot-${strings_kernel_ver}.img"
fi

# Create boot extra artifacts
if [ "${EXTRA_ARTIFACTS}" == "True" ]; then
    # Create dtbo image artifact
    [ -e "${dtbo}" ] && echo "Creating artifact out/dtbo-${strings_kernel_ver}.img" && cp "${dtbo}" "out/dtbo-${strings_kernel_ver}.img"
    # Create vbmeta image artifact
    [ -e "${vbmeta}" ] && echo "Creating artifact out/vbmeta.img"  && cp "${vbmeta}" "out/vbmeta.img"
    # Create vendor_boot image artifact
    [ -e "${vendorboot}" ] && echo "Creating artifact out/vendor_boot-${strings_kernel_ver}.img" && cp "${vendorboot}" "out/vendor_boot-${strings_kernel_ver}.img"
fi

# generate zip
echo "Generating zip"
(cd ${WORK_DIR}/target ; zip -r9 ../../out/$ZIP_NAME * -x .git README.md *placeholder)

echo "done."
