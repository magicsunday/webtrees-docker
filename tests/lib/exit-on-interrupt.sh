# shellcheck shell=bash
# run-parallel.sh lets every bash script that it starts read this file. Without
# the trap a script goes on with its next command when the interrupted program
# handled the signal itself.
trap 'exit 130' INT
