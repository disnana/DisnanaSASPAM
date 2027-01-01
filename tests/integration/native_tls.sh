#!/bin/bash
set -euo pipefail
# Native gateway test with a temporary loopback certificate and Unix bridge.
python3 -m unittest discover -s tests -p test_native_tls.py -v
