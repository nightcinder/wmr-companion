#!/bin/sh
# Runs inside the MobSF container as its JADX (MOBSF_JADX_BINARY) and records
# the exit code. MobSF reports nothing when JADX dies after writing part of the
# code, so the release gate reads this file: 0 and 3 (some methods not
# decompiled, normal for this app) are complete runs.
/home/mobsf/.MobSF/tools/jadx/jadx-*/bin/jadx "$@"
code=$?
echo "$code" >> /tmp/jadx-exit
exit "$code"
