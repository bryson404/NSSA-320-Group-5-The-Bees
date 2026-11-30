#!/usr/bin/env bash
# Offline M5 test suite (no Azure/Ansible/Terraform needed). Exit 0 only if everything passes.
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
rc=0
echo "##### 1/3 static checks of restore.yml";            python3 static_checks.py        || rc=1
echo; echo "##### 2/3 helper scripts on real archives";    bash test_restore_scripts.sh    || rc=1
echo; echo "##### 3/3 dr-test.sh orchestration (stubbed)"; bash test_dr_workflow.sh       || rc=1
echo; [[ $rc -eq 0 ]] && echo "M5 OFFLINE SUITE: ALL PASSED" || echo "M5 OFFLINE SUITE: FAILURES"
exit $rc
