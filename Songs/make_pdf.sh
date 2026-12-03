#!/usr/bin/env bash
# Pripravi venv (če ga še ni), namesti requirements.txt in naredi seznam_pesmi.pdf.
# Dodatni argumenti se posredujejo skripti songs2pdf.py (npr. -o drugo.pdf).
set -euo pipefail
cd "$(dirname "$0")"

if [ ! -x venv/bin/python ]; then
    echo "Ustvarjam venv ..."
    python3 -m venv venv
fi

venv/bin/python -m pip install -q --upgrade pip
venv/bin/python -m pip install -q -r requirements.txt

venv/bin/python songs2pdf.py \
    --skip "Madžarske pesmi" \
    --last "Mladinske pesmi" \
    --last "Lastne pesmi" \
    "$@"
