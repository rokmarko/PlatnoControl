#!/bin/bash -e

#ROOT=$(tar -tf archive.tar | head -1 | cut -d/ -f1)
#echo $ROOT

rm -rf host.$2
#tar -xvf $1 --transform="s|^$ROOT|host.$2|"
mkdir -p "host.$2"
tar -xf $1 --strip-components=1 -C "host.$2"
#mv arm-buildroot-linux-gnueabihf_sdk-buildroot host.$2
host.$2/relocate-sdk.sh
