#!/bin/bash

# ERSAP runtime paths (not defined in Dockerfile)
export ERSAP_HOME=$(pwd)/ersap
export ERSAP_USER_DATA=/global/cfs/cdirs/amsc016/haidis/ersap-data
# C++ ERSAP/xMsg libraries (libersap.so, libxmsg.so) live in lib64; actors in lib
export LD_LIBRARY_PATH=$ERSAP_HOME/lib64:$ERSAP_HOME/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
# source /rootlib/root/bin/thisroot.sh
