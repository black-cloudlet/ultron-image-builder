#!/bin/bash
# RabbitMQ's init container: definitions.json with a salted hash of each
# generated password in place of its placeholder, into the memory-backed volume
# RabbitMQ imports at boot. Each file in the password directory is one user's
# password, named after the user (the projected items in rabbitmq.yaml); the
# template's placeholders say which users must have one. A user without a
# file, or a file that is not ESO's letters and digits, stops the pod here
# rather than in RabbitMQ. Only hashes reach the broker's container.
# bash, not sh: printf's \x escapes are not POSIX.
# Usage: render-definitions.sh <template> <password dir> <output>
set -euo pipefail
template=$1 pwdir=$2 out=$3

# The bytes a string of hex digits spells, on stdout.
unhex() { printf "$(sed 's/../\\x&/g' <<<"$1")"; }

set --
for pw in "$pwdir"/*; do
	[ -e "$pw" ] || break
	user=${pw##*/}
	case $user in
	'' | *[!a-z0-9_]*) echo "password file $pw: user names are [a-z0-9_]"; exit 1 ;;
	esac
	# ESO's generator, symbols 0: letters and digits, no newline. Anything
	# else is not its output, would break the URI clients are given, or would
	# hash to something no client sends.
	pass=$(cat "$pw")
	case $pass in
	'' | *[!A-Za-z0-9]*)
		echo "password for rabbitmq user $user at $pw is empty or not letters and digits only"
		ls -la "$pwdir"; exit 1 ;;
	esac
	[ "$(wc -c <"$pw")" -eq ${#pass} ] \
		|| { echo "password file $pw has bytes after the password"; exit 1; }
	name=$(tr a-z A-Z <<<"$user")
	grep -q "@RABBITMQ_${name}_PASSWORD_HASH@" "$template" \
		|| { echo "password file $pw: $template has no user $user to give it to"; exit 1; }
	# rabbit_password_hashing_sha256: base64 of a 4-byte random salt followed
	# by SHA-256(salt, password). A new salt every start: the import replaces
	# the stored hash each time.
	salt=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n') && [[ $salt =~ ^[0-9a-f]{8}$ ]] \
		|| { echo "could not read a salt from /dev/urandom: '$salt'"; exit 1; }
	digest=$({ unhex "$salt"; printf '%s' "$pass"; } | sha256sum) \
		|| { echo "sha256sum failed on the password for $user"; exit 1; }
	digest=${digest%% *}
	[[ $digest =~ ^[0-9a-f]{64}$ ]] || { echo "sha256sum gave no hash for $user: $digest"; exit 1; }
	# 4 + 32 bytes: 48 characters, no padding.
	hash=$({ unhex "$salt"; unhex "$digest"; } | base64 -w0) && [[ $hash =~ ^[A-Za-z0-9+/]{48}$ ]] \
		|| { echo "could not encode the hash for $user: '$hash'"; exit 1; }
	# base64 is A-Za-z0-9+/=: nothing sed reads in a replacement or as |.
	set -- "$@" -e "s|@RABBITMQ_${name}_PASSWORD_HASH@|$hash|"
done
if [ $# -eq 0 ]; then
	echo "no password files in $pwdir"; ls -la "$pwdir"; exit 1
fi
sed "$@" "$template" > "$out"
if grep -q '@RABBITMQ_' "$out"; then
	echo "these placeholders in $template have no password file in $pwdir:"
	grep -o '@RABBITMQ_[A-Z0-9_]*@' "$out"
	rm -f "$out"; exit 1
fi
