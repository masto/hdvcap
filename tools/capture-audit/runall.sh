#!/bin/zsh
# Scan every capture file in the library (resumable: files already in out/ are skipped).
# Usage: HDVCAP_LIBRARY=/path/to/library ./runall.sh   (needs ffmpeg and ./venv with numpy)
cd "${0:A:h}"; mkdir -p out
LIB=${HDVCAP_LIBRARY:-/Volumes/HDV-Capture/library}
# Original captures only: recapture-N/ and attempt-N/ files share names with the originals.
find "$LIB" -mindepth 2 -maxdepth 2 -name 'T*_s*.*' -type f \( -name '*.m2t' -o -name '*.dv' \) | sort > files.txt
for f in $(cat files.txt); do b=$(basename $f); [[ -f out/$b.json ]] || echo $f; done > todo.txt
xargs -P 3 -n 1 -I{} sh -c './venv/bin/python scan.py "{}" out >> run.log 2>&1 || echo "FAIL {}" >> run.log' < todo.txt
echo ALLDONE >> run.log
