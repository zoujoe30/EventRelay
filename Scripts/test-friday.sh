#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../Tests/Friday"
exec /usr/bin/python3 -IBS -c '
import os,sys,unittest
sys.path.insert(0,os.getcwd())
suite=unittest.defaultTestLoader.loadTestsFromNames(
    ["offline","renewal.Renewal","dual","approval_test","migration","process_test"])
r=unittest.TextTestRunner(verbosity=2).run(suite)
sys.exit(not r.wasSuccessful())
'
