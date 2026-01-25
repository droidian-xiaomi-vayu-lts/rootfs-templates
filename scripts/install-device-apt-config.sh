#!/bin/bash

APT_PACKAGES="${1}"

echo "SCRIPT: Variable APT_PACKAGES = "${APT_PACKAGES}""

if [ -n "${APT_PACKAGES}" ]; then
    echo "Variable APT_PACKAGES defined"
    echo "Updating apt repositories"
    apt-get update
    echo "Checking the supplied packages..."
    arr_apt_packages=($APT_PACKAGES)
    echo "Array 0 = ${arr_apt_packages[0]}"
    echo "Array 1 = ${arr_apt_packages[1]}"
    for package in ${arr_apt_packages[@]}; do
        package_found="$(apt-cache show "${package}")"
        [ -n "${package_found}" ] || package_missing="yes"
    done
    if [ "${package_missing}" == "yes" ]; then
	    echo "Missing supplied device apt package/s"
	    exit 1
    fi
    echo "Installing ${APT_PACKAGES}..."         
    apt-get install -y ${APT_PACKAGES}
fi
